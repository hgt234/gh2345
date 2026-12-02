#Requires -Version 7.2

<#
.SYNOPSIS
    Exempts one personal desktop from idle reclaim until a date, or ends an exemption.

.DESCRIPTION
    Sets ReclaimExemptUntil (today + Days, UTC) and ReclaimExemptReason on the
    VM, and clears any current reclaim flag, so a pending decommission is
    cancelled. The daily reclaim run skips the host until that date and
    removes the exemption tags the day after; normal idle tracking then
    resumes. ReclaimTagCount is kept.

    Days 0 ends an existing exemption immediately.

    Only a VM built by this automation (ManagedBy=AvdProduction) is changed.

.PARAMETER SubscriptionId
    Workload subscription ID.

.PARAMETER SessionHostResourceGroupName
    Resource group holding the VM.

.PARAMETER VmName
    Session-host name, AVD followed by 1-12 digits.

.PARAMETER Days
    Days to exempt, 1-90. 0 ends the exemption.

.PARAMETER Reason
    Why the desktop is kept, for example "Parental leave until March". Stored
    on the VM with the ticket and requester, truncated to the 256-character
    tag limit.

.PARAMETER Ticket
    Ticket or request number authorising the exemption.

.PARAMETER RequestedBy
    Who asked for it. The pipeline passes the person who queued the run.

.EXAMPLE
    ./Set-AvdReclaimExemption.ps1 -SubscriptionId $sub -SessionHostResourceGroupName rg-avd-hosts -VmName AVD0012345 -Days 30 -Reason 'Leave until next month' -Ticket INC0012345 -RequestedBy tech@contoso.com -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][ValidatePattern('\A[0-9a-fA-F-]{36}\z')][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$SessionHostResourceGroupName,
    [Parameter(Mandatory)][ValidatePattern('\AAVD[0-9]{1,12}\z')][string]$VmName,
    [Parameter(Mandatory)][ValidateRange(0, 90)][int]$Days,
    [Parameter(Mandatory)][ValidateLength(5, 400)][string]$Reason,
    [Parameter(Mandatory)][ValidatePattern('\A[A-Za-z]{2,8}[0-9]{4,12}\z')][string]$Ticket,
    [string]$RequestedBy = ''
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AvdReclaim.Common.ps1')

$vmId = "/subscriptions/$SubscriptionId/resourceGroups/$SessionHostResourceGroupName/providers/Microsoft.Compute/virtualMachines/$VmName"
$vm = Invoke-AvdRest -Method GET -Uri "$script:AvdArmUrl${vmId}?api-version=2024-07-01" -Resource Arm -AllowNotFound
if (-not $vm) { throw "VM '$VmName' was not found in '$SessionHostResourceGroupName'." }
if ((Get-TagValue -Resource $vm -Name 'ManagedBy') -cne 'AvdProduction') {
    throw "VM '$VmName' was not built by this automation (no ManagedBy=AvdProduction tag); it is not part of idle reclaim."
}
$tag = $script:AvdReclaimTag
$today = [DateTime]::UtcNow.Date
$flagTags = @{ $tag.TaggedOn = ''; $tag.ExpireOn = ''; $tag.NotifiedOn = '' }
$wasFlagged = [bool](Get-TagValue -Resource $vm -Name $tag.TaggedOn)

if ($Days -eq 0) {
    if (-not (Get-TagValue -Resource $vm -Name $tag.ExemptUntil)) {
        Write-Output "VM '$VmName' has no exemption. Nothing was changed."
        return
    }
    if (-not $PSCmdlet.ShouldProcess($VmName, 'End the reclaim exemption')) {
        Write-Output "Would end the reclaim exemption on '$VmName'. Nothing was changed."
        return
    }
    Set-AvdResourceTag -ResourceId $vmId -Operation Delete -Tags @{ $tag.ExemptUntil = ''; $tag.ExemptReason = '' } -Confirm:$false
    Write-Output "Ended the reclaim exemption on '$VmName'. Idle tracking resumes from the next daily run."
    return
}

$until = Format-AvdReclaimDate -Date $today.AddDays($Days)
$requester = ConvertFrom-AdoMacro $RequestedBy
# Tag values are limited to 256 characters; control characters are dropped so
# the value stays a single readable line.
$note = "$Ticket; $(if ($requester) { "$requester; " })$(Format-AvdReclaimDate -Date $today); $($Reason -replace '[\p{Cc}]', ' ')"
if ($note.Length -gt 256) { $note = $note.Substring(0, 256) }

if (-not $PSCmdlet.ShouldProcess($VmName, "Exempt from idle reclaim until $until$(if ($wasFlagged) { ' and cancel the pending decommission' })")) {
    Write-Output "Would exempt '$VmName' until $until$(if ($wasFlagged) { ' and clear its reclaim flag' }). Nothing was changed."
    return
}
Set-AvdResourceTag -ResourceId $vmId -Operation Merge -Tags @{ $tag.ExemptUntil = $until; $tag.ExemptReason = $note } -Confirm:$false
if ($wasFlagged) {
    Set-AvdResourceTag -ResourceId $vmId -Operation Delete -Tags $flagTags -Confirm:$false
}
Write-Output "Exempted '$VmName' from idle reclaim until $until$(if ($wasFlagged) { '; its pending decommission was cancelled' })."
