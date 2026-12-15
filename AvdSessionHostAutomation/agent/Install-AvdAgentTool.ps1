#Requires -Version 5.1

<#
.SYNOPSIS
    Makes PowerShell 7 and the Azure CLI available to the reclaim job on a
    self-hosted Windows agent, installing them in the agent's tool folder
    when the machine does not have them.

.DESCRIPTION
    Runs as the first step of the reclaim job, under Windows PowerShell 5.1,
    because the later AzureCLI@2 steps need both pwsh and az on PATH before
    they can start.

    For each tool:
    1. When the machine already has it on PATH (PowerShell at
       -MinimumPwshVersion or later; any Azure CLI), that copy is used and
       nothing is installed.
    2. Otherwise the pinned version is used from the agent tool folder
       (-ToolRoot) when an earlier run installed it there.
    3. Otherwise the pinned ZIP is downloaded, checked, and extracted into
       the tool folder. No administrator rights, MSI, or registry changes
       are involved; the files belong to the agent's service account.

    Either way the folder is added to PATH for the rest of the job with the
    task.prependpath logging command. Nothing outside -ToolRoot and the
    temporary download folder is written.

    Checks before a download is used:
    - PowerShell: the ZIP's SHA256 must match the hashes.sha256 file that
      the same GitHub release publishes (or -PwshSha256 when given), and
      pwsh.exe must carry a valid Authenticode signature from Microsoft.
    - Azure CLI: Microsoft publishes no hash for the ZIP and the CLI's own
      files are not signed, so the ZIP's SHA256 is compared with
      -AzureCliSha256, or for the default version with the hash recorded
      below; for any other version without -AzureCliSha256 the hash is
      logged as a warning so it can be pinned. python.exe must carry a valid Authenticode signature from
      the Python Software Foundation.
    A failed check deletes the download and stops the job.

    With -WhatIf, the PATH and tool folder are checked and the script
    reports what it would download; nothing is downloaded or written.

    Sources: PowerShell ZIP install, "Installing PowerShell on Windows"
    (learn.microsoft.com/powershell/scripting/install/installing-powershell-on-windows);
    Azure CLI ZIP package, "Install the Azure CLI on Windows", ZIP tab
    (learn.microsoft.com/cli/azure/install-azure-cli-windows?pivots=zip),
    which notes the ZIP needs no administrative privilege and is in preview;
    PATH update, "Logging commands" PrependPath
    (learn.microsoft.com/azure/devops/pipelines/scripts/logging-commands).
    The AzureCLI@2 task resolves pwsh through PATH (tl.which('pwsh', true))
    and runs az by name, so a prepended folder is honoured.

.PARAMETER ToolRoot
    Folder that holds installed tools, normally $(Agent.ToolsDirectory). On
    a self-hosted agent it survives between runs, so the download happens
    once per version.

.PARAMETER PwshVersion
    PowerShell version to install when none is usable. The default, 7.6.11,
    was the current LTS release on 2026-12-14.

.PARAMETER MinimumPwshVersion
    Oldest PowerShell already on the machine that is accepted. The reclaim
    scripts require 7.2.

.PARAMETER PwshSha256
    Optional SHA256 of the PowerShell ZIP. Required with -PwshZipUrl.

.PARAMETER PwshZipUrl
    Optional download URL for the PowerShell ZIP, for an internal mirror.
    The default is the GitHub release asset for -PwshVersion.

.PARAMETER AzureCliVersion
    Azure CLI version to install when none is on PATH. The default, 2.94.1,
    was the current release on 2026-12-14.

.PARAMETER AzureCliSha256
    Optional SHA256 of the Azure CLI ZIP. Set it whenever -AzureCliVersion
    is not the default: without it the download is trusted on TLS and the
    python.exe signature alone.

.PARAMETER AzureCliZipUrl
    Optional download URL for the Azure CLI ZIP, for an internal mirror.
    The default is Microsoft's versioned ZIP URL for -AzureCliVersion.

.PARAMETER DownloadDirectory
    Folder for the downloads, normally $(Agent.TempDirectory), which the
    agent empties after each job.

.EXAMPLE
    ./Install-AvdAgentTool.ps1 -ToolRoot D:\agent\_work\_tool -DownloadDirectory D:\agent\_work\_temp -WhatIf

    Reports whether each tool is already usable and what would be
    downloaded, without changing anything.

.NOTES
    Windows agents only. On a Linux agent install pwsh and az beforehand;
    the pipeline skips this step there.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][string]$ToolRoot,
    [ValidatePattern('\A[0-9]+\.[0-9]+\.[0-9]+\z')][string]$PwshVersion = '7.6.11',
    [ValidatePattern('\A[0-9]+\.[0-9]+(\.[0-9]+)?\z')][string]$MinimumPwshVersion = '7.2',
    [AllowEmptyString()][ValidatePattern('\A([0-9a-fA-F]{64})?\z')][string]$PwshSha256 = '',
    [AllowEmptyString()][string]$PwshZipUrl = '',
    [ValidatePattern('\A[0-9]+\.[0-9]+\.[0-9]+\z')][string]$AzureCliVersion = '2.94.1',
    [AllowEmptyString()][ValidatePattern('\A([0-9a-fA-F]{64})?\z')][string]$AzureCliSha256 = '',
    [AllowEmptyString()][string]$AzureCliZipUrl = '',
    [Parameter(Mandatory)][string]$DownloadDirectory
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
# The 5.1 progress bar slows Invoke-WebRequest by an order of magnitude.
$ProgressPreference = 'SilentlyContinue'

if ($env:OS -ne 'Windows_NT') {
    throw 'Install-AvdAgentTool.ps1 installs the Windows ZIP packages only. On this agent, install PowerShell 7.2 or later and the Azure CLI beforehand.'
}

if ($PwshZipUrl -and -not $PwshSha256) {
    throw 'A PowerShell download from -PwshZipUrl also needs -PwshSha256, because the release hash file is only read from GitHub.'
}

function Get-AvdUsablePwsh {
    # ApplicationInfo.Version is the file version of pwsh.exe, e.g. 7.6.11.0.
    param([Parameter(Mandatory)][string]$MinimumVersion)
    $minimum = [version]$MinimumVersion
    foreach ($command in @(Get-Command -Name 'pwsh.exe' -CommandType Application -ErrorAction SilentlyContinue)) {
        if ($command.Version -and $command.Version -ge $minimum) { return $command }
        Write-Warning ("Ignoring {0}: version {1} is older than {2}." -f $command.Source, $command.Version, $MinimumVersion)
    }
    return $null
}

function Get-AvdUsableAzureCli {
    # az.cmd only: Get-Command az also matches the extensionless bash
    # launcher that the MSI installs next to it.
    return @(Get-Command -Name 'az.cmd' -CommandType Application -ErrorAction SilentlyContinue) | Select-Object -First 1
}

function Add-AvdJobPath {
    param([Parameter(Mandatory)][string]$Directory)
    Write-Output "##vso[task.prependpath]$Directory"
    $env:PATH = "$Directory;$env:PATH"
}

function Get-AvdDownload {
    param(
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$OutFile
    )
    # Windows PowerShell 5.1 on older .NET defaults may not offer TLS 1.2.
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $Uri -OutFile $OutFile -UseBasicParsing
}

function Test-AvdSignature {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Organization
    )
    $signature = Get-AuthenticodeSignature -LiteralPath $Path
    $subject = ''
    if ($signature.SignerCertificate) { $subject = [string]$signature.SignerCertificate.Subject }
    if ([string]$signature.Status -ne 'Valid' -or $subject -notmatch ('(^|, )O=' + [regex]::Escape($Organization) + '(,|$)')) {
        throw ("{0} is not validly signed by {1} (status {2}, signer '{3}')." -f $Path, $Organization, $signature.Status, $subject)
    }
}

function Get-AvdReleaseHash {
    # hashes.sha256 is UTF-16 with lines '<sha256> *<file name>'.
    param(
        [Parameter(Mandatory)][string]$HashFile,
        [Parameter(Mandatory)][string]$FileName
    )
    foreach ($line in @(Get-Content -LiteralPath $HashFile)) {
        if ($line -match '\A([0-9a-fA-F]{64}) \*?(.+?)\s*\z' -and $Matches[2] -eq $FileName) { return $Matches[1] }
    }
    throw "The release hash file lists no hash for $FileName."
}

function Install-AvdToolZip {
    # Downloads and checks the ZIP, extracts it next to the final folder,
    # runs the content check, then renames it into place and writes the
    # marker. A folder without a marker is a failed earlier attempt and is
    # replaced.
    param(
        [Parameter(Mandatory)][string]$Name,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$ZipName,
        [Parameter(Mandatory)][string]$Destination,
        [Parameter(Mandatory)][AllowEmptyString()][string]$ExpectedSha256,
        [string]$HashUri = '',
        [Parameter(Mandatory)][scriptblock]$ContentCheck,
        [Parameter(Mandatory)][string]$DownloadDirectory
    )
    New-Item -ItemType Directory -Path $DownloadDirectory -Force | Out-Null
    $zipPath = Join-Path $DownloadDirectory $ZipName
    try {
        Write-Output "Downloading $Name from $Uri"
        Get-AvdDownload -Uri $Uri -OutFile $zipPath
        $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash
        $expected = $ExpectedSha256
        if (-not $expected -and $HashUri) {
            $hashPath = "$zipPath.sha256"
            Get-AvdDownload -Uri $HashUri -OutFile $hashPath
            $expected = Get-AvdReleaseHash -HashFile $hashPath -FileName $ZipName
        }
        if ($expected) {
            if ($actual -ne $expected) { throw "$ZipName has SHA256 $actual, expected $expected. The download was discarded." }
            Write-Output "$ZipName SHA256 matches: $actual"
        }
        else {
            Write-Warning "$ZipName is not pinned to a hash. Its SHA256 is $actual; set it in the pipeline variables to pin it."
        }

        $staging = "$Destination.partial"
        foreach ($stale in @($staging, $Destination)) {
            if (Test-Path -LiteralPath $stale) { Remove-Item -LiteralPath $stale -Recurse -Force }
        }
        New-Item -ItemType Directory -Path $staging -Force | Out-Null
        Add-Type -AssemblyName System.IO.Compression.FileSystem
        [IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $staging)
        try {
            & $ContentCheck $staging
        }
        catch {
            Remove-Item -LiteralPath $staging -Recurse -Force
            throw
        }
        Move-Item -LiteralPath $staging -Destination $Destination
        Set-Content -LiteralPath "$Destination.complete" -Value $actual -Encoding ascii
        Write-Output "Installed $Name in $Destination"
    }
    finally {
        Remove-Item -LiteralPath $zipPath, "$zipPath.sha256" -Force -ErrorAction SilentlyContinue
    }
}

# SHA256 of Microsoft's ZIP for the default Azure CLI version, taken from
# two separate downloads of the versioned URL on 2026-12-14. Update it with
# the default version.
$knownAzureCliSha256 = @{
    '2.94.1' = '105BAEC398C3D4026AEFCA78642D9023D2CD9973C1735986F729131742BDDF62'
}
if (-not $AzureCliSha256 -and -not $AzureCliZipUrl -and $knownAzureCliSha256.ContainsKey($AzureCliVersion)) {
    $AzureCliSha256 = $knownAzureCliSha256[$AzureCliVersion]
}

$results = [ordered]@{}

# PowerShell 7
$pwsh = Get-AvdUsablePwsh -MinimumVersion $MinimumPwshVersion
if ($pwsh) {
    Write-Output ("PowerShell: using {0} (version {1})." -f $pwsh.Source, $pwsh.Version)
    $results['pwsh'] = 'Existing'
}
else {
    $pwshDir = Join-Path (Join-Path (Join-Path $ToolRoot 'avd-pwsh') $PwshVersion) 'x64'
    $pwshExe = Join-Path $pwshDir 'pwsh.exe'
    if ((Test-Path -LiteralPath "$pwshDir.complete") -and (Test-Path -LiteralPath $pwshExe)) {
        Write-Output "PowerShell: using $pwshExe from an earlier run."
        Add-AvdJobPath -Directory $pwshDir
        $results['pwsh'] = 'Cached'
    }
    else {
        $zipName = "PowerShell-$PwshVersion-win-x64.zip"
        $uri = $PwshZipUrl
        $hashUri = ''
        if (-not $uri) {
            $uri = "https://github.com/PowerShell/PowerShell/releases/download/v$PwshVersion/$zipName"
            $hashUri = "https://github.com/PowerShell/PowerShell/releases/download/v$PwshVersion/hashes.sha256"
        }
        if ($PSCmdlet.ShouldProcess($pwshDir, "Download PowerShell $PwshVersion from $uri and install it")) {
            Install-AvdToolZip -Name "PowerShell $PwshVersion" -Uri $uri -ZipName $zipName -Destination $pwshDir `
                -ExpectedSha256 $PwshSha256 -HashUri $hashUri -DownloadDirectory $DownloadDirectory -ContentCheck {
                    param($folder)
                    Test-AvdSignature -Path (Join-Path $folder 'pwsh.exe') -Organization 'Microsoft Corporation'
                }
            Add-AvdJobPath -Directory $pwshDir
            $results['pwsh'] = 'Installed'
        }
        else {
            $results['pwsh'] = 'WouldInstall'
        }
    }
    if ($results['pwsh'] -ne 'WouldInstall' -and -not (Get-AvdUsablePwsh -MinimumVersion $MinimumPwshVersion)) {
        throw "PowerShell $PwshVersion was put on PATH but pwsh.exe is still not usable."
    }
}

# Azure CLI
$az = Get-AvdUsableAzureCli
if ($az) {
    Write-Output ("Azure CLI: using {0}." -f $az.Source)
    $results['az'] = 'Existing'
}
else {
    $azRoot = Join-Path (Join-Path (Join-Path $ToolRoot 'avd-azure-cli') $AzureCliVersion) 'x64'
    $azBin = Join-Path $azRoot 'bin'
    if ((Test-Path -LiteralPath "$azRoot.complete") -and (Test-Path -LiteralPath (Join-Path $azBin 'az.cmd'))) {
        Write-Output "Azure CLI: using $azBin from an earlier run."
        Add-AvdJobPath -Directory $azBin
        $results['az'] = 'Cached'
    }
    else {
        $zipName = "azure-cli-$AzureCliVersion-x64.zip"
        $uri = $AzureCliZipUrl
        if (-not $uri) { $uri = "https://azcliprod.blob.core.windows.net/zip/$zipName" }
        if ($PSCmdlet.ShouldProcess($azRoot, "Download Azure CLI $AzureCliVersion from $uri and install it")) {
            Install-AvdToolZip -Name "Azure CLI $AzureCliVersion" -Uri $uri -ZipName $zipName -Destination $azRoot `
                -ExpectedSha256 $AzureCliSha256 -DownloadDirectory $DownloadDirectory -ContentCheck {
                    param($folder)
                    if (-not (Test-Path -LiteralPath (Join-Path $folder 'bin/az.cmd'))) { throw 'The Azure CLI ZIP has no bin\az.cmd.' }
                    Test-AvdSignature -Path (Join-Path $folder 'python.exe') -Organization 'Python Software Foundation'
                }
            Add-AvdJobPath -Directory $azBin
            $results['az'] = 'Installed'
        }
        else {
            $results['az'] = 'WouldInstall'
        }
    }
    if ($results['az'] -ne 'WouldInstall' -and -not (Get-AvdUsableAzureCli)) {
        throw "Azure CLI $AzureCliVersion was put on PATH but az.cmd is still not found."
    }
}

[pscustomobject]$results
