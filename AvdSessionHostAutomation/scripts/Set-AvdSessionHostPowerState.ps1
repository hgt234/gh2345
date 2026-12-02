#Requires -Version 7.2
<#
.SYNOPSIS
    Starts or deallocates a session host VM that belongs to this request.
.DESCRIPTION
    Used by the build pipeline in four places:
    - Provision, State Running: a rerun over a VM that a failed run (or a
      person, or the guest self-deallocate task) deallocated starts it again,
      so its extensions can run and the readiness checks can pass.
    - Readiness, State Running: the same, for "Rerun failed stages", which
      skips a Provision stage that succeeded the first time.
    - Assign, State Running: the same, when only Assign is rerun.
    - OnFailure, State Deallocated: a failed or cancelled build stops the VM,
      so it does not keep running and costing money. The VM, its disk, NIC,
      and AVD registration are kept for troubleshooting; start it to look.

    The VM must carry this request's RITM and RequestedFor tags. A VM owned by
    another request is never touched: with State Running that is an error,
    because the build cannot continue; with State Deallocated it is reported
    and skipped, so a failed run never powers off someone else's desktop. A
    missing VM is not an error: there is nothing to start or stop.

    An ARM deployment for this VM that is still running (for example from a
    run that was cancelled while Provision was deploying, which does not stop
    the deployment in Azure) is waited for first, so the power operation does
    not collide with it. A VM that is already starting, stopping, or
    deallocating is also waited for.

    With -WhatIf, every lookup runs and the change is only reported.
.PARAMETER SubscriptionId
    Target subscription ID.
.PARAMETER ResourceGroupName
    Resource group holding the VM.
.PARAMETER VmName
    Session-host name, AVD followed by 1-12 digits.
.PARAMETER RitmNumber
    RITM the VM must be tagged with.
.PARAMETER RequestedForUpn
    Requested-for UPN the VM must be tagged with.
.PARAMETER State
    Running starts a stopped or deallocated VM. Deallocated deallocates a
    running or stopped VM.
.PARAMETER TimeoutMinutes
    Longest wait for a running deployment or a power transition to finish.
.PARAMETER PollSeconds
    Seconds between checks while waiting.
.EXAMPLE
    ./Set-AvdSessionHostPowerState.ps1 -SubscriptionId $sub -ResourceGroupName rg-avd-hosts -VmName AVD0012345 -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -State Deallocated -WhatIf
.EXAMPLE
    ./Set-AvdSessionHostPowerState.ps1 -SubscriptionId $sub -ResourceGroupName rg-avd-hosts -VmName AVD0012345 -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -State Running
.NOTES
    Needs Microsoft.Compute/virtualMachines/start/action and
    Microsoft.Compute/virtualMachines/deallocate/action plus read on the VM
    resource group, and Microsoft.Resources/deployments/read. The pipeline
    runs it on the deployment service connection.
    Power states: https://learn.microsoft.com/azure/virtual-machines/states-billing
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][ValidatePattern('\AAVD[0-9]{1,12}\z')][string]$VmName,
    [Parameter(Mandatory)][string]$RitmNumber,
    [Parameter(Mandatory)][string]$RequestedForUpn,
    [Parameter(Mandatory)][ValidateSet('Running', 'Deallocated')][string]$State,
    [ValidateRange(1, 120)][int]$TimeoutMinutes = 30,
    [ValidateRange(1, 300)][int]$PollSeconds = 20
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Invoke-AzCliJson {
    param([Parameter(Mandatory)][string[]]$ArgumentList)
    $raw = & az @ArgumentList --only-show-errors --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed: az $($ArgumentList -join ' ')`n$($raw -join [Environment]::NewLine)"
    }
    $text = $raw -join [Environment]::NewLine
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -Depth 100
}

function Get-TagValue {
    param($Resource, [Parameter(Mandatory)][string]$Name)
    $tagsProperty = $Resource.PSObject.Properties['tags']
    if (-not $tagsProperty -or -not $tagsProperty.Value) { return '' }
    $tag = $tagsProperty.Value.PSObject.Properties | Where-Object Name -IEQ $Name | Select-Object -First 1
    if ($tag) { return [string]$tag.Value }
    return ''
}

# The power state is the PowerState/<state> status code of the instance view,
# for example running, deallocated, stopped, starting, stopping, deallocating.
# Empty when Azure reports none (for example a VM whose creation failed).
function Get-VmPowerState {
    $view = Invoke-AzCliJson -ArgumentList @(
        'vm', 'get-instance-view', '--resource-group', $ResourceGroupName,
        '--name', $VmName, '--subscription', $SubscriptionId
    )
    $instanceView = $view.PSObject.Properties['instanceView']
    if (-not $instanceView -or -not $instanceView.Value) { return '' }
    $statuses = $instanceView.Value.PSObject.Properties['statuses']
    if (-not $statuses -or -not $statuses.Value) { return '' }
    $code = @($statuses.Value | ForEach-Object { [string]$_.code } | Where-Object { $_ -like 'PowerState/*' }) | Select-Object -First 1
    if ($code) { return $code.Substring('PowerState/'.Length).ToLowerInvariant() }
    return ''
}

# New-AvdSessionHost.ps1 names every deployment avd-<vm name>-<timestamp>.
function Get-ActiveDeploymentName {
    $prefix = "avd-$($VmName.ToLowerInvariant())-"
    $deployments = @(Invoke-AzCliJson -ArgumentList @(
            'deployment', 'group', 'list', '--resource-group', $ResourceGroupName,
            '--subscription', $SubscriptionId
        ))
    return @($deployments | Where-Object {
            ([string]$_.name).StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase) -and
            [string]$_.properties.provisioningState -inotin @('Succeeded', 'Failed', 'Canceled')
        } | ForEach-Object { [string]$_.name })
}

$existingVms = @(Invoke-AzCliJson -ArgumentList @('vm', 'list', '--resource-group', $ResourceGroupName, '--subscription', $SubscriptionId))
$vm = $existingVms | Where-Object name -CEQ $VmName | Select-Object -First 1
if (-not $vm) {
    Write-Output "No VM named '$VmName' exists in '$ResourceGroupName'; there is nothing to set to $State."
    return
}

$taggedRitm = Get-TagValue -Resource $vm -Name 'RITM'
$taggedUser = Get-TagValue -Resource $vm -Name 'RequestedFor'
if ($taggedRitm -cne $RitmNumber -or $taggedUser -ine $RequestedForUpn) {
    $message = "VM '$VmName' belongs to RITM '$taggedRitm' for '$taggedUser', not to $RitmNumber for '$RequestedForUpn'."
    if ($State -eq 'Running') { throw "$message It was not started." }
    Write-Warning "$message It was left unchanged."
    Write-Output "Left '$VmName' unchanged: it belongs to another request."
    return
}

# One polling budget covers both waits below. Counting polls rather than
# reading the clock keeps the timeout testable without real waiting.
$pollsLeft = [int][Math]::Ceiling($TimeoutMinutes * 60 / $PollSeconds)

$activeDeployments = @(Get-ActiveDeploymentName)
while ($activeDeployments.Count -gt 0) {
    if ($pollsLeft-- -le 0) {
        throw "Deployment '$($activeDeployments -join "', '")' for '$VmName' is still running after $TimeoutMinutes minutes; the VM was not set to $State."
    }
    Write-Output "Waiting for deployment '$($activeDeployments -join "', '")' to finish before setting '$VmName' to $State."
    Start-Sleep -Seconds $PollSeconds
    $activeDeployments = @(Get-ActiveDeploymentName)
}

$transitional = @('starting', 'stopping', 'deallocating')
$powerState = Get-VmPowerState
while ($powerState -in $transitional) {
    if ($pollsLeft-- -le 0) {
        throw "VM '$VmName' is still '$powerState' after $TimeoutMinutes minutes; it was not set to $State."
    }
    Write-Output "VM '$VmName' is '$powerState'; waiting for it to settle."
    Start-Sleep -Seconds $PollSeconds
    $powerState = Get-VmPowerState
}

if ($State -eq 'Running') {
    if ($powerState -eq 'running') {
        Write-Output "VM '$VmName' is already running."
        return
    }
    if (-not $powerState) {
        # Starting a VM with no power state (for example one whose creation
        # failed) fails or does nothing; the deployment that follows repairs it.
        Write-Warning "VM '$VmName' reports no power state; it was not started. The deployment will try to repair it."
        return
    }
    if (-not $PSCmdlet.ShouldProcess($VmName, "Start the VM (currently $powerState)")) {
        Write-Output "Would start '$VmName' (currently $powerState). Nothing was changed."
        return
    }
    [void](Invoke-AzCliJson -ArgumentList @(
            'vm', 'start', '--resource-group', $ResourceGroupName,
            '--name', $VmName, '--subscription', $SubscriptionId
        ))
    Write-Output "Started '$VmName' (was $powerState)."
    return
}

if ($powerState -eq 'deallocated') {
    Write-Output "VM '$VmName' is already deallocated."
    return
}
$currentText = if ($powerState) { $powerState } else { 'no reported power state' }
if (-not $PSCmdlet.ShouldProcess($VmName, "Deallocate the VM (currently $currentText)")) {
    Write-Output "Would deallocate '$VmName' (currently $currentText). Nothing was changed."
    return
}
[void](Invoke-AzCliJson -ArgumentList @(
        'vm', 'deallocate', '--resource-group', $ResourceGroupName,
        '--name', $VmName, '--subscription', $SubscriptionId
    ))
Write-Output "Deallocated '$VmName' (was $currentText). The VM, disk, and AVD registration are kept; start it to troubleshoot."
