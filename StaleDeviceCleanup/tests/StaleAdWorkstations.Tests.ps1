#requires -Version 5.1
#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }

<#
    Offline tests for the AD stale-workstation scripts. The ActiveDirectory cmdlets are replaced
    by an in-memory fake domain: no domain controller, no RSAT, no real changes.
#>

BeforeAll {
    $script:AdDir = Join-Path (Split-Path -Path $PSScriptRoot -Parent) 'ad'

    # The in-memory domain. A plain variable (not $script:) on purpose: the fakes are called from
    # inside the script under test, where $script: means that script's own scope.
    $FakeDomain = @{}

    # Stand-ins for the ActiveDirectory module, so the tests run without RSAT installed.
    function Get-ADDomain { }
    function Get-ADDomainController { param([switch]$Discover, $Service) throw "not mocked: $Discover $Service" }
    function Get-ADOptionalFeature { param($Filter, $Server) throw "not mocked: $Filter $Server" }
    function Get-ADOrganizationalUnit { param($Identity, $Server) throw "not mocked: $Identity $Server" }
    function Get-ADComputer { param($Identity, $LDAPFilter, $Properties, $Server, $SearchBase) throw "not mocked: $Identity $LDAPFilter $Properties $Server $SearchBase" }
    function Get-ADObject { param($SearchBase, $SearchScope, $LDAPFilter, $Properties, $Server) throw "not mocked: $SearchBase $SearchScope $LDAPFilter $Properties $Server" }
    function Get-ADReplicationAttributeMetadata {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'Stub named after the real ActiveDirectory cmdlet.')]
        param($Object, $Server, $Properties)
        throw "not mocked: $Object $Server $Properties"
    }
    function Set-ADComputer {
        [CmdletBinding(SupportsShouldProcess = $true)]
        param($Identity, $Enabled, $Description, $Server)
        if ($PSCmdlet.ShouldProcess("$Identity", 'stub')) { throw "not mocked: $Identity $Enabled $Description $Server" }
    }
    function Move-ADObject {
        [CmdletBinding(SupportsShouldProcess = $true)]
        param($Identity, $TargetPath, $Server)
        if ($PSCmdlet.ShouldProcess("$Identity", 'stub')) { throw "not mocked: $Identity $TargetPath $Server" }
    }
    function Remove-ADObject {
        [CmdletBinding(SupportsShouldProcess = $true)]
        param($Identity, [switch]$Recursive, $Server)
        if ($PSCmdlet.ShouldProcess("$Identity", 'stub')) { throw "not mocked: $Identity $Recursive $Server" }
    }

    function Get-FileTime {
        param([int]$DaysAgo)
        (Get-Date).ToUniversalTime().AddDays(-$DaysAgo).ToFileTimeUtc()
    }

    function Add-FakeComputer {
        # -Logon / -Rotated (machine account secret last changed) are "days ago" (leave out for "never"). -DisabledDays sets the
        # replication-metadata date of the disable; leave out for "metadata unreadable". -Changed is whenChanged in
        # days ago; it defaults to -DisabledDays (nothing touched the object after the disable), else 1.
        param(
            [string]$Name, [string]$Os = 'Windows 10 Enterprise', [bool]$Enabled = $true,
            $Logon = $null, $Rotated = $null, [int]$Created = 900, [string]$Description,
            $DisabledDays = $null, $Changed = $null, [string]$Ou = 'OU=Workstations,DC=corp,DC=example,DC=test'
        )
        if ($null -eq $Changed) { if ($null -ne $DisabledDays) { $Changed = $DisabledDays } else { $Changed = 1 } }
        $guid     = [guid]::NewGuid()
        $computer = [pscustomobject]@{
            Name = $Name; DistinguishedName = "CN=$Name,$Ou"; ObjectGUID = $guid; Enabled = $Enabled
            whenCreated = (Get-Date).AddDays(-$Created); whenChanged = (Get-Date).AddDays(-$Changed)
        }
        # Like real AD, attributes with no value are simply absent from the object.
        if ($Os)                    { $computer | Add-Member -NotePropertyName OperatingSystem -NotePropertyValue $Os }
        if ($Os)                    { $computer | Add-Member -NotePropertyName OperatingSystemVersion -NotePropertyValue '10.0' }
        if ($null -ne $Logon)       { $computer | Add-Member -NotePropertyName lastLogonTimestamp -NotePropertyValue (Get-FileTime $Logon) }
        if ($null -ne $Rotated) { $computer | Add-Member -NotePropertyName pwdLastSet -NotePropertyValue (Get-FileTime $Rotated) }
        if ($Description)           { $computer | Add-Member -NotePropertyName Description -NotePropertyValue $Description }
        $FakeDomain.Computers["$guid"] = $computer
        if ($null -ne $DisabledDays) { $FakeDomain.DisabledOn[$computer.DistinguishedName] = (Get-Date).AddDays(-$DisabledDays) }
    }

    function Get-FakeComputer {
        param([string]$Name)
        $FakeDomain.Computers.Values | Where-Object { $_.Name -eq $Name }
    }

    function Invoke-CleanupScript {
        param([string]$Name, [hashtable]$Arguments = @{})
        $Arguments.OutputDirectory = $script:Out
        $Arguments.LogDirectory    = Join-Path $script:Out 'Logs'
        & (Join-Path $script:AdDir $Name) @Arguments 3>$null 6>$null
    }

    function Get-LatestCsv {
        param([string]$Prefix)
        (Get-ChildItem -LiteralPath $script:Out -Filter "$Prefix-*.csv" | Sort-Object Name | Select-Object -Last 1).FullName
    }

    function Get-ActionMap {
        param([string]$Prefix, [string]$Column)
        $map = @{}
        foreach ($row in (Import-Csv -LiteralPath (Get-LatestCsv $Prefix))) { $map[$row.Name] = $row.$Column }
        $map
    }

    function Set-CsvAction {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '',
            Justification = 'Test helper that edits a CSV in the Pester TestDrive only.')]
        param([string]$Path, [string[]]$Name, [string]$Action)
        $rows = Import-Csv -LiteralPath $Path
        foreach ($row in $rows) { if ($Name -contains $row.Name) { $row.Action = $Action } }
        $rows | Export-Csv -LiteralPath $Path -NoTypeInformation
    }
}

Describe 'Stale AD workstation scripts' {
    BeforeEach {
        $FakeDomain.Computers  = @{}
        $FakeDomain.DisabledOn = @{}
        $FakeDomain.Writes     = New-Object System.Collections.Generic.List[string]
        $FakeDomain.BitLocker  = @{}
        $script:Out            = Join-Path $TestDrive ([guid]::NewGuid().ToString())
        $FakeDomain.DisabledOu     = 'OU=Disabled,DC=corp,DC=example,DC=test'
        $FakeDomain.CitrixOu       = 'OU=Citrix,DC=corp,DC=example,DC=test'

        Add-FakeComputer -Name 'PC-ACTIVE'    -Logon 5   -Rotated 20
        Add-FakeComputer -Name 'PC-STALE'     -Logon 200 -Rotated 150 -Description 'Front desk'
        Add-FakeComputer -Name 'PC-PWDFRESH'  -Logon 200 -Rotated 10
        Add-FakeComputer -Name 'PC-NEW'       -Created 3
        Add-FakeComputer -Name 'PC-FORMULA'   -Logon 5   -Rotated 5 -Description '=cmd|calc'
        Add-FakeComputer -Name 'CTX-001'      -Logon 200 -Rotated 400
        Add-FakeComputer -Name 'VDA-ODD'      -Logon 200 -Rotated 400 -Ou "OU=Pooled,$($FakeDomain.CitrixOu)"
        Add-FakeComputer -Name 'SRV01'        -Logon 300 -Rotated 310 -Os 'Windows Server 2019 Standard'
        Add-FakeComputer -Name 'PRESTAGED'    -Os ''
        Add-FakeComputer -Name 'DIS-OLD'      -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 100 -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-NEW'      -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 10  -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-RECENT'   -Logon 40  -Rotated 45  -Enabled $false -DisabledDays 40  -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-NOMETA'   -Logon 300 -Rotated 310 -Enabled $false -Changed 5 -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-TOUCHED'  -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 100 -Changed 5 -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-KEY'      -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 100 -Ou $FakeDomain.DisabledOu
        Add-FakeComputer -Name 'DIS-KEYDENY'  -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 100 -Ou $FakeDomain.DisabledOu
        $stamp = 'STALE-DISABLED ' + (Get-Date).ToUniversalTime().AddDays(-45).ToString('yyyy-MM-dd') + ' | From: OU=X | old'
        Add-FakeComputer -Name 'DIS-STAMPED'  -Logon 300 -Rotated 310 -Enabled $false -DisabledDays 1 -Description $stamp -Ou $FakeDomain.DisabledOu

        $FakeDomain.BitLocker[(Get-FakeComputer 'DIS-KEY').DistinguishedName]     = [pscustomobject]@{ Name = 'key-1'; 'msFVE-RecoveryPassword' = '111111-222222'; whenCreated = (Get-Date) }
        $FakeDomain.BitLocker[(Get-FakeComputer 'DIS-KEYDENY').DistinguishedName] = [pscustomobject]@{ Name = 'key-2'; whenCreated = (Get-Date) }

        Mock Import-Module { }
        Mock Get-ADDomain { [pscustomobject]@{ PDCEmulator = 'dc01.corp.example.test' } }
        Mock Get-ADDomainController { [pscustomobject]@{ HostName = 'dc05.corp.example.test' } }
        Mock Get-ADOptionalFeature { [pscustomobject]@{ EnabledScopes = @('scope') } }
        Mock Get-ADOrganizationalUnit {
            if ($Identity -notin $FakeDomain.DisabledOu, $FakeDomain.CitrixOu) { throw "Directory object not found: $Identity" }
            [pscustomobject]@{ DistinguishedName = $Identity }
        }
        Mock Get-ADComputer {
            if ($Identity) {
                $computer = $FakeDomain.Computers["$Identity"]
                if (-not $computer) { throw "Cannot find an object with identity: '$Identity'" }
                if ("$Properties" -eq '*' -and $computer.Name -eq 'DIS-KEY') {
                    $computer = $computer | Select-Object *
                    $computer | Add-Member -NotePropertyName 'ms-Mcs-AdmPwd' -NotePropertyValue 'FakeLapsValue'
                }
                return $computer
            }
            if ($LDAPFilter -like '*(!(operatingSystem=`*))*') {
                return $FakeDomain.Computers.Values | Where-Object { -not $_.PSObject.Properties['OperatingSystem'] }
            }
            $patterns = [regex]::Matches($LDAPFilter, 'operatingSystem=([^)]*)') | ForEach-Object { $_.Groups[1].Value }
            $FakeDomain.Computers.Values | Where-Object {
                $os = $_.PSObject.Properties['OperatingSystem']
                $os -and ($patterns | Where-Object { $os.Value -like $_ })
            }
        }
        Mock Get-ADReplicationAttributeMetadata {
            if ($FakeDomain.DisabledOn.ContainsKey($Object)) {
                [pscustomobject]@{ AttributeName = 'userAccountControl'; LastOriginatingChangeTime = $FakeDomain.DisabledOn[$Object] }
            }
        }
        Mock Get-ADObject { if ($FakeDomain.BitLocker.ContainsKey($SearchBase)) { $FakeDomain.BitLocker[$SearchBase] } }
        Mock Set-ADComputer {
            $FakeDomain.Writes.Add("Set $Identity")
            $computer = $FakeDomain.Computers["$Identity"]
            $computer.Enabled = $Enabled
            $computer | Add-Member -NotePropertyName Description -NotePropertyValue $Description -Force
        }
        Mock Move-ADObject {
            $FakeDomain.Writes.Add("Move $Identity")
            $computer = $FakeDomain.Computers["$Identity"]
            $computer.DistinguishedName = "CN=$($computer.Name),$TargetPath"
        }
        Mock Remove-ADObject {
            $FakeDomain.Writes.Add("Remove $Identity")
            $FakeDomain.Computers.Remove("$Identity")
        }
    }

    Context 'Get-StaleAdWorkstations.ps1' {
        It 'proposes the expected action for every kind of workstation and writes nothing' {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeNamePattern = 'CTX-*'; ExcludeOu = $FakeDomain.CitrixOu }
            $action = Get-ActionMap 'StaleAdWorkstations' 'Action'

            $action['PC-ACTIVE']   | Should -Be 'Active'
            $action['PC-STALE']    | Should -Be 'Disable'
            $action['PC-PWDFRESH'] | Should -Be 'Active'      # old logon but fresh machine password
            $action['PC-NEW']      | Should -Be 'Active'      # never logged on, but only just created
            $action['CTX-001']     | Should -Be 'Excluded'    # name pattern
            $action['VDA-ODD']     | Should -Be 'Excluded'    # Citrix OU
            $action['DIS-OLD']     | Should -Be 'Delete'
            $action['DIS-STAMPED'] | Should -Be 'Delete'      # the stamp (45 days) wins over metadata (1 day)
            $action['DIS-NEW']     | Should -Be 'Wait'
            $action['DIS-RECENT']  | Should -Be 'Wait'        # disabled long enough, but not stale yet
            $action['DIS-NOMETA']  | Should -Be 'Wait'        # whenChanged recent, no metadata
            $action['DIS-TOUCHED'] | Should -Be 'Wait'        # whenChanged recent; metadata not asked by default
            (Get-ActionMap 'StaleAdWorkstations' 'DisabledDateSource')['DIS-OLD'] | Should -Be 'WhenChanged'

            $action.ContainsKey('SRV01')     | Should -BeFalse   # servers are out of scope
            $action.ContainsKey('PRESTAGED') | Should -BeFalse   # no OS value: listed separately
            (Import-Csv -LiteralPath (Get-LatestCsv 'NoOperatingSystem')).Name | Should -Be 'PRESTAGED'
            $FakeDomain.Writes.Count | Should -Be 0
        }

        It 'makes no per-object DC calls by default and queries a nearby DC, not the PDC' {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeNamePattern = 'CTX-*'; ExcludeOu = $FakeDomain.CitrixOu }
            Should -Invoke Get-ADReplicationAttributeMetadata -Times 0 -Exactly
            Should -Invoke Get-ADDomain -Times 0 -Exactly
            Should -Invoke Get-ADComputer -ParameterFilter { $Server -ne 'dc05.corp.example.test' } -Times 0 -Exactly
        }

        It 'with -UseReplicationMetadata, asks only for stale, disabled, unstamped machines that look too recent' {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeNamePattern = 'CTX-*'; ExcludeOu = $FakeDomain.CitrixOu; UseReplicationMetadata = $true }
            $action = Get-ActionMap 'StaleAdWorkstations' 'Action'

            $action['DIS-TOUCHED'] | Should -Be 'Delete'      # metadata: disabled 100 days ago
            $action['DIS-NEW']     | Should -Be 'Wait'
            $action['DIS-NOMETA']  | Should -Be 'Wait'
            (Get-ActionMap 'StaleAdWorkstations' 'DisabledDateSource')['DIS-TOUCHED'] | Should -Be 'ReplMetadata'
            # DIS-NEW, DIS-NOMETA, DIS-TOUCHED only: not DIS-OLD (old enough), DIS-STAMPED, DIS-RECENT (not stale) or enabled ones.
            Should -Invoke Get-ADReplicationAttributeMetadata -Times 3 -Exactly
        }

        It 'neutralises a description that Excel would run as a formula' {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1'
            (Get-ActionMap 'StaleAdWorkstations' 'Description')['PC-FORMULA'] | Should -Be "'=cmd|calc"
        }

        It 'stops when an excluded OU does not exist' {
            { Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeOu = 'OU=Typo,DC=corp,DC=example,DC=test' } } |
                Should -Throw '*Directory object not found*'
        }
    }

    Context 'Disable-StaleAdWorkstations.ps1' {
        BeforeEach {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeNamePattern = 'CTX-*'; ExcludeOu = $FakeDomain.CitrixOu }
            $script:Csv = Get-LatestCsv 'StaleAdWorkstations'
        }

        It 'changes nothing without -Execute' {
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu }
            $FakeDomain.Writes.Count | Should -Be 0
            (Get-ActionMap 'DisableResults' 'Outcome')['PC-STALE'] | Should -Be 'WouldDisable'
        }

        It 'changes nothing with -Execute -WhatIf' {
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu; Execute = $true; WhatIf = $true }
            $FakeDomain.Writes.Count | Should -Be 0
            (Get-FakeComputer 'PC-STALE').Enabled | Should -BeTrue
        }

        It 'disables, stamps and moves a stale workstation with -Execute' {
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu; Execute = $true; Confirm = $false }
            $computer = Get-FakeComputer 'PC-STALE'
            $today    = (Get-Date).ToUniversalTime().ToString('yyyy-MM-dd')

            $computer.Enabled           | Should -BeFalse
            $computer.DistinguishedName | Should -Be "CN=PC-STALE,$($FakeDomain.DisabledOu)"
            $computer.Description       | Should -Be "STALE-DISABLED $today | From: OU=Workstations,DC=corp,DC=example,DC=test | Front desk"
            (Get-FakeComputer 'PC-ACTIVE').Enabled | Should -BeTrue
        }

        It 'skips a workstation that came back online after discovery' {
            (Get-FakeComputer 'PC-STALE').lastLogonTimestamp = Get-FileTime 1
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu; Execute = $true; Confirm = $false }
            (Get-FakeComputer 'PC-STALE').Enabled | Should -BeTrue
            (Get-ActionMap 'DisableResults' 'Outcome')['PC-STALE'] | Should -Be 'Skipped'
        }

        It 'stops before any change when the target OU does not exist' {
            { Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = 'OU=Typo,DC=corp,DC=example,DC=test'; Execute = $true; Confirm = $false } } |
                Should -Throw '*Directory object not found*'
            $FakeDomain.Writes.Count | Should -Be 0
        }

        It 'is a no-op when run a second time' {
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu; Execute = $true; Confirm = $false }
            $FakeDomain.Writes.Clear()
            Invoke-CleanupScript 'Disable-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; DisabledOU = $FakeDomain.DisabledOu; Execute = $true; Confirm = $false }
            $FakeDomain.Writes.Count | Should -Be 0
        }
    }

    Context 'Remove-StaleAdWorkstations.ps1' {
        BeforeEach {
            Invoke-CleanupScript 'Get-StaleAdWorkstations.ps1' @{ ExcludeNamePattern = 'CTX-*'; ExcludeOu = $FakeDomain.CitrixOu }
            $script:Csv = Get-LatestCsv 'StaleAdWorkstations'
        }

        It 'changes nothing without -Execute' {
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv }
            $FakeDomain.Writes.Count | Should -Be 0
            (Get-ActionMap 'RemoveResults' 'Outcome')['DIS-OLD'] | Should -Be 'WouldDelete'
        }

        It 'changes nothing with -Execute -WhatIf' {
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; WhatIf = $true }
            $FakeDomain.Writes.Count | Should -Be 0
            Get-FakeComputer 'DIS-OLD' | Should -Not -BeNullOrEmpty
        }

        It 'deletes eligible workstations and saves BitLocker and LAPS secrets first' {
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }

            foreach ($name in 'DIS-OLD', 'DIS-STAMPED', 'DIS-KEY') { Get-FakeComputer $name | Should -BeNullOrEmpty }
            $secrets = @(Import-Csv -LiteralPath (Get-LatestCsv 'Recovery'))
            ($secrets | Where-Object { $_.Type -eq 'BitLocker' }).Secret   | Should -Be '111111-222222'
            ($secrets | Where-Object { $_.Type -eq 'LAPS-Legacy' }).Secret | Should -Be 'FakeLapsValue'
        }

        It 'does not delete a workstation whose BitLocker key cannot be read' {
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            Get-FakeComputer 'DIS-KEYDENY' | Should -Not -BeNullOrEmpty
            (Get-ActionMap 'RemoveResults' 'Outcome')['DIS-KEYDENY'] | Should -Be 'Failed'
        }

        It 'refuses every ineligible workstation, even if the CSV says Delete' {
            $forced = 'PC-ACTIVE', 'DIS-NEW', 'DIS-RECENT', 'DIS-NOMETA'
            Set-CsvAction -Path $script:Csv -Name $forced -Action 'Delete'
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false; SkipRecoveryExport = $true }

            $outcome = Get-ActionMap 'RemoveResults' 'Outcome'
            foreach ($name in $forced) {
                Get-FakeComputer $name | Should -Not -BeNullOrEmpty
                $outcome[$name] | Should -Be 'Skipped'
            }
        }

        It 'confirms the disable date from replication metadata when whenChanged is too recent' {
            Set-CsvAction -Path $script:Csv -Name 'DIS-TOUCHED' -Action 'Delete'
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false; SkipRecoveryExport = $true }
            Get-FakeComputer 'DIS-TOUCHED' | Should -BeNullOrEmpty
            Should -Invoke Get-ADReplicationAttributeMetadata -ParameterFilter { $Object -like 'CN=DIS-OLD,*' } -Times 0 -Exactly
        }

        It 'skips a workstation that was re-enabled after discovery' {
            (Get-FakeComputer 'DIS-OLD').Enabled = $true
            Invoke-CleanupScript 'Remove-StaleAdWorkstations.ps1' @{ InputCsv = $script:Csv; Execute = $true; Confirm = $false }
            Get-FakeComputer 'DIS-OLD' | Should -Not -BeNullOrEmpty
        }
    }
}
