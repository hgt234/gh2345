#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0'; MaximumVersion = '5.99.99' }

# Offline tests for agent/Install-AvdAgentTool.ps1. Downloads are served from
# fixture ZIPs built in TestDrive; PATH lookups and Authenticode checks are
# mocked, so the tests also run on Linux.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:installer = Join-Path $script:repoRoot 'agent/Install-AvdAgentTool.ps1'
    $script:pipeline = Join-Path $script:repoRoot 'pipelines/azure-pipelines-avd-reclaim.yml'

    # Pester can only mock a command that exists; Linux pwsh has no
    # Get-AuthenticodeSignature.
    if (-not (Get-Command -Name Get-AuthenticodeSignature -ErrorAction SilentlyContinue)) {
        function global:Get-AuthenticodeSignature { param([string]$LiteralPath) $null = $LiteralPath }
        $script:removeStub = $true
    }

    # In a mock body $script: means the installer's own scope, so the mocks
    # read the test state through $state, which BeforeEach sets in the test
    # scope they are resolved from.
    $script:state = @{}
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $fixtures = Join-Path $TestDrive 'fixtures'
    $pwshSource = Join-Path $fixtures 'pwsh'
    $azSource = Join-Path $fixtures 'az'
    New-Item -ItemType Directory -Path $pwshSource, (Join-Path $azSource 'bin') -Force | Out-Null
    Set-Content -LiteralPath (Join-Path $pwshSource 'pwsh.exe') -Value 'fixture'
    Set-Content -LiteralPath (Join-Path $azSource 'python.exe') -Value 'fixture'
    Set-Content -LiteralPath (Join-Path $azSource 'bin/az.cmd') -Value 'fixture'
    $state = $script:state
    $state.PwshZip = Join-Path $fixtures 'PowerShell-7.6.11-win-x64.zip'
    $state.AzZip = Join-Path $fixtures 'azure-cli-2.94.1-x64.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($pwshSource, $state.PwshZip)
    [IO.Compression.ZipFile]::CreateFromDirectory($azSource, $state.AzZip)
    $script:pwshHash = (Get-FileHash -LiteralPath $state.PwshZip -Algorithm SHA256).Hash
    $script:azHash = (Get-FileHash -LiteralPath $state.AzZip -Algorithm SHA256).Hash

    function script:Invoke-Installer {
        # The fixture ZIP is not Microsoft's, so tests pin its hash unless
        # they exercise the recorded one.
        param([hashtable]$Extra = @{}, [switch]$RecordedAzureCliHash)
        $parameters = @{ ToolRoot = $script:toolRoot; DownloadDirectory = $script:downloads } + $Extra
        if (-not $RecordedAzureCliHash -and -not $parameters.ContainsKey('AzureCliSha256') -and -not $parameters.ContainsKey('AzureCliVersion')) {
            $parameters['AzureCliSha256'] = $script:azHash
        }
        & $script:installer @parameters 6>$null 3>&1
    }
}

AfterAll {
    if ($script:removeStub) { Remove-Item -Path Function:\Get-AuthenticodeSignature -ErrorAction SilentlyContinue }
}

Describe 'Install-AvdAgentTool' {
    BeforeEach {
        $state = $script:state
        $script:savedOs = $env:OS
        $script:savedPath = $env:PATH
        $env:OS = 'Windows_NT'
        $script:toolRoot = Join-Path $TestDrive ("tools-" + [guid]::NewGuid().ToString('N'))
        $script:downloads = Join-Path $TestDrive ("downloads-" + [guid]::NewGuid().ToString('N'))
        $state.ReleaseHash = $script:pwshHash
        $state.ExistingPwsh = $null
        $state.ExistingAz = $null

        # A tool counts as on PATH when the test says so, or once the
        # installer has prepended its folder.
        Mock Get-Command -ParameterFilter { $Name -eq 'pwsh.exe' } -MockWith {
            if ($env:PATH -match 'avd-pwsh') { return [pscustomobject]@{ Source = 'tool/pwsh.exe'; Version = [version]'7.6.11.0' } }
            if ($state.ExistingPwsh) { $state.ExistingPwsh }
        }
        Mock Get-Command -ParameterFilter { $Name -eq 'az.cmd' } -MockWith {
            if ($env:PATH -match 'avd-azure-cli') { return [pscustomobject]@{ Source = 'tool/az.cmd' } }
            if ($state.ExistingAz) { $state.ExistingAz }
        }
        Mock Invoke-WebRequest -MockWith {
            switch -Regex ($Uri) {
                'hashes\.sha256$' {
                    # Same shape as the release asset: UTF-16 LE, '<hash> *<name>'.
                    $lines = @(
                        (('0' * 64) + ' *PowerShell-7.6.11-win-x64.msi'),
                        ($state.ReleaseHash.ToLowerInvariant() + ' *PowerShell-7.6.11-win-x64.zip')
                    )
                    [IO.File]::WriteAllLines($OutFile, $lines, [Text.Encoding]::Unicode)
                }
                'PowerShell-.*\.zip$' { Copy-Item -LiteralPath $state.PwshZip -Destination $OutFile }
                'azure-cli-.*\.zip$' { Copy-Item -LiteralPath $state.AzZip -Destination $OutFile }
                default { throw "Unexpected download $Uri" }
            }
        }
        Mock Get-AuthenticodeSignature -MockWith {
            $organization = 'Microsoft Corporation'
            if ($LiteralPath -match 'python\.exe$') { $organization = 'Python Software Foundation' }
            [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = "CN=$organization, O=$organization, L=Redmond, C=US" } }
        }
    }

    AfterEach {
        $env:OS = $script:savedOs
        $env:PATH = $script:savedPath
    }

    Context 'Tools already on the machine' {
        It 'uses them and downloads nothing' {
            $state.ExistingPwsh = [pscustomobject]@{ Source = 'C:/pf/pwsh.exe'; Version = [version]'7.4.2.0' }
            $state.ExistingAz = [pscustomobject]@{ Source = 'C:/cli/az.cmd' }
            $output = Invoke-Installer
            $result = $output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }
            $result.pwsh | Should -Be 'Existing'
            $result.az | Should -Be 'Existing'
            @($output | Where-Object { "$_" -like '##vso*' }).Count | Should -Be 0
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            $script:toolRoot | Should -Not -Exist
        }

        It 'installs its own PowerShell when the machine copy is older than 7.2' {
            $state.ExistingPwsh = [pscustomobject]@{ Source = 'C:/pf/pwsh.exe'; Version = [version]'7.1.0.0' }
            $state.ExistingAz = [pscustomobject]@{ Source = 'C:/cli/az.cmd' }
            $output = Invoke-Installer
            ($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Message | Should -Match 'older than 7.2'
            ($output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }).pwsh | Should -Be 'Installed'
        }
    }

    Context 'Nothing on the machine' {
        It 'installs both, puts them on PATH for later steps, and cleans up the downloads' {
            $output = Invoke-Installer @{ AzureCliSha256 = $script:azHash }
            $result = $output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }
            $result.pwsh | Should -Be 'Installed'
            $result.az | Should -Be 'Installed'
            $pwshDir = Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64'
            $azDir = Join-Path $script:toolRoot 'avd-azure-cli/2.94.1/x64'
            Join-Path $pwshDir 'pwsh.exe' | Should -Exist
            Join-Path $azDir 'bin/az.cmd' | Should -Exist
            "$pwshDir.complete" | Should -Exist
            "$azDir.complete" | Should -Exist
            $output | Should -Contain "##vso[task.prependpath]$pwshDir"
            $output | Should -Contain "##vso[task.prependpath]$(Join-Path $azDir 'bin')"
            @(Get-ChildItem -LiteralPath $script:downloads).Count | Should -Be 0
            @($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Count | Should -Be 0
        }

        It 'checks the PowerShell ZIP against the release hash file and pwsh.exe against a Microsoft signature' {
            Invoke-Installer | Out-Null
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.11/hashes.sha256' }
            Should -Invoke Get-AuthenticodeSignature -Times 1 -Exactly -ParameterFilter { $LiteralPath -match 'pwsh\.exe$' }
            Should -Invoke Get-AuthenticodeSignature -Times 1 -Exactly -ParameterFilter { $LiteralPath -match 'python\.exe$' }
        }

        It 'downloads the pinned versions from the official URLs' {
            Invoke-Installer | Out-Null
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://github.com/PowerShell/PowerShell/releases/download/v7.6.11/PowerShell-7.6.11-win-x64.zip' }
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://azcliprod.blob.core.windows.net/zip/azure-cli-2.94.1-x64.zip' }
        }

        It 'warns with the hash when another Azure CLI version is not pinned' {
            $output = Invoke-Installer @{ AzureCliVersion = '2.95.0' }
            ($output | Where-Object { $_ -is [System.Management.Automation.WarningRecord] }).Message | Should -Match $script:azHash
            Should -Invoke Invoke-WebRequest -Times 1 -Exactly -ParameterFilter { $Uri -eq 'https://azcliprod.blob.core.windows.net/zip/azure-cli-2.95.0-x64.zip' }
        }

        It 'checks the default Azure CLI version against its recorded hash' {
            # The fixture is not Microsoft's ZIP, so the recorded hash refuses it.
            { Invoke-Installer -RecordedAzureCliHash } | Should -Throw '*expected 105BAEC398C3D4026AEFCA78642D9023D2CD9973C1735986F729131742BDDF62*'
            Join-Path $script:toolRoot 'avd-azure-cli/2.94.1/x64' | Should -Not -Exist
        }

        It 'reuses an earlier install without downloading' {
            Invoke-Installer | Out-Null
            $env:PATH = $script:savedPath
            $output = Invoke-Installer
            $result = $output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }
            $result.pwsh | Should -Be 'Cached'
            $result.az | Should -Be 'Cached'
            Should -Invoke Invoke-WebRequest -Times 3 -Exactly
        }

        It 'replaces a folder left by a failed earlier attempt' {
            $pwshDir = Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64'
            New-Item -ItemType Directory -Path $pwshDir -Force | Out-Null
            Set-Content -LiteralPath (Join-Path $pwshDir 'pwsh.exe') -Value 'half written'
            Set-Content -LiteralPath (Join-Path $pwshDir 'leftover.dll') -Value 'x'
            $result = Invoke-Installer | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }
            $result.pwsh | Should -Be 'Installed'
            Join-Path $pwshDir 'leftover.dll' | Should -Not -Exist
            Get-Content -LiteralPath (Join-Path $pwshDir 'pwsh.exe') | Should -Be 'fixture'
        }
    }

    Context 'WhatIf' {
        It 'reports what it would install and writes nothing' {
            $output = & $script:installer -ToolRoot $script:toolRoot -DownloadDirectory $script:downloads -WhatIf 6>$null
            $result = $output | Where-Object { $_ -is [pscustomobject] -and $_.PSObject.Properties['pwsh'] }
            $result.pwsh | Should -Be 'WouldInstall'
            $result.az | Should -Be 'WouldInstall'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
            $script:toolRoot | Should -Not -Exist
            $script:downloads | Should -Not -Exist
            @($output | Where-Object { "$_" -like '##vso*' }).Count | Should -Be 0
        }
    }

    Context 'Failed checks' {
        It 'refuses a PowerShell ZIP whose hash differs from the release hash file' {
            $state.ReleaseHash = 'A' * 64
            { Invoke-Installer } | Should -Throw '*expected AAAA*'
            Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64' | Should -Not -Exist
            Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64.complete' | Should -Not -Exist
            @(Get-ChildItem -LiteralPath $script:downloads).Count | Should -Be 0
        }

        It 'refuses an Azure CLI ZIP that does not match the pinned hash' {
            { Invoke-Installer @{ AzureCliSha256 = 'B' * 64 } } | Should -Throw '*expected BBBB*'
            Join-Path $script:toolRoot 'avd-azure-cli/2.94.1/x64' | Should -Not -Exist
        }

        It 'refuses and removes a PowerShell whose signature is not from Microsoft' {
            Mock Get-AuthenticodeSignature -MockWith {
                [pscustomobject]@{ Status = 'Valid'; SignerCertificate = [pscustomobject]@{ Subject = 'CN=Someone, O=Someone Else' } }
            }
            { Invoke-Installer } | Should -Throw '*not validly signed by Microsoft Corporation*'
            Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64' | Should -Not -Exist
            Join-Path $script:toolRoot 'avd-pwsh/7.6.11/x64.partial' | Should -Not -Exist
        }

        It 'refuses an unsigned or tampered pwsh.exe' {
            Mock Get-AuthenticodeSignature -MockWith {
                [pscustomobject]@{ Status = 'HashMismatch'; SignerCertificate = [pscustomobject]@{ Subject = 'CN=Microsoft Corporation, O=Microsoft Corporation' } }
            }
            { Invoke-Installer } | Should -Throw '*status HashMismatch*'
        }

        It 'needs a hash for a PowerShell ZIP from a mirror, before downloading anything' {
            { Invoke-Installer @{ PwshZipUrl = 'https://mirror.example.test/pwsh.zip' } } | Should -Throw '*needs -PwshSha256*'
            Should -Invoke Invoke-WebRequest -Times 0 -Exactly
        }

        It 'stops on a non-Windows agent' {
            $env:OS = ''
            { Invoke-Installer } | Should -Throw '*Windows ZIP packages only*'
        }
    }
}

Describe 'Reclaim pipeline tool step' {
    BeforeAll {
        $script:yaml = Get-Content -LiteralPath $script:pipeline -Raw
    }

    It 'runs before every AzureCLI@2 and Key Vault step' {
        $tool = $script:yaml.IndexOf("filePath: agent/Install-AvdAgentTool.ps1")
        if ($tool -lt 0) { $tool = $script:yaml.IndexOf("& 'agent/Install-AvdAgentTool.ps1'") }
        $tool | Should -BeGreaterThan 0
        $tool | Should -BeLessThan $script:yaml.IndexOf('task: AzureKeyVault@2')
        $tool | Should -BeLessThan $script:yaml.IndexOf('task: AzureCLI@2')
    }

    It 'runs only on Windows agents under Windows PowerShell' {
        $step = $script:yaml.Substring($script:yaml.IndexOf('displayName: Check PowerShell 7 and the Azure CLI'))
        $step = $step.Substring(0, $step.IndexOf('task: AzureKeyVault@2'))
        $step | Should -Match "condition: and\(succeeded\(\), eq\(variables\['Agent.OS'\], 'Windows_NT'\)\)"
        $step | Should -Match 'pwsh: false'
    }

    It 'only passes names the script accepts' {
        $step = $script:yaml.Substring($script:yaml.IndexOf('displayName: Check PowerShell 7 and the Azure CLI'))
        $step = $step.Substring(0, $step.IndexOf('task: AzureKeyVault@2'))
        $names = @([regex]::Matches($step, '(\w+) = \$env:') | ForEach-Object { $_.Groups[1].Value })
        $names = @($names | Sort-Object -Unique)
        $names.Count | Should -BeGreaterOrEqual 8
        $parameters = (Get-Command -Name $script:installer).Parameters.Keys
        foreach ($name in $names) { $parameters | Should -Contain $name }
    }
}
