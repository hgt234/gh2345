#Requires -Version 7.2

<#
.SYNOPSIS
    Applies the reclaim plan's tag changes and sends the idle-desktop notices.

.DESCRIPTION
    Acts on the plan written by Get-AvdReclaimPlan.ps1:
      Clear         removes the flag tags and records ReclaimLastClearedOn.
                    ReclaimTagCount is kept: it is the lifetime count that
                    shows who signs in only to reset the timer.
      Flag          writes ReclaimTaggedOn and the incremented
                    ReclaimTagCount first, so the count survives a failed
                    send, then emails the user and manager, then writes
                    ReclaimNotifiedOn and ReclaimExpireOn.
      RetryNotify   sends the notice for a host flagged earlier whose email
                    failed, then writes ReclaimNotifiedOn and ReclaimExpireOn.
    A host is never decommissioned without ReclaimNotifiedOn, and that tag is
    only written after the send succeeded, so a failed email delays the
    decommission instead of skipping the warning. ReclaimExpireOn is counted
    from the send date, so the full notice period always applies.

    An expired exemption's tags are removed whatever the action is.

    Recipients come from one Graph $batch lookup per 20 users, made only for
    hosts that get an email:
      - active user: To the user, Cc their manager
      - user disabled or deleted: To the manager, or the EUC mailbox when
        there is no manager, Cc the EUC mailbox
      - no assigned user: To the EUC mailbox
      - escalation (ReclaimTagCount reached the threshold): the escalation
        template, with the EUC mailbox on Cc
    A failed lookup (other than "not found") fails that host's notice rather
    than guessing the recipients.

    Mode Report changes nothing and only lists what would happen. Modes Notify
    and Enforce both apply this step; only Enforce lets the decommission step
    delete anything.

    New flags are capped per run (MaxNewFlagsPerRun), longest-idle first. The
    rest are reported as Deferred and picked up by the next run, which keeps
    the first run on a large estate within mailbox sending limits.

.PARAMETER PlanPath
    Plan JSON from Get-AvdReclaimPlan.ps1.

.PARAMETER ResultPath
    Where to write this step's results JSON.

.PARAMETER Mode
    Report, Notify, or Enforce. An undefined variable means Report.

.PARAMETER MailMode
    Graph (default) or Smtp.

.PARAMETER SenderMailbox
    Mailbox the notices are sent from. Graph mode: the pipeline identity
    must be allowed to send as this mailbox.

.PARAMETER EucMailbox
    EUC or service desk mailbox. Receives escalations, notices for
    unassigned hosts and leavers, and (with BccEuc) a copy of every notice.

.PARAMETER BccEuc
    'true' to blind-copy the EUC mailbox on every notice.

.PARAMETER SupportText
    One plain-text sentence telling users how to get help. HTML-encoded.

.PARAMETER MaxNewFlagsPerRun
    Most new flags per run. Default 50.

.PARAMETER TemplateDirectory
    Folder holding reclaim-notice.html and reclaim-escalation.html.

.EXAMPLE
    ./Invoke-AvdReclaimNotice.ps1 -PlanPath ./reclaim-plan.json -Mode Notify -SenderMailbox avd-notices@contoso.com -EucMailbox euc@contoso.com -SupportText 'Contact the service desk for help.' -WhatIf

.NOTES
    user: sendMail https://learn.microsoft.com/graph/api/user-sendmail
    Get user, $expand=manager: https://learn.microsoft.com/graph/api/user-get
    JSON batching: https://learn.microsoft.com/graph/json-batching
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'SmtpPassword', Justification = 'The value arrives from Key Vault through a protected pipeline variable; a SecureString parameter adds no protection in a non-interactive step.')]
param(
    [Parameter(Mandatory)][string]$PlanPath,
    [string]$ResultPath = (Join-Path $PWD 'reclaim-notice.json'),
    [string]$Mode = 'Report',
    [string]$MailMode = 'Graph',
    [string]$SenderMailbox = '',
    [string]$EucMailbox = '',
    [string]$BccEuc = 'false',
    [string]$SupportText = '',
    [string]$MaxNewFlagsPerRun = '50',
    [string]$TemplateDirectory = (Join-Path (Split-Path -Parent $PSScriptRoot) 'templates'),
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
if ($Mode -inotin @('Report', 'Notify', 'Enforce')) { throw "Mode '$Mode' is not valid. Use Report, Notify, or Enforce." }
$script:AvdReadOnly = $Mode -eq 'Report' -or [bool]$WhatIfPreference
$MailMode = ConvertFrom-AdoMacro $MailMode
if (-not $MailMode) { $MailMode = 'Graph' }
if ($MailMode -inotin @('Graph', 'Smtp')) { throw "MailMode '$MailMode' is not valid. Use Graph or Smtp." }
$SenderMailbox = ConvertFrom-AdoMacro $SenderMailbox
$EucMailbox = ConvertFrom-AdoMacro $EucMailbox
$SupportText = ConvertFrom-AdoMacro $SupportText
$bccEucEnabled = (ConvertFrom-AdoMacro $BccEuc) -ieq 'true'
$maxNew = 50
$capText = ConvertFrom-AdoMacro $MaxNewFlagsPerRun
if ($capText -and (-not [int]::TryParse($capText, [ref]$maxNew) -or $maxNew -lt 0 -or $maxNew -gt 5000)) {
    throw "MaxNewFlagsPerRun '$capText' must be a whole number from 0 to 5000."
}
$smtpSettings = @{
    SmtpServer = ConvertFrom-AdoMacro $SmtpServer
    SmtpPort = if ((ConvertFrom-AdoMacro $SmtpPort) -match '^\d+$') { [int](ConvertFrom-AdoMacro $SmtpPort) } else { 25 }
    SmtpUseSsl = (ConvertFrom-AdoMacro $SmtpUseSsl) -ine 'false'
    SmtpUserName = ConvertFrom-AdoMacro $SmtpUserName
    SmtpPassword = ConvertFrom-AdoMacro $SmtpPassword
}

$plan = Get-Content -LiteralPath $PlanPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20
$today = ConvertTo-AvdReclaimDate -Value ([string]$plan.asOfDate)
if (-not $today) { throw "Plan '$PlanPath' has no valid asOfDate." }
$noticeDays = [int]$plan.settings.noticeDays
$camperThreshold = [int]$plan.settings.camperThreshold
$todayText = Format-AvdReclaimDate -Date $today
$expireText = Format-AvdReclaimDate -Date $today.AddDays($noticeDays)
$tag = $script:AvdReclaimTag
$hosts = @($plan.hosts)

$results = [System.Collections.Generic.List[object]]::new()
function Add-Result {
    param($Decision, [string]$Outcome, [string]$Detail, [string[]]$To = @(), [string[]]$Cc = @(), [bool]$Escalated = $false)
    $results.Add([pscustomobject]@{
        vmName = $Decision.VmName
        action = $Decision.Action
        outcome = $Outcome
        detail = $Detail
        to = @($To)
        cc = @($Cc)
        escalated = $Escalated
        tagCount = $Decision.TagCount
    })
    Write-Output ("  {0,-12} {1,-12} {2,-16} {3}" -f $Decision.Action, $Outcome, $Decision.VmName, $Detail)
}

function Test-ExemptionChanged {
    # True when the exemption on the VM is no longer the one the plan saw: a
    # technician can set or renew one while this run is under way, and that
    # must win.
    param([Parameter(Mandatory)]$Decision)
    $live = Invoke-AvdRest -Method GET -Uri "$script:AvdArmUrl$($Decision.VmId)/providers/Microsoft.Resources/tags/default?api-version=2021-04-01" -Resource Arm
    $holder = [pscustomobject]@{ tags = Get-ObjectProperty -InputObject $live -Path 'properties.tags' }
    return (Get-TagValue -Resource $holder -Name $tag.ExemptUntil) -ne [string]$Decision.ExemptUntil
}

$flags = @($hosts | Where-Object Action -EQ 'Flag' | Sort-Object -Property @{ Expression = { [int]$_.IdleDays }; Descending = $true }, VmName)
$mailQueue = @(@($hosts | Where-Object Action -EQ 'RetryNotify') + @($flags | Select-Object -First $maxNew))
$deferred = @($flags | Select-Object -Skip $maxNew)
Write-Output "Mode $Mode. Clear: $(@($hosts | Where-Object Action -EQ 'Clear').Count); notices: $($mailQueue.Count); deferred by the cap of ${maxNew}: $($deferred.Count)."

if ($Mode -eq 'Report') {
    foreach ($decision in $hosts | Where-Object { $_.Action -in 'Clear', 'Flag', 'RetryNotify' -or $_.ClearExemption }) {
        $outcome = if ($deferred -contains $decision) { 'Deferred' } else { 'WouldDo' }
        Add-Result -Decision $decision -Outcome $outcome -Detail "Report mode: $($decision.Reason)"
    }
}
else {
    if ($mailQueue.Count -gt 0) {
        if (-not $SenderMailbox) { throw 'No sender mailbox is configured (AVD_RECLAIM_SENDER), so no notice can be sent.' }
        foreach ($name in 'reclaim-notice.html', 'reclaim-escalation.html') {
            if (-not (Test-Path -LiteralPath (Join-Path $TemplateDirectory $name))) { throw "Template '$name' was not found in '$TemplateDirectory'." }
        }
    }

    # Exemptions set or renewed since the plan, by VM name.
    $newlyExempt = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)

    foreach ($decision in $hosts | Where-Object ClearExemption) {
        try {
            if (Test-ExemptionChanged -Decision $decision) {
                [void]$newlyExempt.Add($decision.VmName)
                Add-Result -Decision $decision -Outcome 'Skipped' -Detail 'The exemption was changed after the plan was made, so it stays.'
                continue
            }
            if ($PSCmdlet.ShouldProcess($decision.VmName, 'Remove the expired reclaim exemption')) {
                Set-AvdResourceTag -ResourceId $decision.VmId -Operation Delete -Tags @{ $tag.ExemptUntil = ''; $tag.ExemptReason = '' } -Confirm:$false
                Add-Result -Decision $decision -Outcome 'Done' -Detail 'Removed the expired exemption.'
            }
            else { Add-Result -Decision $decision -Outcome 'WouldDo' -Detail 'Would remove the expired exemption.' }
        }
        catch { Add-Result -Decision $decision -Outcome 'Failed' -Detail "Exemption removal failed: $($_.Exception.Message)" }
    }

    foreach ($decision in $hosts | Where-Object Action -EQ 'Clear') {
        try {
            if ($PSCmdlet.ShouldProcess($decision.VmName, 'Clear the reclaim flag')) {
                Set-AvdResourceTag -ResourceId $decision.VmId -Operation Delete -Tags $script:AvdReclaimFlagTag -Confirm:$false
                Set-AvdResourceTag -ResourceId $decision.VmId -Operation Merge -Tags @{ $tag.LastClearedOn = $todayText } -Confirm:$false
                Add-Result -Decision $decision -Outcome 'Done' -Detail "Flag cleared ($($decision.Reason)) Lifetime flags: $($decision.TagCount)."
            }
            else { Add-Result -Decision $decision -Outcome 'WouldDo' -Detail "Would clear the flag: $($decision.Reason)" }
        }
        catch { Add-Result -Decision $decision -Outcome 'Failed' -Detail "Clear failed: $($_.Exception.Message)" }
    }

    # One Graph lookup per distinct user, batched, and only for hosts that
    # get an email. The manager comes back in the same call.
    $users = @{}
    $upns = @($mailQueue | ForEach-Object { [string]$_.AssignedUser } | Where-Object { $_ } | Sort-Object -Unique)
    if ($upns.Count -gt 0) {
        $requests = for ($index = 0; $index -lt $upns.Count; $index++) {
            $encoded = [Uri]::EscapeDataString($upns[$index])
            @{ id = [string]$index; method = 'GET'; url = "/users/${encoded}?`$select=id,displayName,givenName,mail,userPrincipalName,accountEnabled&`$expand=manager(`$select=displayName,mail,userPrincipalName)" }
        }
        $answers = Invoke-GraphBatch -Request @($requests)
        for ($index = 0; $index -lt $upns.Count; $index++) {
            $users[$upns[$index]] = $answers[[string]$index]
        }
    }

    foreach ($decision in $deferred) {
        Add-Result -Decision $decision -Outcome 'Deferred' -Detail "Over the cap of $maxNew new flags; the next run picks it up."
    }

    foreach ($decision in $mailQueue) {
        $isFlag = $decision.Action -eq 'Flag'
        $flagCount = if ($isFlag) { [int]$decision.TagCount + 1 } else { [int]$decision.TagCount }
        $escalate = $flagCount -ge $camperThreshold
        try {
            if ($newlyExempt.Contains($decision.VmName)) { continue }
            # Once the expired exemption is removed above, none is expected.
            if (-not $decision.ClearExemption -and (Test-ExemptionChanged -Decision $decision)) {
                Add-Result -Decision $decision -Outcome 'Skipped' -Detail 'The desktop was exempted after the plan was made.'
                continue
            }
            # Work out the recipients before writing anything.
            $upn = [string]$decision.AssignedUser
            $user = $null
            $manager = $null
            if ($upn) {
                $answer = $users[$upn]
                if (-not $answer) { throw "No Graph answer for '$upn'." }
                if ($answer.status -eq 200) {
                    $user = $answer.body
                    $manager = Get-ObjectProperty -InputObject $user -Path 'manager'
                }
                elseif ($answer.status -ne 404) {
                    throw "Graph lookup of '$upn' returned HTTP $($answer.status): $(Get-AvdHttpErrorText -Body $answer.body)"
                }
            }
            $managerMail = [string](Get-ObjectProperty -InputObject $manager -Path 'mail')
            if (-not $managerMail) { $managerMail = [string](Get-ObjectProperty -InputObject $manager -Path 'userPrincipalName') }
            $userActive = $user -and (Get-ObjectProperty -InputObject $user -Path 'accountEnabled') -eq $true
            $to = @(); $cc = @(); $bcc = @()
            if ($userActive) {
                $userMail = [string](Get-ObjectProperty -InputObject $user -Path 'mail')
                if (-not $userMail) { $userMail = [string](Get-ObjectProperty -InputObject $user -Path 'userPrincipalName') }
                $to = @($userMail)
                if ($managerMail) { $cc += $managerMail }
                $greeting = [string](Get-ObjectProperty -InputObject $user -Path 'givenName')
                if (-not $greeting) { $greeting = [string](Get-ObjectProperty -InputObject $user -Path 'displayName') }
            }
            elseif ($upn -and $managerMail) {
                $to = @($managerMail)
                if ($EucMailbox) { $cc += $EucMailbox }
                $greeting = [string](Get-ObjectProperty -InputObject $manager -Path 'displayName')
            }
            else {
                if ($EucMailbox) { $to = @($EucMailbox) }
                $greeting = 'team'
            }
            if (-not $greeting) { $greeting = 'there' }
            if ($escalate -and $EucMailbox) { $cc += $EucMailbox }
            if ($bccEucEnabled -and $EucMailbox) { $bcc += $EucMailbox }
            # The send de-duplicates too; this keeps the results record honest
            # when, for example, the manager is also the EUC mailbox.
            $cc = @($cc | Where-Object { $_ -and $_ -notin $to } | Sort-Object -Unique)
            if ($to.Count -eq 0) {
                throw "No recipient: '$(if ($upn) { $upn } else { 'no assigned user' })' cannot receive mail and no EUC mailbox is configured."
            }
            $displayName = if ($user) { [string](Get-ObjectProperty -InputObject $user -Path 'displayName') } else { '' }
            if (-not $displayName) { $displayName = if ($upn) { $upn } else { 'nobody (unassigned)' } }
            $lastUsed = ConvertTo-AvdUtcDateTime -Value $decision.LastActivityUtc
            $values = @{
                GreetingName = $greeting
                UserDisplayName = $displayName
                HostName = $decision.VmName
                LastUsed = if ($lastUsed) { $lastUsed.ToString('d MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture) } else { 'an unknown date' }
                IdleDays = [string]$decision.IdleDays
                DecomDate = $today.AddDays($noticeDays).ToString('d MMMM yyyy', [Globalization.CultureInfo]::InvariantCulture)
                SupportText = $SupportText
                TagCount = [string]$flagCount
                NoticeDays = [string]$noticeDays
            }
            $template = Join-Path $TemplateDirectory $(if ($escalate) { 'reclaim-escalation.html' } else { 'reclaim-notice.html' })
            $html = Format-AvdReclaimMail -TemplatePath $template -Values $values
            $subject = Get-AvdMailSubject -Html $html

            if (-not $PSCmdlet.ShouldProcess($decision.VmName, "$($decision.Action): tag and email $($to -join '; ')")) {
                Add-Result -Decision $decision -Outcome 'WouldDo' -Detail "Would email '$subject'." -To $to -Cc $cc -Escalated $escalate
                continue
            }
            if ($isFlag) {
                # Written before the send so the lifetime count is durable.
                Set-AvdResourceTag -ResourceId $decision.VmId -Operation Merge -Tags @{ $tag.TaggedOn = $todayText; $tag.TagCount = [string]$flagCount } -Confirm:$false
            }
            $mailArguments = @{
                Mode = $MailMode; From = $SenderMailbox; To = $to; Cc = $cc; Bcc = $bcc
                Subject = $subject; HtmlBody = $html
            }
            if ($MailMode -eq 'Smtp') {
                $mailArguments.SmtpServer = $smtpSettings.SmtpServer
                $mailArguments.SmtpPort = $smtpSettings.SmtpPort
                $mailArguments.SmtpUseSsl = $smtpSettings.SmtpUseSsl
                $mailArguments.SmtpUserName = $smtpSettings.SmtpUserName
                $mailArguments.SmtpPassword = $smtpSettings.SmtpPassword
            }
            Send-AvdReclaimMail @mailArguments -Confirm:$false
            Set-AvdResourceTag -ResourceId $decision.VmId -Operation Merge -Tags @{ $tag.NotifiedOn = $todayText; $tag.ExpireOn = $expireText; $tag.NotifiedUser = $(if ($upn) { $upn } else { 'none' }) } -Confirm:$false
            $note = if ($escalate) { "Escalated (flag $flagCount). " } else { '' }
            Add-Result -Decision $decision -Outcome 'Done' -Detail "${note}Notified; decommission after $expireText." -To $to -Cc $cc -Escalated $escalate
        }
        catch {
            Add-Result -Decision $decision -Outcome 'Failed' -Detail "Notice failed; no ReclaimNotifiedOn written, so it is retried next run: $($_.Exception.Message)" -Escalated $escalate
        }
    }
}

$parent = Split-Path -Parent $ResultPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force -WhatIf:$false -Confirm:$false | Out-Null }
[ordered]@{ mode = $Mode; asOfDate = $todayText; results = @($results) } | ConvertTo-Json -Depth 10 |
    Set-Content -LiteralPath $ResultPath -Encoding utf8 -WhatIf:$false -Confirm:$false

$failed = @($results | Where-Object outcome -EQ 'Failed')
if ($failed.Count -gt 0) {
    Write-Warning "$($failed.Count) reclaim notice action(s) failed; see the results file."
    if ($env:TF_BUILD) { Write-Output '##vso[task.complete result=SucceededWithIssues;]Some reclaim notices failed.' }
}
