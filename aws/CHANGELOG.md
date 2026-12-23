# Changelog (AWS)

Template versions follow `aws-v<MAJOR>.<MINOR>.<PATCH>`. Releases are immutable; each one
publishes `aws/aws-vX.Y.Z/symbol-aws-stack.yaml` and
`aws/aws-vX.Y.Z/symbol-aws-regional-forwarder.yaml` on Symbol's S3 bucket, with their
SHA-256. Any change to a permission is listed here under **Permissions**.

## aws-v1.2.0

### Permissions
- **security**: new inline policy `symbol-security-reads` on the observability role, for what
  `SecurityAudit` and `ViewOnlyAccess` do not cover: the resource inventory
  (`resource-explorer-2:ListIndexes`, `resource-explorer-2:Search`, `tag:GetResources`) and
  configuration reads for OpenSearch Serverless, Macie, Timestream, Image Builder, the
  account's contact information and Lambda recursion. Same egress condition as the rest.
  Resource Explorer must be turned on with an aggregator index for a complete inventory; the
  stack does not turn it on.
- **monitoring**: `cloudtrail:DescribeTrails` and `cloudtrail:GetTrailStatus`, to tell a quiet
  account from one without a trail.
- **finops**: a separate role for the enrolment function below. Symbol cannot assume it.

### FinOps
- New parameter `EnableCostOptimizationHub` (default `true`): a function opts in to AWS Cost
  Optimization Hub (free), with the member accounts when the stack runs in the management
  account. An existing enrolment is left unchanged, deleting the stack does not opt out, and a
  refusal never fails the stack: `SymbolConnectionSummary` says what happened.

## aws-v1.1.0

### Permissions
- **finops**: `organizations:ListRoots`, `organizations:ListOrganizationalUnitsForParent`
  and `organizations:ListAccountsForParent` on the FinOps role (Resource `*`, same egress
  condition). Names and ids of the organisation's root, OUs and accounts only. Symbol reads
  them with this role for the access scope's "Cloud structure" connection, which the
  guided setup now registers beside FinOps. Outside the management account (or the
  delegated administrator) AWS refuses them, and the setup completes with a flat list of
  accounts as before.

### Monitoring
- No change to the rule: AWS Organizations calls (`MoveAccount`, `CreateOrganizationalUnit`,
  ...) already match "AWS API Call via CloudTrail" when the stack runs in the management
  account, and monitoring-service now asks for a tree refresh when it sees one.

## aws-v1.0.0

First release.

### Added
- Main stack `symbol-aws-stack.yaml` (us-east-1, management account, `CAPABILITY_NAMED_IAM`).
  Rules refuse another Region, a stack with no module, an incomplete existing export and a
  start URL without its Region.
- **signin**: custom resource `IdentityCenterDiscovery` (inline Python 3.13 function,
  `sso-admin:ListInstances` across the Regions where Identity Center is offered, short
  timeouts). It never fails the stack and returns a `Problem` text instead. Runs only when
  `IdentityCenterStartUrl` is empty.
- **finops**: role `SymbolFinOps-<org>`; optional bucket `symbol-focus-<account>-<id>`
  (retained on delete) and Data Export `symbol-focus-<org>` (FOCUS 1.0 with AWS columns,
  CSV, gzip, overwrite, prefix `symbol-focus`).
- **monitoring**: role `SymbolObservability-<org>`, queue `symbol-monitoring-<org>` with
  DLQ, EventBridge rule `symbol-monitoring-<org>` (CloudTrail API calls, GuardDuty, Security
  Hub imported findings, Config rules compliance).
- **security**: `SecurityAudit` and `ViewOnlyAccess` on the observability role.
- Regional forwarder `symbol-aws-regional-forwarder.yaml` (one rule and one role per Region).
- Outputs `SymbolConnectionCode` (`SYMBOL-AWS-1.` + base64 JSON, contract v2 §4.5),
  `SymbolConnectionSummary`, `RegionalForwarderTemplateUrl`,
  `RegionalForwarderQuickCreateUrl`, `MonitoringEventBusArn`.
- Tags `symbol-managed`, `symbol-org`, `symbol-template` on every taggable resource.

### Permissions
- Initial set, see [PERMISSIONS.md](PERMISSIONS.md).
