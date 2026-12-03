#requires -Version 5.1
#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

<#
    Offline tests for the Entra stale-device scripts. Microsoft Graph is replaced by an
    in-memory fake tenant: no network, no sign-in, no real changes.
#>

BeforeAll {
    $script:EntraDir = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'entra'

    # The in-memory tenant. A plain variable (not $script:) on purpose: the fake Graph is called
    # from inside the script under test, where $script: means that script's own scope.
    $FakeTenant = @{}

    # Stand-ins for the Graph SDK commands, so the tests run without the module installed.
    function Get-MgContext { }
    function Connect-MgGraph { }
    function Invoke-MgGraphRequest {
        param($Method, $Uri, $OutputType, $Body, $ContentType)
        throw "Invoke-MgGraphRequest was not mocked: $Method $Uri $OutputType $Body $ContentType"
    }

    function Get-Ago {
        param([int]$Days)
        (Get-Date).ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-ddTHH:mm:ssZ')
    }

    function Get-Stamp {
        param([int]$Days)
        'STALE-DISABLED ' + (Get-Date).ToUniversalTime().AddDays(-$Days).ToString('yyyy-MM-dd')
    }

    function Add-FakeDevice {
        # -SignIn / -IntuneSync are "days ago"; leave -IntuneSync out for a device not in Intune.
        param(
            [string]$Name, [string]$Trust = 'AzureAd', [string]$Os = 'Windows',
            $SignIn = $null, $IntuneSync = $null, [bool]$Enabled = $true,
            [string]$Stamp, [switch]$Autopilot, [int]$Registered = 400
        )
        $deviceId   = [guid]::NewGuid().ToString()
        $attributes = @{}
        foreach ($n in 1..15) { $attributes["extensionAttribute$n"] = $null }
        if ($Stamp) { $attributes.extensionAttribute15 = $Stamp }
        $physicalIds = @('[HWID]:h:1')
        if ($Autopilot) { $physicalIds += '[ZTDID]:abc' }
        $signInDate = $null
        if ($null -ne $SignIn) { $signInDate = Get-Ago $SignIn }

        $FakeTenant.Devices.Add(@{
            id = [guid]::NewGuid().ToString(); deviceId = $deviceId.ToUpperInvariant(); displayName = $Name
            accountEnabled = $Enabled; operatingSystem = $Os; operatingSystemVersion = '10.0'; trustType = $Trust
            isManaged = $null; isCompliant = $null; approximateLastSignInDateTime = $signInDate
            registrationDateTime = (Get-Ago $Registered); createdDateTime = (Get-Ago $Registered)
            onPremisesSyncEnabled = $null; physicalIds = $physicalIds; extensionAttributes = $attributes
            deviceOwnership = 'Company'
        })
        if ($null -ne $IntuneSync) {
            $FakeTenant.Managed.Add(@{
                id = "m-$Name-$($FakeTenant.Managed.Count)"; azureADDeviceId = $deviceId; deviceName = $Name
                lastSyncDateTime = (Get-Ago $IntuneSync); managementAgent = 'mdm'; complianceState = 'compliant'
                serialNumber = "SN-$Name"; userPrincipalName = 'user@example.test'
            })
        }
    }

    function Get-FakeDevice {
        # The leading comma keeps the result an array: a lone hashtable would otherwise be
        # unwrapped, and .Count / [0] would then act on the hashtable itself.
        param([string]$Name)
        , @($FakeTenant.Devices | Where-Object { $_.displayName -eq $Name })
    }

    function ConvertTo-GraphObject {
        param($Value)
        $Value | ConvertTo-Json -Depth 6 | ConvertFrom-Json
    }

    function Invoke-FakeGraph {
        # Answers the Graph calls the scripts make, from the in-memory tenant.
        param($Method, $Uri, $Body)
        if ($Method -ne 'GET') { $FakeTenant.Writes.Add("$Method $Uri") }
        $notFound = 'Response status code does not indicate success: NotFound (Not Found).'

        if ($Uri -match '/devices/([0-9a-fA-F-]{36})') {
            $objectId = $Matches[1]
            $device   = $FakeTenant.Devices | Where-Object { $_.id -eq $objectId }
            if (-not $device) { throw $notFound }
            if ($Method -eq 'GET') { return ConvertTo-GraphObject $device }
            if ($Method -eq 'PATCH') {
                $change = $Body | ConvertFrom-Json
                $device.accountEnabled = $change.accountEnabled
                foreach ($property in $change.extensionAttributes.PSObject.Properties) {
                    $device.extensionAttributes[$property.Name] = $property.Value
                }
                return
            }
            if ($Method -eq 'DELETE') { [void]$FakeTenant.Devices.Remove($device); return }
        }
        if ($Method -ne 'GET') { throw "Unexpected write: $Method $Uri" }

        if ($Uri -match "recoveryKeys\?.*deviceId eq '([^']+)'") {
            $device = $FakeTenant.Devices | Where-Object { $_.deviceId -eq $Matches[1] }
            if ($device.displayName -eq $FakeTenant.RecoveryDenied) {
                throw 'Response status code does not indicate success: Forbidden (Forbidden).'
            }
            $keys = @()
            if ($device.displayName -eq $FakeTenant.RecoveryHolder) { $keys = @(@{ id = 'key-1'; createdDateTime = (Get-Ago 300) }) }
            return ConvertTo-GraphObject @{ value = $keys }
        }
        if ($Uri -match 'recoveryKeys/key-1') { return [pscustomobject]@{ id = 'key-1'; key = '111111-222222' } }
        if ($Uri -match 'deviceLocalCredentials/([^?]+)') {
            $device = $FakeTenant.Devices | Where-Object { $_.deviceId -eq $Matches[1] }
            if ($device.displayName -ne $FakeTenant.RecoveryHolder) { throw $notFound }
            $encoded = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes('FakeLapsValue'))
            return ConvertTo-GraphObject @{ credentials = @(@{ accountName = 'Administrator'; backupDateTime = (Get-Ago 20); passwordBase64 = $encoded }) }
        }

        # Collections are served in two pages to exercise @odata.nextLink.
        if ($Uri -like '*managedDevices*') {
            if ($FakeTenant.IntuneDenied) { throw 'Response status code does not indicate success: Unauthorized (Unauthorized).' }
            $all = $FakeTenant.Managed.ToArray()
        }
        else {
            $all = $FakeTenant.Devices.ToArray()
        }
        if ($Uri -like '*PAGE2*') { return ConvertTo-GraphObject @{ value = @($all | Select-Object -Skip 5) } }
        return ConvertTo-GraphObject @{ value = @($all | Select-Object -First 5); '@odata.nextLink' = "$Uri&PAGE2" }
    }

    function Invoke-CleanupScript {
        param([string]$Name, [hashtable]$Arguments = @{})
        $Arguments.OutputDirectory = $script:Out
        $Arguments.LogDirectory    = Join-Path $script:Out 'Logs'
        & (Join-Path $script:EntraDir $Name) @Arguments 3>$null 6>$null
    }

    function Get-LatestCsv {
        param([string]$Prefix)
        (Get-ChildItem -LiteralPath $script:Out -Filter "$Prefix-*.csv" | Sort-Object Name | Select-Object -Last 1).FullName
    }

    function Get-ActionMap {
        # DisplayName -> value of one column, from a discovery or results CSV.
        param([string]$Prefix, [string]$Column)
        $map = @{}
        foreach ($row in (Import-Csv -LiteralPath (Get-LatestCsv $Prefix))) { $map[$row.DisplayName] = $row.$Column }
        $map
    }

    function Set-CsvAction {
        # Simulates a reviewer re-marking rows in the discovery CSV.
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test helper that edits a CSV in the Pester TestDrive only.')]
        param([string]$Path, [string[]]$Name, [string]$Action)
        $rows = Import-Csv -LiteralPath $Path
        foreach ($row in $rows) { if ($Name -contains $row.DisplayName) { $row.Action = $Action } }
        $rows | Export-Csv -LiteralPath $Path -NoTypeInformation
    }
}

Describe 'Stale Entra device scripts' {
    BeforeEach {
        $FakeTenant.Devices        = New-Object System.Collections.Generic.List[hashtable]
        $FakeTenant.Managed        = New-Object System.Collections.Generic.List[hashtable]
        $FakeTenant.Writes         = New-Object System.Collections.Generic.List[string]
        $FakeTenant.RecoveryHolder = 'DIS-OLD'
        $FakeTenant.RecoveryDenied = 'DIS-DENIED'
        $FakeTenant.IntuneDenied   = $false
        $script:Out            = Join-Path $TestDrive ([guid]::NewGuid().ToString())

        Add-FakeDevice -Name 'JOINED-OK'      -SignIn 20  -IntuneSync 2
        Add-FakeDevice -Name 'JOINED-RESCUED' -SignIn 150 -IntuneSync 5
        Add-FakeDevice -Name 'JOINED-STALE'   -SignIn 200 -IntuneSync 180
        Add-FakeDevice -Name 'JOINED-NOMDM'   -SignIn 3
        Add-FakeDevice -Name 'IPHONE-NOMDM'   -SignIn 3   -Trust 'Workplace' -Os 'iOS'
        Add-FakeDevice -Name 'REG-STALE'      -SignIn 300 -Trust 'Workplace'
        Add-FakeDevice -Name 'ANDROID'        -SignIn 500 -Trust 'Workplace' -Os 'Android'
        Add-FakeDevice -Name 'HYBRID'         -SignIn 500 -Trust 'ServerAd'
        Add-FakeDevice -Name 'OTHER-ATTR'     -SignIn 200 -IntuneSync 200 -Stamp 'CostCentre42'
        Add-FakeDevice -Name 'DIS-OLD'        -SignIn 200 -IntuneSync 200 -Enabled $false -Stamp (Get-Stamp 40)
        Add-FakeDevice -Name 'DIS-DENIED'     -SignIn 200 -IntuneSync 200 -Enabled $false -Stamp (Get-Stamp 40)
        Add-FakeDevice -Name 'DIS-AUTOPILOT'  -SignIn 200 -IntuneSync 200 -Enabled $false -Stamp (Get-Stamp 40) -Autopilot
        Add-FakeDevice -Name 'DIS-NEW'        -SignIn 200 -IntuneSync 200 -Enabled $false -Stamp (Get-Stamp 5)
        Add-FakeDevice -Name 'DIS-NOSTAMP'    -SignIn 200 -IntuneSync 200 -Enabled $false
        Add-FakeDevice -Name 'SHARED-NAME'    -SignIn 2   -IntuneSync 2
        Add-FakeDevice -Name 'SHARED-NAME'    -SignIn 300 -IntuneSync 300

        Mock Import-Module { }
        Mock Get-MgContext { [pscustomobject]@{ TenantId = '11111111-1111-1111-1111-111111111111'; Account = 'admin@example.test' } }
        Mock Connect-MgGraph { throw 'Connect-MgGraph must not be called when a session exists' }
        Mock Invoke-MgGraphRequest { Invoke-FakeGraph -Method $Method -Uri $Uri -Body $Body }
    }

    Context 'Get-StaleEntraDevices.ps1' {
        It 'proposes the expected action for every kind of device and writes nothing' {
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1'
            $action = Get-ActionMap 'StaleEntraDevices' 'Action'

            $action['JOINED-OK']      | Should -Be 'Active'
            $action['JOINED-RESCUED'] | Should -Be 'Active'      # stale in Entra, active in Intune
            $action['JOINED-STALE']   | Should -Be 'Disable'
            $action['JOINED-NOMDM']   | Should -Be 'Review'      # Entra joined, not in Intune
            $action['IPHONE-NOMDM']   | Should -Be 'Review'      # iOS, not in Intune
            $action['REG-STALE']      | Should -Be 'Disable'
            $action['ANDROID']        | Should -Be 'OutOfScope'
            $action['HYBRID']         | Should -Be 'Skip'        # owned by AD
            $action['DIS-OLD']        | Should -Be 'Delete'
            $action['DIS-AUTOPILOT']  | Should -Be 'Review'      # must be deregistered first
            $action['DIS-NEW']        | Should -Be 'Wait'
            $action['DIS-NOSTAMP']    | Should -Be 'Disable'     # needs the stamp to start the clock

            $FakeTenant.Writes.Count | Should -Be 0
        }

        It 'flags devices that share a display name and identifies the newest' {
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1'
            $rows = @(Import-Csv -LiteralPath (Get-LatestCsv 'StaleEntraDevices') | Where-Object { $_.DisplayName -eq 'SHARED-NAME' })

            $rows.Count | Should -Be 2
            $rows | ForEach-Object { $_.SameNameCount | Should -Be '2' }
            @($rows | Where-Object { $_.NewestOfName -eq 'True' }).Count | Should -Be 1
            ($rows | Where-Object { $_.NewestOfName -eq 'True' }).Action | Should -Be 'Active'
            ($rows | Where-Object { $_.NewestOfName -eq 'False' }).Action | Should -Be 'Disable'
        }

        It 'treats a hybrid device as an orphan only when the AD list proves its computer is gone' {
            $adCsv = Join-Path $TestDrive 'ad.csv'
            "Name,ObjectGuid`nSOMETHING-ELSE,22222222-2222-2222-2222-222222222222" | Set-Content -LiteralPath $adCsv
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1' @{ AdComputerCsv = $adCsv }
            (Get-ActionMap 'StaleEntraDevices' 'Action')['HYBRID'] | Should -Be 'Disable'

            "Name,ObjectGuid`nHYBRID,$((Get-FakeDevice 'HYBRID')[0].deviceId)" | Set-Content -LiteralPath $adCsv
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1' @{ AdComputerCsv = $adCsv }
            (Get-ActionMap 'StaleEntraDevices' 'Action')['HYBRID'] | Should -Be 'Skip'
        }

        It 'stops rather than treating every device as unmanaged when Intune cannot be read' {
            $FakeTenant.IntuneDenied = $true
            { Invoke-CleanupScript 'Get-StaleEntraDevices.ps1' } | Should -Throw '*Could not read Intune managed devices*'
        }

        It 'does not evaluate the not-in-Intune rule with -SkipIntune' {
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1' @{ SkipIntune = $true }
            (Get-ActionMap 'StaleEntraDevices' 'Action')['JOINED-NOMDM'] | Should -Be 'Active'
            Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly -ParameterFilter { $Uri -like '*managedDevices*' }
        }
    }

    Context 'Disable-StaleEntraDevices.ps1' {
        BeforeEach {
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1'
            $script:Csv = Get-LatestCsv 'StaleEntraDevices'
        }

        It 'changes nothing without -Execute' {
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv }
            $FakeTenant.Writes.Count | Should -Be 0
            (Get-ActionMap 'DisableResults' 'Outcome')['JOINED-STALE'] | Should -Be 'WouldDisable'
            (Get-ActionMap 'DisableResults' 'Outcome')['DIS-NOSTAMP']  | Should -Be 'WouldStamp'
        }

        It 'changes nothing with -Execute -WhatIf and still reports the plan' {
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; WhatIf = $true }
            $FakeTenant.Writes.Count | Should -Be 0
            (Get-ActionMap 'DisableResults' 'Outcome')['JOINED-STALE'] | Should -Be 'WouldDisable'
        }

        It 'disables and stamps stale devices with -Execute' {
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            $today = 'STALE-DISABLED ' + (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')

            foreach ($name in 'JOINED-STALE', 'REG-STALE', 'DIS-NOSTAMP') {
                $device = (Get-FakeDevice $name)[0]
                $device.accountEnabled | Should -BeFalse
                $device.extensionAttributes.extensionAttribute15 | Should -Be $today
            }
            (Get-FakeDevice 'JOINED-OK')[0].accountEnabled | Should -BeTrue
            @($FakeTenant.Writes | Where-Object { $_ -notlike 'PATCH *' }).Count | Should -Be 0
        }

        It 'skips a device that came back online after discovery' {
            (Get-FakeDevice 'JOINED-STALE')[0].approximateLastSignInDateTime = Get-Ago 1
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            (Get-FakeDevice 'JOINED-STALE')[0].accountEnabled | Should -BeTrue
            (Get-ActionMap 'DisableResults' 'Outcome')['JOINED-STALE'] | Should -Be 'Skipped'
        }

        It 'refuses hybrid devices and attributes that hold another value, even if the CSV says Disable' {
            Set-CsvAction -Path $script:Csv -Name 'HYBRID', 'OTHER-ATTR' -Action 'Disable'
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            (Get-FakeDevice 'HYBRID')[0].accountEnabled | Should -BeTrue
            (Get-FakeDevice 'OTHER-ATTR')[0].extensionAttributes.extensionAttribute15 | Should -Be 'CostCentre42'
            (Get-FakeDevice 'OTHER-ATTR')[0].accountEnabled | Should -BeTrue
        }

        It 'is a no-op when run a second time' {
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            $FakeTenant.Writes.Clear()
            Invoke-CleanupScript 'Disable-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            $FakeTenant.Writes.Count | Should -Be 0
        }
    }

    Context 'Remove-StaleEntraDevices.ps1' {
        BeforeEach {
            Invoke-CleanupScript 'Get-StaleEntraDevices.ps1'
            $script:Csv = Get-LatestCsv 'StaleEntraDevices'
        }

        It 'changes nothing without -Execute' {
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv }
            $FakeTenant.Writes.Count | Should -Be 0
            (Get-ActionMap 'RemoveResults' 'Outcome')['DIS-OLD'] | Should -Be 'WouldDelete'
        }

        It 'changes nothing with -Execute -WhatIf' {
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; WhatIf = $true }
            $FakeTenant.Writes.Count | Should -Be 0
            (Get-FakeDevice 'DIS-OLD').Count | Should -Be 1
        }

        It 'deletes an eligible device and saves its recovery secrets first' {
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }

            (Get-FakeDevice 'DIS-OLD').Count | Should -Be 0
            $secrets = @(Import-Csv -LiteralPath (Get-LatestCsv 'Recovery'))
            ($secrets | Where-Object { $_.Type -eq 'BitLocker' }).Secret | Should -Be '111111-222222'
            ($secrets | Where-Object { $_.Type -eq 'LAPS' }).Secret      | Should -Be 'FakeLapsValue'
        }

        It 'does not delete a device whose recovery secrets cannot be read' {
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            (Get-FakeDevice 'DIS-DENIED').Count | Should -Be 1
            (Get-ActionMap 'RemoveResults' 'Outcome')['DIS-DENIED'] | Should -Be 'Failed'
        }

        It 'refuses every ineligible device, even if the CSV says Delete' {
            $forced = 'JOINED-OK', 'HYBRID', 'DIS-AUTOPILOT', 'DIS-NEW', 'DIS-NOSTAMP'
            Set-CsvAction -Path $script:Csv -Name $forced -Action 'Delete'
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false; SkipRecoveryExport = $true }

            $outcome = Get-ActionMap 'RemoveResults' 'Outcome'
            foreach ($name in $forced) {
                (Get-FakeDevice $name).Count | Should -Be 1
                $outcome[$name] | Should -Be 'Skipped'
            }
            @($FakeTenant.Writes | Where-Object { $_ -like 'DELETE *' }).Count | Should -Be 2   # DIS-OLD and DIS-DENIED only
        }

        It 'reports a device that is already gone instead of failing' {
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false; SkipRecoveryExport = $true }
            Invoke-CleanupScript 'Remove-StaleEntraDevices.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false; SkipRecoveryExport = $true }
            (Get-ActionMap 'RemoveResults' 'Outcome')['DIS-OLD'] | Should -Be 'Skipped'
        }
    }
}
