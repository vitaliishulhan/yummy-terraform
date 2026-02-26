variable "app_name" {
  type    = string
  default = "yummy"
}

variable "location" {
  type = string
}

variable "pg_db_name" {
  type = string
}

variable "pg_admin_user" {
  type = string
}

variable "pg_admin_password" {
  type      = string
  sensitive = true
}

variable "subscription_id" {
  type = string
}

variable "frontend_image_tag" {
  type    = string
  default = "latest"
}

variable "backend_image_tag" {
  type    = string
  default = "latest"
}

variable "db_seeder_image_tag" {
  type    = string
  default = "latest"
}