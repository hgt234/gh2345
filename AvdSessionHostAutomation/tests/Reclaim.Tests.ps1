#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0'; MaximumVersion = '5.99.99' }

# Pester runs a mock's body in the scope of the script under test, where
# $script: refers to that script, so the fake ARM/Graph state the mocks share
# with the tests must be global. Every such variable is prefixed Reclaim and
# removed in the AfterAll block at the end of this file.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = 'Mock bodies run in the scope of the script under test; see the comment above.')]
param()

# Offline tests for the idle reclaim pipeline. Every HTTP call goes through
# Invoke-AvdHttp, which is mocked here by a small fake of ARM and Graph that
# records each call, so a test can assert both the outcome and exactly which
# calls were (or were not) made.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:scriptsRoot = Join-Path $script:repoRoot 'scripts'
    $script:commonPath = Join-Path $script:scriptsRoot 'AvdReclaim.Common.ps1'
    $script:planScript = Join-Path $script:scriptsRoot 'Get-AvdReclaimPlan.ps1'
    $script:noticeScript = Join-Path $script:scriptsRoot 'Invoke-AvdReclaimNotice.ps1'
    $script:decomScript = Join-Path $script:scriptsRoot 'Remove-AvdReclaimedSessionHost.ps1'
    $script:exemptScript = Join-Path $script:scriptsRoot 'Set-AvdReclaimExemption.ps1'
    $script:reportScript = Join-Path $script:scriptsRoot 'Send-AvdReclaimReport.ps1'
    $script:templates = Join-Path $script:repoRoot 'templates'
    . $script:commonPath

    $script:sub = '11111111-1111-1111-1111-111111111111'
    $script:rg = "/subscriptions/$script:sub/resourceGroups/rg-hosts"
    $script:poolId = "/subscriptions/$script:sub/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/vdpool-test"

    function ConvertTo-TestObject($Value) { return ($Value | ConvertTo-Json -Depth 30 | ConvertFrom-Json -Depth 30) }

    function Get-TestVm {
        param([string]$Name = 'AVD001', [hashtable]$Tags = @{}, [string]$Created = '2026-01-01T00:00:00Z', [string]$PowerState = 'PowerState/deallocated', [string]$DiskDeleteOption = 'Delete')
        $allTags = @{ ManagedBy = 'AvdProduction'; RITM = "RITM$($Name.Substring(3))"; RequestedFor = 'user1@example.test' }
        foreach ($key in $Tags.Keys) { if ($null -eq $Tags[$key]) { $allTags.Remove($key) } else { $allTags[$key] = $Tags[$key] } }
        ConvertTo-TestObject @{
            name = $Name
            id = "$script:rg/providers/Microsoft.Compute/virtualMachines/$Name"
            tags = $allTags
            properties = @{
                timeCreated = $Created
                storageProfile = @{ osDisk = @{ deleteOption = $DiskDeleteOption; managedDisk = @{ id = "$script:rg/providers/Microsoft.Compute/disks/$($Name.ToLower())-osdisk" } } }
                networkProfile = @{ networkInterfaces = @(@{ id = "$script:rg/providers/Microsoft.Network/networkInterfaces/$($Name.ToLower())-nic"; properties = @{ deleteOption = 'Delete' } }) }
                instanceView = @{ statuses = @(@{ code = 'ProvisioningState/succeeded' }, @{ code = $PowerState }) }
            }
        }
    }

    function Get-TestSessionHost {
        param([string]$Name = 'AVD001', [string]$HeartBeat = '2026-11-19T08:00:00Z', [int]$Sessions = 0, [string]$User = 'user1@example.test')
        ConvertTo-TestObject @{
            name = "vdpool-test/$Name.example.test"
            id = "$script:poolId/sessionHosts/$Name.example.test"
            properties = @{
                lastHeartBeat = $HeartBeat
                sessions = $Sessions
                assignedUser = $User
                resourceId = "$script:rg/providers/Microsoft.Compute/virtualMachines/$Name"
            }
        }
    }

    # --- Fake HTTP -------------------------------------------------------------
    function Initialize-World {
        $global:Reclaimcalls = [System.Collections.Generic.List[object]]::new()
        $global:Reclaimroutes = [System.Collections.Generic.List[object]]::new()
    }
    function Add-Route {
        # Pattern is a regex matched against the full URI. Respond, when
        # given, is called with (Method, Uri, JsonBody) and returns
        # @{ Status; Body } so routes can keep state.
        param([string]$Method, [string]$Pattern, $Body = $null, [int]$Status = 200, [scriptblock]$Respond)
        $global:Reclaimroutes.Add([pscustomobject]@{ Method = $Method; Pattern = $Pattern; Body = $Body; Status = $Status; Respond = $Respond })
    }
    function Get-Call([string]$Method, [string]$Pattern = '.') {
        return @($global:Reclaimcalls | Where-Object { $_.Method -eq $Method -and $_.Uri -match $Pattern })
    }
    function Get-MutatingCall {
        # The Graph $batch POST is a read (user lookups), not a change.
        return @($global:Reclaimcalls | Where-Object { $_.Method -ne 'GET' -and $_.Uri -notmatch '/\$batch$' })
    }
    Initialize-World

    Mock Invoke-AvdHttp {
        $global:Reclaimcalls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $JsonBody })
        foreach ($route in $global:Reclaimroutes) {
            if ($route.Method -ne $Method -or $Uri -notmatch $route.Pattern) { continue }
            if ($route.Respond) {
                $answer = & $route.Respond $Method $Uri $JsonBody
                return [pscustomobject]@{ StatusCode = [int]$answer.Status; Headers = @{}; Body = $answer['Body'] }
            }
            return [pscustomobject]@{ StatusCode = $route.Status; Headers = @{}; Body = $route.Body }
        }
        throw "Unexpected HTTP call in test: $Method $Uri"
    }
    Mock Get-AvdAccessToken { 'test-token' }
    Mock Start-Sleep { }
}

Describe 'Get-AvdReclaimDecision' {
    BeforeAll {
        $script:today = [datetime]'2026-11-20'
        $script:due = @{ ReclaimTaggedOn = '2026-11-01'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-08' }
        function Get-Decision($Vm, $SessionHost) {
            Get-AvdReclaimDecision -Vm $Vm -SessionHost $SessionHost -Today $script:today -IdleDays 30 -NoticeDays 7 -CamperThreshold 3
        }
    }

    It 'skips a VM this automation did not build' {
        $result = Get-Decision (Get-TestVm -Tags @{ ManagedBy = $null }) (Get-TestSessionHost)
        $result.Action | Should -Be 'Skip'
    }

    It 'does nothing for a desktop used recently' {
        (Get-Decision (Get-TestVm) (Get-TestSessionHost -HeartBeat '2026-11-10T00:00:00Z')).Action | Should -Be 'None'
    }

    It 'flags at exactly IdleDays and not one day before' {
        (Get-Decision (Get-TestVm) (Get-TestSessionHost -HeartBeat '2026-10-21T23:59:00Z')).Action | Should -Be 'Flag'
        (Get-Decision (Get-TestVm) (Get-TestSessionHost -HeartBeat '2026-10-22T00:00:00Z')).Action | Should -Be 'None'
    }

    It 'treats a live session as activity today' {
        (Get-Decision (Get-TestVm) (Get-TestSessionHost -HeartBeat '2026-01-01T00:00:00Z' -Sessions 1)).Action | Should -Be 'None'
    }

    It 'leaves a host with <Name> heartbeat for a person, flagged or not' -TestCases @(
        @{ Name = 'no'; Value = $null }, @{ Name = 'an unreadable'; Value = 'n/a' }, @{ Name = 'a zero'; Value = '0001-01-01T00:00:00Z' }
    ) {
        $sessionHost = Get-TestSessionHost
        $sessionHost.properties.lastHeartBeat = $Value
        foreach ($tags in @{}, $script:due) {
            $result = Get-Decision (Get-TestVm -Tags $tags) $sessionHost
            $result.Action | Should -Be 'Skip'
            $result.Review | Should -BeTrue
        }
    }

    It 'counts a rebuilt VM as new, whatever its old registration says' {
        (Get-Decision (Get-TestVm -Created '2026-11-19T00:00:00Z') (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'None'
    }

    It 'escalates when this flag reaches the camper threshold' {
        (Get-Decision (Get-TestVm -Tags @{ ReclaimTagCount = '1' }) (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Escalate | Should -BeFalse
        (Get-Decision (Get-TestVm -Tags @{ ReclaimTagCount = '2' }) (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Escalate | Should -BeTrue
    }

    It 'skips an exempt host, including on the last exempt day' {
        $result = Get-Decision (Get-TestVm -Tags @{ ReclaimExemptUntil = '2026-11-20' }) (Get-TestSessionHost -HeartBeat '2026-01-01T00:00:00Z')
        $result.Action | Should -Be 'Skip'
        $result.ClearExemption | Should -BeFalse
    }

    It 'marks an expired exemption for removal and evaluates the host normally' {
        $result = Get-Decision (Get-TestVm -Tags @{ ReclaimExemptUntil = '2026-11-19' }) (Get-TestSessionHost -HeartBeat '2026-01-01T00:00:00Z')
        $result.ClearExemption | Should -BeTrue
        $result.Action | Should -Be 'Flag'
    }

    It 'keeps protecting a desktop whose exemption date cannot be read' {
        foreach ($tags in @{}, $script:due) {
            $all = $tags.Clone(); $all.ReclaimExemptUntil = '31/12/2027'
            $result = Get-Decision (Get-TestVm -Tags $all) (Get-TestSessionHost -HeartBeat '2026-01-01T00:00:00Z')
            $result.Action | Should -Be 'Skip'
            $result.Review | Should -BeTrue
            $result.ClearExemption | Should -BeFalse
        }
    }

    It 'starts over with a new notice when an exemption ends on a flagged desktop' {
        $all = $script:due.Clone(); $all.ReclaimExemptUntil = '2026-11-19'
        (Get-Decision (Get-TestVm -Tags $all) (Get-TestSessionHost -HeartBeat '2026-01-01T00:00:00Z')).Action | Should -Be 'Clear'
    }

    It 'does not accept a notice from before the flag' {
        $tags = @{ ReclaimTaggedOn = '2026-11-19'; ReclaimNotifiedOn = '2026-10-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-10-08' }
        (Get-Decision (Get-TestVm -Tags $tags) (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'RetryNotify'
    }

    It 'sends a new notice when the desktop has another user than the one notified' {
        (Get-Decision (Get-TestVm -Tags $script:due) (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z' -User 'user2@example.test')).Action | Should -Be 'RetryNotify'
        $tags = $script:due.Clone(); $tags.Remove('ReclaimNotifiedUser')
        (Get-Decision (Get-TestVm -Tags $tags) (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'RetryNotify'
    }

    It 'clears a flag dated in the future' {
        $tags = $script:due.Clone(); $tags.ReclaimTaggedOn = '2027-11-01'; $tags.ReclaimNotifiedOn = '2026-11-01'
        (Get-Decision (Get-TestVm -Tags $tags) (Get-TestSessionHost -HeartBeat '2026-11-19T00:00:00Z')).Action | Should -Be 'Clear'
    }

    It 'never decommissions a desktop used within the idle period, whatever its tags say' {
        (Get-Decision (Get-TestVm -Tags $script:due) (Get-TestSessionHost -HeartBeat '2026-10-30T00:00:00Z')).Action | Should -Be 'Clear'
    }

    It 'leaves a VM with two registrations for a person' {
        $result = Get-AvdReclaimDecision -Vm (Get-TestVm -Tags $script:due) -SessionHost (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z') -RegistrationCount 2 -Today $script:today -IdleDays 30 -NoticeDays 7 -CamperThreshold 3
        $result.Action | Should -Be 'Skip'
        $result.Review | Should -BeTrue
    }

    It 'keeps tag text from issuing pipeline logging commands' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = "##vso[task.setvariable variable=AVD_RECLAIM_MODE]Enforce`n" }
        (Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Reason | Should -Not -Match '##|\n'
    }

    It 'clears a flag when the host was used on or after the flag date' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-15'; ReclaimNotifiedOn = '2026-11-15'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-22'; ReclaimTagCount = '1' }
        $result = Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-11-15T09:00:00Z')
        $result.Action | Should -Be 'Clear'
        $result.TagCount | Should -Be 1
    }

    It 'retries the notice when the flag has no NotifiedOn' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-15'; ReclaimTagCount = '1' }
        (Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'RetryNotify'
    }

    It 'decommissions only the day after the notice period ends' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-12'; ReclaimNotifiedOn = '2026-11-12'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-19'; ReclaimTagCount = '1' }
        $sessionHost = Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z'
        (Get-AvdReclaimDecision -Vm $vm -SessionHost $sessionHost -Today ([datetime]'2026-11-19') -IdleDays 30 -NoticeDays 7 -CamperThreshold 3).Action | Should -Be 'None'
        (Get-Decision $vm $sessionHost).Action | Should -Be 'Decommission'
    }

    It 'never shortens the notice period when ReclaimExpireOn was edited to an earlier date' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-18'; ReclaimNotifiedOn = '2026-11-18'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-01'; ReclaimTagCount = '1' }
        (Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'None'
    }

    It 'honours a ReclaimExpireOn later than the notice period' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-01'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-25'; ReclaimTagCount = '1' }
        (Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'None'
    }

    It 'fails safe on a corrupt flag date by clearing it' {
        $vm = Get-TestVm -Tags @{ ReclaimTaggedOn = '15/11/2026'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test' }
        (Get-Decision $vm (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z')).Action | Should -Be 'Clear'
    }

    It 'decommissions an unregistered VM only when a decommission had already started on it' {
        (Get-Decision (Get-TestVm) $null).Action | Should -Be 'Skip'
        $result = Get-Decision (Get-TestVm -Tags $script:due) $null
        $result.Action | Should -Be 'Skip'
        $result.Review | Should -BeTrue
        $started = $script:due.Clone(); $started.ReclaimDecomStartedOn = '2026-11-19'
        (Get-Decision (Get-TestVm -Tags $started) $null).Action | Should -Be 'Decommission'
        $started.ReclaimNotifiedOn = '2026-11-18'
        (Get-Decision (Get-TestVm -Tags $started) $null).Action | Should -Be 'Skip'
    }

    It 'falls back to the RequestedFor tag when the host has no assigned user' {
        (Get-Decision (Get-TestVm) (Get-TestSessionHost -User '')).AssignedUser | Should -Be 'user1@example.test'
    }
}

Describe 'Reclaim common helpers' {
    BeforeEach { Initialize-World }

    It 'HTML-encodes every template value and refuses a template with an unfilled placeholder' {
        $template = Join-Path $TestDrive 't.html'
        Set-Content -LiteralPath $template -Value '<title>Hi {{Name}}</title><p>{{Name}} {{Other}}</p>'
        $html = Format-AvdReclaimMail -TemplatePath $template -Values @{ Name = '<b>x&y</b>'; Other = 'ok' }
        $html | Should -Match ([regex]::Escape('&lt;b&gt;x&amp;y&lt;/b&gt;'))
        Get-AvdMailSubject -Html $html | Should -Be 'Hi <b>x&y</b>'
        { Format-AvdReclaimMail -TemplatePath $template -Values @{ Name = 'x' } } | Should -Throw '*Other*'
    }

    It 'fills both shipped templates with the values the notice step supplies' {
        $values = @{ GreetingName = 'A'; UserDisplayName = 'B'; HostName = 'AVD1'; LastUsed = 'C'; IdleDays = '30'; DecomDate = 'D'; SupportText = 'E'; TagCount = '3'; NoticeDays = '7' }
        foreach ($name in 'reclaim-notice.html', 'reclaim-escalation.html') {
            $html = Format-AvdReclaimMail -TemplatePath (Join-Path $script:templates $name) -Values $values
            Get-AvdMailSubject -Html $html | Should -Match 'AVD1'
        }
    }

    # The classic Outlook client renders HTML with Word: no flexbox or grid,
    # no CSS backgrounds or gradients, no external stylesheets or scripts,
    # and links ignore padding, so buttons are table cells.
    It '<Name> stays inside what the Outlook (Word) engine renders' -TestCases @(
        @{ Name = 'reclaim-notice.html' }, @{ Name = 'reclaim-escalation.html' }
    ) {
        $html = Get-Content -LiteralPath (Join-Path $script:templates $Name) -Raw
        $html | Should -Not -Match '(?i)display\s*:\s*(flex|grid)'
        $html | Should -Not -Match '(?i)background-image|linear-gradient|url\('
        $html | Should -Not -Match '(?i)<link\b|<script\b|@import|<style\b'
        $html | Should -Match '(?i)<table role="presentation" width="600"'
        $html | Should -Match 'Azure Virtual Desktop Notice'
        # No links: users are asked to access their desktop, not sent a URL.
        $html | Should -Not -Match '(?i)<a\b'
        $html | Should -Match 'mso-hide:all'
        $html | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'retries a throttled call after Retry-After and returns the body' {
        $global:Reclaimattempt = 0
        Mock Invoke-AvdHttp {
            $global:Reclaimattempt++
            if ($global:Reclaimattempt -lt 3) { return [pscustomobject]@{ StatusCode = 429; Headers = @{ 'Retry-After' = @('7') }; Body = $null } }
            return [pscustomobject]@{ StatusCode = 200; Headers = @{}; Body = 'ok' }
        }
        Invoke-AvdRest -Method GET -Uri 'https://management.azure.com/x' -Resource Arm | Should -Be 'ok'
        Should -Invoke Start-Sleep -Times 2 -Exactly -ParameterFilter { $Seconds -eq 7 }
    }

    It 'returns null for 404 only with AllowNotFound, and does not retry a 403' {
        Add-Route GET 'missing' -Status 404
        Add-Route GET 'denied' -Status 403 -Body (ConvertTo-TestObject @{ error = @{ code = 'AuthorizationFailed'; message = 'no' } })
        Invoke-AvdRest -Method GET -Uri 'https://x/missing' -Resource Arm -AllowNotFound | Should -BeNullOrEmpty
        { Invoke-AvdRest -Method GET -Uri 'https://x/missing' -Resource Arm } | Should -Throw '*404*'
        { Invoke-AvdRest -Method GET -Uri 'https://x/denied' -Resource Arm } | Should -Throw '*AuthorizationFailed*'
        @(Get-Call GET 'denied').Count | Should -Be 1
    }

    It 'follows ARM nextLink and Graph @odata.nextLink' {
        Add-Route GET 'page=2' -Body (ConvertTo-TestObject @{ value = @(3); '@odata.nextLink' = $null })
        Add-Route GET 'start' -Body (ConvertTo-TestObject @{ value = @(1, 2); nextLink = 'https://x/list?page=2' })
        $items = Get-AvdPagedValue -Uri 'https://x/start' -Resource Arm
        $items | Should -Be @(1, 2, 3)
    }

    # Regression: returning the page items with the comma operator handed
    # Where-Object one array, so a two-record Intune match never matched and
    # the Intune device was left behind.
    It 'returns paged items that a pipeline filter sees one at a time' {
        Add-Route GET 'two' -Body (ConvertTo-TestObject @{ value = @(@{ id = 'a'; k = 'x' }, @{ id = 'b'; k = 'y' }) })
        @(Get-AvdPagedValue -Uri 'https://x/two' -Resource Graph | Where-Object { [string]$_.k -eq 'y' }).id | Should -Be 'b'
    }

    It 'batches Graph requests 20 at a time and resends throttled ones' {
        $global:ReclaimthrottledOnce = $false
        Add-Route POST '\$batch$' -Respond {
            # Called with (Method, Uri, JsonBody); only the body matters here.
            $requests = ($args[2] | ConvertFrom-Json).requests
            $responses = foreach ($request in $requests) {
                if ($request.id -eq '5' -and -not $global:ReclaimthrottledOnce) {
                    $global:ReclaimthrottledOnce = $true
                    @{ id = $request.id; status = 429; headers = @{ 'Retry-After' = '3' }; body = @{} }
                }
                else { @{ id = $request.id; status = 200; body = @{ echo = $request.url } } }
            }
            @{ Status = 200; Body = (ConvertTo-TestObject @{ responses = @($responses) }) }
        }
        $requests = 0..44 | ForEach-Object { @{ id = [string]$_; method = 'GET'; url = "/users/u$_" } }
        $results = Invoke-GraphBatch -Request $requests
        $results.Count | Should -Be 45
        $results['5'].status | Should -Be 200
        $results['44'].body.echo | Should -Be '/users/u44'
        @(Get-Call POST '\$batch$').Count | Should -Be 4
        Should -Invoke Start-Sleep -Times 1 -Exactly -ParameterFilter { $Seconds -eq 3 }
    }

    It 'deletes tags by sending their live values, and skips tags that are absent' {
        Add-Route GET 'tags/default' -Body (ConvertTo-TestObject @{ properties = @{ tags = @{ reclaimtaggedon = '2026-11-01'; Other = 'x' } } })
        Add-Route PATCH 'tags/default' -Body @{}
        Set-AvdResourceTag -ResourceId '/r/1' -Operation Delete -Tags @{ ReclaimTaggedOn = ''; ReclaimNotifiedOn = ''; ReclaimNotifiedUser = 'user1@example.test' }
        $body = @(Get-Call PATCH)[0].Body | ConvertFrom-Json
        $body.operation | Should -Be 'Delete'
        @($body.properties.tags.PSObject.Properties.Name) | Should -Be @('reclaimtaggedon')
        $body.properties.tags.reclaimtaggedon | Should -Be '2026-11-01'
    }

    It 'makes no tag call at all with -WhatIf' {
        Set-AvdResourceTag -ResourceId '/r/1' -Operation Merge -Tags @{ A = 'b' } -WhatIf
        $global:Reclaimcalls.Count | Should -Be 0
    }

    It 'sends Graph mail with de-duplicated To, Cc, and Bcc' {
        Add-Route POST 'sendMail$' -Status 202
        Send-AvdReclaimMail -Mode Graph -From 'notices@example.test' -To 'a@example.test' -Cc 'a@example.test', 'b@example.test' -Bcc 'b@example.test', 'c@example.test' -Subject 's' -HtmlBody '<p>x</p>' -Confirm:$false
        $call = @(Get-Call POST 'sendMail$')[0]
        $call.Uri | Should -Match '/users/notices%40example\.test/sendMail$'
        $message = ($call.Body | ConvertFrom-Json).message
        @($message.toRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('a@example.test')
        @($message.ccRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('b@example.test')
        @($message.bccRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('c@example.test')
        $message.body.contentType | Should -Be 'HTML'
    }

    It 'sends SMTP mail through the relay wrapper and makes no Graph call' {
        Mock Send-AvdSmtpMessage { }
        Send-AvdReclaimMail -Mode Smtp -SmtpServer 'relay.example.test' -From 'n@example.test' -To 'a@example.test' -Subject 's' -HtmlBody 'x' -Confirm:$false
        Should -Invoke Send-AvdSmtpMessage -Times 1 -Exactly -ParameterFilter { $Message.IsBodyHtml -and $Client.Host -eq 'relay.example.test' }
        $global:Reclaimcalls.Count | Should -Be 0
    }

    It 'sends to an anonymous relay without credentials when the Key Vault step was skipped' {
        # Undefined secret variables arrive as their literal macros.
        Mock Send-AvdSmtpMessage { }
        Send-AvdReclaimMail -Mode Smtp -SmtpServer 'relay.example.test' -SmtpPort 25 -From 'n@example.test' -To 'a@example.test' -Subject 's' -HtmlBody 'x' `
            -SmtpUserName (ConvertFrom-AdoMacro '$(avd-reclaim-smtp-username)') -SmtpPassword (ConvertFrom-AdoMacro '$(avd-reclaim-smtp-password)') -Confirm:$false
        Should -Invoke Send-AvdSmtpMessage -Times 1 -Exactly -ParameterFilter { $null -eq $Client.Credentials -and -not $Client.EnableSsl -and $Client.Port -eq 25 }
    }

    It 'signs in to an authenticated relay when credentials are given' {
        Mock Send-AvdSmtpMessage { }
        Send-AvdReclaimMail -Mode Smtp -SmtpServer 'relay.example.test' -SmtpUseSsl -From 'n@example.test' -To 'a@example.test' -Subject 's' -HtmlBody 'x' `
            -SmtpUserName 'relay-user' -SmtpPassword 'fixture-password' -Confirm:$false
        Should -Invoke Send-AvdSmtpMessage -Times 1 -Exactly -ParameterFilter { $Client.Credentials.UserName -eq 'relay-user' -and $Client.EnableSsl }
    }

    It 'refuses every change and every email while the run is read-only' {
        $script:AvdReadOnly = $true
        try {
            foreach ($method in 'POST', 'PUT', 'PATCH', 'DELETE') { { Invoke-AvdRest -Method $method -Uri 'https://x/y' -Resource Arm } | Should -Throw '*Read-only run*' }
            foreach ($mode in 'Graph', 'Smtp') { { Send-AvdReclaimMail -Mode $mode -SmtpServer 'relay' -From 'a@example.test' -To 'b@example.test' -Subject 's' -HtmlBody 'x' -Confirm:$false } | Should -Throw '*Read-only run*' }
            $global:Reclaimcalls.Count | Should -Be 0
        }
        finally { $script:AvdReadOnly = $false }
    }

    It 'treats an unresolved Azure DevOps macro as empty' {
        ConvertFrom-AdoMacro '$(AVD_RECLAIM_EUC_MAILBOX)' | Should -Be ''
        ConvertFrom-AdoMacro '$(avd-reclaim-smtp-password)' | Should -Be ''
        ConvertFrom-AdoMacro ' x ' | Should -Be 'x'
    }
}

Describe 'Get-AvdReclaimPlan' {
    BeforeEach {
        Initialize-World
        $script:planPath = Join-Path $TestDrive 'plan.json'
        Add-Route GET 'hostPools/vdpool-test\?api-version' -Body (ConvertTo-TestObject @{ properties = @{ hostPoolType = 'Personal' } })
        Add-Route GET 'sessionHosts\?api-version' -Body (ConvertTo-TestObject @{ value = @(
            (Get-TestSessionHost -Name 'AVD001' -HeartBeat '2026-11-19T00:00:00Z'),
            (Get-TestSessionHost -Name 'AVD002' -HeartBeat '2026-09-01T00:00:00Z' -User 'user2@example.test'),
            (Get-TestSessionHost -Name 'AVD009' -HeartBeat '2026-09-01T00:00:00Z' -User 'gone@example.test')
        ) })
        Add-Route GET 'virtualMachines\?api-version' -Body (ConvertTo-TestObject @{ value = @(
            (Get-TestVm -Name 'AVD001'),
            (Get-TestVm -Name 'AVD002'),
            (Get-TestVm -Name 'AVD003' -Tags @{ ManagedBy = 'Someone' })
        ) })
        $script:planArguments = @{
            SubscriptionId = $script:sub; SessionHostResourceGroupName = 'rg-hosts'; PlatformResourceGroupName = 'rg-avd'
            HostPoolName = 'vdpool-test'; AsOfDate = [datetime]'2026-11-20'; PlanPath = $script:planPath
            IdleDays = '$(AVD_RECLAIM_IDLE_DAYS)'; NoticeDays = '$(AVD_RECLAIM_NOTICE_DAYS)'; CamperThreshold = '$(AVD_RECLAIM_CAMPER_THRESHOLD)'
        }
    }

    It 'writes one decision per VM, reports orphan session hosts, and changes nothing' {
        & $script:planScript @script:planArguments | Out-Null
        $plan = Get-Content -LiteralPath $script:planPath -Raw | ConvertFrom-Json
        $plan.asOfDate | Should -Be '2026-11-20'
        $plan.settings.idleDays | Should -Be 30
        ($plan.hosts | Where-Object VmName -EQ 'AVD001').Action | Should -Be 'None'
        ($plan.hosts | Where-Object VmName -EQ 'AVD002').Action | Should -Be 'Flag'
        ($plan.hosts | Where-Object VmName -EQ 'AVD002').AssignedUser | Should -Be 'user2@example.test'
        ($plan.hosts | Where-Object VmName -EQ 'AVD003').Action | Should -Be 'Skip'
        @($plan.orphanSessionHosts).sessionHost | Should -Be @('AVD009')
        @(Get-MutatingCall).Count | Should -Be 0
    }

    It 'makes one call per collection however many hosts there are' {
        & $script:planScript @script:planArguments | Out-Null
        $global:Reclaimcalls.Count | Should -Be 3
    }

    It 'stops instead of treating an answer without a list as no session hosts' {
        ($global:Reclaimroutes | Where-Object Pattern -Match 'sessionHosts').Body = ConvertTo-TestObject @{}
        { & $script:planScript @script:planArguments } | Should -Throw "*no 'value' list*"
    }

    It 'flags a duplicate registration and ignores one that belongs to a VM with the same name elsewhere' {
        $elsewhere = Get-TestSessionHost -Name 'AVD002' -HeartBeat '2026-09-01T00:00:00Z'
        $elsewhere.properties.resourceId = $elsewhere.properties.resourceId -replace 'rg-hosts', 'rg-elsewhere'
        $stale = Get-TestSessionHost -Name 'AVD001' -HeartBeat '2026-08-01T00:00:00Z'; $stale.id += '.old'
        ($global:Reclaimroutes | Where-Object Pattern -Match 'sessionHosts').Body = ConvertTo-TestObject @{ value = @((Get-TestSessionHost -Name 'AVD001'), $stale, $elsewhere) }
        & $script:planScript @script:planArguments 3>$null | Out-Null
        $hosts = (Get-Content -LiteralPath $script:planPath -Raw | ConvertFrom-Json).hosts
        ($hosts | Where-Object VmName -EQ 'AVD001').Reason | Should -Match '2 session hosts are registered'
        ($hosts | Where-Object VmName -EQ 'AVD002').SessionHostId | Should -BeNullOrEmpty
    }

    It 'refuses a pooled host pool' {
        $global:Reclaimroutes[0].Body = ConvertTo-TestObject @{ properties = @{ hostPoolType = 'Pooled' } }
        { & $script:planScript @script:planArguments } | Should -Throw '*personal host pools*'
    }

    It 'refuses a simulated date unless the workload allows it' {
        $script:planArguments.Remove('AsOfDate')
        { & $script:planScript @script:planArguments -AsOfDateOverride '2026-12-31' } | Should -Throw '*does not allow it*'
        { & $script:planScript @script:planArguments -AsOfDateOverride '2026-12-31' -AllowDateOverride '$(AVD_RECLAIM_ALLOW_DATE_OVERRIDE)' } | Should -Throw '*does not allow it*'
        $global:Reclaimcalls.Count | Should -Be 0
    }

    It 'uses an allowed simulated date and marks the plan as simulated' {
        $script:planArguments.Remove('AsOfDate')
        & $script:planScript @script:planArguments -AsOfDateOverride '2026-12-31' -AllowDateOverride 'true' 3>$null | Out-Null
        $plan = Get-Content -LiteralPath $script:planPath -Raw | ConvertFrom-Json
        $plan.asOfDate | Should -Be '2026-12-31'
        $plan.simulatedDate | Should -BeTrue
        ($plan.hosts | Where-Object VmName -EQ 'AVD001').Action | Should -Be 'Flag'
    }

    It 'uses the real date when the override is <Value>' -TestCases @(
        @{ Value = '$(asOfDate)' }, @{ Value = 'none' }, @{ Value = ' None ' }, @{ Value = '' }, @{ Value = ' ' }
    ) {
        & $script:planScript @script:planArguments -AsOfDateOverride $Value | Out-Null
        (Get-Content -LiteralPath $script:planPath -Raw | ConvertFrom-Json).simulatedDate | Should -BeFalse
    }

    It 'rejects a malformed simulated date' {
        $script:planArguments.Remove('AsOfDate')
        { & $script:planScript @script:planArguments -AsOfDateOverride '31/12/2026' -AllowDateOverride 'true' } | Should -Throw '*yyyy-MM-dd*'
    }

    It 'rejects an out-of-range setting' {
        $script:planArguments.IdleDays = '0'
        { & $script:planScript @script:planArguments } | Should -Throw '*IdleDays*'
    }
}

Describe 'Invoke-AvdReclaimNotice' {
    BeforeAll {
        function Get-PlanHost {
            param([string]$Name, [string]$Action, [string]$User = 'user1@example.test', [int]$TagCount = 0, [int]$IdleDays = 40, [bool]$ClearExemption = $false, [string]$ExemptUntil = '2026-11-01')
            [ordered]@{
                VmName = $Name; VmId = "$script:rg/providers/Microsoft.Compute/virtualMachines/$Name"; Ritm = 'RITM1'
                AssignedUser = $User; SessionHostId = "$script:poolId/sessionHosts/$Name.example.test"
                Action = $Action; Reason = 'test'; LastActivityUtc = '2026-10-11T00:00:00.0000000Z'; IdleDays = $IdleDays
                TagCount = $TagCount; TaggedOn = ''; NotifiedOn = ''; ExpireOn = ''; Escalate = $false; ClearExemption = $ClearExemption; ExemptUntil = $ExemptUntil
            }
        }
        function Write-TestPlan([object[]]$Hosts) {
            $path = Join-Path $TestDrive "plan-$([guid]::NewGuid().ToString('N')).json"
            @{ asOfDate = '2026-11-20'; settings = @{ idleDays = 30; noticeDays = 7; camperThreshold = 3 }; hosts = @($Hosts) } |
                ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
            return $path
        }
        function Get-TagPatch([string]$VmName) {
            return @(Get-Call PATCH "virtualMachines/$VmName/providers/Microsoft\.Resources/tags/default" | ForEach-Object { $_.Body | ConvertFrom-Json })
        }
        function Get-SentMail {
            return @(Get-Call POST 'sendMail$' | ForEach-Object { ($_.Body | ConvertFrom-Json).message })
        }
    }

    BeforeEach {
        Initialize-World
        $global:ReclaimgraphUsers = @{
            'user1@example.test' = @{ status = 200; body = @{ id = 'u1'; displayName = 'User One'; givenName = 'Una'; mail = 'user1@example.test'; accountEnabled = $true; manager = @{ displayName = 'Boss'; mail = 'boss@example.test' } } }
            'leaver@example.test' = @{ status = 200; body = @{ id = 'u2'; displayName = 'Left'; givenName = 'Lee'; mail = 'leaver@example.test'; accountEnabled = $false; manager = @{ displayName = 'Boss'; mail = 'boss@example.test' } } }
            'deleted@example.test' = @{ status = 404; body = @{ error = @{ code = 'Request_ResourceNotFound' } } }
        }
        Add-Route POST '\$batch$' -Respond {
            $answers = foreach ($request in ($args[2] | ConvertFrom-Json).requests) {
                $upn = [Uri]::UnescapeDataString(($request.url -split '[/?]')[2])
                $known = $global:ReclaimgraphUsers[$upn]
                if (-not $known) { throw "test: unknown user $upn" }
                @{ id = $request.id; status = $known.status; body = $known.body }
            }
            @{ Status = 200; Body = (ConvertTo-TestObject @{ responses = @($answers) }) }
        }
        Add-Route GET 'tags/default' -Body (ConvertTo-TestObject @{ properties = @{ tags = @{ ReclaimTaggedOn = '2026-11-01'; ReclaimExpireOn = '2026-11-08'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExemptUntil = '2026-11-01'; ReclaimExemptReason = 'r' } } })
        Add-Route PATCH 'tags/default' -Body @{}
        Add-Route POST 'sendMail$' -Status 202
        $script:noticeArguments = @{
            Mode = 'Notify'; SenderMailbox = 'notices@example.test'; EucMailbox = 'euc@example.test'
            SupportText = 'Call the desk.'; ResultPath = (Join-Path $TestDrive 'notice.json'); TemplateDirectory = $script:templates
        }
    }

    It 'changes and sends nothing in Report mode' {
        $plan = Write-TestPlan @((Get-PlanHost 'AVD001' 'Flag'), (Get-PlanHost 'AVD002' 'Clear'))
        & $script:noticeScript -PlanPath $plan @script:noticeArguments -Mode Report | Out-Null
        $global:Reclaimcalls.Count | Should -Be 0
        $result = Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json
        @($result.results.outcome | Sort-Object -Unique) | Should -Be @('WouldDo')
    }

    It 'treats an undefined mode variable as Report' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag')
        & $script:noticeScript -PlanPath $plan @script:noticeArguments -Mode '$(AVD_RECLAIM_MODE)' | Out-Null
        $global:Reclaimcalls.Count | Should -Be 0
    }

    It 'looks up recipients but changes and sends nothing with -WhatIf' {
        $plan = Write-TestPlan @((Get-PlanHost 'AVD001' 'Flag'), (Get-PlanHost 'AVD002' 'Clear'))
        & $script:noticeScript -PlanPath $plan @script:noticeArguments -WhatIf | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        @(Get-Call POST '\$batch$').Count | Should -Be 1
    }

    It 'flags in order: count first, then email user with manager on Cc, then NotifiedOn and ExpireOn' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag' -TagCount 0)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $mutations = @(Get-MutatingCall)
        $mutations.Count | Should -Be 3
        $mutations[0].Uri | Should -Match 'tags/default'
        $mutations[1].Uri | Should -Match 'sendMail$'
        $first = $mutations[0].Body | ConvertFrom-Json
        $first.properties.tags.ReclaimTaggedOn | Should -Be '2026-11-20'
        $first.properties.tags.ReclaimTagCount | Should -Be '1'
        $last = $mutations[2].Body | ConvertFrom-Json
        $last.properties.tags.ReclaimNotifiedOn | Should -Be '2026-11-20'
        $last.properties.tags.ReclaimExpireOn | Should -Be '2026-11-27'
        $last.properties.tags.ReclaimNotifiedUser | Should -Be 'user1@example.test'
        $mail = @(Get-SentMail)[0]
        @($mail.toRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('user1@example.test')
        @($mail.ccRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('boss@example.test')
        $mail.subject | Should -Match 'AVD001'
        $mail.body.content | Should -Match 'Hello Una'
        $mail.body.content | Should -Match '27 November 2026'
    }

    It 'keeps the flag and count but writes no NotifiedOn when the send fails, so the next run retries' {
        $global:Reclaimroutes | Where-Object Pattern -EQ 'sendMail$' | ForEach-Object { $_.Status = 403 }
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag')
        & $script:noticeScript -PlanPath $plan @script:noticeArguments 3>$null | Out-Null
        $patches = Get-TagPatch 'AVD001'
        $patches.Count | Should -Be 1
        $patches[0].properties.tags.PSObject.Properties.Name | Should -Not -Contain 'ReclaimNotifiedOn'
        (Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Failed' -Because ((Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
    }

    It 'retries a notice without incrementing the count' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'RetryNotify' -TagCount 1)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $patches = Get-TagPatch 'AVD001'
        $patches.Count | Should -Be 1
        $patches[0].properties.tags.PSObject.Properties.Name | Should -Not -Contain 'ReclaimTagCount'
        @(Get-SentMail).Count | Should -Be 1
    }

    It 'sends a disabled user''s notice to the manager with EUC on Cc' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag' -User 'leaver@example.test')
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $mail = @(Get-SentMail)[0]
        @($mail.toRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('boss@example.test')
        @($mail.ccRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('euc@example.test')
    }

    It 'sends a deleted user''s or unassigned host''s notice to the EUC mailbox' {
        $plan = Write-TestPlan @((Get-PlanHost 'AVD001' 'Flag' -User 'deleted@example.test'), (Get-PlanHost 'AVD002' 'Flag' -User ''))
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $mails = Get-SentMail
        $mails.Count | Should -Be 2
        foreach ($mail in $mails) { @($mail.toRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('euc@example.test') }
    }

    It 'fails the notice instead of guessing when nobody can receive it' {
        $script:noticeArguments.EucMailbox = '$(AVD_RECLAIM_EUC_MAILBOX)'
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag' -User '')
        & $script:noticeScript -PlanPath $plan @script:noticeArguments 3>$null | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        (Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail | Should -Match 'No recipient'
    }

    It 'escalates at the camper threshold with the escalation template and EUC on Cc' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Flag' -TagCount 2)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $mail = @(Get-SentMail)[0]
        $mail.subject | Should -Match 'flagged as unused 3 times'
        @($mail.ccRecipients | ForEach-Object { $_.emailAddress.address }) | Should -Be @('boss@example.test', 'euc@example.test')
        @(Get-TagPatch 'AVD001')[0].properties.tags.ReclaimTagCount | Should -Be '3'
    }

    It 'caps new flags per run, longest idle first, and defers the rest' {
        $plan = Write-TestPlan @((Get-PlanHost 'AVD001' 'Flag' -IdleDays 31), (Get-PlanHost 'AVD002' 'Flag' -IdleDays 90), (Get-PlanHost 'AVD003' 'Flag' -IdleDays 45))
        & $script:noticeScript -PlanPath $plan @script:noticeArguments -MaxNewFlagsPerRun '1' | Out-Null
        @(Get-SentMail).Count | Should -Be 1
        @(Get-SentMail)[0].subject | Should -Match 'AVD002'
        $results = (Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json).results
        @($results | Where-Object outcome -EQ 'Deferred').vmName | Sort-Object | Should -Be @('AVD001', 'AVD003')
    }

    It 'clears a used host''s flag but keeps its lifetime count' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'Clear' -TagCount 2)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $patches = Get-TagPatch 'AVD001'
        $patches[0].operation | Should -Be 'Delete'
        @($patches[0].properties.tags.PSObject.Properties.Name | Sort-Object) | Should -Be @('ReclaimExpireOn', 'ReclaimNotifiedOn', 'ReclaimNotifiedUser', 'ReclaimTaggedOn')
        $patches[1].operation | Should -Be 'Merge'
        $patches[1].properties.tags.ReclaimLastClearedOn | Should -Be '2026-11-20'
        @(Get-SentMail).Count | Should -Be 0
    }

    It 'respects an exemption set or renewed after the plan (<Action>)' -TestCases @(
        @{ Action = 'Flag'; Planned = ''; Expired = $false }, @{ Action = 'RetryNotify'; Planned = ''; Expired = $false }, @{ Action = 'Flag'; Planned = '2026-10-01'; Expired = $true }
    ) {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' $Action -ExemptUntil $Planned -ClearExemption $Expired)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        (Get-Content -LiteralPath $script:noticeArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Skipped'
    }

    It 'removes an expired exemption' {
        $plan = Write-TestPlan @(Get-PlanHost 'AVD001' 'None' -ClearExemption $true)
        & $script:noticeScript -PlanPath $plan @script:noticeArguments | Out-Null
        $patch = @(Get-TagPatch 'AVD001')[0]
        $patch.operation | Should -Be 'Delete'
        @($patch.properties.tags.PSObject.Properties.Name | Sort-Object) | Should -Be @('ReclaimExemptReason', 'ReclaimExemptUntil')
    }
}

Describe 'Remove-AvdReclaimedSessionHost' {
    BeforeAll {
        $script:dueTags = @{ ReclaimTaggedOn = '2026-11-01'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-08'; ReclaimTagCount = '1' }
        function Write-DecomPlan([string[]]$Names = @('AVD001')) {
            $hosts = foreach ($name in $Names) {
                Get-AvdReclaimDecision -Vm (Get-TestVm -Name $name -Tags $script:dueTags) -SessionHost (Get-TestSessionHost -Name $name -HeartBeat '2026-09-01T00:00:00Z') `
                    -Today ([datetime]'2026-11-20') -IdleDays 30 -NoticeDays 7 -CamperThreshold 3
            }
            $path = Join-Path $TestDrive "decom-$([guid]::NewGuid().ToString('N')).json"
            @{ asOfDate = '2026-11-20'; subscriptionId = $script:sub; hostPoolId = $script:poolId
               settings = @{ idleDays = 30; noticeDays = 7; camperThreshold = 3 }; hosts = @($hosts) } | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
            return $path
        }
        function Get-DecomResult { (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0] }
        function Add-DecomWorld {
            param($Vm = (Get-TestVm -Tags $script:dueTags), $SessionHost = (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z'), [object[]]$OtherVms = @(), [object[]]$OtherSessionHosts = @())
            $global:ReclaimvmDeleted = $false
            $global:ReclaimtestVm = $Vm
            Add-Route GET 'virtualMachines/AVD001\?api-version=2024-07-01&\$expand=instanceView$' -Body $Vm
            Add-Route GET 'virtualMachines/AVD001\?api-version=2024-07-01$' -Respond { if ($global:ReclaimvmDeleted) { @{ Status = 404 } } else { @{ Status = 200; Body = $global:ReclaimtestVm } } }
            Add-Route DELETE 'virtualMachines/AVD001\?api-version=2024-07-01$' -Respond { $global:ReclaimvmDeleted = $true; @{ Status = 202 } }
            Add-Route GET 'sessionHosts/AVD001\.example\.test\?api-version=2024-04-03$' -Body $SessionHost -Status $(if ($SessionHost) { 200 } else { 404 })
            Add-Route PATCH 'sessionHosts/AVD001\.example\.test\?api-version=2024-04-03$' -Body @{}
            Add-Route DELETE 'sessionHosts/AVD001\.example\.test\?api-version=2024-04-03&force=true$' -Body @{}
            Add-Route GET 'graph\.microsoft\.com/v1\.0/users/user1%40example\.test\?\$select=id$' -Body (ConvertTo-TestObject @{ id = 'u1' })
            # Assignments come from every personal pool in the subscription.
            # The pooled pool has no session-host route, so reading it fails.
            Add-Route GET "subscriptions/$script:sub/providers/Microsoft\.DesktopVirtualization/hostPools\?api-version=2024-04-03$" -Body (ConvertTo-TestObject @{ value = @(
                @{ id = $script:poolId; name = 'vdpool-test'; properties = @{ hostPoolType = 'Personal' } },
                @{ id = ($script:poolId -replace 'vdpool-test', 'vdpool-other'); name = 'vdpool-other'; properties = @{ hostPoolType = 'Personal' } },
                @{ id = ($script:poolId -replace 'vdpool-test', 'vdpool-shared'); name = 'vdpool-shared'; properties = @{ hostPoolType = 'Pooled' } }
            ) })
            Add-Route GET 'hostPools/vdpool-test/sessionHosts\?api-version=2024-04-03$' -Body (ConvertTo-TestObject @{ value = @(@($SessionHost) | Where-Object { $_ }) })
            Add-Route GET 'hostPools/vdpool-other/sessionHosts\?api-version=2024-04-03$' -Body (ConvertTo-TestObject @{ value = @($OtherSessionHosts) })
            Add-Route GET '/resources\?\$filter=' -Body (ConvertTo-TestObject @{ value = @(@{ id = $Vm.id; type = 'Microsoft.Compute/virtualMachines'; tags = @{ ManagedBy = 'AvdProduction' } }) + @($OtherVms) })
            Add-Route GET 'virtualMachines/AVD001/providers/Microsoft\.Authorization/roleAssignments' -Body (ConvertTo-TestObject @{ value = @(
                @{ id = "$($Vm.id)/providers/Microsoft.Authorization/roleAssignments/ra1"; name = 'ra1'; properties = @{ scope = $Vm.id; roleDefinitionId = '/subscriptions/x/providers/Microsoft.Authorization/roleDefinitions/fb879df8-f326-4884-b1cf-06f3ad86be52' } },
                @{ id = "$($Vm.id)/providers/Microsoft.Authorization/roleAssignments/ra2"; name = 'ra2'; properties = @{ scope = $Vm.id; roleDefinitionId = '/subscriptions/x/providers/Microsoft.Authorization/roleDefinitions/acdd72a7-3385-48ef-bd42-f606fba81ae7' } },
                @{ id = "$script:rg/providers/Microsoft.Authorization/roleAssignments/ra3"; name = 'ra3'; properties = @{ scope = $script:rg; roleDefinitionId = '/subscriptions/x/providers/Microsoft.Authorization/roleDefinitions/fb879df8-f326-4884-b1cf-06f3ad86be52' } }
            ) })
            Add-Route GET 'applicationGroups/vdag-test/providers/Microsoft\.Authorization/roleAssignments' -Body (ConvertTo-TestObject @{ value = @(
                @{ id = "/subscriptions/$script:sub/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/applicationGroups/vdag-test/providers/Microsoft.Authorization/roleAssignments/ra4"; name = 'ra4'; properties = @{ scope = "/subscriptions/$script:sub/resourceGroups/rg-avd/providers/Microsoft.DesktopVirtualization/applicationGroups/vdag-test"; roleDefinitionId = '/x/roleDefinitions/1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63' } }
            ) })
            Add-Route DELETE 'roleAssignments/ra[0-9]\?api-version=2022-04-01$' -Body @{}
            Add-Route DELETE 'groups/22222222-2222-2222-2222-222222222222/members/u1/\$ref$' -Status 204
            Add-Route GET 'v1\.0/devices\?\$filter=' -Body (ConvertTo-TestObject @{ value = @(@{ id = 'dev-obj'; deviceId = 'dev-1'; displayName = 'AVD001'; trustType = 'AzureAd' }) })
            Add-Route GET 'managedDevices\?\$filter=' -Body (ConvertTo-TestObject @{ value = @(@{ id = 'md-1'; deviceName = 'AVD001'; azureADDeviceId = 'dev-1' }, @{ id = 'md-stale'; deviceName = 'AVD001'; azureADDeviceId = 'other' }) })
            Add-Route DELETE 'managedDevices/md-1$' -Status 204
            Add-Route DELETE 'v1\.0/devices/dev-obj$' -Status 204
            Add-Route GET "subscriptions/$script:sub/providers/Microsoft\.Authorization/locks\?api-version=2020-05-01$" -Body (ConvertTo-TestObject @{ value = @() })
            Add-Route PATCH 'virtualMachines/AVD001/providers/Microsoft\.Resources/tags/default' -Body @{}
        }
    }

    BeforeEach {
        Initialize-World
        $script:decomArguments = @{
            Mode = 'Enforce'; DesktopAppGroupName = 'vdag-test'; UserAccessMode = 'Direct'
            AccessGroupId = '22222222-2222-2222-2222-222222222222'; ResultPath = (Join-Path $TestDrive 'decom.json'); Confirm = $false
        }
    }

    It 'only reports in Notify mode and makes no call' {
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -Mode Notify | Out-Null
        $global:Reclaimcalls.Count | Should -Be 0
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'WouldDo'
    }

    It 're-checks the host but changes nothing with -WhatIf' {
        Add-DecomWorld
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -WhatIf | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        @(Get-Call GET 'instanceView').Count | Should -Be 1
        (Get-DecomResult).detail | Should -Match 'User access of user1@example\.test would be removed'
    }

    It 'runs every step and deletes the VM last' {
        Add-DecomWorld
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        $result = (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0]
        $result.outcome | Should -Be 'Done' -Because $result.detail
        $mutations = @(Get-MutatingCall)
        $mutations[0].Method | Should -Be 'PATCH'
        ($mutations[0].Body | ConvertFrom-Json).properties.allowNewSession | Should -BeFalse
        # The registration holds the assigned user, so it goes after the
        # access steps and just before the VM.
        ($mutations[-3].Body | ConvertFrom-Json).properties.tags.ReclaimDecomStartedOn | Should -Be '2026-11-20'
        $mutations[-2].Uri | Should -Match 'sessionHosts/AVD001\.example\.test\?api-version=2024-04-03&force=true$'
        $mutations[-1].Uri | Should -Match 'virtualMachines/AVD001\?api-version'
        $mutations[-1].Method | Should -Be 'DELETE'
        # Only VM User Login at the VM's own scope; Contributor-style and inherited grants stay.
        @(Get-Call DELETE 'roleAssignments/ra').Uri | ForEach-Object { ($_ -split '\?')[0] -split '/' | Select-Object -Last 1 } | Should -Be @('ra1', 'ra4')
        @(Get-Call DELETE 'members/u1/\$ref$').Count | Should -Be 1
        @(Get-Call DELETE 'managedDevices/').Uri | Should -Match 'md-1$'
        @(Get-Call DELETE 'v1\.0/devices/').Count | Should -Be 1
    }

    Context 'Whose access is removed' {
        BeforeAll {
            function Assert-AccessKept {
                @(Get-Call DELETE 'members/').Count | Should -Be 0
                @(Get-Call DELETE 'roleAssignments/ra4').Count | Should -Be 0
                @(Get-Call DELETE 'virtualMachines/AVD001\?').Count | Should -Be 1
            }
            function Get-TaggedVm([string]$Name) {
                @{ id = "$script:rg/providers/Microsoft.Compute/virtualMachines/$Name"; type = 'Microsoft.Compute/virtualMachines'; tags = @{ ManagedBy = 'AvdProduction' } }
            }
        }

        It 'keeps access when AVD has another desktop assigned to the user, although no tag says so' {
            Add-DecomWorld -OtherSessionHosts @(Get-TestSessionHost -Name 'AVD777' -User 'USER1@example.test')
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            Assert-AccessKept
            ((Get-DecomResult).steps | Where-Object step -EQ 'RemoveUserAccess').detail | Should -Match 'AVD777 in vdpool-other, assigned in AVD'
        }

        It 'ignores a RequestedFor tag on a desktop that AVD has assigned to somebody else' {
            Add-DecomWorld -OtherVms @(Get-TaggedVm 'AVD777') -OtherSessionHosts @(Get-TestSessionHost -Name 'AVD777' -User 'user2@example.test')
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            @(Get-Call DELETE 'members/u1/').Count | Should -Be 1
            @(Get-Call DELETE 'roleAssignments/ra4').Count | Should -Be 1
        }

        It 'keeps access while a desktop requested for the user has no assigned user yet' {
            Add-DecomWorld -OtherVms @(Get-TaggedVm 'AVD777')
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            Assert-AccessKept
        }

        It 'removes the access of the user AVD assigned when the RequestedFor tag names somebody else' {
            $tags = $script:dueTags.Clone(); $tags.RequestedFor = 'wrong@example.test'
            Add-DecomWorld -Vm (Get-TestVm -Tags $tags)
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            @(Get-Call DELETE 'members/u1/').Count | Should -Be 1
            @(Get-Call GET 'wrong%40example').Count | Should -Be 0
            ((Get-DecomResult).steps | Where-Object step -EQ 'CheckRequestedForTag').outcome | Should -Be 'Warning'
        }

        It 'removes nobody''s access when only the tag names a user' {
            Add-DecomWorld -SessionHost (Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z' -User '')
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
            Assert-AccessKept
            ((Get-DecomResult).steps | Where-Object step -EQ 'RemoveUserAccess').outcome | Should -Be 'Warning'
        }

        It 'changes nothing when the assignments cannot be read' {
            Add-DecomWorld
            $global:Reclaimroutes | Where-Object { $_.Pattern -match 'vdpool-other/sessionHosts' } | ForEach-Object { $_.Status = 403 }
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
            @(Get-MutatingCall).Count | Should -Be 0
            (Get-DecomResult).outcome | Should -Be 'Failed'
        }
    }

    It 'skips a running VM' {
        Add-DecomWorld -Vm (Get-TestVm -Tags $script:dueTags -PowerState 'PowerState/running')
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Skipped' -Because ((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
    }

    It 'skips a host used since the plan was written' {
        Add-DecomWorld -SessionHost (Get-TestSessionHost -HeartBeat '2026-11-20T07:00:00Z')
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail | Should -Match 'now Clear'
    }

    It 'skips a host exempted since the plan was written' {
        $tags = $script:dueTags.Clone(); $tags.ReclaimExemptUntil = '2026-12-31'
        Add-DecomWorld -Vm (Get-TestVm -Tags $tags)
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
    }

    It 'keeps the VM when a required step fails, so the next run retries' {
        Add-DecomWorld
        $global:Reclaimroutes | Where-Object Pattern -Match 'members' | ForEach-Object { $_.Status = 403 }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
        @(Get-Call DELETE 'virtualMachines/AVD001\?').Count | Should -Be 0
        # Still registered, so the retry still knows the assigned user.
        @(Get-Call DELETE 'sessionHosts/').Count | Should -Be 0
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Failed' -Because ((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
    }

    It 'continues with a warning when role assignments cannot be removed' {
        Add-DecomWorld
        $global:Reclaimroutes | Where-Object { $_.Method -eq 'DELETE' -and $_.Pattern -match 'roleAssignments' } | ForEach-Object { $_.Status = 403 }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
        $result = (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0]
        $result.outcome | Should -Be 'Done' -Because $result.detail
        ($result.steps | Where-Object step -EQ 'RemoveVmRoleAssignments').outcome | Should -Be 'Warning'
    }

    It 'finishes an earlier partial run whose session host is already gone' {
        $tags = $script:dueTags.Clone(); $tags.ReclaimDecomStartedOn = '2026-11-19'
        Add-DecomWorld -SessionHost $null -Vm (Get-TestVm -Tags $tags)
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Done' -Because ((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
        @(Get-Call DELETE 'sessionHosts/').Count | Should -Be 0
        @(Get-Call DELETE 'virtualMachines/AVD001\?').Count | Should -Be 1
    }

    It 'keeps a due VM whose registration is missing for an unknown reason' {
        Add-DecomWorld -SessionHost $null
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
        (Get-DecomResult).outcome | Should -Be 'Skipped'
    }

    It 'stops, and allows new sessions again, when <Name> during the drain' -TestCases @(
        @{ Name = 'the user connects'; Change = { $global:ReclaimhostNow.properties.sessions = 1 } }
        @{ Name = 'the VM is started'; Change = { $global:ReclaimtestVm.properties.instanceView.statuses[1].code = 'PowerState/running' } }
    ) {
        Add-DecomWorld
        $global:ReclaimhostNow = Get-TestSessionHost -HeartBeat '2026-09-01T00:00:00Z'
        $global:ReclaimdrainEvent = $Change
        ($global:Reclaimroutes | Where-Object { $_.Method -eq 'GET' -and $_.Pattern -match '^sessionHosts/AVD001' }).Respond = { @{ Status = 200; Body = $global:ReclaimhostNow } }
        ($global:Reclaimroutes | Where-Object { $_.Method -eq 'PATCH' -and $_.Pattern -match '^sessionHosts/AVD001' }).Respond = { & $global:ReclaimdrainEvent; @{ Status = 200; Body = @{} } }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        (Get-DecomResult).outcome | Should -Be 'Skipped'
        @(Get-Call DELETE).Count | Should -Be 0
        @(Get-Call PATCH 'sessionHosts/' | ForEach-Object { ($_.Body | ConvertFrom-Json).properties.allowNewSession }) | Should -Be @($false, $true)
    }

    It 'allows new sessions again when a step fails before the session host is removed' {
        Add-DecomWorld
        $global:Reclaimroutes | Where-Object Pattern -Match 'members' | ForEach-Object { $_.Status = 403 }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
        @(Get-Call PATCH 'sessionHosts/' | ForEach-Object { ($_.Body | ConvertFrom-Json).properties.allowNewSession })[-1] | Should -BeTrue
        (Get-DecomResult).detail | Should -Match 'Already done: RemoveVmRoleAssignments'
    }

    It 'leaves a desktop alone when <Name> is locked' -TestCases @(
        @{ Name = 'the VM'; Scope = '/resourceGroups/rg-hosts/providers/Microsoft.Compute/virtualMachines/avd001'; Outcome = 'Skipped' }
        @{ Name = 'its resource group'; Scope = '/resourcegroups/RG-HOSTS'; Outcome = 'Skipped' }
        @{ Name = 'the subscription'; Scope = ''; Outcome = 'Skipped' }
        @{ Name = 'only another VM with a longer name'; Scope = '/resourceGroups/rg-hosts/providers/Microsoft.Compute/virtualMachines/AVD0011'; Outcome = 'Done' }
    ) {
        Add-DecomWorld
        ($global:Reclaimroutes | Where-Object Pattern -Match 'locks').Body = ConvertTo-TestObject @{ value = @(@{ id = "/subscriptions/$script:sub$Scope/providers/Microsoft.Authorization/locks/keep" }) }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        (Get-DecomResult).outcome | Should -Be $Outcome
        if ($Outcome -eq 'Skipped') { @(Get-MutatingCall).Count | Should -Be 0 }
    }

    It 'deletes no device record when several devices share the name' {
        Add-DecomWorld
        ($global:Reclaimroutes | Where-Object Pattern -EQ 'v1\.0/devices\?\$filter=').Body = ConvertTo-TestObject @{ value = @(
            @{ id = 'dev-obj'; deviceId = 'dev-1'; displayName = 'AVD001'; trustType = 'AzureAd' }, @{ id = 'laptop'; deviceId = 'dev-2'; displayName = 'AVD001'; trustType = 'AzureAd' }) }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
        @(Get-Call DELETE '(devices|managedDevices)/').Count | Should -Be 0
        (Get-DecomResult).outcome | Should -Be 'Done'
    }

    It 'refuses a plan for a future date unless the plan is marked as simulated' {
        $path = Write-DecomPlan
        $plan = Get-Content -LiteralPath $path -Raw | ConvertFrom-Json; $plan.asOfDate = '2999-01-01'
        $plan | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath $path
        { & $script:decomScript -PlanPath $path @script:decomArguments } | Should -Throw '*in the future*'
        $global:Reclaimcalls.Count | Should -Be 0
    }

    It 'counts already-deleted records (404) as done' {
        Add-DecomWorld
        $global:Reclaimroutes | Where-Object { $_.Method -eq 'DELETE' -and $_.Pattern -match 'members|managedDevices|devices/' } | ForEach-Object { $_.Status = 404 }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Done' -Because ((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
    }

    It 'deletes an OS disk that was not set to delete with the VM, after the VM is gone' {
        Add-DecomWorld -Vm (Get-TestVm -Tags $script:dueTags -DiskDeleteOption 'Detach')
        Add-Route DELETE 'disks/avd001-osdisk\?api-version' -Status 202
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
        $mutations = @(Get-MutatingCall)
        $mutations[-1].Uri | Should -Match 'disks/avd001-osdisk'
        $mutations[-2].Uri | Should -Match 'virtualMachines/AVD001\?'
    }

    It 'fails, keeping the tags as the queue, when the VM is still deleting after the last poll' {
        Add-DecomWorld
        $global:Reclaimroutes | Where-Object { $_.Method -eq 'DELETE' -and $_.Pattern -match 'virtualMachines' } | ForEach-Object { $_.Respond = { @{ Status = 202 } } }
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -VmDeletePolls 2 3>$null | Out-Null
        (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].outcome | Should -Be 'Failed' -Because ((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0].detail)
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It 'caps decommissions per run and defers the rest' {
        & $script:decomScript -PlanPath (Write-DecomPlan -Names 'AVD001', 'AVD002', 'AVD003') @script:decomArguments -MaxDecomPerRun '0' | Out-Null
        $global:Reclaimcalls.Count | Should -Be 0
        @((Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results.outcome | Sort-Object -Unique) | Should -Be @('Deferred')
    }

    It 'skips device cleanup when it is turned off' {
        Add-DecomWorld
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -DeleteDevices 'false' | Out-Null
        @(Get-Call GET 'devices').Count | Should -Be 0
        @(Get-Call GET 'managedDevices').Count | Should -Be 0
    }

    It 'deletes only the Entra device in EntraOnly mode, without calling Intune' {
        Add-DecomWorld
        & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -DeleteDevices 'EntraOnly' | Out-Null
        @(Get-Call GET 'managedDevices').Count | Should -Be 0
        @(Get-Call DELETE 'v1\.0/devices/').Count | Should -Be 1
        $result = (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0]
        $result.outcome | Should -Be 'Done' -Because $result.detail
    }

    It 'rejects an unknown device cleanup mode' {
        { & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -DeleteDevices 'some' } | Should -Throw '*EntraOnly*'
    }

    Context 'ServiceNow' {
        BeforeEach {
            Add-DecomWorld
            $global:ReclaimsnCalls = [System.Collections.Generic.List[object]]::new()
            Mock Invoke-RestMethod {
                $global:ReclaimsnCalls.Add([pscustomobject]@{ Method = [string]$Method; Uri = [string]$Uri; Body = $Body })
                if ($Uri -match 'oauth_token\.do$') { return [pscustomobject]@{ access_token = 'sn-token' } }
                if ($Method -eq 'Get' -and $Uri -match 'cmdb_ci_computer') { return [pscustomobject]@{ result = @([pscustomobject]@{ sys_id = 'ci1'; name = 'AVD001'; install_status = '1' }) } }
                if ($Method -eq 'Get' -and $Uri -match 'sc_req_item') { return [pscustomobject]@{ result = @([pscustomobject]@{ sys_id = 'ritm1'; number = 'RITM001' }) } }
                return [pscustomobject]@{ result = @{} }
            }
            $script:decomArguments.ServiceNowInstanceUrl = 'https://example.service-now.com'
            $script:decomArguments.ServiceNowClientId = 'id'
            $script:decomArguments.ServiceNowClientSecret = 'secret'
            $script:decomArguments.ServiceNowEnabled = 'true'
        }

        It 'makes no ServiceNow call when the retirement switch is off, even with ServiceNow configured' -TestCases @(
            @{ Switch = 'false' }, @{ Switch = '$(AVD_RECLAIM_SERVICENOW_ENABLED)' }, @{ Switch = '' }
        ) {
            $script:decomArguments.ServiceNowEnabled = $Switch
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            $global:ReclaimsnCalls.Count | Should -Be 0
            $result = (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0]
            $result.outcome | Should -Be 'Done' -Because $result.detail
            $step = $result.steps | Where-Object step -EQ 'RetireCmdbCi'
            $step.outcome | Should -Be 'Skipped'
            $step.detail | Should -Match 'AVD_RECLAIM_SERVICENOW_ENABLED'
            @($result.steps | Where-Object step -EQ 'RitmWorkNote').Count | Should -Be 0
            @(Get-Call DELETE 'virtualMachines/AVD001\?').Count | Should -Be 1
        }

        It 'stops before touching any host when the switch is on but ServiceNow is not configured' {
            $script:decomArguments.ServiceNowInstanceUrl = '$(SN_INSTANCE_URL)'
            { & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments } | Should -Throw '*AVD_RECLAIM_SERVICENOW_ENABLED*'
            @(Get-MutatingCall).Count | Should -Be 0
        }

        It 'does not block <Mode> mode when the switch is on but ServiceNow is not configured' -TestCases @(
            @{ Mode = 'Report' }, @{ Mode = 'Notify' }
        ) {
            $script:decomArguments.ServiceNowInstanceUrl = '$(SN_INSTANCE_URL)'
            $script:decomArguments.Mode = $Mode
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments -WarningVariable warnings 3>$null | Out-Null
            "$warnings" | Should -Match 'Enforce mode would stop here'
            (Get-DecomResult).outcome | Should -Be 'WouldDo'
            $global:ReclaimsnCalls.Count | Should -Be 0
        }

        It 'retires the CMDB CI before deleting the VM and notes the RITM after' {
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments | Out-Null
            $ciPatch = @($global:ReclaimsnCalls | Where-Object { $_.Method -eq 'Patch' -and $_.Uri -match 'cmdb_ci_computer/ci1$' })
            $ciPatch.Count | Should -Be 1
            ($ciPatch[0].Body | ConvertFrom-Json).install_status | Should -Be '7'
            $note = @($global:ReclaimsnCalls | Where-Object { $_.Method -eq 'Patch' -and $_.Uri -match 'sc_req_item/ritm1$' })
            ($note[0].Body | ConvertFrom-Json).work_notes | Should -Match 'AVD001 was decommissioned'
        }

        It 'retires nothing when several CIs share the name' {
            Mock Invoke-RestMethod {
                if ($Uri -match 'oauth_token\.do$') { return [pscustomobject]@{ access_token = 't' } }
                if ($Method -eq 'Get' -and $Uri -match 'cmdb_ci_computer') { return [pscustomobject]@{ result = @(@{ sys_id = 'a'; name = 'AVD001' }, @{ sys_id = 'b'; name = 'avd001' }) } }
                if ($Method -eq 'Patch' -and $Uri -match 'cmdb_ci_computer') { throw 'test: must not patch' }
                return [pscustomobject]@{ result = @() }
            }
            & $script:decomScript -PlanPath (Write-DecomPlan) @script:decomArguments 3>$null | Out-Null
            $result = (Get-Content -LiteralPath $script:decomArguments.ResultPath -Raw | ConvertFrom-Json).results[0]
            ($result.steps | Where-Object step -EQ 'RetireCmdbCi').outcome | Should -Be 'Warning'
        }
    }
}

Describe 'Set-AvdReclaimExemption' {
    BeforeEach {
        Initialize-World
        $script:exemptArguments = @{ SubscriptionId = $script:sub; SessionHostResourceGroupName = 'rg-hosts'; VmName = 'AVD001'; Reason = 'On leave until March'; Ticket = 'INC0012345'; RequestedBy = 'tech@example.test'; Confirm = $false }
        Add-Route GET 'tags/default' -Body (ConvertTo-TestObject @{ properties = @{ tags = @{ ReclaimTaggedOn = '2026-11-01'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-08'; ReclaimExemptUntil = '2026-12-01'; ReclaimExemptReason = 'x' } } })
        Add-Route PATCH 'tags/default' -Body @{}
    }

    It 'sets the exemption with a dated reason and cancels a pending decommission' {
        Add-Route GET 'virtualMachines/AVD001\?api-version' -Body (Get-TestVm -Tags @{ ReclaimTaggedOn = '2026-11-01' })
        & $script:exemptScript @script:exemptArguments -Days 30 | Out-Null
        $patches = @(Get-Call PATCH | ForEach-Object { $_.Body | ConvertFrom-Json })
        $patches[0].operation | Should -Be 'Merge'
        $patches[0].properties.tags.ReclaimExemptUntil | Should -Be ([DateTime]::UtcNow.Date.AddDays(30).ToString('yyyy-MM-dd'))
        $patches[0].properties.tags.ReclaimExemptReason | Should -Match '^INC0012345; tech@example\.test; \d{4}-\d{2}-\d{2}; On leave until March$'
        $patches[1].operation | Should -Be 'Delete'
        @($patches[1].properties.tags.PSObject.Properties.Name | Sort-Object) | Should -Be @('ReclaimExpireOn', 'ReclaimNotifiedOn', 'ReclaimNotifiedUser', 'ReclaimTaggedOn')
    }

    It 'ends an exemption with 0 days' {
        Add-Route GET 'virtualMachines/AVD001\?api-version' -Body (Get-TestVm -Tags @{ ReclaimExemptUntil = '2026-12-01' })
        & $script:exemptScript @script:exemptArguments -Days 0 | Out-Null
        $patch = @(Get-Call PATCH)[0].Body | ConvertFrom-Json
        $patch.operation | Should -Be 'Delete'
        @($patch.properties.tags.PSObject.Properties.Name | Sort-Object) | Should -Be @('ReclaimExemptReason', 'ReclaimExemptUntil')
    }

    It 'refuses a VM this automation did not build' {
        Add-Route GET 'virtualMachines/AVD001\?api-version' -Body (Get-TestVm -Tags @{ ManagedBy = $null })
        { & $script:exemptScript @script:exemptArguments -Days 30 } | Should -Throw '*not built by this automation*'
        @(Get-MutatingCall).Count | Should -Be 0
    }

    It 'changes nothing with -WhatIf' {
        Add-Route GET 'virtualMachines/AVD001\?api-version' -Body (Get-TestVm)
        & $script:exemptScript @script:exemptArguments -Days 30 -WhatIf | Out-Null
        @(Get-MutatingCall).Count | Should -Be 0
    }

    It 'rejects <Name>' -TestCases @(
        @{ Name = 'more than 90 days'; Change = @{ Days = 91 } }
        @{ Name = 'a host name with a command'; Change = @{ Days = 5; VmName = 'AVD1;rm' } }
        @{ Name = 'a free-text ticket'; Change = @{ Days = 5; Ticket = 'see email' } }
        @{ Name = 'an empty reason'; Change = @{ Days = 5; Reason = '' } }
    ) {
        $arguments = $script:exemptArguments.Clone()
        foreach ($key in $Change.Keys) { $arguments[$key] = $Change[$key] }
        { & $script:exemptScript @arguments } | Should -Throw
    }
}

Describe 'Send-AvdReclaimReport' {
    BeforeEach {
        Initialize-World
        Add-Route POST 'sendMail$' -Status 202
        $script:reportPlan = Join-Path $TestDrive 'report-plan.json'
        @{ asOfDate = '2026-11-20'; settings = @{ camperThreshold = 3 }; orphanSessionHosts = @()
           hosts = @(
               @{ VmName = 'AVD001'; AssignedUser = 'a@example.test'; Action = 'Flag'; TagCount = 2 },
               @{ VmName = 'AVD002'; AssignedUser = 'b@example.test'; Action = 'None'; TagCount = 0 }
           ) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:reportPlan
        $script:reportNotice = Join-Path $TestDrive 'report-notice.json'
        @{ results = @(@{ vmName = 'AVD001'; action = 'Flag'; outcome = 'Done'; detail = 'Notified | ok' }) } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $script:reportNotice
        $script:reportArguments = @{ PlanPath = $script:reportPlan; NoticeResultPath = $script:reportNotice; Workload = 'test'; SenderMailbox = 'n@example.test'; EucMailbox = 'euc@example.test'; SummaryPath = (Join-Path $TestDrive 'summary.md'); Confirm = $false }
    }

    It 'lists campers, counting today''s flag, and emails a digest when something changed' {
        & $script:reportScript @script:reportArguments -Mode Notify | Out-Null
        $summary = Get-Content -LiteralPath $script:reportArguments.SummaryPath -Raw
        $summary | Should -Match '\| AVD001 \| a@example.test \| 3 \| Flag \|'
        $summary | Should -Match 'Notified \\\| ok'
        @(Get-Call POST 'sendMail$').Count | Should -Be 1
    }

    It 'sends no digest in Report mode' {
        & $script:reportScript @script:reportArguments -Mode Report | Out-Null
        $global:Reclaimcalls.Count | Should -Be 0
    }
}

Describe 'Reclaim pipelines' {
    BeforeAll {
        $script:reclaimYaml = Get-Content -LiteralPath (Join-Path $script:repoRoot 'pipelines/azure-pipelines-avd-reclaim.yml') -Raw
        $script:exemptYaml = Get-Content -LiteralPath (Join-Path $script:repoRoot 'pipelines/azure-pipelines-avd-reclaim-exempt.yml') -Raw
    }

    It 'runs daily on main even without changes, and never on push or PR' {
        $script:reclaimYaml | Should -Match '(?m)^trigger: none'
        $script:reclaimYaml | Should -Match '(?m)^pr: none'
        $script:reclaimYaml | Should -Match "(?s)schedules:.*?- cron: '0 6 \* \* \*'.*?include:\s+- main\s+always: true"
    }

    It 'builds one independent stage per workload with that workload''s variable group' {
        $script:reclaimYaml | Should -Match ([regex]::Escape('${{ each workload in parameters.workloads }}:'))
        $script:reclaimYaml | Should -Match ([regex]::Escape("- stage: Reclaim_`${{ replace(workload, '-', '_') }}"))
        $script:reclaimYaml | Should -Match '(?s)- stage: Reclaim_.*?dependsOn: \[\]'
        $script:reclaimYaml | Should -Match ([regex]::Escape('- group: avd-prod-${{ workload }}'))
    }

    It 'runs every Azure step on the reclaim connection' {
        foreach ($yaml in $script:reclaimYaml, $script:exemptYaml) {
            $connections = @([regex]::Matches($yaml, 'azureSubscription: (.+)') | ForEach-Object { $_.Groups[1].Value.Trim() } | Sort-Object -Unique)
            $connections | Should -Be @('$(AVD_RECLAIM_SERVICE_CONNECTION)')
        }
    }

    It 'orders plan, notice, decommission, and report, and confirms the decommission non-interactively' {
        $order = 'Get-AvdReclaimPlan.ps1', 'Invoke-AvdReclaimNotice.ps1', 'Remove-AvdReclaimedSessionHost.ps1', 'Send-AvdReclaimReport.ps1' | ForEach-Object { $script:reclaimYaml.IndexOf($_) }
        $order | Should -Be ($order | Sort-Object)
        $order[0] | Should -BeGreaterThan 0
        $script:reclaimYaml | Should -Match "(?s)Remove-AvdReclaimedSessionHost\.ps1'.*?-Confirm:\`$false"
    }

    It 'reads Key Vault only in SMTP mode and loads ServiceNow only when enabled' {
        # Also only with a vault name: an anonymous relay needs no Key Vault.
        $script:reclaimYaml | Should -Match "(?s)task: AzureKeyVault@2.*?condition: and\(succeeded\(\), eq\(variables\['AVD_RECLAIM_MAIL_MODE'\], 'Smtp'\), ne\(variables\['AVD_RECLAIM_KEY_VAULT_NAME'\], ''\)\)"
        $script:reclaimYaml | Should -Match ([regex]::Escape("`${{ if eq(parameters.serviceNowEnabled, true) }}:"))
    }

    It 'calls only scripts that exist, and passes every value through env' {
        foreach ($yaml in $script:reclaimYaml, $script:exemptYaml) {
            $paths = @([regex]::Matches($yaml, "'(scripts/[^']+)'") | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique)
            $paths.Count | Should -BeGreaterThan 0
            foreach ($path in $paths) { Join-Path $script:repoRoot $path | Should -Exist }
            # No macro or parameter inside inline script text.
            $inline = [regex]::Matches($yaml, '(?s)inlineScript: \|(.*?)(?=\r?\n\s*- task:|\r?\n\s*#|\z)') | ForEach-Object { $_.Groups[1].Value }
            foreach ($block in $inline) {
                $block | Should -Not -Match '\$\(' -Because 'values reach scripts through env, never through script text'
                $block | Should -Not -Match '\$\{\{'
            }
        }
    }

    It 'passes the ServiceNow retirement switch to the decommission step' {
        $script:reclaimYaml | Should -Match ([regex]::Escape('SERVICENOW_ENABLED: $(AVD_RECLAIM_SERVICENOW_ENABLED)'))
        $script:reclaimYaml | Should -Match "(?s)Remove-AvdReclaimedSessionHost\.ps1'.*?-ServiceNowEnabled \`$env:SERVICENOW_ENABLED"
        $example = Get-Content -LiteralPath (Join-Path $script:repoRoot 'config/avd-prod-reclaim.variables.example.yml') -Raw
        $example | Should -Match "(?m)^\s+AVD_RECLAIM_SERVICENOW_ENABLED: 'false'"
    }

    It 'passes the simulated date only through the guarded plan step' {
        $script:reclaimYaml | Should -Match "(?m)^  - name: asOfDate\r?\n(    .*\r?\n)*?    default: none\r?$"
        $script:reclaimYaml | Should -Match ([regex]::Escape('AS_OF_DATE: ${{ parameters.asOfDate }}'))
        $script:reclaimYaml | Should -Match ([regex]::Escape('ALLOW_DATE_OVERRIDE: $(AVD_RECLAIM_ALLOW_DATE_OVERRIDE)'))
        $script:reclaimYaml | Should -Match ([regex]::Escape('-AllowDateOverride $env:ALLOW_DATE_OVERRIDE'))
        @([regex]::Matches($script:reclaimYaml, 'parameters\.asOfDate')).Count | Should -Be 1
    }

    # Lab finding 2026-12-02: a connection named only in the stage-level
    # workload group fails at compile time ("could not be found").
    It 'takes the service connection from the pipeline-level reclaim group, never a workload group' {
        $script:reclaimYaml | Should -Match '(?m)^variables:\r?\n(  #.*\r?\n)*  - group: avd-prod-reclaim'
        $workloadExample = Get-Content -LiteralPath (Join-Path $script:repoRoot 'config/avd-prod-workload.variables.example.yml') -Raw
        $reclaimExample = Get-Content -LiteralPath (Join-Path $script:repoRoot 'config/avd-prod-reclaim.variables.example.yml') -Raw
        $workloadExample | Should -Not -Match '(?m)^\s+AVD_RECLAIM_SERVICE_CONNECTION:'
        $reclaimExample | Should -Match '(?m)^\s+AVD_RECLAIM_SERVICE_CONNECTION:'
    }

    It 'publishes the run records even when a step fails' {
        $script:reclaimYaml | Should -Match '(?s)task: PublishPipelineArtifact@1.*?condition: always\(\)'
        # Lab finding: when Plan fails nothing creates the folder, so the
        # summary step must, or the publish step fails as well.
        $script:reclaimYaml | Should -Match '(?s)if \(-not \(Test-Path -LiteralPath \$plan\)\) \{.*?New-Item -ItemType Directory -Path \$env:RECLAIM_DIRECTORY -Force'
    }
}

AfterAll {
    Get-Variable -Scope Global -Name 'Reclaim*' -ErrorAction SilentlyContinue | Remove-Variable -Scope Global -Force
}
