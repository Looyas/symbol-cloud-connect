# What the administrator needs, and what Symbol gets

Two different questions. The first is about the person running the setup; the second is
about the identities it leaves behind.

## 1. What YOU need to run the setup

### On the subscription

**Owner**, or **Contributor + User Access Administrator**.

Contributor alone is not enough: every module ends in a role assignment
(`Microsoft.Authorization/roleAssignments/write`), and Contributor explicitly excludes it.
That is deliberate on Azure's part — being able to create resources is not the same as
being able to grant access to them.

### In the directory

Permission to **register an application**. By default Entra allows any user to
(`authorizationPolicy.defaultUserRolePermissions.allowedToCreateApps = true`), but many
organisations turn it off.

`symbol-setup.sh` reads that policy **before creating anything** and, if it is off, checks
whether you hold a directory role that overrides it (*Application Developer*, *Application
Administrator*, *Cloud Application Administrator* or *Global Administrator*). If neither,
it stops and prints the fix rather than failing halfway through an apply with a Graph
error that does not say what to do.

### For the `signin` module only

A **Global Administrator** must grant admin consent to Symbol's own sign-in application —
once, from the link Symbol shows after the code is accepted. This is not something the
template can do, and not something you need before running it: the setup completes, and
the sign-in check stays red until the consent is granted.

### Optional: on the Tenant Root Group (access scope)

**Owner** or **User Access Administrator** on the **Tenant Root Group**, to let Symbol list
your management groups (see §2, *Cloud structure*). Owner of a subscription does not
include it. A Global Administrator can take it with *Microsoft Entra ID → Properties →
Access management for Azure resources*.

Without it nothing fails: the script warns, prints the one command a directory
administrator can run later, and everything else is connected. `--no-structure` skips the
step altogether.

### Optional: Microsoft Entra ID (security scan)

**Global Administrator** or **Privileged Role Administrator**, to grant the five read-only
Microsoft Graph permissions listed in §2, *Microsoft Entra ID*. The script asks separately,
after everything else is connected. Answer No, pass `--no-entra`, or lack the role: nothing
fails, and the script prints the command an administrator can run later.

## 2. What Symbol gets

Two applications in **your** directory, which **you own**. Both are read-only. Neither can
read the directory itself, unless you accept the optional Microsoft Entra ID step for
`Symbol Observability`.

### `Symbol Finops`

| Role | Scope | Why |
|---|---|---|
| `Storage Blob Data Reader` | the export's **storage account** | Reads the FOCUS 1.0 export (cost ingestion) |
| `Cost Management Reader` | the subscription | Cost queries |
| `Reader` | the subscription | Advisor recommendations, and the name, type, region and tags of the resources costs belong to (Resource Graph). Configuration only: no data, no keys |

The blob role is scoped to the storage **account**. Container scope would be tighter,
and azure-v1.0.1 used it — but the Terraform provider creates a container-scoped
assignment and then never confirms it, polling thirty minutes before timing out. When
the setup creates the account this costs nothing: it holds the Symbol export and nothing
else. With `--existing-export`, pointing at an account of your own, Symbol can read every
container in it — so point it at an account whose other contents you are content to
share, or let the setup make its own.

### `Symbol Observability`

| Role | Scope | Why |
|---|---|---|
| `Reader` | the subscription | Resource configuration through Resource Graph (CIS scanning) |
| `Security Reader` | the subscription | Microsoft Defender for Cloud findings, where you run it |
| `Monitoring Reader` | the subscription | Diagnostic settings and metric definitions, which several posture checks inspect |
| `Azure Event Hubs Data Receiver` | the **hub** | Receives Activity Log events. Receive only — it cannot write to the hub or manage it |

All four are built-in Azure roles. None of them can change anything.

### Microsoft Entra ID (security scan) — optional, asked separately, outside Terraform

Microsoft Graph application permissions, held by `Symbol Observability`:

| Permission | Why |
|---|---|
| `Directory.Read.All` | Users, groups and directory roles: who is an administrator, guest accounts |
| `Policy.Read.All` | Conditional access, authorization and security-default policies |
| `AuditLog.Read.All` | Sign-in activity, to find accounts nobody uses, and the MFA registration report |
| `UserAuthenticationMethod.Read.All` | Which users have MFA methods registered |
| `Application.Read.All` | App registrations: expired or long-lived secrets and certificates |

They cover the **whole directory**, not one subscription, which is why they are a separate
question. All are read-only. `--destroy` deletes the application and the permissions with
it. To withdraw them earlier: *Microsoft Entra ID → Enterprise applications → Symbol
Observability → Permissions*.

### Cloud structure (access scope) — best effort, outside Terraform

| Role | Scope | Held by | Why |
|---|---|---|---|
| `Management Group Reader` | the **Tenant Root Group** (its name is the tenant id) | `Symbol Observability`, else `Symbol Finops` | Lists your management groups and the subscriptions in them, so an administrator in Symbol can scope roles and members to them |

Read-only, and only the hierarchy: no resource, no cost, no secret. It is the one grant
above subscription scope, which is why the **script** makes it after the apply and
Terraform does not — destroying one subscription's connection must not take it away from
another's state, and a refusal at the root group must not fail an apply that has already
connected everything else. `--destroy` removes it before deleting the application. It is
not granted with `--no-structure`, for a sign-in-only setup, or when you may not assign
roles at the root group (the script then prints the command to run later).

## 3. What writes INTO the Event Hub

Azure Monitor, using the namespace's own `RootManageSharedAccessKey` SAS rule. That
credential never leaves your subscription and has nothing to do with Symbol: Symbol reads
with an Entra token as `Symbol Observability`, and the two travel in opposite directions.

## 4. Resource providers

The script registers these if they are not already, which needs Contributor or Owner:

- `Microsoft.CostManagement`
- `Microsoft.EventHub`
- `Microsoft.Insights`
- `Microsoft.Storage`

Registering one that is already registered changes nothing.

## 5. What is NEVER asked for

- **No Graph application permission without your separate yes**, and never one that writes.
  `Symbol Finops` gets none at all.
- **No write role**, anywhere.
- **No Defender plan is enabled.** `Microsoft.Security/pricings` is billed per resource per
  month; Defender is read where you already run it and turned on never.
- **No management group scope in the template.** Everything Terraform grants is scoped to
  the one subscription you named. The single exception is the optional, read-only
  `Management Group Reader` above, which the script grants outside Terraform and
  `--no-structure` skips.
