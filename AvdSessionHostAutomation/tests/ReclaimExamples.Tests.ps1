#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0'; MaximumVersion = '5.99.99' }

# The offline mock and the read-only dry run in examples/. The mock runs the
# real reclaim scripts end to end, so these are also whole-pipeline tests.

BeforeAll {
    $script:examples = Join-Path (Split-Path -Parent $PSScriptRoot) 'examples'
    $script:mock = Join-Path $script:examples 'Invoke-AvdReclaimMock.ps1'
    $script:dryRun = Join-Path $script:examples 'Invoke-AvdReclaimDryRun.example.ps1'
    $script:start = [datetime]'2026-11-20'
    function Read-Result([string]$Directory, [string]$Name, [int]$Day = 1) {
        return (Get-Content -LiteralPath (Join-Path $Directory ("day-{0:00}/$Name" -f $Day)) -Raw | ConvertFrom-Json).results
    }
    function Get-Change([string]$Directory) { return @(Import-Csv -LiteralPath (Join-Path $Directory 'calls.csv')) }
}

Describe 'Invoke-AvdReclaimMock' {
    BeforeEach { $script:out = Join-Path $TestDrive ([guid]::NewGuid().ToString('N')) }

    It 'decommissions the due desktops and decides access from the AVD assignment' {
        & $script:mock -StartDate $script:start -OutputDirectory $script:out 3>$null | Out-Null
        $results = Read-Result $script:out 'reclaim-decom.json'
        @($results | Where-Object outcome -EQ 'Done').vmName | Should -Be @('AVD0000006', 'AVD0000007', 'AVD0000009', 'AVD0000016')
        ($results | Where-Object vmName -EQ 'AVD0000010').outcome | Should -Be 'Skipped'
        $members = @(Get-Change $script:out | Where-Object Target -Like '*/members/*').Target
        $members.Count | Should -Be 2
        $members -join ' ' | Should -Match 'id-finley'
        $members -join ' ' | Should -Match 'id-harper'
        @(Get-Change $script:out | Where-Object Method -EQ 'SERVICENOW').Count | Should -Be 0
        # Not registered, unreadable exemption, locked: not one change.
        @(Get-Change $script:out | Where-Object Target -Match 'AVD00000(17|18|19)').Count | Should -Be 0
    }

    It 'changes nothing in Report mode, even with an unfinished ServiceNow setup' {
        & $script:mock -StartDate $script:start -Mode Report -ServiceNow OnWithoutCredentials -OutputDirectory $script:out 3>$null | Out-Null
        @(Get-Change $script:out).Count | Should -Be 0
    }

    It 'stops Enforce before any decommission when ServiceNow is on without credentials' {
        { & $script:mock -StartDate $script:start -ServiceNow OnWithoutCredentials -OutputDirectory $script:out 3>$null | Out-Null } | Should -Throw '*AVD_RECLAIM_SERVICENOW_ENABLED*'
        @(Get-Change $script:out | Where-Object Method -EQ 'DELETE').Count | Should -Be 0
    }

    It 'updates ServiceNow when the switch is on' {
        & $script:mock -StartDate $script:start -ServiceNow On -OutputDirectory $script:out 3>$null | Out-Null
        @(Get-Change $script:out | Where-Object Target -Like 'cmdb_ci_computer/*').Count | Should -Be 4
    }

    It 'takes an idle desktop from notice to removal over nine days' {
        & $script:mock -StartDate $script:start -Days 9 -OutputDirectory $script:out 3>$null | Out-Null
        @(Read-Result $script:out 'reclaim-notice.json' 1 | Where-Object vmName -EQ 'AVD0000002').outcome | Should -Be 'Done'
        @(Read-Result $script:out 'reclaim-decom.json' 8 | Where-Object vmName -EQ 'AVD0000002').Count | Should -Be 0
        @(Read-Result $script:out 'reclaim-decom.json' 9 | Where-Object vmName -EQ 'AVD0000002').outcome | Should -Be 'Done'
    }

    It 'keeps the desktop registered and retries it when the group permission is missing' {
        & $script:mock -StartDate $script:start -Days 2 -FailOn 'DELETE .*/groups/' -OutputDirectory $script:out 3>$null | Out-Null
        foreach ($day in 1, 2) { @(Read-Result $script:out 'reclaim-decom.json' $day | Where-Object vmName -EQ 'AVD0000006').outcome | Should -Be 'Failed' }
        @(Get-Change $script:out | Where-Object { $_.Method -eq 'DELETE' -and $_.Target -match '(virtualMachines|sessionHosts)/AVD0000006[^/]*$' }).Count | Should -Be 0
    }

    It 'leaves no replaced command behind in the session' {
        & $script:mock -StartDate $script:start -OutputDirectory $script:out 3>$null | Out-Null
        foreach ($name in 'Invoke-RestMethod', 'Start-Sleep') { (Get-Command -Name $name).CommandType | Should -Be 'Cmdlet' }
    }
}

Describe 'Invoke-AvdReclaimDryRun example' {
    BeforeAll {
        $script:values = @{
            SubscriptionId = '11111111-1111-1111-1111-111111111111'; SessionHostResourceGroup = 'rg-hosts'; PlatformResourceGroup = 'rg-avd'
            HostPoolName = 'vdpool-test'; DesktopAppGroupName = 'vdag-test'; UserAccessMode = 'Direct'; AccessGroupId = ''; SelfDeallocateRoleId = ''
            SenderMailbox = 'n@example.test'; EucMailbox = 'euc@example.test'; IdleDays = '30'; NoticeDays = '7'; CamperThreshold = '3'
            MaxNewFlagsPerRun = '50'; MaxDecomPerRun = '10'; DeleteDevices = 'true'
        }
        function az { }
        Mock az { $global:LASTEXITCODE = 0; '{"accessToken":"test"}' }
    }

    It 'refuses to run with unfilled placeholders' {
        { & $script:dryRun -ReportDirectory $TestDrive } | Should -Throw '*Replace the placeholders*'
    }

    It 'sends only reads, and reports the notice and whose access would go' {
        Mock Invoke-RestMethod {
            # -StatusCodeVariable sets a variable in the calling function. How
            # many scopes up that is depends on Pester, so set it wherever it
            # exists. The notice step runs with -WhatIf, which Set-Variable obeys.
            for ($level = 1; $level -lt 60; $level++) {
                try { if (Get-Variable -Name $StatusCodeVariable -Scope $level -ErrorAction SilentlyContinue) { Set-Variable -Name $StatusCodeVariable -Value 200 -Scope $level -WhatIf:$false } }
                catch { break }
            }
            $rg = '/subscriptions/11111111-1111-1111-1111-111111111111/resourceGroups'
            $pool = "$rg/rg-avd/providers/Microsoft.DesktopVirtualization/hostPools/vdpool-test"
            $vmRoot = "$rg/rg-hosts/providers/Microsoft.Compute/virtualMachines"
            $due = @{ ManagedBy = 'AvdProduction'; ReclaimTaggedOn = '2026-11-01'; ReclaimNotifiedOn = '2026-11-01'; ReclaimNotifiedUser = 'user1@example.test'; ReclaimExpireOn = '2026-11-08'; ReclaimTagCount = '1' }
            $makeVm = { param($Name, $Tags) @{ id = "$vmRoot/$Name"; name = $Name; tags = $Tags; properties = @{ instanceView = @{ statuses = @(@{ code = 'PowerState/deallocated' }) } } } }
            $makeHost = { param($Name) @{ id = "$pool/sessionHosts/$Name.example.test"; name = "vdpool-test/$Name.example.test"; properties = @{ lastHeartBeat = '2026-09-01T00:00:00Z'; sessions = 0; assignedUser = 'user1@example.test'; resourceId = "$vmRoot/$Name" } } }
            $answer = switch -Regex ([Uri]::UnescapeDataString([string]$Uri)) {
                '/\$batch$' { @{ responses = @(@{ id = '0'; status = 200; body = @{ displayName = 'User One'; givenName = 'User'; mail = 'user1@example.test'; accountEnabled = $true } }) }; break }
                '/users/' { @{ id = 'u1' }; break }
                '/tags/default\?' { @{ properties = @{ tags = @{ ManagedBy = 'AvdProduction' } } }; break }
                '/locks\?' { @{ value = @() }; break }
                '/resources\?' { @{ value = @() }; break }
                'DesktopVirtualization/hostPools\?' { @{ value = @(@{ id = $pool; name = 'vdpool-test'; properties = @{ hostPoolType = 'Personal' } }) }; break }
                '/sessionHosts\?' { @{ value = @((& $makeHost 'AVD001'), (& $makeHost 'AVD002')) }; break }
                '/sessionHosts/AVD001' { & $makeHost 'AVD001'; break }
                '/hostPools/vdpool-test\?' { @{ properties = @{ hostPoolType = 'Personal' } }; break }
                '/virtualMachines\?' { @{ value = @((& $makeVm 'AVD001' $due), (& $makeVm 'AVD002' @{ ManagedBy = 'AvdProduction' })) }; break }
                '/virtualMachines/AVD001\?' { & $makeVm 'AVD001' $due; break }
                default { throw "Unexpected call in test: $Method $Uri" }
            }
            $answer | ConvertTo-Json -Depth 20 | ConvertFrom-Json
        }
        $output = (& $script:dryRun -Workload $script:values -AsOfDate '2026-11-20' -ReportDirectory $TestDrive) -join "`n"
        $output | Should -Match 'AVD002: to user1@example\.test'
        $output | Should -Match 'User access stays: user1@example\.test has another desktop: AVD002 in vdpool-test, assigned in AVD'
        $output | Should -Match 'Nothing was changed'
        Should -Invoke Invoke-RestMethod -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' -and $Uri -notlike '*$batch' }
    }

    It 'has a check that blocks changes and never runs a step without -WhatIf' {
        $text = Get-Content -LiteralPath $script:dryRun -Raw
        foreach ($step in 'Invoke-AvdReclaimNotice.ps1', 'Remove-AvdReclaimedSessionHost.ps1') {
            $text | Should -Match "(?s)& \(Join-Path \`$scriptsRoot '$([regex]::Escape($step))'\)(?:[^\n]*``\r?\n)*[^\n]*-WhatIf\r?\n"
        }
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($script:dryRun, [ref]$null, [ref]$null)
        $guard = $ast.Find({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $args[0].Name -eq 'Invoke-ReadOnlyHttp' }, $true)
        Set-Variable -Name sendRequest -Value { 'sent' }
        . ([scriptblock]::Create($guard.Extent.Text))
        $batch = 'https://graph.microsoft.com/v1.0/$batch'
        Invoke-ReadOnlyHttp -Method GET -Uri 'https://x' | Should -Be 'sent'
        Invoke-ReadOnlyHttp -Method POST -Uri $batch -JsonBody '{"requests":[{"method":"GET"}]}' | Should -Be 'sent'
        { Invoke-ReadOnlyHttp -Method POST -Uri $batch -JsonBody '{"requests":[{"method":"GET"},{"method":"DELETE"}]}' } | Should -Throw '*refused*'
        foreach ($method in 'POST', 'PATCH', 'PUT', 'DELETE') { { Invoke-ReadOnlyHttp -Method $method -Uri 'https://x' } | Should -Throw '*refused*' }
    }
}
