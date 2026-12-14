#Requires -Version 7.2

<#
.SYNOPSIS
    Summarises one workload's reclaim run in the pipeline and, when anything happened, emails the EUC team.

.DESCRIPTION
    Reads the plan, notice, and decommission results and writes a markdown
    summary that the pipeline attaches to the run (task.uploadsummary). The
    summary lists the counts, every action and failure, and the "campers":
    desktops flagged CamperThreshold times or more, which shows who signs in
    only to reset the timer.

    In Notify and Enforce modes a digest email goes to the EUC mailbox, but
    only on days with a flag, clear, escalation, decommission, or failure.

.PARAMETER PlanPath
    Plan JSON from Get-AvdReclaimPlan.ps1.

.PARAMETER NoticeResultPath
    Results JSON from Invoke-AvdReclaimNotice.ps1. Optional.

.PARAMETER DecomResultPath
    Results JSON from Remove-AvdReclaimedSessionHost.ps1. Optional.

.PARAMETER Workload
    Workload name, shown in the summary and the digest subject.

.PARAMETER SummaryPath
    Where to write the markdown summary.

.EXAMPLE
    ./Send-AvdReclaimReport.ps1 -PlanPath ./reclaim-plan.json -NoticeResultPath ./reclaim-notice.json -DecomResultPath ./reclaim-decom.json -Workload finance -Mode Notify -SenderMailbox avd-notices@contoso.com -EucMailbox euc@contoso.com -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Low')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SmtpPassword', Justification = 'The value arrives from Key Vault through a protected pipeline variable.')]
param(
    [Parameter(Mandatory)][string]$PlanPath,
    [string]$NoticeResultPath = '',
    [string]$DecomResultPath = '',
    [Parameter(Mandatory)][string]$Workload,
    [string]$Mode = 'Report',
    [string]$MailMode = 'Graph',
    [string]$SenderMailbox = '',
    [string]$EucMailbox = '',
    [string]$SummaryPath = (Join-Path $PWD 'reclaim-summary.md'),
    [string]$SmtpServer = '',
    [string]$SmtpPort = '25',
    [string]$SmtpUseSsl = 'true',
    [string]$SmtpUserName = '',
    [string]$SmtpPassword = ''
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AvdReclaim.Common.ps1')

$Mode = ConvertFrom-AdoMacro $Mode
if (-not $Mode) { $Mode = 'Report' }
$script:AvdReadOnly = $Mode -eq 'Report' -or [bool]$WhatIfPreference
$MailMode = ConvertFrom-AdoMacro $MailMode
if (-not $MailMode) { $MailMode = 'Graph' }
$SenderMailbox = ConvertFrom-AdoMacro $SenderMailbox
$EucMailbox = ConvertFrom-AdoMacro $EucMailbox

function Read-Result([string]$Path) {
    if (-not $Path -or -not (Test-Path -LiteralPath $Path)) { return @() }
    return @((Get-Content -LiteralPath $Path -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20).results)
}
$plan = Get-Content -LiteralPath $PlanPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20
$notices = Read-Result $NoticeResultPath
$decoms = Read-Result $DecomResultPath
$threshold = [int]$plan.settings.camperThreshold

# Campers: lifetime flag count at or over the threshold, counting today's flag.
$flaggedToday = @($notices | Where-Object { $_.action -eq 'Flag' -and $_.outcome -eq 'Done' } | ForEach-Object vmName)
$campers = @($plan.hosts | Where-Object { $_.Action -ne 'Skip' } | ForEach-Object {
    $count = [int]$_.TagCount + $(if ($flaggedToday -contains $_.VmName) { 1 } else { 0 })
    if ($count -ge $threshold) { [pscustomobject]@{ VmName = $_.VmName; AssignedUser = $_.AssignedUser; Flags = $count; Action = $_.Action } }
} | Sort-Object Flags -Descending)

$actionCounts = $plan.hosts | Group-Object Action | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" }
$rows = @(@($notices) + @($decoms) | Where-Object { $_ })
$failures = @($rows | Where-Object outcome -EQ 'Failed')

function ConvertTo-MdCell([string]$Text) { return ($Text -replace '\|', '\|' -replace '[\r\n]+', ' ') }
$md = [System.Text.StringBuilder]::new()
$simulated = [bool]($plan.PSObject.Properties['simulatedDate'] -and $plan.simulatedDate)
$dateLabel = if ($simulated) { "$($plan.asOfDate) SIMULATED" } else { [string]$plan.asOfDate }
[void]$md.AppendLine("## Idle reclaim: $Workload, $dateLabel ($Mode mode)")
if ($simulated) {
    [void]$md.AppendLine()
    [void]$md.AppendLine('**This run used a simulated date (lab rehearsal, AVD_RECLAIM_ALLOW_DATE_OVERRIDE=true).**')
}
[void]$md.AppendLine()
[void]$md.AppendLine("VMs evaluated: $(@($plan.hosts).Count). Decisions: $($actionCounts -join ', '). Orphan session hosts (no VM): $(@($plan.orphanSessionHosts).Count).")
[void]$md.AppendLine()
if ($rows.Count -gt 0) {
    [void]$md.AppendLine('| Host | Action | Outcome | Detail |')
    [void]$md.AppendLine('|---|---|---|---|')
    foreach ($row in $rows) {
        $action = if ($row.PSObject.Properties['action']) { $row.action } else { 'Decommission' }
        [void]$md.AppendLine("| $($row.vmName) | $action | $($row.outcome) | $(ConvertTo-MdCell $row.detail) |")
    }
    [void]$md.AppendLine()
}
if ($campers.Count -gt 0) {
    [void]$md.AppendLine("### Flagged $threshold or more times")
    [void]$md.AppendLine('| Host | User | Times flagged | Today |')
    [void]$md.AppendLine('|---|---|---|---|')
    foreach ($camper in $campers) { [void]$md.AppendLine("| $($camper.VmName) | $($camper.AssignedUser) | $($camper.Flags) | $($camper.Action) |") }
    [void]$md.AppendLine()
}
$reviews = @($plan.hosts | Where-Object { $_.PSObject.Properties['Review'] -and $_.Review })
if ($reviews.Count -gt 0) {
    [void]$md.AppendLine('### Check by hand')
    [void]$md.AppendLine('These desktops are left alone until somebody looks at them.')
    [void]$md.AppendLine()
    [void]$md.AppendLine('| Host | Why |')
    [void]$md.AppendLine('|---|---|')
    foreach ($item in $reviews) { [void]$md.AppendLine("| $($item.VmName) | $(ConvertTo-MdCell $item.Reason) |") }
    [void]$md.AppendLine()
}
foreach ($orphan in @($plan.orphanSessionHosts)) {
    [void]$md.AppendLine("- Session host $($orphan.sessionHost) ($($orphan.assignedUser)) has no VM in the workload resource group; check it by hand.")
}
$parent = Split-Path -Parent $SummaryPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force -WhatIf:$false -Confirm:$false | Out-Null }
$md.ToString() | Set-Content -LiteralPath $SummaryPath -Encoding utf8 -WhatIf:$false -Confirm:$false
if ($env:TF_BUILD) { Write-Output "##vso[task.uploadsummary]$SummaryPath" }
Write-Output $md.ToString()

$changed = @($rows | Where-Object { $_.outcome -in 'Done', 'Failed' })
if ($Mode -eq 'Report' -or $changed.Count -eq 0) {
    Write-Output 'No digest email: Report mode or nothing changed today.'
    return
}
if (-not $EucMailbox -or -not $SenderMailbox) {
    Write-Output 'No digest email: the EUC mailbox or sender is not configured.'
    return
}

$encode = { param($text) [System.Net.WebUtility]::HtmlEncode([string]$text) }
$html = [System.Text.StringBuilder]::new()
[void]$html.Append('<!doctype html><html><body style="font-family: Segoe UI, Arial, sans-serif; font-size: 14px;">')
[void]$html.Append("<p>Idle reclaim for workload <strong>$(& $encode $Workload)</strong> on $(& $encode $plan.asOfDate). Failures: $($failures.Count).</p>")
[void]$html.Append('<table border="1" cellpadding="4" style="border-collapse: collapse;"><tr><th>Host</th><th>Action</th><th>Outcome</th><th>Detail</th></tr>')
foreach ($row in $changed) {
    $action = if ($row.PSObject.Properties['action']) { $row.action } else { 'Decommission' }
    [void]$html.Append("<tr><td>$(& $encode $row.vmName)</td><td>$(& $encode $action)</td><td>$(& $encode $row.outcome)</td><td>$(& $encode $row.detail)</td></tr>")
}
[void]$html.Append('</table>')
if ($campers.Count -gt 0) {
    [void]$html.Append("<p>Desktops flagged $threshold or more times:</p><ul>")
    foreach ($camper in $campers) { [void]$html.Append("<li>$(& $encode $camper.VmName), $(& $encode $camper.AssignedUser): $($camper.Flags) times</li>") }
    [void]$html.Append('</ul>')
}
[void]$html.Append('</body></html>')

$mailArguments = @{
    Mode = $MailMode; From = $SenderMailbox; To = @($EucMailbox)
    Subject = "AVD idle reclaim: $Workload, $dateLabel ($($changed.Count) change(s), $($failures.Count) failure(s))"
    HtmlBody = $html.ToString()
}
if ($MailMode -eq 'Smtp') {
    $mailArguments.SmtpServer = ConvertFrom-AdoMacro $SmtpServer
    $mailArguments.SmtpPort = if ((ConvertFrom-AdoMacro $SmtpPort) -match '^\d+$') { [int](ConvertFrom-AdoMacro $SmtpPort) } else { 25 }
    $mailArguments.SmtpUseSsl = (ConvertFrom-AdoMacro $SmtpUseSsl) -ine 'false'
    $mailArguments.SmtpUserName = ConvertFrom-AdoMacro $SmtpUserName
    $mailArguments.SmtpPassword = ConvertFrom-AdoMacro $SmtpPassword
}
if (-not $PSCmdlet.ShouldProcess($EucMailbox, 'Send the reclaim digest')) {
    Write-Output "Would send the reclaim digest to $EucMailbox. Nothing was sent."
    return
}
try {
    Send-AvdReclaimMail @mailArguments -Confirm:$false
    Write-Output "Sent the reclaim digest to $EucMailbox."
}
catch {
    # The digest is informational; the summary above already holds the facts.
    Write-Warning "The reclaim digest could not be sent: $($_.Exception.Message)"
}
