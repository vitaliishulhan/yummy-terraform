terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 4.26.0"
    }

    docker = {
      source  = "kreuzwerker/docker"
      version = "~> 3.2.0"
    }
  }

  required_version = ">= 1.1.0"
}

locals {
  backend_path  = "${path.module}/../yummy-backend"
  frontend_path = "${path.module}/../yummy-frontend"
  backend_image_name = "${var.app_name}-backend"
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

# PostgreSQL
resource "random_id" "pg_suffix" {
  byte_length = 2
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
  delegated_subnet_id    = null

  backup_retention_days        = 7
  geo_redundant_backup_enabled = false

  lifecycle {
    ignore_changes = [zone]
    # prevent_destroy = true
  }
}

resource "azurerm_postgresql_flexible_server_firewall_rule" "allow_all" {
  name             = "allow-all"
  server_id        = azurerm_postgresql_flexible_server.pg_server.id
  start_ip_address = "0.0.0.0"
  end_ip_address   = "255.255.255.255"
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

#env file with db info for backend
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

# seed db

resource "null_resource" "seed_db" {
  depends_on = [azurerm_postgresql_flexible_server.pg_server, azurerm_postgresql_flexible_server_database.db]

  provisioner "local-exec" {
    environment = {
      PGHOST     = azurerm_postgresql_flexible_server.pg_server.fqdn
      PGUSER     = var.pg_admin_user
      PGPASSWORD = var.pg_admin_password
      PGDATABASE = var.pg_db_name
    }
    command = <<EOT
      psql -f ${path.module}/../yummy-backend/scripts/init.sql
    EOT
  }
}


provider "docker" {
  registry_auth {
    address  = azurerm_container_registry.acr.login_server
    username = azurerm_container_registry.acr.admin_username
    password = azurerm_container_registry.acr.admin_password
  }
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
VITE_SERVER_BASEPATH=http://${azurerm_container_group.backend.ip_address}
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
}

resource "docker_registry_image" "registry_frontend" {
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
  depends_on = [ docker_registry_image.registry_frontend ]

  name                = "${var.app_name}-frontend"
  location            = var.location
  resource_group_name = azurerm_resource_group.app_rg.name
  service_plan_id     = azurerm_service_plan.frontend.id

  site_config {
    application_stack {
      docker_registry_url      = "https://${azurerm_container_registry.acr.login_server}"
      docker_image_name        = "${local.frontend_image_name}:latest"
      docker_registry_username = azurerm_container_registry.acr.admin_username
      docker_registry_password = azurerm_container_registry.acr.admin_password
    }
  }
}