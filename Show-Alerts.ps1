<#
.SYNOPSIS
    Lists the Service Health alert rules + action group created by Setup-ServiceHealthAlerts.ps1.
#>

[CmdletBinding()]
param(
    [string] $ConfigFile = (Join-Path $PSScriptRoot 'config.json')
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $ConfigFile)) { throw "Config file not found: $ConfigFile" }
$cfg = Get-Content -Path $ConfigFile -Raw | ConvertFrom-Json

$TenantId          = if ($cfg.PSObject.Properties.Name -contains 'tenantId') { $cfg.tenantId } else { '' }
$ResourceGroupName = $cfg.resourceGroupName
$ActionGroupName   = $cfg.notification.actionGroupName
$SubscriptionIds   = @($cfg.subscriptions | Where-Object { $_.enabled } | ForEach-Object { $_.id })
$AlertRules        = [ordered]@{
    Incidents   = $cfg.alertRuleNames.incidents
    Maintenance = $cfg.alertRuleNames.maintenance
    Advisories  = $cfg.alertRuleNames.advisories
}

foreach ($sid in $SubscriptionIds) {
    $ctxParams = @{ SubscriptionId = $sid; ErrorAction = 'Stop' }
    if ($TenantId) { $ctxParams.TenantId = $TenantId }
    Set-AzContext @ctxParams | Out-Null
    $subName = (Get-AzContext).Subscription.Name

    Write-Host "`n############################################################" -ForegroundColor Magenta
    Write-Host "#  $subName  ($sid)" -ForegroundColor Magenta
    Write-Host "############################################################" -ForegroundColor Magenta

    Write-Host "`n=== Action group ===" -ForegroundColor Cyan
    $ag = Get-AzActionGroup -ResourceGroupName $ResourceGroupName -Name $ActionGroupName -ErrorAction SilentlyContinue
    if ($ag) {
        [pscustomobject]@{
            Name        = $ag.Name
            ShortName   = $ag.GroupShortName
            Enabled     = $ag.Enabled
            Receivers   = ($ag.EmailReceiver | ForEach-Object { "$($_.Name) -> $($_.EmailAddress)" }) -join '; '
        } | Format-List
    } else {
        Write-Warning "Action group '$ActionGroupName' not found in $ResourceGroupName"
    }

    Write-Host "`n=== Service Health alert rules ===" -ForegroundColor Cyan
    foreach ($name in $AlertRules.Values) {
        $rule = Get-AzActivityLogAlert -ResourceGroupName $ResourceGroupName -Name $name -ErrorAction SilentlyContinue
        if (-not $rule) { Write-Warning "Rule '$name' not found"; continue }

        Write-Host "`n--- $($rule.Name) ---" -ForegroundColor Yellow
        [pscustomobject]@{
            Enabled     = $rule.Enabled
            Description = $rule.Description
            Scopes      = ($rule.Scope -join ', ')
            Actions     = ($rule.ActionGroup.Id -join ', ')
        } | Format-List

        Write-Host "Conditions:"
        $rule.ConditionAllOf | ForEach-Object {
            if ($_.Field) {
                "    {0,-65} = {1}" -f $_.Field, $_.Equal
            } elseif ($_.AnyOf) {
                $first = $_.AnyOf[0]
                "    {0,-65} IN ({1})" -f $first.Field, (($_.AnyOf | ForEach-Object Equal) -join ', ')
            }
        }
    }
}

Write-Host ""

