# Recommendations export (optional). Google writes every recommendation of the organisation
# to BigQuery once a day (BigQuery Data Transfer Service). Symbol then reads one table
# instead of calling the Recommender API for each project, location and recommender.
# https://cloud.google.com/recommender/docs/bq-export/export-recommendations-to-bq
#
#   Recommender --(daily transfer, run as symbol-rec-export)--> symbol_recommendations
#                                                               .recommendations_export
#
# symbol-rec-export is used by Google's transfer only. It has no key, and Symbol cannot act
# as it. symbol-finops can read the dataset, nothing else.
#
# Consumer at Symbol: cloud-api-rec (fetchers/gcp_export.py).

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = ">= 8.0.0"
    }
  }
}

variable "project_id" {
  type        = string
  description = "Project that receives the export and pays for its storage."
}

variable "organization_id" {
  type        = string
  description = "Organisation whose recommendations are exported."
}

variable "dataset_location" {
  type        = string
  description = "Location of the export dataset."
}

variable "reader_member" {
  type        = string
  description = "IAM member of the FinOps identity: reads the export."
}

variable "role_suffix" {
  type        = string
  description = "Suffix of the custom role's id, read once at creation (letters, digits, '_' or '.')."
}

locals {
  dataset_id = "symbol_recommendations"

  # Google's id of the "Recommender" data source. symbol-setup.sh enrols the project in it.
  data_source_id = "6063d10f-0000-2c12-a706-f403045e6250"

  # Google asks for these on the project of the transfer. roles/bigquery.admin holds them,
  # with read access to every dataset of the project: a custom role avoids that.
  transfer_permissions = [
    "bigquery.jobs.create",
    "bigquery.transfers.get",
    "bigquery.transfers.update",
  ]

  exporter_member = "serviceAccount:${google_service_account.export.email}"
}

resource "google_project_service" "transfer" {
  project            = var.project_id
  service            = "bigquerydatatransfer.googleapis.com"
  disable_on_destroy = false
}

resource "google_service_account" "export" {
  project      = var.project_id
  account_id   = "symbol-rec-export"
  display_name = "Symbol recommendations export"
  description  = "Runs Google's daily recommendations export to BigQuery. No key. Managed by symbol-cloud-connect."
}

# See modules/security: a deleted custom role keeps its id for up to 37 days.
resource "terraform_data" "role_suffix" {
  input = var.role_suffix

  lifecycle {
    ignore_changes = [input]
  }
}

resource "google_project_iam_custom_role" "transfer" {
  project     = var.project_id
  role_id     = "symbolRecExport_${terraform_data.role_suffix.input}"
  title       = "Symbol recommendations export"
  description = "Runs the recommendations export. Managed by symbol-cloud-connect."
  permissions = local.transfer_permissions
}

resource "google_project_iam_member" "transfer" {
  project = var.project_id
  role    = "projects/${google_project_iam_custom_role.transfer.project}/roles/${google_project_iam_custom_role.transfer.role_id}"
  member  = local.exporter_member
}

resource "google_organization_iam_member" "exporter" {
  org_id = var.organization_id
  role   = "roles/recommender.exporter"
  member = local.exporter_member
}

# Only holds Google's daily copy of the recommendations, so destroy deletes it.
resource "google_bigquery_dataset" "export" {
  #checkov:skip=CKV_GCP_81:Google-managed encryption at rest (default). CMEK needs a customer-owned KMS key, which this template does not create.
  project                    = var.project_id
  dataset_id                 = local.dataset_id
  location                   = var.dataset_location
  friendly_name              = "Symbol recommendations export"
  description                = "Google's daily export of the organisation's recommendations, read by Symbol. Created by symbol-cloud-connect; deleted on revocation."
  delete_contents_on_destroy = true
}

resource "google_bigquery_dataset_iam_member" "exporter" {
  project    = var.project_id
  dataset_id = google_bigquery_dataset.export.dataset_id
  role       = "roles/bigquery.dataOwner"
  member     = local.exporter_member
}

resource "google_bigquery_dataset_iam_member" "reader" {
  project    = var.project_id
  dataset_id = google_bigquery_dataset.export.dataset_id
  role       = "roles/bigquery.dataViewer"
  member     = var.reader_member
}

resource "google_bigquery_data_transfer_config" "export" {
  project                = var.project_id
  location               = var.dataset_location
  display_name           = "symbol-recommendations-export"
  data_source_id         = local.data_source_id
  destination_dataset_id = google_bigquery_dataset.export.dataset_id
  schedule               = "every 24 hours"
  service_account_name   = google_service_account.export.email
  params = {
    organization_id = var.organization_id
  }

  depends_on = [
    google_project_service.transfer,
    google_project_iam_member.transfer,
    google_organization_iam_member.exporter,
    google_bigquery_dataset_iam_member.exporter,
  ]
}

output "dataset_id" {
  description = "Dataset that receives recommendations_export."
  value       = google_bigquery_dataset.export.dataset_id
}

output "iam_grants" {
  description = "Every grant made by this module: target, role, member."
  value = [
    { target = "projects/${google_project_iam_member.transfer.project}", role = google_project_iam_member.transfer.role, member = google_project_iam_member.transfer.member },
    { target = "organizations/${google_organization_iam_member.exporter.org_id}", role = google_organization_iam_member.exporter.role, member = google_organization_iam_member.exporter.member },
    { target = "dataset:${google_bigquery_dataset_iam_member.exporter.dataset_id}", role = google_bigquery_dataset_iam_member.exporter.role, member = google_bigquery_dataset_iam_member.exporter.member },
    { target = "dataset:${google_bigquery_dataset_iam_member.reader.dataset_id}", role = google_bigquery_dataset_iam_member.reader.role, member = google_bigquery_dataset_iam_member.reader.member },
  ]
}

output "transfer" {
  description = "The transfer as created."
  value = {
    data_source_id  = google_bigquery_data_transfer_config.export.data_source_id
    organization_id = google_bigquery_data_transfer_config.export.params["organization_id"]
    service_account = google_bigquery_data_transfer_config.export.service_account_name
  }
}
