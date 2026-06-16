<#
.SYNOPSIS
    Removes the Service Health resource group (and all contained resources).
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [string] $ConfigFile = (Join-Path $PSScriptRoot 'config.json'),
    [switch] $Force
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path $ConfigFile)) { throw "Config file not found: $ConfigFile" }
$cfg = Get-Content -Path $ConfigFile -Raw | ConvertFrom-Json

$TenantId          = if ($cfg.PSObject.Properties.Name -contains 'tenantId') { $cfg.tenantId } else { '' }
$ResourceGroupName = $cfg.resourceGroupName
$SubscriptionIds   = @($cfg.subscriptions | Where-Object { $_.enabled } | ForEach-Object { $_.id })

if (-not $Force) {
    $confirm = Read-Host "Type the RG name '$ResourceGroupName' to delete it from ALL configured subscriptions"
    if ($confirm -ne $ResourceGroupName) {
        Write-Host "Aborted." -ForegroundColor Yellow
        return
    }
}

foreach ($sid in $SubscriptionIds) {
    $ctxParams = @{ SubscriptionId = $sid; ErrorAction = 'Stop' }
    if ($TenantId) { $ctxParams.TenantId = $TenantId }
    Set-AzContext @ctxParams | Out-Null
    $subName = (Get-AzContext).Subscription.Name
    Write-Host "`n--- $subName ($sid) ---" -ForegroundColor Cyan

    $rg = Get-AzResourceGroup -Name $ResourceGroupName -ErrorAction SilentlyContinue
    if (-not $rg) {
        Write-Host "  RG '$ResourceGroupName' not found. Skipping." -ForegroundColor Yellow
        continue
    }

    if ($PSCmdlet.ShouldProcess("$ResourceGroupName in $subName", 'Remove-AzResourceGroup')) {
        Remove-AzResourceGroup -Name $ResourceGroupName -Force | Out-Null
        Write-Host "  Deleted '$ResourceGroupName'." -ForegroundColor Green
    }
}

