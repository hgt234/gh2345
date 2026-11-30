#Requires -Version 7.2

<#
.SYNOPSIS
    Places a registered session host in drain mode after a failed build.

.DESCRIPTION
    Looks up the session host in the existing host pool and, when it is
    registered, sets allowNewSession to false so nobody can sign in to a host
    that failed its readiness gates. The VM itself is preserved for
    investigation; nothing is deleted. When no registration exists the script
    reports that and changes nothing.

    The VM must carry this request's RITM and RequestedFor tags. A run that
    failed because the host name already belongs to another request must
    never drain that other person's desktop, so a VM with other tags, or no
    VM at all, is reported and left alone.

    With -WhatIf, the lookup runs and the drain change is only reported.

.PARAMETER SubscriptionId
    Target subscription ID.

.PARAMETER PlatformResourceGroupName
    Resource group holding the existing host pool.

.PARAMETER HostPoolName
    Existing AVD personal host-pool name.

.PARAMETER VmName
    Session-host name, AVD followed by 1-12 digits.

.PARAMETER SessionHostResourceGroupName
    Resource group holding the VM, whose tags prove ownership.

.PARAMETER RitmNumber
    RITM the VM must be tagged with.

.PARAMETER RequestedForUpn
    Requested-for UPN the VM must be tagged with.

.EXAMPLE
    ./Set-AvdDrainMode.ps1 -SubscriptionId $sub -PlatformResourceGroupName rg-avd -HostPoolName vdpool-prod -VmName AVD0012345 -SessionHostResourceGroupName rg-avd-hosts -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$PlatformResourceGroupName,
    [Parameter(Mandatory)][string]$HostPoolName,
    [Parameter(Mandatory)][ValidatePattern('\AAVD[0-9]{1,12}\z')][string]$VmName,
    [Parameter(Mandatory)][string]$SessionHostResourceGroupName,
    [Parameter(Mandatory)][string]$RitmNumber,
    [Parameter(Mandatory)][string]$RequestedForUpn
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$vmRaw = & az vm list --resource-group $SessionHostResourceGroupName --subscription $SubscriptionId --only-show-errors --output json 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Warning "Unable to read the VMs in '$SessionHostResourceGroupName', so ownership of '$VmName' cannot be proven; drain mode was not changed: $($vmRaw -join [Environment]::NewLine)"
    return
}
$vm = @(($vmRaw -join [Environment]::NewLine) | ConvertFrom-Json -Depth 100) | Where-Object name -CEQ $VmName | Select-Object -First 1
if (-not $vm) {
    Write-Output "No VM named '$VmName' exists in '$SessionHostResourceGroupName'; drain mode was not changed."
    return
}
function Get-TagValue {
    param($Resource, [Parameter(Mandatory)][string]$Name)
    $tagsProperty = $Resource.PSObject.Properties['tags']
    if (-not $tagsProperty -or -not $tagsProperty.Value) { return '' }
    $tag = $tagsProperty.Value.PSObject.Properties | Where-Object Name -IEQ $Name | Select-Object -First 1
    if ($tag) { return [string]$tag.Value }
    return ''
}
$taggedRitm = Get-TagValue -Resource $vm -Name 'RITM'
$taggedUser = Get-TagValue -Resource $vm -Name 'RequestedFor'
if ($taggedRitm -cne $RitmNumber -or $taggedUser -ine $RequestedForUpn) {
    Write-Warning "VM '$VmName' belongs to RITM '$taggedRitm' for '$taggedUser', not to $RitmNumber for '$RequestedForUpn'; drain mode was not changed."
    return
}

$hostPoolId = "/subscriptions/$SubscriptionId/resourceGroups/$PlatformResourceGroupName/providers/Microsoft.DesktopVirtualization/hostPools/$HostPoolName"
$raw = & az rest --method GET --url "https://management.azure.com$hostPoolId/sessionHosts?api-version=2024-04-03" --only-show-errors --output json 2>&1
if ($LASTEXITCODE -ne 0) {
    Write-Warning "Unable to inspect AVD session hosts: $($raw -join [Environment]::NewLine)"
    return
}
$response = ($raw -join [Environment]::NewLine) | ConvertFrom-Json -Depth 100
$sessionHost = @($response.value) | Where-Object {
    $leaf = (([string]$_.name -split '/')[-1] -split '\.')[0]
    $leaf -ieq $VmName
} | Select-Object -First 1
if (-not $sessionHost) {
    Write-Output "No AVD registration exists for '$VmName'; no drain-mode change was required."
    return
}

if (-not $PSCmdlet.ShouldProcess($VmName, "Set allowNewSession=false on session host in '$HostPoolName'")) {
    Write-Output "Would place '$VmName' in drain mode. Nothing was changed."
    return
}

# The body goes through a file: on Windows agents az is az.cmd, and cmd.exe
# strips the double quotes from an inline JSON argument.
$body = @{ properties = @{ allowNewSession = $false } } | ConvertTo-Json -Compress
$bodyPath = Join-Path ([IO.Path]::GetTempPath()) "avd-drain-$([Guid]::NewGuid().ToString('N')).json"
try {
    $body | Set-Content -LiteralPath $bodyPath -Encoding utf8
    $raw = & az rest --method PATCH --url "https://management.azure.com$($sessionHost.id)?api-version=2024-04-03" --headers 'Content-Type=application/json' --body "@$bodyPath" --only-show-errors --output none 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Unable to place '$VmName' in drain mode: $($raw -join [Environment]::NewLine)"
    }
}
finally {
    Remove-Item -LiteralPath $bodyPath -Force -ErrorAction SilentlyContinue
}
Write-Output "Placed '$VmName' in drain mode after provisioning failure."
