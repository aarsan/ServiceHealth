# Azure Service Health Alerts — PowerShell

A repeatable, scripted setup of **Azure Service Health alerts** across one or many
subscriptions, using the `Az` PowerShell module. Define your configuration once in
`config.json`, then run the scripts to provision identical alerting everywhere.

---

## What we're building

```
+-----------------------------+        +------------------------+        +----------------+
|  Azure Service Health       |        | Activity Log Alert     |        | Action Group   |
|  (Service issues, planned   | -----> | (category=ServiceHealth| -----> | Email / SMS /  |
|  maintenance, advisories)   |        |  + filters)            |        | Webhook / ITSM |
+-----------------------------+        +------------------------+        +----------------+
```

Three alert rules will be created, all targeting one Action Group:

| Rule | Incident Type | Use case |
|------|---------------|----------|
| `sh-alert-incidents`   | `Incident`            | Active outages affecting your services |
| `sh-alert-maintenance` | `Maintenance`         | Planned maintenance windows |
| `sh-alert-advisories`  | `Informational` + `ActionRequired` | Health & security advisories |

Each rule is **scoped to the subscription** and filtered by **impacted services** and **regions** you care about (configured in `config.json`).

### Configuration (`config.json`)

All settings live in **`config.json`** — the only file you edit. The scripts read
it directly. Each subscription, service, and region has an `enabled` toggle, so you
can turn entries on/off without deleting them:

```json
{
  "tenantId": "",
  "resourceGroupName": "rg-servicehealth",
  "location": "eastus",
  "notification": {
    "email": "service-health-alerts@example.com",
    "actionGroupName": "ag-servicehealth",
    "actionGroupShortName": "svchealth"
  },
  "subscriptions": [
    { "id": "00000000-0000-0000-0000-000000000000", "name": "Production", "enabled": true }
  ],
  "services": [
    { "name": "Virtual Machines", "enabled": true },
    { "name": "SQL Database",      "enabled": true }
  ],
  "regions": [
    { "name": "East US",   "enabled": true },
    { "name": "West US 2", "enabled": false }
  ]
}
```

Rules:
- **Tenant** — optional. Leave `""` to use whatever tenant your `Connect-AzAccount` session is in. Set it only if your subscriptions live in a specific tenant.
- **Subscriptions** — every `enabled: true` entry gets the full setup (RG + action group + 3 rules). Add as many as you like.
- **Services** — if **no** service is enabled, rules match **all** services. Names are validated against Microsoft's live catalog at runtime; deprecated/misspelled names are dropped with a warning.
- **Regions** — if **no** region is enabled, rules match **all** regions.
- `config.schema.json` provides editor IntelliSense/validation (referenced via `$schema`).

### Multiple subscriptions

`config.json` takes a **list** of subscriptions. The setup script loops over every enabled entry and creates the same resource group, action group, and three rules in each one:

```json
"subscriptions": [
  { "id": "00000000-0000-0000-0000-000000000000", "name": "Production",     "enabled": true },
  { "id": "11111111-1111-1111-1111-111111111111", "name": "Non-Production", "enabled": true }
]
```

`Show-Alerts.ps1` and `Cleanup.ps1` honor the same list, so verification and teardown also fan out across every subscription.

### Alert on ALL services and ALL regions (the simplest setup)

If you don't want to hand-pick services or regions, just leave **both arrays empty**.
The rules will then fire for **every** Azure service in **every** region — the
broadest possible coverage:

```json
"services": [],
"regions": []
```

You can also mix and match: leave `services` empty (all services) but filter
`regions` to just the ones you run in, or vice versa. The same "empty = all" rule
applies to each independently:

```json
"services": [],                               // all services
"regions": [ { "name": "East US", "enabled": true } ]   // only East US
```

> Tip: an entry with `"enabled": false` counts as *not selected*. If **no** entry
> in an array is enabled, that array is treated as empty (= match all).

### Service-name validation (avoids the "deprecated services" warning)

Service names in `config.json` must match Microsoft's **current** Service Health catalog exactly, or the portal flags the rule with *"includes deprecated services."* The setup script pulls the live catalog from `Microsoft.ResourceHealth/metadata/supportedServices` and automatically **drops or warns** on any invalid name. Notable gotchas:

| Wrong / deprecated | Correct |
|--------------------|---------|
| `Azure SQL Database` | `SQL Database` |
| `Azure Networking` | *(no single match — use `Virtual Network`, `Network Infrastructure`, etc.)* |

---

## Prereqs

```powershell
# Install once
Install-Module Az -Scope CurrentUser -Repository PSGallery -Force

# Sign in
Connect-AzAccount
Set-AzContext -SubscriptionId '<your-sub-id>'
```

Required RBAC: **Monitoring Contributor** (or Contributor) on the target subscription / resource group.

---

## Usage

1. **Edit `config.json`** — set your subscriptions, notification email, and (optionally) the tenant, services, and regions you want to filter on.
2. **Run `Setup-ServiceHealthAlerts.ps1`** — idempotent; loops over every enabled subscription and creates:
   - Resource group
   - Action group (email receiver)
   - Three activity-log alert rules with Service Health conditions
3. **Run `Show-Alerts.ps1`** — confirms the rules exist and prints their conditions.
4. **Verify in the portal** — open *Service Health → Health alerts* to see the same rules in the UI.
5. **Run `Cleanup.ps1`** — removes the resource group (and everything in it) from every configured subscription.

---

## Why script it

- **Scale**: one configuration file, applied identically across every subscription via a loop.
- **Source-controlled**: alert config lives in Git. PR review, audit trail, rollback.
- **Coverage**: catches *service issues*, *planned maintenance*, *health advisories*, and *security advisories* — the four buckets Microsoft publishes.
- **Routing**: Action Groups support email, SMS, voice, webhook, Logic Apps, Azure Functions, ITSM connectors (ServiceNow), and Event Hubs — wire straight into existing incident workflows.
- **Cost**: Service Health alerts have no cost; Action Group notifications are minimal (free email tier, per-message SMS).
- **Best practice**: pair this with **Resource Health** alerts on critical individual resources for the full picture.

---

## Files

| File | Purpose |
|------|---------|
| [config.json](config.json) | **Edit this** — tenant, subscriptions, services, regions (each with an `enabled` toggle), RG, email |
| [config.schema.json](config.schema.json) | JSON schema for editor validation/IntelliSense |
| [Setup-ServiceHealthAlerts.ps1](Setup-ServiceHealthAlerts.ps1) | Main provisioning script — idempotent |
| [Show-Alerts.ps1](Show-Alerts.ps1) | Verifies and prints the created alert rules |
| [Cleanup.ps1](Cleanup.ps1) | Removes the resource group and everything in it |
