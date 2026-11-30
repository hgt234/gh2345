#Requires -Version 7.2

<#
.SYNOPSIS
    Deploys one private Entra-joined AVD personal session host into existing
    infrastructure.

.DESCRIPTION
    Resolves the requested Entra user, selects the newest usable gallery image
    version when none is pinned, reuses the host pool's AVD registration token
    when at least 30 minutes remain (otherwise renews it), and then deploys the
    reference-only session-host Bicep template additively.

    The OS disk is 256 GiB by default. When a Premium SSD performance tier is
    configured, it is set on the disk after the deployment, because the
    VM's managedDisk block has no tier property.

    Safety rails: the VM name must be RITM-derived; an existing VM with the
    same name is only converged when its RITM and requested-for tags match the
    request; the ARM what-if result is evaluated first and any Delete or
    Recreate operation blocks the deployment; the deployment runs in
    Incremental mode so existing resources are never removed. The network,
    host pool, application group, and workspace are referenced, never created.

    Reruns: converging an existing VM prints a resume summary. Extensions that
    succeeded are not run again; an extension that failed or never finished
    gets a new forceUpdateTag so it runs again. The VM must be running for an
    extension to run, so the pipeline starts a stopped VM first
    (Set-AvdSessionHostPowerState.ps1).

    With -WhatIf, every read-only step runs, the what-if report is produced,
    and the token renewal and deployment are skipped.

.PARAMETER SubscriptionId
    Target subscription ID.

.PARAMETER TenantId
    Expected Entra tenant ID; the authenticated context must match.

.PARAMETER ResourceGroupName
    Resource group that receives the VM, NIC, and OS disk.

.PARAMETER PlatformResourceGroupName
    Resource group holding the existing host pool.

.PARAMETER HostPoolName
    Existing AVD personal host-pool name.

.PARAMETER SubnetId
    Full resource ID of the existing session-host subnet.

.PARAMETER VmName
    RITM-derived host name, AVD followed by 1-12 digits.

.PARAMETER RitmNumber
    ServiceNow RITM number, kept as a resource tag.

.PARAMETER RequestedForUpn
    UPN of the person receiving the desktop, kept as a resource tag.

.PARAMETER TemplateFile
    Path of the session-host Bicep template.

.PARAMETER AvdDscConfigurationUri
    Microsoft AVD DSC configuration package URI.

.PARAMETER ImageSourceType
    Gallery for the corporate image or Marketplace for a fresh Microsoft image.

.PARAMETER GalleryImageDefinitionId
    Gallery image definition whose newest usable version is selected when no
    version is pinned.

.PARAMETER GalleryImageVersionId
    Pinned gallery image version. Overrides automatic selection.

.PARAMETER EnvironmentName
    Environment tag value written to every deployed resource.

.PARAMETER Location
    Azure region; must match the VNet region.

.PARAMETER VmSize
    Session-host VM size.

.PARAMETER LocalAdminUsername
    Local break-glass administrator name.

.PARAMETER OsDiskSku
    OS disk SKU.

.PARAMETER OsDiskSizeGB
    OS disk size in GiB for a new VM; 256 by default. The size sets the
    disk's baseline performance (256 GiB is E15 on Standard SSD, P15 on
    Premium SSD). An existing VM keeps its current OS disk size: the build
    never resizes a disk.

.PARAMETER OsDiskPerformanceTier
    Optional Premium SSD performance tier for the OS disk, for example P30.
    Empty keeps the size's baseline tier. Requires OsDiskSku Premium_LRS and
    a tier at or above the baseline. The VM's managedDisk block has no tier
    property, so the tier is set on the disk after deployment. The change
    needs no downtime, and Azure bills the disk at the tier's rate. A lower
    value than the disk's current tier downgrades it; Azure allows a
    downgrade once every 12 hours.
    https://learn.microsoft.com/azure/virtual-machines/disks-change-performance

.PARAMETER RegistrationTokenLifetimeMinutes
    Lifetime of a newly created registration token.

.PARAMETER WhatIfReportPath
    File that receives the full ARM what-if JSON.

.EXAMPLE
    ./New-AvdSessionHost.ps1 -SubscriptionId $sub -TenantId $tenant -ResourceGroupName rg-avd-hosts -PlatformResourceGroupName rg-avd -HostPoolName vdpool-prod -SubnetId $subnetId -VmName AVD0012345 -RitmNumber RITM0012345 -RequestedForUpn user@contoso.com -TemplateFile ../infra/session-host.bicep -AvdDscConfigurationUri $dscUri -GalleryImageDefinitionId $imageDefId -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
param(
    [Parameter(Mandatory)][string]$SubscriptionId,
    [Parameter(Mandatory)][string]$TenantId,
    [Parameter(Mandatory)][string]$ResourceGroupName,
    [Parameter(Mandatory)][string]$PlatformResourceGroupName,
    [Parameter(Mandatory)][string]$HostPoolName,
    [Parameter(Mandatory)][string]$SubnetId,
    [Parameter(Mandatory)][ValidatePattern('\AAVD[0-9]{1,12}\z')][string]$VmName,
    [Parameter(Mandatory)][string]$RitmNumber,
    [Parameter(Mandatory)][string]$RequestedForUpn,
    [Parameter(Mandatory)][string]$TemplateFile,
    [Parameter(Mandatory)][string]$AvdDscConfigurationUri,
    [ValidateSet('Gallery', 'Marketplace')][string]$ImageSourceType = 'Gallery',
    [string]$GalleryImageDefinitionId,
    [string]$GalleryImageVersionId,
    [string]$EnvironmentName = 'Production',
    [string]$Location = 'centralus',
    [string]$VmSize = 'Standard_E4bs_v5',
    [string]$LocalAdminUsername = 'avdlocaladmin',
    [ValidateSet('StandardSSD_LRS', 'Premium_LRS')][string]$OsDiskSku = 'StandardSSD_LRS',
    [ValidateRange(128, 2048)][int]$OsDiskSizeGB = 256,
    # Not a ValidateSet: an undefined variable arrives as the literal
    # $(AVD_OS_DISK_PERFORMANCE_TIER) macro and must mean "baseline".
    [string]$OsDiskPerformanceTier = '',
    [ValidateRange(30, 1440)][int]$RegistrationTokenLifetimeMinutes = 1440,
    [string]$WhatIfReportPath
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

function Invoke-AzCliJson {
    param([Parameter(Mandatory)][string[]]$ArgumentList)
    $raw = & az @ArgumentList --only-show-errors --output json 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Azure CLI failed: az $($ArgumentList -join ' ')`n$($raw -join [Environment]::NewLine)"
    }
    $text = $raw -join [Environment]::NewLine
    if ([string]::IsNullOrWhiteSpace($text)) { return $null }
    return $text | ConvertFrom-Json -Depth 100
}

function Get-RandomPassword {
    $random = [Security.Cryptography.RandomNumberGenerator]::GetBytes(24)
    return ([Convert]::ToBase64String($random).TrimEnd('=') + '!aA7')
}

# Premium SSD tiers in ascending order with the largest size each covers, in
# GiB. A disk's baseline tier is the first one whose size is at least the
# disk's size. P60 and above need disks over 4 TiB, so they are not offered.
# https://learn.microsoft.com/azure/virtual-machines/disks-change-performance
$premiumTierSizes = [ordered]@{ P10 = 128; P15 = 256; P20 = 512; P30 = 1024; P40 = 2048; P50 = 4096 }

function Get-PremiumBaselineTier {
    param([Parameter(Mandatory)][int]$SizeGB)
    foreach ($entry in $premiumTierSizes.GetEnumerator()) {
        if ($SizeGB -le $entry.Value) { return $entry.Key }
    }
    throw "No Premium SSD tier covers a $SizeGB GiB disk."
}

function Test-TierBelowBaseline {
    param([Parameter(Mandatory)][string]$Tier, [Parameter(Mandatory)][int]$SizeGB)
    $order = @($premiumTierSizes.Keys)
    return [array]::IndexOf($order, $Tier) -lt [array]::IndexOf($order, (Get-PremiumBaselineTier -SizeGB $SizeGB))
}

function Get-DiskTier {
    param([Parameter(Mandatory)][string]$Url)
    $disk = Invoke-AzCliJson -ArgumentList @('rest', '--method', 'GET', '--url', $Url)
    $tierProperty = $disk.properties.PSObject.Properties['tier']
    if ($tierProperty) { return [string]$tierProperty.Value }
    return ''
}

$OsDiskPerformanceTier = if ($OsDiskPerformanceTier -match '^\$\([A-Za-z0-9_.-]+\)$' -or [string]::IsNullOrWhiteSpace($OsDiskPerformanceTier)) {
    ''
}
else {
    $OsDiskPerformanceTier.Trim().ToUpperInvariant()
}
if ($OsDiskPerformanceTier) {
    if ($OsDiskPerformanceTier -notin @($premiumTierSizes.Keys)) {
        throw "OsDiskPerformanceTier '$OsDiskPerformanceTier' is not valid. Use one of $(@($premiumTierSizes.Keys) -join ', '), or leave it empty for the baseline."
    }
    if ($OsDiskSku -ne 'Premium_LRS') {
        throw "OsDiskPerformanceTier needs OsDiskSku Premium_LRS; performance tiers exist only for Premium SSD (OsDiskSku is '$OsDiskSku')."
    }
}

if ($ImageSourceType -eq 'Gallery' -and
    [string]::IsNullOrWhiteSpace($GalleryImageVersionId) -and
    [string]::IsNullOrWhiteSpace($GalleryImageDefinitionId)) {
    throw 'GalleryImageDefinitionId or GalleryImageVersionId is required when ImageSourceType is Gallery.'
}
if (-not (Test-Path -LiteralPath $TemplateFile -PathType Leaf)) {
    throw "Session-host Bicep template was not found: $TemplateFile"
}

$account = Invoke-AzCliJson -ArgumentList @('account', 'show')
if ([string]$account.id -ine $SubscriptionId) {
    & az account set --subscription $SubscriptionId --only-show-errors
    if ($LASTEXITCODE -ne 0) { throw "Unable to select subscription '$SubscriptionId'." }
    $account = Invoke-AzCliJson -ArgumentList @('account', 'show')
}
if ([string]$account.tenantId -ine $TenantId) {
    throw "Authenticated tenant '$($account.tenantId)' does not match requested tenant '$TenantId'."
}

$encodedUpn = [Uri]::EscapeDataString($RequestedForUpn)
$user = Invoke-AzCliJson -ArgumentList @(
    'rest', '--method', 'GET',
    '--url', "https://graph.microsoft.com/v1.0/users/${encodedUpn}?`$select=id,userPrincipalName,accountEnabled"
)
if (-not $user -or -not $user.id) { throw "Entra user '$RequestedForUpn' was not found." }
if ($user.accountEnabled -ne $true) { throw "Entra user '$RequestedForUpn' is disabled." }

$effectiveOsDiskSizeGB = $OsDiskSizeGB
# A name collision is only acceptable when it is the same request converging:
# the existing VM must carry this exact RITM and requested-for owner.
$existingVms = @(Invoke-AzCliJson -ArgumentList @('vm', 'list', '--resource-group', $ResourceGroupName, '--subscription', $SubscriptionId))
$existingVm = $existingVms | Where-Object name -CEQ $VmName | Select-Object -First 1
if ($existingVm) {
    $existingRitm = if ($existingVm.tags) { [string]($existingVm.tags.PSObject.Properties | Where-Object Name -IEQ 'RITM' | Select-Object -First 1).Value } else { '' }
    $existingUser = if ($existingVm.tags) { [string]($existingVm.tags.PSObject.Properties | Where-Object Name -IEQ 'RequestedFor' | Select-Object -First 1).Value } else { '' }
    if ($existingRitm -cne $RitmNumber -or $existingUser -ine $RequestedForUpn) {
        throw "VM '$VmName' already exists but is owned by RITM '$existingRitm' for '$existingUser'."
    }
    # Converging an existing VM must not resize its OS disk: a VM built
    # before the size was configurable has the image's size, and resizing an
    # OS disk needs the VM deallocated. Keep whatever size it has.
    # Read defensively: Set-StrictMode throws on a missing property.
    $existingSize = 0
    $storageProfile = $existingVm.PSObject.Properties['storageProfile']
    $osDisk = if ($storageProfile -and $storageProfile.Value) { $storageProfile.Value.PSObject.Properties['osDisk'] } else { $null }
    $sizeProperty = if ($osDisk -and $osDisk.Value) { $osDisk.Value.PSObject.Properties['diskSizeGB'] } else { $null }
    if ($sizeProperty -and $sizeProperty.Value) { $existingSize = [int]$sizeProperty.Value }
    if ($existingSize -gt 0 -and $existingSize -ne $OsDiskSizeGB) {
        Write-Warning "VM '$VmName' already exists with a $existingSize GiB OS disk; keeping that size instead of $OsDiskSizeGB GiB."
        # A separate variable: the parameter's range check would reject an
        # older VM's 127 GiB image-sized disk if it were assigned back.
        $effectiveOsDiskSizeGB = $existingSize
    }
}

# A rerun finishes what an earlier run left undone. An extension runs again
# only when its settings or forceUpdateTag change, so an extension that
# failed (a resize that hit a restart, an agent install that timed out) would
# otherwise stay failed forever. Each succeeded extension keeps its current
# tag, so it is not run again; each one that did not succeed gets a new tag.
# A missing extension is simply created. The template parameter names map to
# the extension names below.
# https://learn.microsoft.com/azure/templates/microsoft.compute/virtualmachines/extensions
$extensionTagParameters = [ordered]@{
    ExtendOsVolume = 'extendOsVolumeForceUpdateTag'
    AADLoginForWindows = 'entraJoinForceUpdateTag'
    MicrosoftPowershellDSC = 'avdRegistrationForceUpdateTag'
}
$extensionForceUpdateTags = @{}
foreach ($parameterName in $extensionTagParameters.Values) { $extensionForceUpdateTags[$parameterName] = '' }
if ($existingVm) {
    $rerunTag = "rerun-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
    $extensions = @(Invoke-AzCliJson -ArgumentList @(
            'vm', 'extension', 'list', '--resource-group', $ResourceGroupName,
            '--vm-name', $VmName, '--subscription', $SubscriptionId
        ))
    foreach ($entry in $extensionTagParameters.GetEnumerator()) {
        $extension = $extensions | Where-Object name -IEQ $entry.Key | Select-Object -First 1
        if (-not $extension) {
            Write-Output "Resume: extension '$($entry.Key)' is not installed yet and will be installed."
            continue
        }
        $stateProperty = $extension.PSObject.Properties['provisioningState']
        $state = if ($stateProperty -and $stateProperty.Value) { [string]$stateProperty.Value } else { 'Unknown' }
        $tagProperty = $extension.PSObject.Properties['forceUpdateTag']
        $currentTag = if ($tagProperty -and $tagProperty.Value) { [string]$tagProperty.Value } else { '' }
        if ($state -ieq 'Succeeded') {
            $extensionForceUpdateTags[$entry.Value] = $currentTag
            Write-Output "Resume: extension '$($entry.Key)' succeeded earlier and is not run again."
        }
        else {
            $extensionForceUpdateTags[$entry.Value] = $rerunTag
            Write-Output "Resume: extension '$($entry.Key)' is '$state' and will run again."
        }
    }
}
if ($OsDiskPerformanceTier -and (Test-TierBelowBaseline -Tier $OsDiskPerformanceTier -SizeGB $effectiveOsDiskSizeGB)) {
    throw "OsDiskPerformanceTier '$OsDiskPerformanceTier' is below the $(Get-PremiumBaselineTier -SizeGB $effectiveOsDiskSizeGB) baseline of a $effectiveOsDiskSizeGB GiB disk. Use the baseline or a higher tier."
}

if ($ImageSourceType -eq 'Gallery' -and [string]::IsNullOrWhiteSpace($GalleryImageVersionId)) {
    $versionResponse = Invoke-AzCliJson -ArgumentList @(
        'rest', '--method', 'GET',
        '--url', "https://management.azure.com${GalleryImageDefinitionId}/versions?api-version=2024-03-03"
    )
    $latestVersion = @($versionResponse.value) | Where-Object {
        $_.properties.publishingProfile.excludeFromLatest -ne $true -and
        [string]$_.properties.provisioningState -ieq 'Succeeded'
    } | Sort-Object { [DateTime]$_.properties.publishingProfile.publishedDate } -Descending | Select-Object -First 1
    if (-not $latestVersion) { throw "No usable image version exists under '$GalleryImageDefinitionId'." }
    $GalleryImageVersionId = [string]$latestVersion.id
}

$hostPoolId = "/subscriptions/$SubscriptionId/resourceGroups/$PlatformResourceGroupName/providers/Microsoft.DesktopVirtualization/hostPools/$HostPoolName"
$tokenResponse = $null
try {
    $tokenResponse = Invoke-AzCliJson -ArgumentList @(
        'rest', '--method', 'POST',
        '--url', "https://management.azure.com$hostPoolId/retrieveRegistrationToken?api-version=2024-04-03"
    )
}
catch {
    Write-Verbose 'No reusable AVD registration token was available; a new token will be requested.'
}
$registrationToken = if ($tokenResponse -and $tokenResponse.PSObject.Properties.Name -contains 'token') { [string]$tokenResponse.token } else { '' }
$tokenExpiration = if ($tokenResponse -and $tokenResponse.PSObject.Properties.Name -contains 'expirationTime' -and $tokenResponse.expirationTime) {
    [DateTime]$tokenResponse.expirationTime
}
else {
    [DateTime]::MinValue
}
if ([string]::IsNullOrWhiteSpace($registrationToken) -or $tokenExpiration -lt [DateTime]::UtcNow.AddMinutes(30)) {
    if ($PSCmdlet.ShouldProcess($hostPoolId, 'Renew AVD registration token')) {
        $expiration = [DateTime]::UtcNow.AddMinutes($RegistrationTokenLifetimeMinutes).ToString('o')
        $registrationBody = @{
            properties = @{
                registrationInfo = @{
                    expirationTime = $expiration
                    registrationTokenOperation = 'Update'
                }
            }
        } | ConvertTo-Json -Depth 10 -Compress
        # The body goes through a file: on Windows agents az is az.cmd, and
        # cmd.exe strips the double quotes from an inline JSON argument.
        $registrationBodyPath = Join-Path ([IO.Path]::GetTempPath()) "avd-registration-$([Guid]::NewGuid().ToString('N')).json"
        try {
            $registrationBody | Set-Content -LiteralPath $registrationBodyPath -Encoding utf8
            [void](Invoke-AzCliJson -ArgumentList @(
                'rest', '--method', 'PATCH',
                '--url', "https://management.azure.com${hostPoolId}?api-version=2024-04-03",
                '--headers', 'Content-Type=application/json',
                '--body', "@$registrationBodyPath"
            ))
        }
        finally {
            Remove-Item -LiteralPath $registrationBodyPath -Force -ErrorAction SilentlyContinue
        }
        $tokenResponse = Invoke-AzCliJson -ArgumentList @(
            'rest', '--method', 'POST',
            '--url', "https://management.azure.com$hostPoolId/retrieveRegistrationToken?api-version=2024-04-03"
        )
        $registrationToken = if ($tokenResponse -and $tokenResponse.PSObject.Properties.Name -contains 'token') { [string]$tokenResponse.token } else { '' }
        if ([string]::IsNullOrWhiteSpace($registrationToken)) {
            throw "AVD did not return a registration token for host pool '$HostPoolName'."
        }
    }
    else {
        # What-if evaluation still needs a parameter value; this placeholder is
        # never deployed because the deployment itself is also skipped.
        $registrationToken = 'whatif-placeholder-token'
    }
}
# setsecret masks the token only inside Azure DevOps (TF_BUILD is set on every
# agent). Anywhere else the line would just print the token, so it is skipped.
# https://learn.microsoft.com/azure/devops/pipelines/build/variables#system-variables
if ($registrationToken -cne 'whatif-placeholder-token' -and $env:TF_BUILD -ieq 'True') {
    Write-Output "##vso[task.setsecret]$registrationToken"
}

$parameterFile = [IO.Path]::Combine([IO.Path]::GetTempPath(), "avd-$VmName-$([Guid]::NewGuid().ToString('N')).parameters.json")
try {
    $parameters = [ordered]@{
        '$schema' = 'https://schema.management.azure.com/schemas/2019-04-01/deploymentParameters.json#'
        contentVersion = '1.0.0.0'
        parameters = [ordered]@{
            vmName = @{ value = $VmName }
            location = @{ value = $Location }
            vmSize = @{ value = $VmSize }
            subnetId = @{ value = $SubnetId }
            hostPoolName = @{ value = $HostPoolName }
            ritmNumber = @{ value = $RitmNumber }
            requestedForUpn = @{ value = $RequestedForUpn }
            environmentName = @{ value = $EnvironmentName }
            imageSourceType = @{ value = $ImageSourceType }
            galleryImageVersionId = @{ value = [string]$GalleryImageVersionId }
            avdDscConfigurationUri = @{ value = $AvdDscConfigurationUri }
            registrationToken = @{ value = $registrationToken }
            localAdminUsername = @{ value = $LocalAdminUsername }
            localAdminPassword = @{ value = (Get-RandomPassword) }
            osDiskSku = @{ value = $OsDiskSku }
            osDiskSizeGB = @{ value = $effectiveOsDiskSizeGB }
        }
    }
    foreach ($parameterName in $extensionForceUpdateTags.Keys) {
        $parameters.parameters[$parameterName] = @{ value = [string]$extensionForceUpdateTags[$parameterName] }
    }
    # The temporary parameter file and the what-if report are local working
    # files, not changes to Azure. They are exempt from -WhatIf and -Confirm:
    # otherwise -WhatIf skips writing the file and the ARM what-if, the one
    # step -WhatIf exists to run, cannot read its parameters.
    $parameters | ConvertTo-Json -Depth 20 | Set-Content -LiteralPath $parameterFile -Encoding utf8 -WhatIf:$false -Confirm:$false

    $whatIfRaw = & az deployment group what-if `
        --name "avd-$($VmName.ToLowerInvariant())-whatif" `
        --resource-group $ResourceGroupName `
        --subscription $SubscriptionId `
        --template-file $TemplateFile `
        --parameters "@$parameterFile" `
        --result-format FullResourcePayloads `
        --no-pretty-print `
        --only-show-errors `
        --output json
    if ($LASTEXITCODE -ne 0) { throw 'Session-host what-if failed.' }
    $whatIfText = $whatIfRaw -join [Environment]::NewLine
    if ($WhatIfReportPath) {
        $reportParent = Split-Path -Parent $WhatIfReportPath
        if ($reportParent -and -not (Test-Path -LiteralPath $reportParent)) {
            New-Item -ItemType Directory -Path $reportParent -Force -WhatIf:$false -Confirm:$false | Out-Null
        }
        $whatIfText | Set-Content -LiteralPath $WhatIfReportPath -Encoding utf8 -WhatIf:$false -Confirm:$false
    }
    $whatIfResult = $whatIfText | ConvertFrom-Json -Depth 100
    if (@($whatIfResult.changes | Where-Object changeType -In @('Delete', 'Recreate')).Count -gt 0) {
        throw 'Session-host what-if contains a delete or recreate operation. Deployment is blocked.'
    }

    if (-not $PSCmdlet.ShouldProcess($VmName, "Deploy session host into '$ResourceGroupName' for '$RequestedForUpn'")) {
        $diskPlan = "$OsDiskSku, $effectiveOsDiskSizeGB GiB"
        if ($OsDiskPerformanceTier) { $diskPlan += ", performance tier $OsDiskPerformanceTier set after deployment" }
        Write-Output "What-if completed for '$VmName' (OS disk: $diskPlan). No deployment was performed."
        return
    }

    $deploymentName = "avd-$($VmName.ToLowerInvariant())-$([DateTime]::UtcNow.ToString('yyyyMMddHHmmss'))"
    $deployment = Invoke-AzCliJson -ArgumentList @(
        'deployment', 'group', 'create',
        '--name', $deploymentName,
        '--resource-group', $ResourceGroupName,
        '--subscription', $SubscriptionId,
        '--template-file', $TemplateFile,
        '--parameters', "@$parameterFile",
        '--mode', 'Incremental'
    )
}
finally {
    if (Test-Path -LiteralPath $parameterFile) {
        # Always delete: the file holds the generated local admin password.
        Remove-Item -LiteralPath $parameterFile -Force -WhatIf:$false -Confirm:$false
    }
    $registrationToken = $null
}

$vmId = [string]$deployment.properties.outputs.vmId.value
$osDiskName = [string]$deployment.properties.outputs.osDiskName.value

if ($OsDiskPerformanceTier) {
    $diskUrl = "https://management.azure.com/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.Compute/disks/${osDiskName}?api-version=2024-03-02"
    $currentTier = Get-DiskTier -Url $diskUrl
    if ($currentTier -ieq $OsDiskPerformanceTier) {
        Write-Verbose "OS disk '$osDiskName' already uses performance tier $OsDiskPerformanceTier."
    }
    elseif ($PSCmdlet.ShouldProcess($osDiskName, "Set OS disk performance tier from '$currentTier' to '$OsDiskPerformanceTier'")) {
        $tierBody = @{ properties = @{ tier = $OsDiskPerformanceTier } } | ConvertTo-Json -Compress
        $tierBodyPath = Join-Path ([IO.Path]::GetTempPath()) "avd-disk-tier-$([Guid]::NewGuid().ToString('N')).json"
        try {
            $tierBody | Set-Content -LiteralPath $tierBodyPath -Encoding utf8
            [void](Invoke-AzCliJson -ArgumentList @(
                'rest', '--method', 'PATCH',
                '--url', $diskUrl,
                '--headers', 'Content-Type=application/json',
                '--body', "@$tierBodyPath"
            ))
        }
        finally {
            Remove-Item -LiteralPath $tierBodyPath -Force -ErrorAction SilentlyContinue
        }
        # The update can complete asynchronously; confirm it before reporting.
        $deadline = [DateTime]::UtcNow.AddMinutes(10)
        while (($currentTier = Get-DiskTier -Url $diskUrl) -ine $OsDiskPerformanceTier) {
            if ([DateTime]::UtcNow -ge $deadline) {
                throw "OS disk '$osDiskName' still reports tier '$currentTier' 10 minutes after requesting $OsDiskPerformanceTier."
            }
            Start-Sleep -Seconds 15
        }
    }
}
$osDiskTierText = if ($OsDiskPerformanceTier) { $OsDiskPerformanceTier } else { 'baseline' }

Write-Output "##vso[task.setvariable variable=vmId;isOutput=true]$vmId"
Write-Output "##vso[task.setvariable variable=osDiskName;isOutput=true]$osDiskName"
Write-Output "##vso[task.setvariable variable=userObjectId;isOutput=true]$($user.id)"
Write-Output "##vso[task.setvariable variable=deploymentName;isOutput=true]$deploymentName"
Write-Output "##vso[task.setvariable variable=galleryImageVersionId;isOutput=true]$GalleryImageVersionId"
Write-Output "Deployed or converged '$VmName' for '$RequestedForUpn' without a public IP address (OS disk: $OsDiskSku, $effectiveOsDiskSizeGB GiB, tier $osDiskTierText)."
