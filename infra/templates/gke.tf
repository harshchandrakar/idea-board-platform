# Reference template: GKE cluster + autoscaling node pool. The LLM adapts the
# "# <ADAPT>" values from platform.json into infra/generated/gcp/main.tf.

terraform {
  required_version = ">= 1.5"
  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
  }
  backend "gcs" {} # state bucket supplied at `terraform init`
}

variable "project_id" {
  type = string # passed with -var at apply time (it's per-account, not in the spec)
}

provider "google" {
  project = var.project_id
  region  = "asia-south1" # <ADAPT: region>
}

resource "google_compute_network" "vpc" {
  name                    = "idea-board-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "subnet" {
  name          = "idea-board-subnet"
  region        = "asia-south1" # <ADAPT: region>
  network       = google_compute_network.vpc.id
  ip_cidr_range = "10.10.0.0/16"
}

resource "google_container_cluster" "primary" {
  name                     = "idea-board"
  location                 = "asia-south1-a" # <ADAPT: zone>
  remove_default_node_pool = true
  initial_node_count       = 1
  network                  = google_compute_network.vpc.id
  subnetwork               = google_compute_subnetwork.subnet.id
  deletion_protection      = false
}

resource "google_container_node_pool" "primary_nodes" {
  name               = "idea-board-pool"
  location           = "asia-south1-a" # <ADAPT: zone>
  cluster            = google_container_cluster.primary.name
  initial_node_count = 1

  autoscaling {
    min_node_count = 1 # <ADAPT: min_nodes>
    max_node_count = 3 # <ADAPT: max_nodes>
  }

  management {
    auto_repair  = true
    auto_upgrade = true
  }

  node_config {
    machine_type = "e2-small" # <ADAPT: machine_type>
    disk_size_gb = 30
    disk_type    = "pd-standard"
    oauth_scopes = ["https://www.googleapis.com/auth/cloud-platform"]
    labels = {
      env        = "managed"
      managed-by = "terraform"
    }
  }
}

# --- Managed Postgres: one "prod" instance for the real app, one "dev" instance
# shared by every /ops PR preview. Neither is a pod — both live outside the
# cluster, so `terraform destroy`-ing the cluster no longer destroys the data.

resource "google_project_service" "cloudresourcemanager" {
  service            = "cloudresourcemanager.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "servicenetworking" {
  service            = "servicenetworking.googleapis.com"
  disable_on_destroy = false
  depends_on         = [google_project_service.cloudresourcemanager]
}

resource "google_project_service" "sqladmin" {
  service            = "sqladmin.googleapis.com"
  disable_on_destroy = false
  depends_on         = [google_project_service.cloudresourcemanager]
}

# Private IP range for VPC peering so Cloud SQL never gets a public address.
resource "google_compute_global_address" "private_ip_range" {
  name          = "idea-board-sql-range"
  purpose       = "VPC_PEERING"
  address_type  = "INTERNAL"
  prefix_length = 16
  network       = google_compute_network.vpc.id
}

resource "google_service_networking_connection" "private_vpc_connection" {
  network                 = google_compute_network.vpc.id
  service                 = "servicenetworking.googleapis.com"
  reserved_peering_ranges = [google_compute_global_address.private_ip_range.name]
  depends_on              = [google_project_service.servicenetworking, google_project_service.cloudresourcemanager]
}

variable "postgres_user" {
  type = string
}

variable "postgres_password" {
  type      = string
  sensitive = true
}

variable "postgres_db" {
  type    = string
  default = "ideas"
}

variable "dev_postgres_db" {
  type    = string
  default = "ideas_dev"
}

resource "google_sql_database_instance" "prod" {
  name                = "idea-board-prod-db"
  database_version    = "POSTGRES_16"
  region              = "asia-south1" # <ADAPT: region>
  deletion_protection = false         # case-study project; flip to true for real prod

  settings {
    tier              = "db-f1-micro" # <ADAPT: db_tier>
    availability_type = "ZONAL"       # single-zone, cheapest (no HA standby)
    disk_size         = 10
    disk_autoresize   = false

    backup_configuration {
      enabled = true # minimal-cost default retention; tune via backup_retention_settings if needed
    }

    ip_configuration {
      ipv4_enabled    = false # never a public IP — policy.rego denies it anyway
      private_network = google_compute_network.vpc.id
    }
  }

  depends_on = [google_service_networking_connection.private_vpc_connection]
}

# Dev is intentionally NOT adapted by db_tier — it's one shared, low-stakes
# instance for every PR preview, always the cheapest tier regardless of
# environment sizing. Only "prod" above scales with platform.json's sizing intent.
resource "google_sql_database_instance" "dev" {
  name                = "idea-board-dev-db"
  database_version    = "POSTGRES_16"
  region              = "asia-south1" # <ADAPT: region>
  deletion_protection = false

  settings {
    tier              = "db-f1-micro"
    availability_type = "ZONAL"
    disk_size         = 10
    disk_autoresize   = false

    backup_configuration {
      enabled = true
    }

    ip_configuration {
      ipv4_enabled    = false
      private_network = google_compute_network.vpc.id
    }
  }

  depends_on = [google_service_networking_connection.private_vpc_connection]
}

resource "google_sql_database" "prod" {
  name     = var.postgres_db
  instance = google_sql_database_instance.prod.name
}

resource "google_sql_user" "prod" {
  name     = var.postgres_user
  instance = google_sql_database_instance.prod.name
  password = var.postgres_password
}

resource "google_sql_database" "dev" {
  name     = var.dev_postgres_db
  instance = google_sql_database_instance.dev.name
}

resource "google_sql_user" "dev" {
  name     = var.postgres_user
  instance = google_sql_database_instance.dev.name
  password = var.postgres_password
}

output "cluster_name" {
  value = google_container_cluster.primary.name
}

output "get_credentials_command" {
  value = "gcloud container clusters get-credentials ${google_container_cluster.primary.name} --zone asia-south1-a --project ${var.project_id}"
}

output "prod_db_host" {
  value = google_sql_database_instance.prod.private_ip_address
}

output "prod_db_port" {
  value = 5432
}

output "dev_db_host" {
  value = google_sql_database_instance.dev.private_ip_address
}

output "dev_db_port" {
  value = 5432
}
