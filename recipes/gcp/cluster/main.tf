terraform {
  backend "gcs" {
  }
}

provider "google" {
  project = var.project_name
  region  = var.location
}

provider "google-beta" {
  project = var.project_name
}

provider "google" {
  project = var.command_centre_project_name
  region  = var.command_centre_location
  alias   = "command-centre"
}

locals {
  short_name = substr((var.cluster_name), 0, 4)
}

module "perans_vpc" {
  source = "../../../modules/vpc/gcp"

  name    = var.vpc_name
  project = var.project_name
  region  = var.location

  providers = {
    google = google
  }
}

moved {
  from = module.vpc
  to   = module.perans_vpc
}

module "k8s" {
  source = "../../../modules/k8s/managed/gcp"

  name = var.cluster_name

  network_name    = module.perans_vpc.network.name
  subnetwork_name = module.perans_vpc.private_subnetwork.name
  create_database_node_pool = var.create_database_node_pool
  db_initial_node_count = var.db_initial_node_count

  providers = {
    google = google
  }
}

/* Get the GCP storage service agent email */
data "google_storage_project_service_account" "gcs_account" {
}

/* Add the correct permissions to the service agent so that it can use our CMEK */
resource "google_kms_crypto_key_iam_binding" "binding" {
  crypto_key_id = module.k8s.secrets_kms_key.id
  role          = "roles/cloudkms.cryptoKeyEncrypterDecrypter"

  members = ["serviceAccount:${data.google_storage_project_service_account.gcs_account.email_address}"]
}

locals {
 loki_bucket_name =  var.set_random_suffix_for_loki_bucket ? "loki-storage-${var.cluster_name}-${random_id.gs_bucket_loki_suffix[0].hex}" : "loki-storage-${var.cluster_name}"
}

resource "random_id" "gs_bucket_loki_suffix" {
  count = var.set_random_suffix_for_loki_bucket ? 1 : 0
  byte_length = 8
}

resource "google_storage_bucket" "loki" {
  name          =  local.loki_bucket_name
  force_destroy = false
  location      = var.location
  storage_class = "STANDARD"
  uniform_bucket_level_access = true

  versioning {
    enabled = true
  }
  encryption {
    default_kms_key_name = module.k8s.secrets_kms_key.id
  }

  depends_on = [
    google_kms_crypto_key_iam_binding.binding
  ]
}

/* Add workload identity for Loki to be able to access the storage bucket in the same project */
resource "google_storage_bucket_iam_member" "loki_bucket_wi" {
  bucket = google_storage_bucket.loki.name
  role = "roles/storage.objectUser"

  member = "principal://iam.googleapis.com/projects/${var.project_id}/locations/global/workloadIdentityPools/${var.project_name}.svc.id.goog/subject/ns/observability/sa/loki"

  depends_on = [ module.k8s ]
}

/* Add workload identity for cert-manager to be able to administer DNS entries in the command-centre project */
resource "google_project_iam_member" "cert_manager_dns_wi" {
  role    = "roles/dns.admin"

  member = "principal://iam.googleapis.com/projects/${var.project_id}/locations/global/workloadIdentityPools/${var.project_name}.svc.id.goog/subject/ns/cert-manager/sa/cert-manager"

  project  = var.command_centre_project_id
  provider = google.command-centre

  depends_on = [ module.k8s ]
}

/* Add workload identity for external-dns to be able to administer DNS entries in the command-centre project */
resource "google_project_iam_member" "external_dns_wi" {
  role    = "roles/dns.admin"

  member = "principal://iam.googleapis.com/projects/${var.project_id}/locations/global/workloadIdentityPools/${var.project_name}.svc.id.goog/subject/ns/external-dns/sa/external-dns"

  project  = var.command_centre_project_id
  provider = google.command-centre

  depends_on = [ module.k8s ]
}

resource "google_project_iam_member" "k8s_admin_command_centre_principal_set" {
  project = var.project_id
  role    = "roles/container.admin"
  member  = var.github_action_principal_set
}

resource "google_project_iam_member" "nodepool_artifact_reader" {
  role    = "roles/artifactregistry.reader"

  member = "serviceAccount:${module.k8s.node_pool_sa_email}"

  project  = var.command_centre_project_id
  provider = google.command-centre
}


resource "google_project_iam_member" "database_nodepool_artifact_reader" {
  count = var.create_database_node_pool ? 1 : 0
  role    = "roles/artifactregistry.reader"
  member = "serviceAccount:${module.k8s.db_node_pool_sa_email}"

  project  = var.command_centre_project_id
  provider = google.command-centre
}