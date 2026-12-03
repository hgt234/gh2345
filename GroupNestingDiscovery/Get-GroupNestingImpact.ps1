#requires -Version 5.1
<#
.SYNOPSIS
Read-only discovery of what depends on a group being nested inside other
groups, and what "flatten in place" would need to add before the nesting is
removed.

.DESCRIPTION
For a source group (for example "Entra group A") that is a member of other
groups (for example "App group A", "App group B", "App group C"), this script:

  1. Walks up every group the source is nested in, directly or through other
     groups.
  2. Expands the source group's effective members (users and devices,
     including those in groups nested inside it).
  3. For each direct parent, works out which members would LOSE membership of
     that parent, and of each group above it, if only that nesting were
     removed. Members who are already direct members, or who reach the group
     another way, are reported separately.
  4. Lists what targets every group in the chain: Intune assignments (apps,
     app configuration and protection, settings catalog, templates, ADMX,
     security baselines, compliance, scripts, remediations, update profiles,
     enrollment configurations), Conditional Access include/exclude, enterprise
     app role assignments, and group-based licensing.
  5. Flags risks per group: use as an exclusion (members come back into scope
     when they lose membership), AD-synced or mail-enabled membership,
     role-assignable groups, and coverage gaps.
  6. Writes a "flatten in place" proposal: add each losing member directly,
     then remove the nesting. Applying that proposal leaves every group's
     effective membership unchanged while cutting the dependency on the
     source group.

STRICTLY READ-ONLY. Every Graph request is a GET (see Invoke-GndGraphGet).
The sign-in requests read-only scopes only, and the run stops if the token
holds any scope that is not read-only (a delegated token carries every scope
previously consented for the client app, not only the requested ones). Use
-ClientId with a dedicated app registration that has only read permissions
to guarantee a read-only token.

The only writes are local report files, which honor -WhatIf.

Output (one timestamped folder under -OutputDirectory):
  Report.html         Searchable summary of everything below
  DirectParents.csv   One row per direct parent: counts, consumers, flags
  Groups.csv          Source group and every group above it
  Consumers.csv       Deployments and access that target those groups
  FlattenPlan.csv     Proposed direct adds then nesting removals (not applied)
  Impact.csv          Every source member against every affected group
  Coverage.csv        What was read, partly read, not read, or skipped
  Summary.json        Run metadata and counts

The CSVs contain UPNs, device names and object IDs. The default location is
the git-ignored exports/ folder.

.PARAMETER GroupId
Object ID of the source group.

.PARAMETER GroupName
Exact display name of the source group. The run stops if the name matches
no group or more than one group.

.PARAMETER TenantId
Entra tenant ID or verified domain. If omitted, sign-in selects it.

.PARAMETER ClientId
Application (client) ID of a dedicated app registration to sign in with,
instead of the Microsoft Graph Command Line Tools app. Grant that app only
the delegated read permissions listed in the README.

.PARAMETER UseDeviceCode
Sign in with the device code flow (for example from WSL or a session without
a browser).

.PARAMETER AccessToken
An existing Microsoft Graph access token (SecureString), for example from a
pipeline. Cannot be combined with -TenantId, -ClientId or -UseDeviceCode.
The token's scopes are checked like any other sign-in: a token holding
non-read scopes (such as an Azure CLI token) is refused unless
-AllowBroaderTokenScopes is given. The token is not refreshed.

.PARAMETER OutputDirectory
Folder in which the timestamped report folder is created. Relative paths
resolve against the current location. Defaults to exports/GroupNestingDiscovery.

.PARAMETER MaxDepth
How many levels of parent groups to walk. Default 10.

.PARAMETER HtmlRowLimit
Maximum rows per table in Report.html (default 2000). The CSVs always hold
every row; Impact.csv is source members x affected groups rows long.

.PARAMETER SkipIntune
Do not read Intune assignments (and do not request Intune scopes).

.PARAMETER SkipConditionalAccess
Do not read Conditional Access policies (and do not request Policy.Read.All).

.PARAMETER SkipAppRoleAssignment
Do not read enterprise app role assignments (and do not request
Directory.Read.All, which Learn lists as the least-privileged delegated
permission for them).

.PARAMETER AllowBroaderTokenScopes
Continue with a warning when the token holds non-read scopes. The script
still only sends GET requests. Prefer -ClientId instead.

.PARAMETER PassThru
Also return the discovery result object.

.EXAMPLE
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupName 'Entra group A'
Runs the discovery and writes the report to exports/GroupNestingDiscovery.

.EXAMPLE
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupName 'Entra group A' -WhatIf
Runs the full read-only discovery, prints the per-parent summary, and writes
no files.

.EXAMPLE
.\GroupNestingDiscovery\Get-GroupNestingImpact.ps1 -GroupId 00000000-0000-0000-0000-000000000000 -ClientId 00000000-0000-0000-0000-000000000000 -TenantId contoso.onmicrosoft.com
Signs in through a dedicated read-only app registration.

.NOTES
Requires the Microsoft.Graph.Authentication module:
  Install-Module Microsoft.Graph.Authentication -Scope CurrentUser
Delegated permissions requested, and the reason for each, are in README.md.
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium', DefaultParameterSetName = 'ByName')]
param(
    [Parameter(Mandatory, ParameterSetName = 'ById')]
    [guid] $GroupId,

    [Parameter(Mandatory, ParameterSetName = 'ByName')]
    [ValidateNotNullOrEmpty()]
    [string] $GroupName,

    [ValidateNotNullOrEmpty()]
    [string] $TenantId,

    [guid] $ClientId,

    [switch] $UseDeviceCode,

    [securestring] $AccessToken,

    [ValidateNotNullOrEmpty()]
    [string] $OutputDirectory = 'exports/GroupNestingDiscovery',

    [ValidateRange(1, 50)]
    [int] $MaxDepth = 10,

    [ValidateRange(1, 10000000)]
    [int] $HtmlRowLimit = 2000,

    [switch] $SkipIntune,
    [switch] $SkipConditionalAccess,
    [switch] $SkipAppRoleAssignment,
    [switch] $AllowBroaderTokenScopes,
    [switch] $PassThru
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'GroupNestingDiscovery.Common.ps1')

if (-not (Get-Module -ListAvailable -Name Microsoft.Graph.Authentication)) {
    throw 'Microsoft.Graph.Authentication is required. Install it with: Install-Module Microsoft.Graph.Authentication -Scope CurrentUser'
}
Import-Module Microsoft.Graph.Authentication

# Explicit read-only scopes. Reasons and sources are in README.md.
$scopes = New-Object System.Collections.Generic.List[string]
$scopes.Add('Group.Read.All')          # groups, members, memberOf, assignedLicenses
$scopes.Add('User.ReadBasic.All')      # user members' UPN and display name
$scopes.Add('Device.Read.All')         # device members' properties
if (-not $SkipIntune) {
    $scopes.Add('DeviceManagementApps.Read.All')          # apps, app config, app protection
    $scopes.Add('DeviceManagementConfiguration.Read.All') # policies, compliance, updates, filters
    $scopes.Add('DeviceManagementScripts.Read.All')       # platform scripts, remediations
    $scopes.Add('DeviceManagementServiceConfig.Read.All') # enrollment configurations
}
if (-not $SkipConditionalAccess) { $scopes.Add('Policy.Read.All') }
if (-not $SkipAppRoleAssignment) { $scopes.Add('Directory.Read.All') }

$requestedNonRead = @(Test-GndReadOnlyScope -Scope $scopes.ToArray())
if ($requestedNonRead.Count -gt 0) { throw "Internal error: non-read scope requested: $($requestedNonRead -join ', ')" }

if ($AccessToken) {
    # Connect-MgGraph's AccessToken parameter set accepts no Scopes, TenantId,
    # ClientId, device code or ContextScope.
    $conflicts = @('TenantId', 'ClientId', 'UseDeviceCode') | Where-Object { $PSBoundParameters.ContainsKey($_) }
    if (@($conflicts).Count -gt 0) { throw "-AccessToken cannot be combined with: -$(@($conflicts) -join ', -')" }
    Write-Verbose 'Connecting with the supplied access token'
    Connect-MgGraph -AccessToken $AccessToken -NoWelcome | Out-Null
}
else {
    $connect = @{ Scopes = $scopes.ToArray(); ContextScope = 'Process'; NoWelcome = $true }
    if ($TenantId) { $connect.TenantId = $TenantId }
    # A [guid] parameter is never $null, so test whether it was supplied.
    if ($PSBoundParameters.ContainsKey('ClientId')) { $connect.ClientId = $ClientId.ToString() }
    if ($UseDeviceCode) { $connect.UseDeviceCode = $true }
    Write-Verbose "Connecting with scopes: $($scopes -join ', ')"
    Connect-MgGraph @connect | Out-Null
}

$context = Get-MgContext
$granted = @()
if ($context) { $granted = @($context.Scopes) }
$tokenNonRead = @(Test-GndReadOnlyScope -Scope $granted)
if ($tokenNonRead.Count -gt 0) {
    $message = "The signed-in token holds scopes that are not read-only: $($tokenNonRead -join ', '). " +
    'Delegated tokens carry every scope previously consented for the client app. ' +
    'Sign in with -ClientId <read-only app registration> to get a read-only token, or pass -AllowBroaderTokenScopes to continue (this script still sends GET requests only).'
    if (-not $AllowBroaderTokenScopes) { throw $message }
    Write-Warning $message
}

if ($PSCmdlet.ParameterSetName -eq 'ByName') {
    $escaped = [uri]::EscapeDataString($GroupName.Replace("'", "''"))
    $matched = @(Get-GndGraphCollection -Uri ("v1.0/groups?`$filter=displayName eq '{0}'&`$select=id,displayName" -f $escaped))
    if ($matched.Count -eq 0) { throw "No group has the display name '$GroupName'." }
    if ($matched.Count -gt 1) {
        throw "More than one group has the display name '$GroupName'. Use -GroupId with one of: $((@($matched) | ForEach-Object { Get-GndProperty $_ 'id' }) -join ', ')"
    }
    $sourceId = [string](Get-GndProperty $matched[0] 'id')
}
else {
    $sourceId = $GroupId.ToString()
}

$discovery = @{ SourceGroupId = $sourceId; MaxDepth = $MaxDepth; SkipIntune = $SkipIntune; SkipConditionalAccess = $SkipConditionalAccess; SkipAppRoleAssignment = $SkipAppRoleAssignment }
$result = Invoke-GndDiscovery @discovery

# Interactive summary.
Write-Information '' -InformationAction Continue
Write-Information "Source group: $($result.SourceGroupName) - $($result.SourceMemberCount) effective members ($($result.SourceMemberTypes))" -InformationAction Continue
if (@($result.DirectParents).Count -eq 0) { Write-Information '  It is not nested in any group.' -InformationAction Continue }
foreach ($parent in $result.DirectParents) {
    Write-Information ("  {0} [{1}]: {2} deployments/access entries, {3} exclusion uses, {4} members outside the source, {5} to add if flattened" -f $parent.DirectParentName, $parent.Pattern, $parent.Deployments, $parent.ExclusionUses, $parent.MembersOutsideSource, $parent.LosesMembership) -InformationAction Continue
    if ($parent.Flags) { Write-Warning "$($parent.DirectParentName): $($parent.Flags)" }
}
$gaps = @($result.Coverage | Where-Object { $_.Status -eq 'NotRead' -or $_.Status -eq 'Partial' })
foreach ($gap in $gaps) { Write-Warning "Coverage gap - $($gap.Area): $($gap.Status). $($gap.Detail)" }
if ($result.AncestryTruncated) { Write-Warning "The parent walk stopped at -MaxDepth $MaxDepth." }

$safeName = ($result.SourceGroupName -replace '[^A-Za-z0-9._-]+', '-').Trim('-')
if (-not $safeName) { $safeName = $sourceId }
$basePath = if ([System.IO.Path]::IsPathRooted($OutputDirectory)) { $OutputDirectory } else { Join-Path (Get-Location).Path $OutputDirectory }
$runPath = Join-Path $basePath ('{0}_{1}' -f $safeName, (Get-Date -Format 'yyyyMMdd_HHmmss'))

if ($PSCmdlet.ShouldProcess($runPath, 'Write group nesting discovery report')) {
    New-Item -ItemType Directory -Path $runPath -Force | Out-Null
    $files = [ordered]@{
        'DirectParents.csv' = $result.DirectParents
        'Groups.csv'        = $result.Groups
        'Consumers.csv'     = $result.Consumers
        'FlattenPlan.csv'   = $result.Plan
        'Impact.csv'        = $result.Impact
        'Coverage.csv'      = $result.Coverage
    }
    foreach ($name in $files.Keys) {
        Export-GndCsv -Rows @($files[$name]) -Name $name -Directory $runPath
    }
    $summary = [ordered]@{
        generatedAt       = $result.GeneratedAt
        sourceGroupId     = $result.SourceGroupId
        sourceGroupName   = $result.SourceGroupName
        sourceMemberCount = $result.SourceMemberCount
        sourceMemberTypes = $result.SourceMemberTypes
        nestedInSource    = @($result.NestedInSource)
        ancestryTruncated = $result.AncestryTruncated
        directParents     = @($result.DirectParents)
        coverage          = @($result.Coverage)
        scopesRequested   = $scopes.ToArray()
        tokenNonReadScopes = $tokenNonRead
    }
    Set-Content -LiteralPath (Join-Path $runPath 'Summary.json') -Value (ConvertTo-Json -InputObject $summary -Depth 6) -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $runPath 'Report.html') -Value (ConvertTo-GndHtmlReport -Result $result -MaxRowsPerTable $HtmlRowLimit) -Encoding UTF8
    Write-Information "Report written to $runPath" -InformationAction Continue
}

if ($PassThru) { $result }
