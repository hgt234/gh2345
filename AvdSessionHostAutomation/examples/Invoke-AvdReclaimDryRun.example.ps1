#Requires -Version 7.2

<#
.SYNOPSIS
    Dry run of the idle reclaim from your own session: the real estate, read
    only. Nothing is tagged, emailed, or deleted.

.DESCRIPTION
    Template. Copy it to Invoke-AvdReclaimDryRun.ps1 in this folder (that name
    is git-ignored), replace every <PLACEHOLDER> in $values with the value
    from the avd-prod-<workload> and avd-prod-reclaim variable groups, and run
    the copy.

    It runs the pipeline's four steps against the real estate:

    1. Get-AvdReclaimPlan.ps1 decides per desktop, exactly as the pipeline
       does.
    2. Invoke-AvdReclaimNotice.ps1 -WhatIf looks up the users and managers and
       lists who would be emailed.
    3. Remove-AvdReclaimedSessionHost.ps1 in Enforce mode with -WhatIf
       re-checks each due desktop and says whose access would be removed, or
       which other desktop keeps it.
    4. Send-AvdReclaimReport.ps1 in Report mode writes the summary.

    Two things keep it read-only. -WhatIf is fixed in the script, and every
    Azure and Graph request passes a check here that refuses anything but a
    read, so a fault in -WhatIf could not change anything either. ServiceNow
    is never called.

    It runs as you, not as the service connection, so it proves the decisions
    and the values but not the connection's permissions. You need Reader on
    the subscription, because the check for a user's other desktops reads every
    personal host pool in it, and Graph read on users and their managers.

    Run 'az login --tenant <tenant-id>' first, from a location Conditional
    Access allows. To test the logic with no Azure at all, use
    Invoke-AvdReclaimMock.ps1.

.PARAMETER AsOfDate
    Plan as if the run were on this date, for example next week, to see what
    is coming up. Default today (UTC).

.PARAMETER ReportDirectory
    Where the plan, results, and summary are written. They hold VM names and
    UPNs, so the default is outside the repository. Delete it when finished.

.PARAMETER Workload
    Optional replacement for the values in $values below, with the same keys.
    Used by the tests; normally you edit the values in your copy.

.EXAMPLE
    ./examples/Invoke-AvdReclaimDryRun.ps1

.EXAMPLE
    ./examples/Invoke-AvdReclaimDryRun.ps1 -AsOfDate 2027-01-15
#>
[CmdletBinding()]
param(
    [datetime]$AsOfDate = [DateTime]::UtcNow.Date,
    [string]$ReportDirectory = (Join-Path ([IO.Path]::GetTempPath()) 'avd-reclaim-dryrun'),
    [System.Collections.IDictionary]$Workload
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

# Copy each value from the variable groups. Optional values that your group
# leaves empty or undefined are ''.
$values = [ordered]@{
    # avd-prod-<workload>
    SubscriptionId            = '<AVD_SUBSCRIPTION_ID>'
    SessionHostResourceGroup  = '<AVD_SESSION_HOST_RESOURCE_GROUP>'
    PlatformResourceGroup     = '<AVD_PLATFORM_RESOURCE_GROUP>'
    HostPoolName              = '<AVD_HOST_POOL_NAME>'
    DesktopAppGroupName       = '<AVD_DESKTOP_APP_GROUP_NAME>'
    # Direct or Group.
    UserAccessMode            = '<AVD_USER_ACCESS_MODE>'
    AccessGroupId             = '<AVD_ACCESS_GROUP_ID>'
    SelfDeallocateRoleId      = '<AVD_SELF_DEALLOCATE_ROLE_ID>'
    # avd-prod-reclaim
    SenderMailbox             = '<AVD_RECLAIM_SENDER>'
    EucMailbox                = '<AVD_RECLAIM_EUC_MAILBOX>'
    IdleDays                  = '30'
    NoticeDays                = '7'
    CamperThreshold           = '3'
    MaxNewFlagsPerRun         = '50'
    MaxDecomPerRun            = '10'
    # true, EntraOnly, or false.
    DeleteDevices             = 'true'
}
if ($Workload) { $values = $Workload }

$unfilled = @($values.GetEnumerator() | Where-Object { [string]$_.Value -match '<[A-Z_]+>' } | ForEach-Object { $_.Key })
if ($unfilled.Count -gt 0) {
    throw "Replace the placeholders from the variable groups first: $($unfilled -join ', ')"
}

$scriptsRoot = Join-Path (Split-Path -Parent $PSScriptRoot) 'scripts'

# Refuse every request that could change something. PowerShell resolves an
# alias before a function, so the scripts below call this check instead of
# their own Invoke-AvdHttp, and the check passes reads on to the real one.
. (Join-Path $scriptsRoot 'AvdReclaim.Common.ps1')
$sendRequest = ${function:Invoke-AvdHttp}
function Invoke-ReadOnlyHttp {
    param([string]$Method, [string]$Uri, [hashtable]$Headers, [string]$JsonBody)
    $isRead = $Method -eq 'GET'
    if ($Method -eq 'POST' -and $Uri -eq 'https://graph.microsoft.com/v1.0/$batch') {
        # The user lookups are sent as one batch. Every request in it must be
        # a read as well.
        $isRead = @(($JsonBody | ConvertFrom-Json).requests | Where-Object { $_.method -ne 'GET' }).Count -eq 0
    }
    if (-not $isRead) { throw "Dry run: refused to send $Method $Uri. Nothing was changed." }
    return & $sendRequest @PSBoundParameters
}
Set-Alias -Name Invoke-AvdHttp -Value Invoke-ReadOnlyHttp -Scope Script

New-Item -ItemType Directory -Path $ReportDirectory -Force | Out-Null
$planPath = Join-Path $ReportDirectory 'reclaim-plan.json'
$noticePath = Join-Path $ReportDirectory 'reclaim-notice.json'
$decomPath = Join-Path $ReportDirectory 'reclaim-decom.json'
$summaryPath = Join-Path $ReportDirectory 'reclaim-summary.md'

Write-Output '--- 1. Plan ---'
& (Join-Path $scriptsRoot 'Get-AvdReclaimPlan.ps1') -SubscriptionId $values.SubscriptionId `
    -SessionHostResourceGroupName $values.SessionHostResourceGroup -PlatformResourceGroupName $values.PlatformResourceGroup `
    -HostPoolName $values.HostPoolName -IdleDays $values.IdleDays -NoticeDays $values.NoticeDays `
    -CamperThreshold $values.CamperThreshold -AsOfDate $AsOfDate -PlanPath $planPath

Write-Output '--- 2. Notices that would be sent ---'
& (Join-Path $scriptsRoot 'Invoke-AvdReclaimNotice.ps1') -PlanPath $planPath -ResultPath $noticePath -Mode Notify `
    -SenderMailbox $values.SenderMailbox -EucMailbox $values.EucMailbox -MaxNewFlagsPerRun $values.MaxNewFlagsPerRun -WhatIf
foreach ($notice in @((Get-Content -LiteralPath $noticePath -Raw | ConvertFrom-Json).results | Where-Object { @($_.to).Count -gt 0 })) {
    Write-Output "  $($notice.vmName): to $(@($notice.to) -join '; '), cc $(@($notice.cc) -join '; ')"
}

Write-Output '--- 3. Decommissions that would run ---'
& (Join-Path $scriptsRoot 'Remove-AvdReclaimedSessionHost.ps1') -PlanPath $planPath -ResultPath $decomPath -Mode Enforce `
    -DesktopAppGroupName $values.DesktopAppGroupName -UserAccessMode $values.UserAccessMode -AccessGroupId $values.AccessGroupId `
    -SelfDeallocateRoleId $values.SelfDeallocateRoleId -DeleteDevices $values.DeleteDevices -MaxDecomPerRun $values.MaxDecomPerRun -WhatIf

& (Join-Path $scriptsRoot 'Send-AvdReclaimReport.ps1') -PlanPath $planPath -NoticeResultPath $noticePath -DecomResultPath $decomPath `
    -Workload 'dry run' -Mode Report -SummaryPath $summaryPath | Out-Null

$failed = @(foreach ($path in $noticePath, $decomPath) { (Get-Content -LiteralPath $path -Raw | ConvertFrom-Json).results | Where-Object outcome -EQ 'Failed' })
Write-Output "Summary: $summaryPath"
if ($failed.Count -gt 0) {
    $failed | ForEach-Object { Write-Warning "$($_.vmName): $($_.detail)" }
    throw "Dry run found $($failed.Count) problem(s). Nothing was changed."
}
Write-Output 'Dry run finished. Nothing was changed.'
