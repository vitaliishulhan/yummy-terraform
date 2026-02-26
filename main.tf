terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.58.0"
    }

    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.6.2"
    }
  }

  required_version = ">= 1.1.0"
}

locals {
  backend_path        = "${path.module}/../yummy-backend"
  frontend_path       = "${path.module}/../yummy-frontend"
  backend_image_name  = "${var.app_name}-backend"
  frontend_image_name = "${var.app_name}-frontend"
}

provider "azurerm" {
  subscription_id = var.subscription_id
  features {}
}


resource "azurerm_resource_group" "app_rg" {
  name     = var.app_name
  location = var.location
}

// ===
// VNet and Subnets
// ===

resource "azurerm_virtual_network" "yummy_vnet" {
  name                = "yummy-vnet"
  resource_group_name = azurerm_resource_group.app_rg.name
  location            = var.location
  address_space       = ["10.0.0.0/16"]

}

resource "azurerm_subnet" "yummy_vnet_default_subnet" {
  name                              = "default"
  resource_group_name               = azurerm_resource_group.app_rg.name
  virtual_network_name              = azurerm_virtual_network.yummy_vnet.name
  address_prefixes                  = ["10.0.0.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"
}

resource "azurerm_subnet" "aci_subnet" {
  name                              = "aci_subnet"
  resource_group_name               = azurerm_resource_group.app_rg.name
  virtual_network_name              = azurerm_virtual_network.yummy_vnet.name
  address_prefixes                  = ["10.0.1.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"

  delegation {
    name = "aci-delegation"
    service_delegation {
      name = "Microsoft.ContainerInstance/containerGroups"

      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

resource "azurerm_subnet" "frontend_subnet" {
  name                 = "frontend_subnet"
  virtual_network_name = azurerm_virtual_network.yummy_vnet.name
  resource_group_name  = azurerm_resource_group.app_rg.name

  address_prefixes                  = ["10.0.2.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"

  delegation {
    name = "frontend-delegation"
    service_delegation {
      name    = "Microsoft.Web/serverFarms"
      actions = ["Microsoft.Network/virtualNetworks/subnets/action"]
    }
  }
}

resource "azurerm_subnet" "postgres_subnet" {
  name                 = "postgres_subnet"
  virtual_network_name = azurerm_virtual_network.yummy_vnet.name
  resource_group_name  = azurerm_resource_group.app_rg.name

  address_prefixes                  = ["10.0.3.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"

  delegation {
    name = "postgres-delegation"
    service_delegation {
      name    = "Microsoft.DBforPostgreSQL/flexibleServers"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# ===
# PostgreSQL
# ===
resource "random_id" "pg_suffix" {
  byte_length = 2
}

resource "azurerm_private_dns_zone" "postgres_dns" {
  name                = "privatelink.postgres.database.azure.com"
  resource_group_name = azurerm_resource_group.app_rg.name
}

resource "azurerm_private_dns_zone_virtual_network_link" "postgres_dns_link" {
  name                  = "postgres-dns-link"
  resource_group_name   = azurerm_resource_group.app_rg.name
  private_dns_zone_name = azurerm_private_dns_zone.postgres_dns.name
  virtual_network_id    = azurerm_virtual_network.yummy_vnet.id
}

resource "azurerm_postgresql_flexible_server" "pg_server" {
  create_mode         = "Default"
  name                = "${var.app_name}-db-server-${random_id.pg_suffix.hex}"
  resource_group_name = azurerm_resource_group.app_rg.name
  location            = var.location

  administrator_login    = var.pg_admin_user
  administrator_password = var.pg_admin_password
  version                = "16"
  sku_name               = "B_Standard_B1ms"
  storage_mb             = 32768
  delegated_subnet_id    = azurerm_subnet.postgres_subnet.id

  backup_retention_days         = 7
  geo_redundant_backup_enabled  = false
  public_network_access_enabled = false
  private_dns_zone_id           = azurerm_private_dns_zone.postgres_dns.id

  lifecycle {
    ignore_changes = [zone]
    # prevent_destroy = true
  }
}

resource "azurerm_postgresql_flexible_server_configuration" "disable_ssl" {
  name      = "require_secure_transport"
  server_id = azurerm_postgresql_flexible_server.pg_server.id
  value     = "OFF"
}

resource "azurerm_postgresql_flexible_server_database" "db" {
  server_id = azurerm_postgresql_flexible_server.pg_server.id
  name      = var.pg_db_name
  collation = "en_US.utf8"
  charset   = "UTF8"

  lifecycle {
    # prevent_destroy = true
  }
}

# env file with db info for backend
resource "local_file" "env_file" {
  depends_on = [azurerm_postgresql_flexible_server.pg_server]

  filename = "${local.backend_path}/db.env"

  content = <<EOT
    PGHOST=${azurerm_postgresql_flexible_server.pg_server.fqdn}
    PGUSER=${var.pg_admin_user}
    PGPASSWORD=${var.pg_admin_password}
    PGDATABASE=${var.pg_db_name}
  EOT
}

# ACR
resource "random_string" "acr_suffix" {
  length  = 4
  upper   = false
  numeric = true
  special = false
}

resource "azurerm_container_registry" "acr" {
  name                = "${var.app_name}acr${random_string.acr_suffix.result}"
  resource_group_name = azurerm_resource_group.app_rg.name
  location            = var.location
  sku                 = "Basic"
  admin_enabled       = true
}

provider "docker" {
  registry_auth {
    address  = azurerm_container_registry.acr.login_server
    username = azurerm_container_registry.acr.admin_username
    password = azurerm_container_registry.acr.admin_password
  }
}

# ===
# Docker Images and Deployments
# ===

# DB Seeder
resource "docker_image" "db_seeder" {
  depends_on = [
    local_file.env_file,
    azurerm_postgresql_flexible_server.pg_server,
    azurerm_postgresql_flexible_server_database.db
  ]

  name = "${azurerm_container_registry.acr.login_server}/${local.backend_image_name}-db-seeder"

  build {
    context    = local.backend_path
    dockerfile = "${local.backend_path}/Dockerfile.db-seeder"
  }

  triggers = {
    dir_checksum = sha1(join("", [for f in fileset(local.backend_path, "./scripts/**") : filesha1("${local.backend_path}/${f}")]))
  }
}

resource "docker_registry_image" "registry_db_seeder" {
  name          = docker_image.db_seeder.name
  keep_remotely = true

  triggers = {
    db_seeder_image_hash = docker_image.db_seeder.repo_digest
  }
}

resource "azurerm_container_group" "db_seeder" {
  depends_on          = [docker_registry_image.registry_db_seeder]
  name                = "${var.app_name}-db-seeder"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  os_type             = "Linux"
  restart_policy      = "Never"
  ip_address_type     = "Private"
  subnet_ids          = [azurerm_subnet.aci_subnet.id]

  image_registry_credential {
    server   = azurerm_container_registry.acr.login_server
    username = azurerm_container_registry.acr.admin_username
    password = azurerm_container_registry.acr.admin_password
  }
  container {
    name   = "${local.backend_image_name}-db-seeder"
    image  = docker_registry_image.registry_db_seeder.name
    cpu    = "0.5"
    memory = "1.0"

    environment_variables = {
      RUN_SEED   = "true"
      PGHOST     = azurerm_postgresql_flexible_server.pg_server.fqdn
      PGUSER     = var.pg_admin_user
      PGDATABASE = var.pg_db_name
    }

    secure_environment_variables = {
      PGPASSWORD = var.pg_admin_password
    }

    ports {
      port     = 80
      protocol = "TCP"
    }
  }
}

# Backend
resource "docker_image" "backend" {
  depends_on = [
    local_file.env_file,
    azurerm_postgresql_flexible_server.pg_server,
    azurerm_postgresql_flexible_server_database.db
  ]

  name = "${azurerm_container_registry.acr.login_server}/${local.backend_image_name}"
  build {
    context  = local.backend_path
    no_cache = true
  }
}

resource "docker_registry_image" "registry_backend" {
  name          = docker_image.backend.name
  keep_remotely = true

  triggers = {
    backend_image_hash = docker_image.backend.repo_digest
  }
}

resource "azurerm_container_group" "backend" {
  depends_on          = [docker_registry_image.registry_backend]
  name                = "${var.app_name}-container-group"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  os_type             = "Linux"
  restart_policy      = "Never"

  ip_address_type = "Private"
  subnet_ids      = [azurerm_subnet.aci_subnet.id]

  image_registry_credential {
    server   = azurerm_container_registry.acr.login_server
    username = azurerm_container_registry.acr.admin_username
    password = azurerm_container_registry.acr.admin_password
  }

  container {
    name   = local.backend_image_name
    image  = docker_registry_image.registry_backend.name
    cpu    = "0.5"
    memory = "1.0"

    ports {
      port     = 80
      protocol = "TCP"
    }
  }
}

resource "local_file" "fe_env_file" {
  depends_on = [azurerm_container_group.backend]
  filename   = "${local.frontend_path}/.env"
  content    = <<EOT
VITE_SERVER_BASEPATH=${azurerm_api_management.yummy_api.gateway_url}/${azurerm_api_management_api.yummy_api_definition.path}
  EOT
}

# Frontend
resource "docker_image" "frontend" {
  depends_on = [local_file.fe_env_file]

  name = "${azurerm_container_registry.acr.login_server}/${local.frontend_image_name}"
  build {
    context  = local.frontend_path
    no_cache = true
  }

  triggers = {
    dir_checksum = sha1(join("", [for f in fileset(local.frontend_path, "./src/**") : filesha1("${local.frontend_path}/${f}")]))
  }
}

resource "docker_registry_image" "registry_frontend" {
  depends_on = [docker_image.frontend, local_file.fe_env_file]

  name = docker_image.frontend.name

  keep_remotely = true

  triggers = {
    frontend_image_hash = docker_image.frontend.repo_digest
  }
}

resource "azurerm_service_plan" "frontend" {
  name                = "fesp"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  sku_name            = "B1"
  os_type             = "Linux"
}

resource "azurerm_linux_web_app" "frontend" {
  depends_on = [docker_registry_image.registry_frontend]

  name                = "${var.app_name}-frontend"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  service_plan_id     = azurerm_service_plan.frontend.id

  virtual_network_subnet_id = azurerm_subnet.frontend_subnet.id

  site_config {
    application_stack {
      docker_registry_url      = "https://${azurerm_container_registry.acr.login_server}"
      docker_image_name        = "${local.frontend_image_name}:${var.frontend_image_tag}"
      docker_registry_username = azurerm_container_registry.acr.admin_username
      docker_registry_password = azurerm_container_registry.acr.admin_password
    }
  }
}

# API Management

resource "azurerm_subnet" "apim_subnet" {
  name                 = "apim_subnet"
  virtual_network_name = azurerm_virtual_network.yummy_vnet.name
  resource_group_name  = azurerm_resource_group.app_rg.name

  address_prefixes                  = ["10.0.4.0/24"]
  private_endpoint_network_policies = "NetworkSecurityGroupEnabled"
}

resource "azurerm_network_security_group" "apim_nsg" {
  name                = "apim-nsg"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name

  # Client to APIM
  security_rule {
    name                       = "allow-apim-inbound"
    priority                   = 100
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "443"
    source_address_prefix      = "Internet"
    destination_address_prefix = "VirtualNetwork"
  }

  # APIM Management
  security_rule {
    name                       = "allow-apim-management"
    priority                   = 110
    direction                  = "Inbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "3443"
    source_address_prefix      = "ApiManagement"
    destination_address_prefix = "VirtualNetwork"
  }

  # APIM to Backend
  security_rule {
    name                       = "allow-backend-outbound"
    priority                   = 100
    direction                  = "Outbound"
    access                     = "Allow"
    protocol                   = "Tcp"
    source_port_range          = "*"
    destination_port_range     = "80"
    source_address_prefix      = "VirtualNetwork"
    destination_address_prefix = azurerm_subnet.aci_subnet.address_prefixes[0]
  }
}

resource "azurerm_subnet_network_security_group_association" "apim_subnet_nsg_association" {
  subnet_id                 = azurerm_subnet.apim_subnet.id
  network_security_group_id = azurerm_network_security_group.apim_nsg.id
}

resource "azurerm_public_ip" "apim_pip" {
  name                = "${var.app_name}-apim-pip"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  allocation_method   = "Static"
  sku                 = "Standard"
  domain_name_label   = "${var.app_name}-apim"
}

resource "azurerm_api_management" "yummy_api" {
  name                = "${var.app_name}-apim"
  resource_group_name = azurerm_resource_group.app_rg.name
  location            = var.location
  sku_name            = "Developer_1"
  publisher_email     = "vitalii.shulhan@accenture.com"
  publisher_name      = "YummyApp"

  # VNet integration
  virtual_network_type = "External"

  virtual_network_configuration {
    subnet_id = azurerm_subnet.apim_subnet.id
  }

  public_ip_address_id = azurerm_public_ip.apim_pip.id
}

resource "azurerm_api_management_api" "yummy_api_definition" {
  name                = "yummy-api"
  resource_group_name = azurerm_resource_group.app_rg.name
  api_management_name = azurerm_api_management.yummy_api.name
  revision            = "1"
  display_name        = "Yummy API"
  path                = "yummy"
  protocols           = ["https"]

  service_url           = "http://${azurerm_container_group.backend.ip_address}"
  subscription_required = false
}

resource "azurerm_api_management_api_operation" "get_products" {
  operation_id        = "products-get"
  display_name        = "Get All Products Operation"
  resource_group_name = azurerm_resource_group.app_rg.name
  method              = "GET"
  url_template        = "/products"

  api_name            = azurerm_api_management_api.yummy_api_definition.name
  api_management_name = azurerm_api_management.yummy_api.name
}
