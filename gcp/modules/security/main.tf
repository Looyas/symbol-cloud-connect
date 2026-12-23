# Security (contract v2 §5.6). Consumer at Symbol: Security-agent-scanner (CIS GCP
# checks: Cloud Asset searchAllResources, IAM policies, compute, storage, logging,
# BigQuery metadata) at the chosen scope. Read-only roles only.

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
  description = "Customer project (API enablement / quota project)."
}

variable "member" {
  type        = string
  description = "IAM member of the observability identity."
}

variable "scope_type" {
  type        = string
  description = "project, folder or organization."
}

variable "scope_id" {
  type        = string
  description = "Project id, folder number or organisation number."
}

variable "organization_id" {
  type        = string
  description = "Organisation number: holds the custom role when the scope is a folder or the organisation (Google has no folder-level custom role)."
}

variable "create_scc_read_role" {
  type        = bool
  description = "Create and grant the custom role that reads Security Command Center."
}

variable "role_suffix" {
  type        = string
  description = "Suffix of the custom role's id, read once at creation (letters, digits, '_' or '.')."
}

locals {
  services = toset([
    "cloudasset.googleapis.com",
    "cloudresourcemanager.googleapis.com",
    "iam.googleapis.com",
    "securitycenter.googleapis.com",
    "securitycentermanagement.googleapis.com",
  ])

  # What the compliance scan reads that no role in scope_roles holds. A custom role with
  # these two only: the predefined roles/securitycenter.adminViewer reads far more.
  # Same list as SECURITY_CUSTOM_ROLE_PERMISSIONS in connections-service's
  # app/setup/providers/gcp.py.
  scc_read_permissions = [
    "securitycentermanagement.securityCenterServices.list",
    "securitycenter.findings.list",
  ]
  scc_role_id    = "symbolSccRead_${terraform_data.role_suffix.input}"
  scc_role_title = "Symbol Security Command Center read"
  scc_role_text  = "Read-only: lists the Security Command Center services and findings. Managed by symbol-cloud-connect."

  scc_role_in_project = var.create_scc_read_role && var.scope_type == "project"
  scc_role_in_org     = var.create_scc_read_role && var.scope_type != "project"

  scope_roles = toset([
    "roles/viewer",               # basic read-only role required by the contract; broad (see PERMISSIONS.md "Notes")
    "roles/iam.securityReviewer", # get/list every IAM policy (allow policies on all resource types)
    "roles/cloudasset.viewer",    # searchAllResources / searchAllIamPolicies
    # storage.buckets.get (the scanner's get_bucket, CIS section 5): in none of the
    # three roles above. Bucket metadata only: no object listing or reading.
    "roles/storage.bucketViewer",
  ])
}

resource "google_project_service" "this" {
  for_each = local.services

  project            = var.project_id
  service            = each.key
  disable_on_destroy = false
}

resource "google_project_iam_member" "scope" {
  for_each = var.scope_type == "project" ? local.scope_roles : toset([])

  project = var.scope_id
  role    = each.key
  member  = var.member
}

resource "google_folder_iam_member" "scope" {
  for_each = var.scope_type == "folder" ? local.scope_roles : toset([])

  folder = "folders/${var.scope_id}"
  role   = each.key
  member = var.member
}

resource "google_organization_iam_member" "scope" {
  for_each = var.scope_type == "organization" ? local.scope_roles : toset([])

  org_id = var.scope_id
  role   = each.key
  member = var.member
}

###############################################################################
# Security Command Center read (custom role)
###############################################################################

# Google keeps the id of a deleted custom role reserved for up to 37 days, so a fixed id
# would make "destroy, then set up again" fail. The suffix comes from the setup session
# that creates the role, and stays: later sessions are ignored.
resource "terraform_data" "role_suffix" {
  input = var.role_suffix

  lifecycle {
    ignore_changes = [input]
  }
}

resource "google_project_iam_custom_role" "scc_read" {
  count = local.scc_role_in_project ? 1 : 0

  project     = var.project_id
  role_id     = local.scc_role_id
  title       = local.scc_role_title
  description = local.scc_role_text
  permissions = local.scc_read_permissions
}

resource "google_organization_iam_custom_role" "scc_read" {
  count = local.scc_role_in_org ? 1 : 0

  org_id      = var.organization_id
  role_id     = local.scc_role_id
  title       = local.scc_role_title
  description = local.scc_role_text
  permissions = local.scc_read_permissions
}

resource "google_project_iam_member" "scc_read" {
  count = local.scc_role_in_project ? 1 : 0

  project = var.scope_id
  role    = "projects/${google_project_iam_custom_role.scc_read[0].project}/roles/${google_project_iam_custom_role.scc_read[0].role_id}"
  member  = var.member
}

resource "google_folder_iam_member" "scc_read" {
  count = local.scc_role_in_org && var.scope_type == "folder" ? 1 : 0

  folder = "folders/${var.scope_id}"
  role   = "organizations/${google_organization_iam_custom_role.scc_read[0].org_id}/roles/${google_organization_iam_custom_role.scc_read[0].role_id}"
  member = var.member
}

resource "google_organization_iam_member" "scc_read" {
  count = local.scc_role_in_org && var.scope_type == "organization" ? 1 : 0

  org_id = var.scope_id
  role   = "organizations/${google_organization_iam_custom_role.scc_read[0].org_id}/roles/${google_organization_iam_custom_role.scc_read[0].role_id}"
  member = var.member
}

output "scc_read_permissions" {
  description = "Permissions of the custom role, or an empty list when it is not created."
  value = sort(flatten([
    [for r in google_project_iam_custom_role.scc_read : tolist(r.permissions)],
    [for r in google_organization_iam_custom_role.scc_read : tolist(r.permissions)],
  ]))
}

output "granted_roles" {
  description = "Roles granted to the observability identity at the scope."
  value       = sort(tolist(local.scope_roles))
}

output "iam_grants" {
  description = "Every grant to the observability identity made by this module."
  value = concat(
    [for g in google_project_iam_member.scope : { target = "projects/${g.project}", role = g.role, member = g.member }],
    [for g in google_folder_iam_member.scope : { target = g.folder, role = g.role, member = g.member }],
    [for g in google_organization_iam_member.scope : { target = "organizations/${g.org_id}", role = g.role, member = g.member }],
    [for g in google_project_iam_member.scc_read : { target = "projects/${g.project}", role = g.role, member = g.member }],
    [for g in google_folder_iam_member.scc_read : { target = g.folder, role = g.role, member = g.member }],
    [for g in google_organization_iam_member.scc_read : { target = "organizations/${g.org_id}", role = g.role, member = g.member }],
  )
}
