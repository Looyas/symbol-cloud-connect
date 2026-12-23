#!/usr/bin/env bash
# Symbol Cloud Connect for Azure - guided setup (CLOUD-SETUP-CONTRACT-V2 §6.5-§6.6, azure-v1).
#
# Run from Azure Cloud Shell, signed in as an administrator of the subscription (see
# PERMISSIONS.md). Symbol shows the exact command; it clones this repository at a pinned
# tag and commit, then runs:
#
#   azure/symbol-setup.sh --org <org> --session <uuid> --template azure-vX.Y.Z \
#     --modules signin,finops,monitoring,security [--subscription <guid>] \
#     [--location westeurope] [--existing-export <account>/<rg>/<container>/<dir>/<name>] \
#     [--existing-eventhub <namespace>/<rg>/<hub>] \
#     [--rotate finops|observability] [--no-structure] [--no-entra] [--yes]
#
#   azure/symbol-setup.sh --destroy --org <org> [--subscription <guid>] [--yes]
#
# Steps: 1 environment, 2 subscription and directory, 3 the directory's app-registration
# policy, 4 resource providers, 5 state storage + init, 6 plan / confirm / apply,
# 6b read access to the tenant's management groups for access scope (best effort; skip
# it with --no-structure), 6c read access to Microsoft Entra ID for the security scan (asked
# separately, best effort; skip it with --no-entra), 7 the connection code. The code is SECRET: it carries the
# client secret of each application Symbol will sign in as. It is printed once, for
# Symbol, and never written to a file by this script.
set -euo pipefail
umask 077

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
readonly TF_DIR="${SCRIPT_DIR}"

readonly TERRAFORM_MIN="1.5.0"
readonly STATE_RESOURCE_GROUP="symbol-cloud-connect-state"
readonly STATE_CONTAINER="tfstate"
#: Must match modules/finops/main.tf -- the preflight probes what the template writes.
readonly COST_API_VERSION="2025-03-01"
#: Must match local.consumer_group in main.tf and CONSUMER_GROUP in connections-service.
readonly CONSUMER_GROUP="symbol-monitoring"
#: What connections-service's "Cloud structure" connection needs to list the tenant's
#: management groups and subscriptions (app/structure/fetch_azure.py). Read-only.
readonly STRUCTURE_ROLE="Management Group Reader"
#: A service principal created seconds ago may not have replicated to Azure RBAC yet.
readonly STRUCTURE_ATTEMPTS=4
readonly STRUCTURE_WAIT_SECONDS=15

#: Microsoft Graph, and the read-only application permissions the security scan's Entra ID
#: checks use. The ids are Microsoft's, the same in every directory. Must match
#: GRAPH_APPLICATION_PERMISSIONS in connections-service (app/setup/providers/azure.py).
readonly GRAPH_APP_ID="00000003-0000-0000-c000-000000000000"
readonly GRAPH_URL="https://graph.microsoft.com/v1.0"
readonly GRAPH_PERMISSIONS=(
  "Directory.Read.All=7ab1d382-f21e-4acd-a863-ba3e13f7da61"
  "Policy.Read.All=246dd0d5-5bd0-4def-940b-0421030a5b68"
  "AuditLog.Read.All=b0afded3-3588-46d8-8b3d-9842eff778da"
  "UserAuthenticationMethod.Read.All=38d9df27-64da-44fd-b7c5-a6fbac20248f"
  "Application.Read.All=9a5d68dd-52b0-4cc2-bd40-abcf44ac3a30"
)
readonly RE_GUID='^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$'

# Resource providers every module needs registered. Registering one already registered
# changes nothing.
readonly REQUIRED_PROVIDERS=(
  "Microsoft.CostManagement"
  "Microsoft.EventHub"
  "Microsoft.Insights"
  "Microsoft.Storage"
)

ORG=""
SESSION=""
TEMPLATE=""
MODULES=""
SUBSCRIPTION=""
LOCATION="westeurope"
ROTATE=""
DESTROY="false"
ASSUME_YES="false"
NO_STRUCTURE="false"
NO_ENTRA="false"
EXISTING_EXPORT=""
EXISTING_EVENTHUB=""
SECRET_MONTHS="12"

TENANT=""
OWNER_OID=""
STATE_ACCOUNT=""
VAR_FILE=""
TF="terraform"

# ---------------------------------------------------------------------------
# Output and failure
# ---------------------------------------------------------------------------

info() { printf '\033[1;34m==>\033[0m %s\n' "$*" >&2; }
note() { printf '    %s\n' "$*" >&2; }
warn() { printf '\033[1;33mWARNING:\033[0m %s\n' "$*" >&2; }

die() {
  printf '\033[1;31mERROR:\033[0m %s\n' "$*" >&2
  exit 1
}

cleanup() {
  # The var file carries no secret (every secret is generated in Azure and read back
  # through the state), but it names the organisation and session: not left behind.
  [[ -n "${VAR_FILE}" && -f "${VAR_FILE}" ]] && rm -f "${VAR_FILE}"
  return 0
}
trap cleanup EXIT

# The header comment above, up to its first non-comment line. Not a fixed line range:
# '2,22p' also printed the `set` and `umask` lines, and drifted with every header edit.
usage() {
  sed -n '2,/^[^#]/{/^#/p;}' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
}

require_match() { # value regex what
  [[ "$1" =~ $2 ]] || die "$3"
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "$1 is required and was not found. Run this from Azure Cloud Shell, where it is installed."
}

# One Terraform output, or nothing. The `cd` is inside the subshell so the script's own
# directory never moves, and the caller adds its own fallback with a plain `||` -- which
# is why this exists rather than `cd X && tf ... || true` at each call site (SC2015: that
# reads as if-then-else and is not one).
tf_output() { # output-name
  (cd "${TF_DIR}" && "${TF}" output -raw "$1") 2>/dev/null
}

tf_output_json() { # output-name
  (cd "${TF_DIR}" && "${TF}" output -json "$1") 2>/dev/null
}

confirm() { # prompt -> 0 when the user typed y/yes
  [[ "${ASSUME_YES}" == "true" ]] && return 0
  local reply=""
  printf '%s [y/N] ' "$1" >&2
  read -r reply || true
  [[ "${reply}" =~ ^[Yy]([Ee][Ss])?$ ]]
}

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------

need_value() { # flag remaining-args-count
  [[ "$2" -ge 2 ]] || die "$1 needs a value."
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --org) need_value "$1" "$#"; ORG="$2"; shift 2 ;;
      --session) need_value "$1" "$#"; SESSION="$2"; shift 2 ;;
      --template) need_value "$1" "$#"; TEMPLATE="$2"; shift 2 ;;
      --modules) need_value "$1" "$#"; MODULES="$2"; shift 2 ;;
      --subscription) need_value "$1" "$#"; SUBSCRIPTION="$2"; shift 2 ;;
      --location) need_value "$1" "$#"; LOCATION="$2"; shift 2 ;;
      --existing-export) need_value "$1" "$#"; EXISTING_EXPORT="$2"; shift 2 ;;
      --existing-eventhub) need_value "$1" "$#"; EXISTING_EVENTHUB="$2"; shift 2 ;;
      --secret-months) need_value "$1" "$#"; SECRET_MONTHS="$2"; shift 2 ;;
      --rotate) need_value "$1" "$#"; ROTATE="$2"; shift 2 ;;
      --destroy) DESTROY="true"; shift ;;
      --no-structure) NO_STRUCTURE="true"; shift ;;
      --no-entra) NO_ENTRA="true"; shift ;;
      --yes) ASSUME_YES="true"; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die "Unknown argument: $1" ;;
    esac
  done
}

validate_args() {
  require_match "${ORG}" '^[A-Za-z0-9_-]{1,44}$' \
    "--org must be 1-44 characters of letters, digits, '_' and '-'."

  if [[ "${DESTROY}" == "true" ]]; then
    # A destroy carries no session and no release -- it removes whatever is in state.
    # But variables.tf validates both, and `destroy_mode` only bypasses the lifecycle
    # PRECONDITIONS, not variable validation: left empty, terraform refuses the var file
    # with "setup_session_id must be a UUID" and the revoke cannot run at all.
    SESSION="${SESSION:-00000000-0000-0000-0000-000000000000}"
    TEMPLATE="${TEMPLATE:-azure-v1.0.0}"
    MODULES="${MODULES:-finops,monitoring,security}"
    return 0
  fi

  require_match "${SESSION}" '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' \
    "--session must be the setup session UUID Symbol gave you."
  require_match "${TEMPLATE}" '^azure-v[0-9]+\.[0-9]+\.[0-9]+$' \
    "--template must be 'azure-vX.Y.Z'."
  require_match "${MODULES}" '^[a-z,]{1,64}$' \
    "--modules must be a comma-separated list."
  require_match "${LOCATION}" '^[a-z0-9]{3,40}$' \
    "--location must be an Azure region name such as 'westeurope'."
  require_match "${SECRET_MONTHS}" '^([1-9]|1[0-9]|2[0-4])$' \
    "--secret-months must be between 1 and 24."

  local module
  for module in ${MODULES//,/ }; do
    case "${module}" in
      signin | finops | monitoring | security) ;;
      *) die "Unknown module '${module}'. Known: signin, finops, monitoring, security." ;;
    esac
  done

  case "${ROTATE}" in
    "") ;;
    finops)
      has_module finops || die "--rotate finops needs the finops module." ;;
    observability)
      has_module monitoring || has_module security \
        || die "--rotate observability needs the monitoring or security module." ;;
    *) die "--rotate must be finops or observability." ;;
  esac
}

has_module() { [[ ",${MODULES}," == *",$1,"* ]]; }
needs_finops() { has_module finops; }
needs_observability() { has_module monitoring || has_module security; }

# ---------------------------------------------------------------------------
# Step 1: the environment
# ---------------------------------------------------------------------------

version_ge() { # a b -> a >= b
  [[ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -n1)" == "$2" ]]
}

check_environment() {
  require_cmd az
  require_cmd python3
  require_cmd terraform

  local version
  version="$(terraform version -json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["terraform_version"])' 2>/dev/null || true)"
  [[ -n "${version}" ]] || die "Could not read the Terraform version. Run this from Azure Cloud Shell."
  version_ge "${version}" "${TERRAFORM_MIN}" \
    || die "Terraform ${version} is older than ${TERRAFORM_MIN}. Azure Cloud Shell ships a newer one; run this there."
  info "Terraform ${version}"
}

# ---------------------------------------------------------------------------
# Step 2: the subscription and the directory
# ---------------------------------------------------------------------------

resolve_account() {
  local account
  account="$(az account show -o json 2>/dev/null || true)"
  [[ -n "${account}" ]] || die "Not signed in to Azure. Run 'az login' (Cloud Shell does it for you) and try again."

  if [[ -n "${SUBSCRIPTION}" ]]; then
    require_match "${SUBSCRIPTION}" '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$' \
      "--subscription must be a subscription id (a GUID)."
    az account set --subscription "${SUBSCRIPTION}" 2>/dev/null \
      || die "Could not select subscription ${SUBSCRIPTION}. Check that you have access to it."
    account="$(az account show -o json)"
  fi

  SUBSCRIPTION="$(printf '%s' "${account}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
  TENANT="$(printf '%s' "${account}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["tenantId"])')"

  OWNER_OID="$(az ad signed-in-user show --query id -o tsv 2>/dev/null || true)"
  [[ -n "${OWNER_OID}" ]] \
    || die "Could not read your own directory object. The setup needs to make you the owner of the applications it creates, so that you can manage them afterwards."

  info "Subscription ${SUBSCRIPTION}"
  note "Directory (tenant): ${TENANT}"
}

# ---------------------------------------------------------------------------
# Step 3: may this account register an application?
#
# The Entra analogue of GCP's service-account key policy. Checked BEFORE anything is
# created, because the failure otherwise lands halfway through an apply with a Graph
# error that does not say what to do about it.
# ---------------------------------------------------------------------------

check_app_registration_allowed() {
  local allowed=""
  allowed="$(az rest --method GET \
    --url 'https://graph.microsoft.com/v1.0/policies/authorizationPolicy' \
    --query 'defaultUserRolePermissions.allowedToCreateApps' -o tsv 2>/dev/null || true)"

  if [[ "${allowed}" == "false" ]]; then
    # Being refused by the tenant setting is not final: a directory role grants it.
    local roles=""
    roles="$(az rest --method GET \
      --url "https://graph.microsoft.com/v1.0/me/transitiveMemberOf/microsoft.graph.directoryRole?\$select=displayName" \
      --query 'value[].displayName' -o tsv 2>/dev/null || true)"
    if ! printf '%s' "${roles}" | grep -qiE 'Application Administrator|Cloud Application Administrator|Application Developer|Global Administrator'; then
      die "This directory does not let ordinary users register applications (authorizationPolicy.allowedToCreateApps = false), and you do not hold a role that overrides it.

Ask a directory administrator to either:
  * grant you the 'Application Developer' role in Microsoft Entra ID, or
  * run this setup themselves.

Symbol's automatic setup creates two applications in YOUR directory -- 'Symbol Finops' and 'Symbol Observability' -- each read-only and owned by you."
    fi
    note "Users cannot register applications in this directory, but your directory role allows it."
  fi
  info "Application registration is permitted for this account"
}

# ---------------------------------------------------------------------------
# Step 3b: may this account read Cost Management?
#
# Owner on the SUBSCRIPTION is not enough, and that surprises people. Cost access is
# governed at the BILLING account: an EA administrator can turn charge visibility off
# for subscription owners, and on MCA the Cost Management roles live on the billing
# profile. When it is off, creating the export fails with 401 RBACAccessDenied --
# which azure-v1.0.1 discovered only AFTER creating twenty resources.
#
# A read is the proxy for a write here: where cost access is withheld, both go.
# ---------------------------------------------------------------------------

check_cost_management_access() {
  needs_finops || return 0
  if az rest --method GET \
      --url "https://management.azure.com/subscriptions/${SUBSCRIPTION}/providers/Microsoft.CostManagement/exports?api-version=${COST_API_VERSION}" \
      -o none 2>/dev/null; then
    info "Cost Management is readable on this subscription"
    return 0
  fi

  die "This account cannot read Cost Management on subscription ${SUBSCRIPTION}, so the
FinOps export cannot be created. Owner on the subscription does not grant this: cost
access is controlled at the BILLING account.

Ask whoever administers your Azure billing to do ONE of these:
  * Enterprise Agreement: turn on 'AO view charges' (and 'DA view charges') in the EA
    portal, so subscription owners may see costs.
  * Microsoft Customer Agreement: grant you 'Cost Management Contributor' on the
    billing profile, or on this subscription.

Or connect the other modules now and add FinOps later -- rerun the Symbol setup with
--modules monitoring,security. Nothing has been created."
}

# ---------------------------------------------------------------------------
# Step 4: resource providers
# ---------------------------------------------------------------------------

register_providers() {
  local namespace state
  for namespace in "${REQUIRED_PROVIDERS[@]}"; do
    state="$(az provider show --namespace "${namespace}" --query registrationState -o tsv 2>/dev/null || true)"
    if [[ "${state}" != "Registered" ]]; then
      info "Registering resource provider ${namespace}"
      az provider register --namespace "${namespace}" --wait 2>/dev/null \
        || die "Could not register ${namespace}. You need Contributor or Owner on subscription ${SUBSCRIPTION} (see PERMISSIONS.md)."
    fi
  done
  info "Resource providers registered"
}

# ---------------------------------------------------------------------------
# Step 5: Terraform state, in the customer's own subscription
#
# The state holds the client secrets this template creates, so the account is private,
# versioned and encrypted, and lives in the customer's subscription -- never in
# Symbol's. SECURITY.md says so plainly rather than leaving it to be discovered.
# ---------------------------------------------------------------------------

state_account_name() {
  # Deterministic: a re-run after a lost local checkout finds the SAME account instead
  # of creating a second one beside it. 24 characters, lower-case alphanumerics.
  local hash
  hash="$(printf '%s-%s' "$(printf '%s' "${SUBSCRIPTION}" | tr '[:upper:]' '[:lower:]')" "$(printf '%s' "${ORG}" | tr '[:upper:]' '[:lower:]')" \
    | python3 -c 'import hashlib,sys; print(hashlib.sha1(sys.stdin.read().strip().encode()).hexdigest())')"
  printf 'symboltf%s' "${hash:0:16}"
}

ensure_state() {
  local create="$1"
  STATE_ACCOUNT="$(state_account_name)"

  if ! az group show --name "${STATE_RESOURCE_GROUP}" >/dev/null 2>&1; then
    [[ "${create}" == "true" ]] \
      || die "Resource group ${STATE_RESOURCE_GROUP} not found in subscription ${SUBSCRIPTION}: there is nothing to destroy from here."
    info "Creating the state resource group ${STATE_RESOURCE_GROUP}"
    az group create --name "${STATE_RESOURCE_GROUP}" --location "${LOCATION}" -o none \
      || die "Could not create ${STATE_RESOURCE_GROUP}. You need Contributor or Owner on the subscription."
  fi

  if ! az storage account show --name "${STATE_ACCOUNT}" --resource-group "${STATE_RESOURCE_GROUP}" >/dev/null 2>&1; then
    [[ "${create}" == "true" ]] \
      || die "State storage account ${STATE_ACCOUNT} not found: there is nothing to destroy from here."
    info "Creating the state storage account ${STATE_ACCOUNT} (private, versioned)"
    az storage account create \
      --name "${STATE_ACCOUNT}" \
      --resource-group "${STATE_RESOURCE_GROUP}" \
      --location "${LOCATION}" \
      --sku Standard_LRS \
      --kind StorageV2 \
      --min-tls-version TLS1_2 \
      --allow-blob-public-access false \
      -o none \
      || die "Could not create the state storage account ${STATE_ACCOUNT}."
    az storage account blob-service-properties update \
      --account-name "${STATE_ACCOUNT}" \
      --resource-group "${STATE_RESOURCE_GROUP}" \
      --enable-versioning true -o none 2>/dev/null || true
  fi

  local key
  key="$(az storage account keys list --account-name "${STATE_ACCOUNT}" \
    --resource-group "${STATE_RESOURCE_GROUP}" --query '[0].value' -o tsv 2>/dev/null || true)"
  [[ -n "${key}" ]] || die "Could not read the key of the state storage account ${STATE_ACCOUNT}."
  export ARM_ACCESS_KEY="${key}"

  az storage container create --name "${STATE_CONTAINER}" \
    --account-name "${STATE_ACCOUNT}" --account-key "${key}" -o none 2>/dev/null || true

  info "Terraform state: ${STATE_ACCOUNT}/${STATE_CONTAINER}/symbol-cloud-connect/${ORG}.tfstate"
  (cd "${TF_DIR}" && "${TF}" init -input=false -reconfigure \
    -backend-config="resource_group_name=${STATE_RESOURCE_GROUP}" \
    -backend-config="storage_account_name=${STATE_ACCOUNT}" \
    -backend-config="container_name=${STATE_CONTAINER}" \
    -backend-config="key=symbol-cloud-connect/${ORG}.tfstate" >/dev/null) \
    || die "terraform init failed."
}

# ---------------------------------------------------------------------------
# Step 6: the variables, the plan and the apply
# ---------------------------------------------------------------------------

# The secret_rotation_ids of the previous run, with --rotate's identity set to this
# session: a plain re-run keeps every secret Symbol holds, and only an explicit
# rotation replaces one.
resolve_rotation_ids() {
  local previous="{}"
  previous="$(tf_output_json secret_rotation_ids || printf '{}')"
  ROTATE="${ROTATE}" SESSION="${SESSION}" python3 -c '
import json, os, sys
try:
    current = json.loads(sys.stdin.read() or "{}")
    if not isinstance(current, dict):
        current = {}
except Exception:
    current = {}
rotate = os.environ.get("ROTATE") or ""
if rotate:
    current[rotate] = os.environ["SESSION"]
for identity in ("finops", "observability"):
    current.setdefault(identity, "initial")
print(json.dumps(current))
' <<<"${previous}"
}

split_export() { # account/rg/container/dir/name
  IFS='/' read -r EXPORT_ACCOUNT EXPORT_RG EXPORT_CONTAINER EXPORT_DIR EXPORT_NAME <<<"$1"
  [[ -n "${EXPORT_ACCOUNT}" && -n "${EXPORT_RG}" && -n "${EXPORT_CONTAINER}" && -n "${EXPORT_NAME}" ]] \
    || die "--existing-export must be <storage-account>/<resource-group>/<container>/<directory>/<export-name>."
}

# Does Symbol's consumer group already exist on a hub the admin pointed us at? The
# manual guide creates this exact group, so someone who connected by hand and now runs
# the automatic setup over the same hub has it already -- and Terraform cannot create
# what is already there without an import (azure-v1.0.4 failed exactly there).
consumer_group_exists() { # namespace resource-group hub
  az eventhubs eventhub consumer-group show --name "${CONSUMER_GROUP}" \
    --namespace-name "$1" --resource-group "$2" --eventhub-name "$3" -o none 2>/dev/null
}

split_eventhub() { # namespace/rg/hub
  IFS='/' read -r HUB_NAMESPACE HUB_RG HUB_NAME <<<"$1"
  [[ -n "${HUB_NAMESPACE}" && -n "${HUB_RG}" && -n "${HUB_NAME}" ]] \
    || die "--existing-eventhub must be <namespace>/<resource-group>/<hub>."
}

module_bool() { has_module "$1" && printf 'true' || printf 'false'; }

# Every value reaches Python through the ENVIRONMENT, never interpolated into the
# heredoc. A storage account name or a region cannot then end a quote, and the script
# has one fewer way to build a var file that does not say what it reads like.
write_var_file() {
  VAR_FILE="$(mktemp "${TMPDIR:-/tmp}/symbol-azure-XXXXXX.tfvars.json")"

  local create_export="true" create_hub="true" create_group="true"
  local export_account="" export_rg="" export_container="" export_dir="" export_name=""
  local hub_namespace="" hub_rg="" hub_name=""

  if [[ -n "${EXISTING_EXPORT}" ]]; then
    split_export "${EXISTING_EXPORT}"
    create_export="false"
    export_account="${EXPORT_ACCOUNT}"; export_rg="${EXPORT_RG}"
    export_container="${EXPORT_CONTAINER}"; export_dir="${EXPORT_DIR}"
    export_name="${EXPORT_NAME}"
  fi
  if [[ -n "${EXISTING_EVENTHUB}" ]]; then
    split_eventhub "${EXISTING_EVENTHUB}"
    create_hub="false"
    hub_namespace="${HUB_NAMESPACE}"; hub_rg="${HUB_RG}"; hub_name="${HUB_NAME}"
    if consumer_group_exists "${hub_namespace}" "${hub_rg}" "${hub_name}"; then
      create_group="false"
      info "Consumer group ${CONSUMER_GROUP} already exists on ${hub_namespace}/${hub_name}: Symbol will use it"
    fi
  fi

  SYMBOL_ORG="${ORG}" \
  SYMBOL_SESSION="${SESSION}" \
  SYMBOL_TEMPLATE="${TEMPLATE}" \
  SYMBOL_TENANT="${TENANT}" \
  SYMBOL_SUBSCRIPTION="${SUBSCRIPTION}" \
  SYMBOL_LOCATION="${LOCATION}" \
  SYMBOL_DESTROY="${DESTROY}" \
  SYMBOL_SIGNIN="$(module_bool signin)" \
  SYMBOL_FINOPS="$(module_bool finops)" \
  SYMBOL_MONITORING="$(module_bool monitoring)" \
  SYMBOL_SECURITY="$(module_bool security)" \
  SYMBOL_CREATE_EXPORT="${create_export}" \
  SYMBOL_EXPORT_ACCOUNT="${export_account}" \
  SYMBOL_EXPORT_RG="${export_rg}" \
  SYMBOL_EXPORT_CONTAINER="${export_container}" \
  SYMBOL_EXPORT_DIR="${export_dir}" \
  SYMBOL_EXPORT_NAME="${export_name}" \
  SYMBOL_CREATE_HUB="${create_hub}" \
  SYMBOL_CREATE_GROUP="${create_group}" \
  SYMBOL_HUB_NAMESPACE="${hub_namespace}" \
  SYMBOL_HUB_RG="${hub_rg}" \
  SYMBOL_HUB_NAME="${hub_name}" \
  SYMBOL_SECRET_MONTHS="${SECRET_MONTHS}" \
  SYMBOL_ROTATION="$(resolve_rotation_ids)" \
  python3 - "${VAR_FILE}" <<'PYTHON'
import json, os, sys

def flag(name):
    return os.environ[name] == "true"

values = {
    "symbol_org_id": os.environ["SYMBOL_ORG"],
    "setup_session_id": os.environ["SYMBOL_SESSION"],
    "template_version": os.environ["SYMBOL_TEMPLATE"],
    "tenant_id": os.environ["SYMBOL_TENANT"],
    "subscription_id": os.environ["SYMBOL_SUBSCRIPTION"],
    "location": os.environ["SYMBOL_LOCATION"],
    "destroy_mode": flag("SYMBOL_DESTROY"),
    "enable_signin": flag("SYMBOL_SIGNIN"),
    "enable_finops": flag("SYMBOL_FINOPS"),
    "enable_monitoring": flag("SYMBOL_MONITORING"),
    "enable_security": flag("SYMBOL_SECURITY"),
    "create_cost_export": flag("SYMBOL_CREATE_EXPORT"),
    "existing_export_storage_account": os.environ["SYMBOL_EXPORT_ACCOUNT"],
    "existing_export_resource_group": os.environ["SYMBOL_EXPORT_RG"],
    "existing_export_container": os.environ["SYMBOL_EXPORT_CONTAINER"],
    "existing_export_directory": os.environ["SYMBOL_EXPORT_DIR"],
    "existing_export_name": os.environ["SYMBOL_EXPORT_NAME"],
    "create_eventhub": flag("SYMBOL_CREATE_HUB"),
    "create_consumer_group": flag("SYMBOL_CREATE_GROUP"),
    "existing_eventhub_namespace": os.environ["SYMBOL_HUB_NAMESPACE"],
    "existing_eventhub_resource_group": os.environ["SYMBOL_HUB_RG"],
    "existing_eventhub_name": os.environ["SYMBOL_HUB_NAME"],
    "secret_valid_months": int(os.environ["SYMBOL_SECRET_MONTHS"]),
    "secret_rotation_ids": json.loads(os.environ["SYMBOL_ROTATION"] or "{}"),
}
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(values, handle, indent=2)
PYTHON
}

plan_and_apply() {
  info "Planning"
  (cd "${TF_DIR}" && "${TF}" plan -input=false -var-file="${VAR_FILE}" -out=symbol.tfplan) \
    || die "terraform plan failed. Nothing was created."

  if ! confirm "Apply this plan to subscription ${SUBSCRIPTION}?"; then
    (cd "${TF_DIR}" && rm -f symbol.tfplan)
    die "Cancelled. Nothing was created."
  fi

  info "Applying"
  (cd "${TF_DIR}" && "${TF}" apply -input=false symbol.tfplan) \
    || die "terraform apply failed. Run the command again: Terraform continues from where it stopped."
  (cd "${TF_DIR}" && rm -f symbol.tfplan)
}

# ---------------------------------------------------------------------------
# Step 6b: read access to the tenant's management groups (access scope)
#
# Symbol lets an administrator scope roles and members to places in the cloud. To offer
# the tenant's management groups and subscriptions as those places, the application
# Symbol reads with -- Observability, else FinOps, the same choice connections-service
# makes -- needs Management Group Reader on the Tenant Root Group, whose name IS the
# tenant id. It is read-only: management groups, their hierarchy and the subscriptions
# in them. No resource, cost or secret.
#
# Done here and not in Terraform, on purpose:
#   * The template stays subscription-scoped (tests/test_code_schema.py pins it); its
#     state then never holds a tenant-wide grant that destroying ONE subscription's
#     connection would take away from the others.
#   * Owner of a subscription usually holds nothing at the root group. In Terraform a
#     refusal would fail the whole apply; here it is a warning with the exact command
#     a directory administrator can run, and everything else is still connected.
#
# Best effort: this never stops the setup. Without the grant, access scope sees only the
# subscriptions the application can already read, and Symbol says so when the code is
# pasted.
# ---------------------------------------------------------------------------

structure_scope() {
  printf '/providers/Microsoft.Management/managementGroups/%s' "${TENANT}"
}

#: The object id from the Terraform output, or nothing when there is none or it is not
#: a GUID (it is passed to `az`, so it is checked rather than trusted).
structure_principal() {
  local principal
  principal="$(tf_output structure_reader_object_id || true)"
  [[ "${principal}" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]] \
    && printf '%s' "${principal}"
  return 0
}

structure_manual_command() { # principal
  # The continuation backslash is an argument, so no format string has to escape it.
  # "\\" and not '\': shellcheck reads a lone '\' as a botched quote escape (SC1003).
  printf '  az role assignment create --assignee-object-id %s %s\n' "$1" "\\"
  printf '    --assignee-principal-type ServicePrincipal --role "%s" %s\n' "${STRUCTURE_ROLE}" "\\"
  printf '    --scope %s\n' "$(structure_scope)"
}

grant_structure_read() {
  if [[ "${NO_STRUCTURE}" == "true" ]]; then
    note "Management groups: skipped (--no-structure). Access scope sees the subscriptions Symbol can read."
    return 0
  fi

  local principal scope attempt output=""
  principal="$(structure_principal)"
  if [[ -z "${principal}" ]]; then
    note "Management groups: no Symbol application to grant (a sign-in-only setup has none)."
    return 0
  fi
  scope="$(structure_scope)"

  info "Granting ${STRUCTURE_ROLE} on the Tenant Root Group (read-only, for access scope)"
  for ((attempt = 1; attempt <= STRUCTURE_ATTEMPTS; attempt++)); do
    # --assignee-object-id with the principal type skips a Graph lookup of an application
    # created seconds ago, which is the usual reason this fails on a first run.
    if output="$(az role assignment create --assignee-object-id "${principal}" \
        --assignee-principal-type ServicePrincipal --role "${STRUCTURE_ROLE}" \
        --scope "${scope}" -o none 2>&1)"; then
      info "Management groups: readable by Symbol"
      return 0
    fi
    case "${output}" in
      *RoleAssignmentExists* | *"already exists"*)
        info "Management groups: already readable by Symbol"
        return 0 ;;
      *PrincipalNotFound* | *"does not exist in the directory"*)
        # Replication of the new service principal: worth waiting for.
        if ((attempt < STRUCTURE_ATTEMPTS)); then
          note "The new application is not visible to Azure RBAC yet; retrying in ${STRUCTURE_WAIT_SECONDS}s"
          sleep "${STRUCTURE_WAIT_SECONDS}"
          continue
        fi ;;
    esac
    break
  done

  case "${output}" in
    *AuthorizationFailed* | *"does not have authorization"* | *Forbidden*)
      warn "You cannot assign roles on the Tenant Root Group, so Symbol cannot list this directory's management groups yet. Everything else is connected." ;;
    *)
      warn "Symbol could not be granted ${STRUCTURE_ROLE} on the Tenant Root Group. Everything else is connected."
      # The last line of Azure's own error: what failed, without the CLI's stack noise.
      note "Azure said: $(printf '%s' "${output}" | tail -n 1 | cut -c1-300)" ;;
  esac
  printf '%s\n' "A directory administrator with Owner or User Access Administrator on the Tenant Root
Group (a Global Administrator can take it with 'Access management for Azure resources')
can add it at any time -- nothing has to be set up again:
$(structure_manual_command "${principal}")
Until then, access scope sees only the subscriptions Symbol can already read." >&2
  return 0
}

#: Before the destroy: Terraform does not own this assignment, and once the application
#: is deleted it would linger on the root group as an orphan ("Identity not found").
revoke_structure_read() {
  local principal scope found
  principal="$(structure_principal)"
  [[ -n "${principal}" ]] || return 0
  scope="$(structure_scope)"

  # Nothing to do -- or not readable by this account, in which case it cannot have been
  # made by this account either -- when the listing is empty or refused.
  found="$(az role assignment list --assignee "${principal}" --role "${STRUCTURE_ROLE}" \
    --scope "${scope}" --query 'length(@)' -o tsv 2>/dev/null || true)"
  [[ "${found}" =~ ^[1-9][0-9]*$ ]] || return 0

  info "Removing ${STRUCTURE_ROLE} on the Tenant Root Group"
  if az role assignment delete --assignee "${principal}" --role "${STRUCTURE_ROLE}" \
      --scope "${scope}" -o none 2>/dev/null; then
    info "Management groups: Symbol's read removed"
  else
    warn "Could not remove ${STRUCTURE_ROLE} for ${principal} on $(structure_scope). A directory administrator can remove it under Management groups > Tenant Root Group > Access control (IAM)."
  fi
  return 0
}

# ---------------------------------------------------------------------------
# Step 6c: read access to Microsoft Entra ID (security scan)
#
# Compliance frameworks also check the directory: users, MFA, conditional access, app
# registrations. That data is behind Microsoft Graph, not Azure RBAC, so the roles on the
# subscription do not reach it.
#
# Asked on its own, after the apply: it covers the whole directory, not one subscription,
# and needs a Global or Privileged Role Administrator. Outside Terraform for the reasons
# of step 6b. The permissions are assigned directly to the service principal, so they do
# not appear in the application's manifest, which Terraform owns and would reset. They
# disappear with the application on --destroy.
#
# Best effort: without them, only the Entra ID checks report missing permission.
# ---------------------------------------------------------------------------

entra_manual_command() { # principal graph-principal role-id...
  local principal="$1" graph="$2"
  shift 2
  printf '  for role in %s; do\n' "$*"
  printf '    az rest --method POST --url "%s/servicePrincipals/%s/appRoleAssignments" %s\n' "${GRAPH_URL}" "${principal}" "\\"
  # shellcheck disable=SC2016  # ${role} is for the shell that runs the printed command.
  printf '      --body "{\\"principalId\\": \\"%s\\", \\"resourceId\\": \\"%s\\", \\"appRoleId\\": \\"${role}\\"}" -o none\n' "${principal}" "${graph}"
  printf '  done\n'
}

print_entra_manual() { # principal graph-principal role-id...
  printf '%s\n' "A Global Administrator or Privileged Role Administrator can grant them at any time, from
Azure Cloud Shell -- nothing has to be set up again:
$(entra_manual_command "$@")
Until then, the Entra ID checks report missing permission. The rest of the scan runs." >&2
}

grant_entra_read() {
  has_module security || return 0
  if [[ "${NO_ENTRA}" == "true" ]]; then
    note "Microsoft Entra ID: skipped (--no-entra). The Entra ID checks will report missing permission."
    return 0
  fi

  local principal graph held entry role attempt output=""
  local -a names=() missing=()
  # With the security module this is Symbol Observability (outputs.tf).
  principal="$(structure_principal)"
  graph="$(az ad sp show --id "${GRAPH_APP_ID}" --query id -o tsv 2>/dev/null || true)"
  if [[ -z "${principal}" || ! "${graph}" =~ ${RE_GUID} ]]; then
    warn "Microsoft Graph could not be read in this directory, so Symbol's Entra ID checks are not set up. Everything else is connected."
    return 0
  fi

  held="$(az rest --method GET --url "${GRAPH_URL}/servicePrincipals/${principal}/appRoleAssignments" \
    --query 'value[].appRoleId' -o tsv 2>/dev/null || true)"
  for entry in "${GRAPH_PERMISSIONS[@]}"; do
    # The ids above are lower case.
    if [[ "${held,,}" != *"${entry#*=}"* ]]; then
      names+=("${entry%%=*}")
      missing+=("${entry#*=}")
    fi
  done
  if [[ ${#missing[@]} -eq 0 ]]; then
    info "Microsoft Entra ID: already readable by Symbol"
    return 0
  fi

  info "The security scan can also check Microsoft Entra ID (optional)"
  note "Read-only Microsoft Graph permissions for Symbol Observability: ${names[*]}"
  note "They cover the whole directory: users, groups, sign-in logs and methods, policies, app registrations."
  note "Symbol cannot change anything there. You need Global or Privileged Role Administrator."
  if ! confirm "Grant them now? Answering No skips this step only."; then
    note "Microsoft Entra ID: skipped."
    print_entra_manual "${principal}" "${graph}" "${missing[@]}"
    return 0
  fi

  for role in "${missing[@]}"; do
    for ((attempt = 1; attempt <= STRUCTURE_ATTEMPTS; attempt++)); do
      if output="$(az rest --method POST --url "${GRAPH_URL}/servicePrincipals/${principal}/appRoleAssignments" \
          --body "{\"principalId\": \"${principal}\", \"resourceId\": \"${graph}\", \"appRoleId\": \"${role}\"}" \
          -o none 2>&1)"; then
        continue 2
      fi
      case "${output}" in
        *"already exists"*) continue 2 ;;
        *Request_ResourceNotFound* | *"does not exist"*)
          if ((attempt < STRUCTURE_ATTEMPTS)); then
            note "The new application is not visible to Microsoft Graph yet; retrying in ${STRUCTURE_WAIT_SECONDS}s"
            sleep "${STRUCTURE_WAIT_SECONDS}"
            continue
          fi ;;
      esac
      case "${output}" in
        *Authorization_RequestDenied* | *"Insufficient privileges"* | *Forbidden*)
          warn "You cannot grant Microsoft Graph permissions in this directory, so Symbol's Entra ID checks are not set up yet. Everything else is connected." ;;
        *)
          warn "The Microsoft Graph permissions could not be granted. Everything else is connected."
          note "Microsoft said: $(printf '%s' "${output}" | tail -n 1 | cut -c1-300)" ;;
      esac
      print_entra_manual "${principal}" "${graph}" "${missing[@]}"
      return 0
    done
  done
  info "Microsoft Entra ID: readable by Symbol"
  return 0
}

destroy() {
  warn "This removes the Symbol applications, their secrets, the role assignments, and the export and Event Hub this template created in subscription ${SUBSCRIPTION}."
  if ! confirm "Destroy everything Symbol Cloud Connect created?"; then
    die "Cancelled. Nothing was removed."
  fi
  revoke_structure_read
  info "Destroying"
  (cd "${TF_DIR}" && "${TF}" destroy -input=false -auto-approve -var-file="${VAR_FILE}") \
    || die "terraform destroy failed."
  info "Done. Disconnect Azure in Symbol as well, so it stops trying to read this subscription."
}

# ---------------------------------------------------------------------------
# Step 7: the connection code
# ---------------------------------------------------------------------------

print_code() {
  local code summary
  summary="$(tf_output symbol_connection_summary || true)"
  code="$(tf_output symbol_connection_code || true)"
  [[ -n "${code}" ]] || die "The connection code could not be read from the Terraform output."

  printf '\n%s\n' "${summary}" >&2
  printf '\n\033[1;31m%s\033[0m\n' "+------------------------------------------------------------------+" >&2
  printf '\033[1;31m%s\033[0m\n' "|  SECRET - this code contains the client secrets of the two       |" >&2
  printf '\033[1;31m%s\033[0m\n' "|  applications. Paste it into Symbol and nowhere else. Do not     |" >&2
  printf '\033[1;31m%s\033[0m\n' "|  save it to a file, a ticket or a chat message.                  |" >&2
  printf '\033[1;31m%s\033[0m\n\n' "+------------------------------------------------------------------+" >&2
  printf '%s\n\n' "${code}"
  printf 'Paste it in Symbol: Administration > Cloud configuration > Azure.\n' >&2
  if has_module signin; then
    printf '\nSign-in still needs ONE more step: a directory administrator must grant\nadmin consent to Symbol'"'"'s sign-in application, from the link Symbol shows\nafter you paste the code.\n' >&2
  fi
}

# ---------------------------------------------------------------------------

main() {
  parse_args "$@"
  validate_args

  check_environment
  resolve_account

  if [[ "${DESTROY}" == "true" ]]; then
    ensure_state "false"
    write_var_file
    destroy
    exit 0
  fi

  check_app_registration_allowed
  check_cost_management_access
  register_providers
  ensure_state "true"
  write_var_file
  plan_and_apply
  grant_structure_read
  grant_entra_read
  print_code
}

main "$@"
