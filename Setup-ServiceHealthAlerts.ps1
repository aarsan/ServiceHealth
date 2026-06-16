<#
.SYNOPSIS
    Provisions Azure Service Health alerting end-to-end.

.DESCRIPTION
    Idempotent script. Creates:
      1. A resource group (if missing)
      2. An Action Group with an email receiver
      3. Three Activity Log Alert rules filtered to category=ServiceHealth:
           - Service Issues (Incident)
           - Planned Maintenance
           - Health / Security Advisories
    All three rules are scoped to the subscription and optionally filtered to
    the services and regions listed in config.ps1.

.NOTES
    Requires: Az.Accounts, Az.Resources, Az.Monitor  (>= 5.0)
#>

[CmdletBinding()]
param(
    [string] $ConfigFile = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest

# ---------------------------------------------------------------------------
# Narration helpers
# ---------------------------------------------------------------------------
function Write-Step    ([string]$Msg) { Write-Host "`n==> $Msg"  -ForegroundColor Cyan }
function Write-Info    ([string]$Msg) { Write-Host "    $Msg"    -ForegroundColor Gray }
function Write-Ok      ([string]$Msg) { Write-Host "    [OK] $Msg" -ForegroundColor Green }
function Write-WarnMsg ([string]$Msg) { Write-Host "    [WARN] $Msg" -ForegroundColor Yellow }

# ---------------------------------------------------------------------------
# Load configuration from config.json
# ---------------------------------------------------------------------------
Write-Step "Loading configuration from $ConfigFile"
if (-not (Test-Path $ConfigFile)) { throw "Config file not found: $ConfigFile" }
try {
    $cfg = Get-Content -Path $ConfigFile -Raw | ConvertFrom-Json
} catch {
    throw "$ConfigFile is not valid JSON: $($_.Exception.Message)"
}

$TenantId          = if ($cfg.PSObject.Properties.Name -contains 'tenantId') { $cfg.tenantId } else { '' }
$ResourceGroupName = $cfg.resourceGroupName
$Location          = $cfg.location
$NotificationEmail = $cfg.notification.email
$ActionGroupName   = $cfg.notification.actionGroupName
$ActionGroupShort  = $cfg.notification.actionGroupShortName
$SubscriptionIds   = @($cfg.subscriptions | Where-Object { $_.enabled } | ForEach-Object { $_.id })
$ImpactedServices  = @($cfg.services | Where-Object { $_.enabled } | ForEach-Object { $_.name })
$ImpactedRegions   = @($cfg.regions  | Where-Object { $_.enabled } | ForEach-Object { $_.name })
$AlertRules        = [ordered]@{
    Incidents   = $cfg.alertRuleNames.incidents
    Maintenance = $cfg.alertRuleNames.maintenance
    Advisories  = $cfg.alertRuleNames.advisories
}
Write-Ok "Config loaded"

# ---------------------------------------------------------------------------
# Verify modules
# ---------------------------------------------------------------------------
Write-Step "Checking required Az modules"
foreach ($m in 'Az.Accounts','Az.Resources','Az.Monitor') {
    if (-not (Get-Module -ListAvailable -Name $m)) {
        throw "Module '$m' not installed. Run: Install-Module Az -Scope CurrentUser"
    }
    Import-Module $m -ErrorAction Stop | Out-Null
    Write-Info "$m loaded"
}

# ---------------------------------------------------------------------------
# Azure context
# ---------------------------------------------------------------------------
Write-Step "Verifying Azure context"
$ctx = Get-AzContext
if (-not $ctx) { throw "Not signed in. Run: Connect-AzAccount" }
Write-Ok "Signed in as $($ctx.Account.Id)"

# Normalize: accept either $SubscriptionIds (preferred) or legacy $SubscriptionId.
if (-not (Get-Variable -Name SubscriptionIds -Scope Script -ErrorAction SilentlyContinue) -and `
    -not (Get-Variable -Name SubscriptionIds -ErrorAction SilentlyContinue)) {
    if ($SubscriptionId) { $SubscriptionIds = @($SubscriptionId) }
}
if (-not $SubscriptionIds -or $SubscriptionIds.Count -eq 0) {
    throw "No subscriptions configured. Set `$SubscriptionIds in config.ps1."
}
Write-Info "Subscriptions to configure: $($SubscriptionIds.Count)"

# ---------------------------------------------------------------------------
# Validate service-name filters against the live Service Health catalog
# ---------------------------------------------------------------------------
if ($ImpactedServices -and $ImpactedServices.Count -gt 0) {
    Write-Step "Validating impacted-service names against the live catalog"
    try {
        $resp = Invoke-AzRestMethod -Path '/providers/Microsoft.ResourceHealth/metadata/supportedServices?api-version=2023-10-01-preview' -Method GET -ErrorAction Stop
        $catalog = ($resp.Content | ConvertFrom-Json).properties.supportedValues.displayName
        $bad = $ImpactedServices | Where-Object { $_ -notin $catalog }
        if ($bad) {
            Write-WarnMsg "Dropping invalid/deprecated service name(s): $($bad -join ', ')"
            $ImpactedServices = @($ImpactedServices | Where-Object { $_ -in $catalog })
        }
        Write-Ok "Using services: $($ImpactedServices -join ', ')"
    } catch {
        Write-WarnMsg "Could not fetch service catalog ($($_.Exception.Message)). Proceeding with names as-is."
    }
}

# Condition builders
# ---------------------------------------------------------------------------
function New-AnyOfLeaf {
    param([string]$Field, [string[]]$Values)
    if (-not $Values -or $Values.Count -eq 0) { return $null }

    # Single value -> a simple leaf condition.
    if ($Values.Count -eq 1) {
        return New-AzActivityLogAlertAlertRuleAnyOfOrLeafConditionObject -Field $Field -Equal $Values[0]
    }

    # Multiple values -> wrap leaves in an anyOf so the field can match any of them.
    $leaves = @(foreach ($v in $Values) {
        New-AzActivityLogAlertAlertRuleLeafConditionObject -Field $Field -Equal $v
    })
    New-AzActivityLogAlertAlertRuleAnyOfOrLeafConditionObject -AnyOf $leaves
}

function Build-ServiceHealthConditions {
    param(
        [Parameter(Mandatory)] [string[]] $IncidentTypes
    )

    $conditions = New-Object System.Collections.Generic.List[object]

    # Always: category == ServiceHealth
    $conditions.Add(
        (New-AzActivityLogAlertAlertRuleAnyOfOrLeafConditionObject `
            -Field 'category' -Equal 'ServiceHealth')
    )

    # Incident type(s)
    if ($IncidentTypes.Count -eq 1) {
        $conditions.Add(
            (New-AzActivityLogAlertAlertRuleAnyOfOrLeafConditionObject `
                -Field 'properties.incidentType' -Equal $IncidentTypes[0])
        )
    } else {
        $incidentLeaves = @(foreach ($t in $IncidentTypes) {
            New-AzActivityLogAlertAlertRuleLeafConditionObject `
                -Field 'properties.incidentType' -Equal $t
        })
        $conditions.Add(
            (New-AzActivityLogAlertAlertRuleAnyOfOrLeafConditionObject -AnyOf $incidentLeaves)
        )
    }

    # Impacted services filter (optional)
    $svc = New-AnyOfLeaf `
        -Field  'properties.impactedServices[*].ServiceName' `
        -Values $ImpactedServices
    if ($svc) { $conditions.Add($svc) }

    # Impacted regions filter (optional)
    $reg = New-AnyOfLeaf `
        -Field  'properties.impactedServices[*].ImpactedRegions[*].RegionName' `
        -Values $ImpactedRegions
    if ($reg) { $conditions.Add($reg) }

    return ,$conditions.ToArray()
}

# ---------------------------------------------------------------------------
# Alert rule helper  (uses script-scoped $subScope / $actionRef set per sub)
# ---------------------------------------------------------------------------
function Set-ServiceHealthAlertRule {
    param(
        [Parameter(Mandatory)] [string]   $Name,
        [Parameter(Mandatory)] [string]   $Description,
        [Parameter(Mandatory)] [string[]] $IncidentTypes
    )

    Write-Step "Creating alert rule '$Name'  ($($IncidentTypes -join ', '))"

    $conditions = Build-ServiceHealthConditions -IncidentTypes $IncidentTypes

    $rule = New-AzActivityLogAlert `
        -Name              $Name `
        -ResourceGroupName $ResourceGroupName `
        -Location          'Global' `
        -Scope             @($subScope) `
        -Condition         $conditions `
        -Action            @($actionRef) `
        -Description       $Description `
        -Enabled           $true `
        -ErrorAction       Stop

    if (-not $rule) { throw "Rule '$Name' was not created (no object returned)." }
    Write-Ok "$Name created"
}

# ---------------------------------------------------------------------------
# Per-subscription provisioning loop
# ---------------------------------------------------------------------------
$results = @()
foreach ($sid in $SubscriptionIds) {
    Write-Host ""
    Write-Host "############################################################" -ForegroundColor Magenta
    Write-Host "#  Subscription $sid" -ForegroundColor Magenta
    Write-Host "############################################################" -ForegroundColor Magenta

    # --- context -----------------------------------------------------------
    try {
        $ctxParams = @{ SubscriptionId = $sid; ErrorAction = 'Stop' }
        if ($TenantId) { $ctxParams.TenantId = $TenantId }
        Set-AzContext @ctxParams | Out-Null
    } catch {
        Write-WarnMsg "Skipping $sid -- cannot set context: $($_.Exception.Message)"
        continue
    }
    $ctxSub = Get-AzContext
    Write-Ok "Active: $($ctxSub.Subscription.Name)  ($sid)"
    $subScope = "/subscriptions/$sid"

    # --- resource group ----------------------------------------------------
    Write-Step "Ensuring resource group '$ResourceGroupName' in $Location"
    $rg = Get-AzResourceGroup -Name $ResourceGroupName -ErrorAction SilentlyContinue
    if (-not $rg) {
        $rg = New-AzResourceGroup -Name $ResourceGroupName -Location $Location -Tag @{ purpose='servicehealth' }
        Write-Ok "Created RG $($rg.ResourceGroupName)"
    } else {
        Write-Info "RG already exists"
    }

    # --- action group ------------------------------------------------------
    Write-Step "Ensuring action group '$ActionGroupName' (-> $NotificationEmail)"
    $emailReceiver = New-AzActionGroupEmailReceiverObject `
        -Name 'OnCallEmail' -EmailAddress $NotificationEmail -UseCommonAlertSchema $true
    $actionGroup = New-AzActionGroup `
        -Name              $ActionGroupName `
        -ResourceGroupName $ResourceGroupName `
        -Location          'Global' `
        -GroupShortName    $ActionGroupShort `
        -EmailReceiver     $emailReceiver `
        -Enabled
    Write-Ok "Action group ready: $($actionGroup.Id)"
    $actionRef = New-AzActivityLogAlertActionGroupObject -Id $actionGroup.Id

    # --- the three rules ---------------------------------------------------
    try {
        Set-ServiceHealthAlertRule -Name $AlertRules.Incidents `
            -Description 'Active Azure service issues impacting our subscription' `
            -IncidentTypes @('Incident')
        Set-ServiceHealthAlertRule -Name $AlertRules.Maintenance `
            -Description 'Planned maintenance windows affecting our services' `
            -IncidentTypes @('Maintenance')
        Set-ServiceHealthAlertRule -Name $AlertRules.Advisories `
            -Description 'Health advisories and security notifications' `
            -IncidentTypes @('Informational','ActionRequired','Security')
        $results += [pscustomobject]@{ Subscription = $ctxSub.Subscription.Name; Id = $sid; Status = 'OK' }
    } catch {
        Write-WarnMsg "Failed in $sid : $($_.Exception.Message)"
        $results += [pscustomobject]@{ Subscription = $ctxSub.Subscription.Name; Id = $sid; Status = "FAILED: $($_.Exception.Message)" }
    }
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
Write-Step "Done"
Write-Host ""
Write-Host "  Action group : $ActionGroupName  -> $NotificationEmail"
Write-Host "  RG / sub     : $ResourceGroupName ($Location)"
Write-Host "  Rules / sub  : $($AlertRules.Values -join ', ')"
Write-Host "  Services     : $($ImpactedServices -join ', ')"
Write-Host "  Regions      : $($ImpactedRegions -join ', ')"
Write-Host ""
Write-Host "  Per-subscription result:" -ForegroundColor Cyan
$results | Format-Table -AutoSize | Out-String | Write-Host
Write-Host "  Portal: Service Health -> Health alerts" -ForegroundColor Cyan
Write-Host ""

