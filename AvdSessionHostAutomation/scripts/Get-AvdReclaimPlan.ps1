#Requires -Version 7.2

<#
.SYNOPSIS
    Decides, for every session host of one workload, what the idle reclaim run does today. Read-only.

.DESCRIPTION
    Reads the workload's host pool, its session hosts, and the VMs in the
    session-host resource group, then applies Get-AvdReclaimDecision to each
    VM built by this automation (ManagedBy=AvdProduction). The result is
    written to a JSON plan that Invoke-AvdReclaimNotice.ps1 and
    Remove-AvdReclaimedSessionHost.ps1 act on.

    Activity is the session host's lastHeartBeat (or a live session). That is
    a reliable usage signal only because idle hosts are always deallocated
    (Start VM on Connect plus the guest self-deallocate task): a running agent
    means someone started the VM by connecting to it.

    Calls per run: one host pool read, one paged session-host list, and one
    paged VM list. No per-host calls, so the cost does not grow with the
    number of hosts beyond paging.

    This script changes nothing and needs no -WhatIf; it only writes the plan
    file.

.PARAMETER SubscriptionId
    Workload subscription ID.

.PARAMETER SessionHostResourceGroupName
    Resource group holding the workload's VMs.

.PARAMETER PlatformResourceGroupName
    Resource group holding the host pool.

.PARAMETER HostPoolName
    Personal host pool name. A pooled host pool is refused.

.PARAMETER IdleDays
    Days without activity before a host is flagged. Default 30.

.PARAMETER NoticeDays
    Days between the notice and decommission. Default 7.

.PARAMETER CamperThreshold
    Lifetime flag count at which the notice escalates to the EUC team. Default 3.

.PARAMETER AsOfDate
    Run date (UTC). Defaults to today. For tests; the pipeline uses
    AsOfDateOverride instead.

.PARAMETER AsOfDateOverride
    A yyyy-MM-dd run date from the pipeline's asOfDate parameter, used to
    rehearse the lifecycle with a simulated "today". Empty or 'none' means
    the real date. Honoured only when
    AllowDateOverride is 'true' (AVD_RECLAIM_ALLOW_DATE_OVERRIDE, set in a lab
    workload group only); otherwise a non-empty value stops the run. A
    simulated future date shortens notice periods, so production must never
    allow it.

.PARAMETER AllowDateOverride
    'true' to honour AsOfDateOverride. Anything else refuses it.

.PARAMETER PlanPath
    Where to write the plan JSON.

.EXAMPLE
    ./Get-AvdReclaimPlan.ps1 -SubscriptionId $sub -SessionHostResourceGroupName rg-avd-hosts -PlatformResourceGroupName rg-avd -HostPoolName vdpool-prod -PlanPath ./reclaim-plan.json

.NOTES
    Session Hosts - List: https://learn.microsoft.com/rest/api/desktopvirtualization/session-hosts/list
    Virtual Machines - List: https://learn.microsoft.com/rest/api/compute/virtual-machines/list
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F-]{36}\z')][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$SessionHostResourceGroupName,
    [Parameter(Mandatory)][string]$PlatformResourceGroupName,
    [Parameter(Mandatory)][string]$HostPoolName,
    # Strings, not ints: an undefined variable arrives as the literal
    # $(NAME) macro and must mean "use the default".
    [string]$IdleDays = '30',
    [string]$NoticeDays = '7',
    [string]$CamperThreshold = '3',
    [Nullable[datetime]]$AsOfDate,
    [string]$AsOfDateOverride = '',
    [string]$AllowDateOverride = 'false',
    [string]$PlanPath = (Join-Path $PWD 'reclaim-plan.json')
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AvdReclaim.Common.ps1')
$script:AvdReadOnly = $true

function ConvertTo-Setting {
    param([string]$Value, [int]$Default, [int]$Minimum, [int]$Maximum, [string]$Name)
    $text = ConvertFrom-AdoMacro $Value
    if (-not $text) { return $Default }
    $number = 0
    if (-not [int]::TryParse($text, [ref]$number) -or $number -lt $Minimum -or $number -gt $Maximum) {
        throw "$Name '$text' must be a whole number from $Minimum to $Maximum."
    }
    return $number
}
$settings = [ordered]@{
    idleDays = ConvertTo-Setting $IdleDays 30 1 365 'IdleDays'
    noticeDays = ConvertTo-Setting $NoticeDays 7 1 90 'NoticeDays'
    camperThreshold = ConvertTo-Setting $CamperThreshold 3 1 100 'CamperThreshold'
}
$today = if ($AsOfDate) { [datetime]::SpecifyKind(([datetime]$AsOfDate).Date, [DateTimeKind]::Utc) } else { [DateTime]::UtcNow.Date }
$override = ConvertFrom-AdoMacro $AsOfDateOverride
# The pipeline parameter's default. Like an empty value, it means today.
if ($override -ieq 'none') { $override = '' }
if ($override) {
    if ((ConvertFrom-AdoMacro $AllowDateOverride) -ine 'true') {
        throw "A simulated run date ('$override') was given, but this workload does not allow it (AVD_RECLAIM_ALLOW_DATE_OVERRIDE is not 'true'). Date overrides are for lab rehearsals only."
    }
    $simulated = ConvertTo-AvdReclaimDate -Value $override
    if (-not $simulated) { throw "asOfDate '$override' is not a yyyy-MM-dd date." }
    $today = $simulated
    Write-Warning "SIMULATED RUN DATE $override (AVD_RECLAIM_ALLOW_DATE_OVERRIDE is true). Every decision in this run uses that date."
}

$hostPoolId = "/subscriptions/$SubscriptionId/resourceGroups/$PlatformResourceGroupName/providers/Microsoft.DesktopVirtualization/hostPools/$HostPoolName"
$hostPool = Invoke-AvdRest -Method GET -Uri "$script:AvdArmUrl${hostPoolId}?api-version=2024-04-03" -Resource Arm
$poolType = [string](Get-ObjectProperty -InputObject $hostPool -Path 'properties.hostPoolType')
if ($poolType -ine 'Personal') {
    throw "Host pool '$HostPoolName' is '$poolType'. Idle reclaim only applies to personal host pools."
}

$sessionHosts = Get-AvdPagedValue -Resource Arm -Uri "$script:AvdArmUrl$hostPoolId/sessionHosts?api-version=2024-04-03"
$vms = Get-AvdPagedValue -Resource Arm -Uri "$script:AvdArmUrl/subscriptions/$SubscriptionId/resourceGroups/$SessionHostResourceGroupName/providers/Microsoft.Compute/virtualMachines?api-version=2024-07-01"

# Index session hosts by VM resource ID. The VM name is only used for a host
# that reports no resource ID: when it does report one, a VM with the same name
# in another resource group is a different desktop.
$byVmId = @{}
$byName = @{}
foreach ($sessionHost in $sessionHosts) {
    $resourceId = [string](Get-ObjectProperty -InputObject $sessionHost -Path 'properties.resourceId')
    $index = if ($resourceId) { $byVmId } else { $byName }
    $key = $(if ($resourceId) { $resourceId } else { Get-AvdSessionHostLeafName -Name ([string]$sessionHost.name) }).ToLowerInvariant()
    if (-not $key) { continue }
    if (-not $index.ContainsKey($key)) { $index[$key] = [System.Collections.Generic.List[object]]::new() }
    $index[$key].Add($sessionHost)
}

$decisions = [System.Collections.Generic.List[object]]::new()
$matchedHosts = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach ($vm in $vms) {
    $registrations = @(foreach ($list in $byVmId[([string]$vm.id).ToLowerInvariant()], $byName[([string]$vm.name).ToLowerInvariant()]) { if ($list) { $list } })
    foreach ($registration in $registrations) { [void]$matchedHosts.Add([string]$registration.id) }
    $sessionHost = if ($registrations.Count -gt 0) { $registrations[0] } else { $null }
    $decisions.Add((Get-AvdReclaimDecision -Vm $vm -SessionHost $sessionHost -RegistrationCount $registrations.Count -Today $today `
        -IdleDays $settings.idleDays -NoticeDays $settings.noticeDays -CamperThreshold $settings.camperThreshold))
}

# Registrations whose VM is gone are reported only; a human decides.
$orphans = @($sessionHosts | Where-Object { -not $matchedHosts.Contains([string]$_.id) } | ForEach-Object {
    [pscustomobject]@{
        sessionHost = Get-AvdSessionHostLeafName -Name ([string]$_.name)
        assignedUser = [string](Get-ObjectProperty -InputObject $_ -Path 'properties.assignedUser')
        lastHeartBeat = [string](Get-ObjectProperty -InputObject $_ -Path 'properties.lastHeartBeat')
    }
})

$plan = [ordered]@{
    schemaVersion = 1
    generatedUtc = [DateTime]::UtcNow.ToString('o')
    asOfDate = Format-AvdReclaimDate -Date $today
    simulatedDate = [bool]$override
    subscriptionId = $SubscriptionId
    sessionHostResourceGroup = $SessionHostResourceGroupName
    hostPoolId = $hostPoolId
    settings = $settings
    hosts = @($decisions)
    orphanSessionHosts = $orphans
}
$parent = Split-Path -Parent $PlanPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
$plan | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $PlanPath -Encoding utf8

$counts = $decisions | Group-Object Action | Sort-Object Name | ForEach-Object { "$($_.Name)=$($_.Count)" }
Write-Output "Reclaim plan for '$HostPoolName' on $($plan.asOfDate): $($decisions.Count) VM(s); $($counts -join ', '). Orphan session hosts: $($orphans.Count)."
foreach ($decision in $decisions | Where-Object Review) {
    Write-Warning "$($decision.VmName): $($decision.Reason)"
}
foreach ($decision in $decisions | Where-Object Action -in 'Flag', 'Clear', 'RetryNotify', 'Decommission') {
    Write-Output ("  {0,-13} {1,-16} {2}" -f $decision.Action, $decision.VmName, $decision.Reason)
}
