#requires -Version 5.1
<#
Shared logic for Get-GroupNestingImpact.ps1.

Answers one question for a source group (for example "Entra group A") that is
nested inside other groups (for example "App group A/B/C"):

    If the nesting is removed from one parent group, which members lose
    membership of that parent (and of every group above it), and what is
    deployed or enforced through those groups?

Everything here is read-only. The only Graph call in this file is
Invoke-GndGraphGet, which hard-codes -Method GET. The analysis functions are
pure (in-memory maps in, objects out) so GroupNestingDiscovery.Tests.ps1 can
test them offline with fake data.
#>

Set-StrictMode -Version 3.0

$script:GndGraphRoot = 'https://graph.microsoft.com'

# Intune collections whose items carry group assignments. All are Graph beta:
# Intune's configuration resources are exposed through beta. Each collection
# is listed, then each item's assignments are read with the documented
# per-item call  <Uri>/{id}/assignments . $expand=assignments is not used:
# no Intune list page on Learn documents it. Each family is optional: a
# failure is recorded as a coverage gap in the report rather than stopping
# the run. Permissions per family are listed in the README.
#
# Not included: windowsAutopilotDeploymentProfiles. Learn documents its
# assignments only under windowsAutopilotDeviceIdentities/{id}/deploymentProfile,
# not as a per-profile assignments list (checked 2026-11-17).
# configurationPolicies/{id}/assignments has no Learn page (404 on
# 2026-11-17) but the relationship exists on the resource and the path is
# already used by Export-IntuneConfigurationReport.ps1 in this repo.
$script:GndIntuneWorkloads = @(
    @{ Name = 'App';                                Uri = 'beta/deviceAppManagement/mobileApps' }
    @{ Name = 'App configuration (managed devices)'; Uri = 'beta/deviceAppManagement/mobileAppConfigurations' }
    @{ Name = 'App configuration (managed apps)';   Uri = 'beta/deviceAppManagement/targetedManagedAppConfigurations' }
    @{ Name = 'App protection (iOS)';               Uri = 'beta/deviceAppManagement/iosManagedAppProtections' }
    @{ Name = 'App protection (Android)';           Uri = 'beta/deviceAppManagement/androidManagedAppProtections' }
    @{ Name = 'App protection (Windows)';           Uri = 'beta/deviceAppManagement/windowsManagedAppProtections' }
    @{ Name = 'Settings catalog / endpoint security'; Uri = 'beta/deviceManagement/configurationPolicies' }
    @{ Name = 'Device configuration (template)';    Uri = 'beta/deviceManagement/deviceConfigurations' }
    @{ Name = 'Administrative template (ADMX)';     Uri = 'beta/deviceManagement/groupPolicyConfigurations' }
    @{ Name = 'Security baseline / intent';         Uri = 'beta/deviceManagement/intents' }
    @{ Name = 'Compliance policy';                  Uri = 'beta/deviceManagement/deviceCompliancePolicies' }
    @{ Name = 'Platform script (Windows)';          Uri = 'beta/deviceManagement/deviceManagementScripts' }
    @{ Name = 'Shell script (macOS)';               Uri = 'beta/deviceManagement/deviceShellScripts' }
    @{ Name = 'Remediation';                        Uri = 'beta/deviceManagement/deviceHealthScripts' }
    @{ Name = 'Feature update profile';             Uri = 'beta/deviceManagement/windowsFeatureUpdateProfiles' }
    @{ Name = 'Quality update profile';             Uri = 'beta/deviceManagement/windowsQualityUpdateProfiles' }
    @{ Name = 'Quality update policy';              Uri = 'beta/deviceManagement/windowsQualityUpdatePolicies' }
    @{ Name = 'Driver update profile';              Uri = 'beta/deviceManagement/windowsDriverUpdateProfiles' }
    @{ Name = 'Enrollment configuration';           Uri = 'beta/deviceManagement/deviceEnrollmentConfigurations' }
)

# Group properties used for risk flags. assignedLicenses is returned only when
# selected (group resource, v1.0).
$script:GndGroupSelect = 'id,displayName,description,groupTypes,membershipRule,onPremisesSyncEnabled,securityEnabled,mailEnabled,isAssignableToRole,assignedLicenses'

#region Helpers

function Get-GndProperty {
    # Null-safe property read under StrictMode (missing property -> $null).
    # Handles both PSObjects and dictionaries.
    param($Object, [Parameter(Mandatory)] [string] $Name)
    if ($null -eq $Object) { return $null }
    if ($Object -is [System.Collections.IDictionary]) {
        if ($Object.Contains($Name)) { return $Object[$Name] }
        return $null
    }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function Resolve-GndGraphUri {
    # Accepts 'v1.0/...', 'beta/...' or an absolute Graph URL (nextLink).
    param([Parameter(Mandatory)] [string] $Uri)
    if ($Uri -match '^https://') { return $Uri }
    return '{0}/{1}' -f $script:GndGraphRoot, $Uri.TrimStart('/')
}

#endregion

#region Read-only Graph access

function Invoke-GndGraphGet {
    <#
    The single Graph entry point. GET is hard-coded: there is no parameter
    that could turn this into a write. Throttling retries are handled by the
    Microsoft Graph PowerShell SDK's retry handler (Set-MgRequestContext).

    -EventualConsistency adds 'ConsistencyLevel: eventual'. Learn's
    group-list-members and group-list-memberof pages state that their query
    parameters (and the OData cast) need advanced query capabilities: that
    header plus $count=true in the URI.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [switch] $EventualConsistency
    )
    $request = @{ Method = 'GET'; Uri = (Resolve-GndGraphUri $Uri); OutputType = 'PSObject' }
    if ($EventualConsistency) { $request.Headers = @{ ConsistencyLevel = 'eventual' } }
    Invoke-MgGraphRequest @request
}

function Get-GndGraphCollection {
    # Follows @odata.nextLink until the collection is complete.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [switch] $EventualConsistency
    )
    $items = New-Object System.Collections.Generic.List[object]
    $next = $Uri
    while ($next) {
        $response = Invoke-GndGraphGet -Uri $next -EventualConsistency:$EventualConsistency
        foreach ($item in @(Get-GndProperty $response 'value')) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $next = [string](Get-GndProperty $response '@odata.nextLink')
    }
    return $items.ToArray()
}

function Test-GndReadOnlyScope {
    <#
    Returns the scopes in -Scope that are not read-only. A scope is treated as
    read-only when one of its dot-separated segments is exactly 'Read' or
    'ReadBasic' and no segment contains 'Write' (User.Read,
    Group.Read.All, Member.Read.Hidden, Policy.Read.ConditionalAccess). The
    OpenID scopes are allowed. Anything else, including
    Directory.AccessAsUser.All, is returned.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param([AllowEmptyCollection()] [string[]] $Scope = @())
    $openId = @('openid', 'profile', 'offline_access', 'email')
    $nonRead = foreach ($item in $Scope) {
        if ([string]::IsNullOrWhiteSpace($item)) { continue }
        $name = $item.Trim()
        # Scopes can arrive as full resource URIs; keep the last path part.
        if ($name -match '/') { $name = $name.Substring($name.LastIndexOf('/') + 1) }
        if ($openId -contains $name.ToLowerInvariant()) { continue }
        $segments = $name.Split('.')
        $hasRead = @($segments | Where-Object { $_ -eq 'Read' -or $_ -eq 'ReadBasic' }).Count -gt 0
        $hasWrite = @($segments | Where-Object { $_ -match '(?i)write' }).Count -gt 0
        if (-not $hasRead -or $hasWrite) { $item }
    }
    return @($nonRead)
}

#endregion

#region Directory model

function ConvertTo-GndDirectoryObject {
    # Flattens a Graph directoryObject (a group member) into a fixed shape.
    param([Parameter(Mandatory)] $InputObject)
    $odataType = [string](Get-GndProperty $InputObject '@odata.type')
    $type = switch ($odataType) {
        '#microsoft.graph.user'             { 'User'; break }
        '#microsoft.graph.device'           { 'Device'; break }
        '#microsoft.graph.group'            { 'Group'; break }
        '#microsoft.graph.orgContact'       { 'OrgContact'; break }
        '#microsoft.graph.servicePrincipal' { 'ServicePrincipal'; break }
        default {
            if ($odataType) { $odataType -replace '^#microsoft\.graph\.', '' } else { 'Unknown' }
        }
    }
    [pscustomobject]@{
        Id                = [string](Get-GndProperty $InputObject 'id')
        Type              = $type
        DisplayName       = [string](Get-GndProperty $InputObject 'displayName')
        UserPrincipalName = [string](Get-GndProperty $InputObject 'userPrincipalName')
        DeviceId          = [string](Get-GndProperty $InputObject 'deviceId')
    }
}

function Get-GndAncestry {
    <#
    Walks upward from -SourceGroupId (breadth first) through the groups it is
    a member of. -GetParents is called with a group id and must return
    objects with Id and DisplayName for that group's direct parent groups.

    Returns:
      Nodes      id -> [pscustomobject] Id, DisplayName, Depth (shortest),
                 IsDirectParent, ReachedVia (child group ids)
      ParentMap  child id -> string[] parent ids (every edge seen)
      Truncated  $true when -MaxDepth stopped the walk
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourceGroupId,
        [Parameter(Mandatory)] [scriptblock] $GetParents,
        [ValidateRange(1, 50)] [int] $MaxDepth = 10
    )
    $nodes = @{}
    $parentMap = @{}
    $truncated = $false
    $queue = New-Object System.Collections.Generic.Queue[object]
    $queue.Enqueue(@($SourceGroupId, 0))
    $expanded = New-Object System.Collections.Generic.HashSet[string]
    [void]$expanded.Add($SourceGroupId)

    while ($queue.Count -gt 0) {
        $entry = $queue.Dequeue()
        $childId = [string]$entry[0]
        $depth = [int]$entry[1]
        if ($depth -ge $MaxDepth) {
            if (@(& $GetParents $childId).Count -gt 0) { $truncated = $true }
            continue
        }
        $parents = @(& $GetParents $childId)
        $parentMap[$childId] = @($parents | ForEach-Object { [string]$_.Id })
        foreach ($parent in $parents) {
            $parentId = [string]$parent.Id
            if ($parentId -eq $SourceGroupId) { continue }   # cycle back to the source
            if (-not $nodes.ContainsKey($parentId)) {
                $nodes[$parentId] = [pscustomobject]@{
                    Id             = $parentId
                    DisplayName    = [string]$parent.DisplayName
                    Depth          = $depth + 1
                    IsDirectParent = ($childId -eq $SourceGroupId)
                    ReachedVia     = New-Object System.Collections.Generic.List[string]
                }
            }
            if (-not $nodes[$parentId].ReachedVia.Contains($childId)) { $nodes[$parentId].ReachedVia.Add($childId) }
            if ($childId -eq $SourceGroupId) { $nodes[$parentId].IsDirectParent = $true }
            if ($expanded.Add($parentId)) { $queue.Enqueue(@($parentId, ($depth + 1))) }
        }
    }
    [pscustomobject]@{ Nodes = $nodes; ParentMap = $parentMap; Truncated = $truncated }
}

function Get-GndAncestorId {
    # Every group id above -StartId in -ParentMap (not including -StartId).
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] [string] $StartId,
        [Parameter(Mandatory)] [hashtable] $ParentMap
    )
    $seen = New-Object System.Collections.Generic.HashSet[string]
    $queue = New-Object System.Collections.Generic.Queue[string]
    $queue.Enqueue($StartId)
    $result = New-Object System.Collections.Generic.List[string]
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        if (-not $ParentMap.ContainsKey($current)) { continue }
        foreach ($parentId in @($ParentMap[$current])) {
            if ($parentId -eq $StartId) { continue }
            if ($seen.Add($parentId)) { $result.Add($parentId); $queue.Enqueue($parentId) }
        }
    }
    return $result.ToArray()
}

function Get-GndEffectiveMember {
    <#
    Effective (transitive) non-group members of -GroupId, as a hashtable
    id -> member object. -GetMembers is called with a group id and must return
    ConvertTo-GndDirectoryObject-shaped records for its direct members.

    -SkipParentId/-SkipChildId remove one nesting edge for the calculation:
    while expanding the skip parent, the skip child group is ignored. This is
    "what membership would look like if that one nesting were removed".
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $GroupId,
        [Parameter(Mandatory)] [scriptblock] $GetMembers,
        [string] $SkipParentId,
        [string] $SkipChildId
    )
    $result = @{}
    $visited = New-Object System.Collections.Generic.HashSet[string]
    $queue = New-Object System.Collections.Generic.Queue[string]
    [void]$visited.Add($GroupId)
    $queue.Enqueue($GroupId)
    while ($queue.Count -gt 0) {
        $current = $queue.Dequeue()
        foreach ($member in @(& $GetMembers $current)) {
            if ($member.Type -eq 'Group') {
                if ($SkipParentId -and $current -eq $SkipParentId -and $member.Id -eq $SkipChildId) { continue }
                if ($visited.Add($member.Id)) { $queue.Enqueue($member.Id) }
            }
            elseif (-not $result.ContainsKey($member.Id)) {
                $result[$member.Id] = $member
            }
        }
    }
    return $result
}

function Get-GndFlattenImpact {
    <#
    For one nesting edge (source group -> -DirectParentId), classifies every
    effective member of the source group against the direct parent and each
    group above it:

      AlreadyDirectMember   direct member of the direct parent already
      RetainedViaOtherPath  still a member through another route
      LosesMembership       membership depends only on this nesting

    Flattening in place (adding every LosesMembership member of the direct
    parent as a direct member) keeps all groups above it unchanged too, because
    they reach those members through the direct parent.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourceGroupId,
        [Parameter(Mandatory)] [hashtable] $SourceMembers,
        [Parameter(Mandatory)] [string] $DirectParentId,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [string[]] $AboveParentIds,
        [Parameter(Mandatory)] [scriptblock] $GetMembers,
        [Parameter(Mandatory)] [hashtable] $GroupNames
    )
    $directIds = New-Object System.Collections.Generic.HashSet[string]
    foreach ($member in @(& $GetMembers $DirectParentId)) {
        if ($member.Type -ne 'Group') { [void]$directIds.Add($member.Id) }
    }

    $affected = @($DirectParentId) + @($AboveParentIds)
    $sortedMembers = @($SourceMembers.Values | Sort-Object Type, DisplayName, Id)
    foreach ($groupId in $affected) {
        $without = Get-GndEffectiveMember -GroupId $groupId -GetMembers $GetMembers -SkipParentId $DirectParentId -SkipChildId $SourceGroupId
        $isDirect = ($groupId -eq $DirectParentId)
        foreach ($member in $sortedMembers) {
            $status = if ($isDirect -and $directIds.Contains($member.Id)) { 'AlreadyDirectMember' }
            elseif ($without.ContainsKey($member.Id)) { 'RetainedViaOtherPath' }
            else { 'LosesMembership' }
            [pscustomobject]@{
                DirectParentId         = $DirectParentId
                DirectParentName       = [string]$GroupNames[$DirectParentId]
                AffectedGroupId        = $groupId
                AffectedGroupName      = [string]$GroupNames[$groupId]
                AffectedIsDirectParent = $isDirect
                MemberId               = $member.Id
                MemberType             = $member.Type
                MemberDisplayName      = $member.DisplayName
                UserPrincipalName      = $member.UserPrincipalName
                DeviceId               = $member.DeviceId
                Status                 = $status
            }
        }
    }
}

function Get-GndFlattenPlan {
    <#
    Turns impact rows into the ordered "flatten in place" plan per direct
    parent: Step 1 adds each member who would lose membership as a direct
    member; Step 2 removes the nested source group. Users and devices can be
    added; other member types are marked ManualReview. Nothing is executed;
    this is the reviewed input for a later, separate change step.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $ImpactRows,
        [Parameter(Mandatory)] [string] $SourceGroupId,
        [Parameter(Mandatory)] [string] $SourceGroupName
    )
    $byParent = $ImpactRows | Where-Object { $_.AffectedIsDirectParent } | Group-Object DirectParentId
    foreach ($parent in $byParent) {
        $first = $parent.Group[0]
        foreach ($row in @($parent.Group | Where-Object Status -EQ 'LosesMembership')) {
            $action = if ($row.MemberType -eq 'User' -or $row.MemberType -eq 'Device') { 'AddDirectMember' } else { 'ManualReview' }
            [pscustomobject]@{
                Step              = 1
                Action            = $action
                ParentGroupId     = $first.DirectParentId
                ParentGroupName   = $first.DirectParentName
                MemberId          = $row.MemberId
                MemberType        = $row.MemberType
                MemberDisplayName = $row.MemberDisplayName
                UserPrincipalName = $row.UserPrincipalName
                DeviceId          = $row.DeviceId
            }
        }
        [pscustomobject]@{
            Step              = 2
            Action            = 'RemoveNestedGroup'
            ParentGroupId     = $first.DirectParentId
            ParentGroupName   = $first.DirectParentName
            MemberId          = $SourceGroupId
            MemberType        = 'Group'
            MemberDisplayName = $SourceGroupName
            UserPrincipalName = ''
            DeviceId          = ''
        }
    }
}

function Get-GndParentComposition {
    <#
    Describes a direct parent relative to the source group.

      MembersOutsideSource  effective members of the parent that are not
                            effective members of the source group
      OtherDirectEntries    direct entries of the parent other than the source
                            group (users, devices, nested groups)
      Pattern               SameAsSource when MembersOutsideSource is 0: the
                            parent's effective membership is exactly the
                            source group's, so anything assigned to the parent
                            reaches exactly the source group's members.
                            Otherwise Mixed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $ParentId,
        [Parameter(Mandatory)] [string] $SourceGroupId,
        [Parameter(Mandatory)] [hashtable] $SourceMembers,
        [Parameter(Mandatory)] [scriptblock] $GetMembers
    )
    $effective = Get-GndEffectiveMember -GroupId $ParentId -GetMembers $GetMembers
    $outside = 0
    foreach ($id in $effective.Keys) { if (-not $SourceMembers.ContainsKey($id)) { $outside++ } }
    $other = @(& $GetMembers $ParentId | Where-Object { -not ($_.Type -eq 'Group' -and $_.Id -eq $SourceGroupId) }).Count
    $pattern = if ($outside -eq 0) { 'SameAsSource' } else { 'Mixed' }
    [pscustomobject]@{ Pattern = $pattern; MembersOutsideSource = $outside; OtherDirectEntries = $other }
}

function Get-GndSuggestedApproach {
    <#
    Plain-language next step for one direct parent. A suggestion for the
    reviewer, not a decision.

      SameAsSource  Retarget: point this group's assignments at the source
                    group itself, then retire this group. Effective targets
                    do not change, nothing is copied, and anyone added to the
                    source group later keeps receiving them.
      Mixed         Flatten in place (direct adds, then remove the nesting),
                    or first split the outside members into their own group.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [ValidateSet('SameAsSource', 'Mixed')] [string] $Pattern,
        [Parameter(Mandatory)] [int] $DeploymentCount,
        [Parameter(Mandatory)] [bool] $HasGroupsAbove,
        [bool] $CoverageComplete = $true
    )
    if ($DeploymentCount -eq 0) {
        $text = 'Retire: nothing in the checked areas targets this group or the groups above it.'
        if (-not $CoverageComplete) { $text += ' Some areas could not be read; check Coverage first.' }
        return $text
    }
    $text = if ($Pattern -eq 'SameAsSource') {
        'Retarget: move these assignments to the source group, then retire this group. Same effective targets, no membership copy, new starters keep receiving them.'
    }
    else {
        'Flatten in place: add the LosesMembership members directly, then remove the nesting. Or split the outside members into their own group first.'
    }
    if ($HasGroupsAbove) { $text += ' This group is nested in other groups: handle those before retiring it.' }
    return $text
}

#endregion

#region Consumers (what uses each group)

function ConvertTo-GndAssignmentRecord {
    <#
    One Intune assignment -> one record. Target types:
      exclusionGroupAssignmentTarget -> Exclude
      groupAssignmentTarget          -> Include
      allLicensedUsersAssignmentTarget / allDevicesAssignmentTarget
                                     -> AllUsers / AllDevices
    The exclusion check runs first because its type name also ends in
    'groupAssignmentTarget'.
    #>
    param(
        [Parameter(Mandatory)] [string] $Workload,
        [Parameter(Mandatory)] $Policy,
        [Parameter(Mandatory)] $Assignment,
        [Parameter(Mandatory)] [hashtable] $FilterMap
    )
    $target = Get-GndProperty $Assignment 'target'
    $targetType = [string](Get-GndProperty $target '@odata.type')
    $kind = switch -Regex ($targetType) {
        '(?i)exclusionGroupAssignmentTarget$' { 'Exclude'; break }
        '(?i)groupAssignmentTarget$'          { 'Include'; break }
        '(?i)allLicensedUsersAssignmentTarget$' { 'AllUsers'; break }
        '(?i)allDevicesAssignmentTarget$'     { 'AllDevices'; break }
        default { ($targetType -replace '^#?microsoft\.graph\.', '') }
    }
    $policyName = [string](Get-GndProperty $Policy 'displayName')
    if (-not $policyName) { $policyName = [string](Get-GndProperty $Policy 'name') }
    $filterId = [string](Get-GndProperty $target 'deviceAndAppManagementAssignmentFilterId')
    $filterType = [string](Get-GndProperty $target 'deviceAndAppManagementAssignmentFilterType')
    if ($filterType -eq 'none') { $filterType = '' }
    $filterName = ''
    if ($filterId -and $filterId -ne '00000000-0000-0000-0000-000000000000') {
        $filter = $FilterMap[$filterId]
        $filterName = if ($filter) { [string](Get-GndProperty $filter 'displayName') } else { "Unresolved filter [$filterId]" }
    }
    [pscustomobject]@{
        Source      = 'Intune'
        Workload    = $Workload
        ItemName    = $policyName
        ItemId      = [string](Get-GndProperty $Policy 'id')
        ItemType    = ([string](Get-GndProperty $Policy '@odata.type')) -replace '^#?microsoft\.graph\.', ''
        Assignment  = $kind
        Intent      = [string](Get-GndProperty $Assignment 'intent')
        GroupId     = [string](Get-GndProperty $target 'groupId')
        FilterType  = $filterType
        FilterName  = $filterName
    }
}

function ConvertTo-GndConditionalAccessRecord {
    # One Conditional Access policy -> one record per included/excluded group.
    param([Parameter(Mandatory)] $Policy)
    $users = Get-GndProperty (Get-GndProperty $Policy 'conditions') 'users'
    foreach ($pair in @(@('includeGroups', 'Include'), @('excludeGroups', 'Exclude'))) {
        foreach ($groupId in @(Get-GndProperty $users $pair[0])) {
            if (-not $groupId) { continue }
            [pscustomobject]@{
                Source     = 'Entra'
                Workload   = 'Conditional Access'
                ItemName   = [string](Get-GndProperty $Policy 'displayName')
                ItemId     = [string](Get-GndProperty $Policy 'id')
                ItemType   = 'conditionalAccessPolicy'
                Assignment = $pair[1]
                Intent     = [string](Get-GndProperty $Policy 'state')
                GroupId    = [string]$groupId
                FilterType = ''
                FilterName = ''
            }
        }
    }
}

function Get-GndGroupRiskFlag {
    <#
    Plain-language warnings for one affected group. -Consumers are the
    consumer records for that group; -IsDirectParent marks the group whose
    membership the flatten step changes.
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory)] $Group,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Consumers,
        [Parameter(Mandatory)] [bool] $IsDirectParent,
        [bool] $CoverageComplete = $true
    )
    $flags = New-Object System.Collections.Generic.List[string]
    $excludes = @($Consumers | Where-Object Assignment -EQ 'Exclude')
    if ($excludes.Count -gt 0) {
        $names = ($excludes | ForEach-Object { '{0}: {1}' -f $_.Workload, $_.ItemName } | Sort-Object -Unique) -join '; '
        $flags.Add("REVERSE EXCLUSION: this group is used as an exclusion. Members who lose membership come back INTO scope of: $names")
    }
    if ($IsDirectParent -and (Get-GndProperty $Group 'onPremisesSyncEnabled') -eq $true) {
        $flags.Add('SYNCED FROM ON-PREM AD: membership must be changed in Active Directory, not Entra.')
    }
    # Graph member changes support only security and Microsoft 365 groups
    # (group-post-members, v1.0). Microsoft 365 (Unified) groups cannot
    # contain groups, so a mail-enabled parent here is a mail-enabled
    # security group or distribution group.
    $isUnified = @(Get-GndProperty $Group 'groupTypes') -contains 'Unified'
    if ($IsDirectParent -and (Get-GndProperty $Group 'mailEnabled') -eq $true -and -not $isUnified) {
        $flags.Add('MAIL-ENABLED: Graph cannot change membership of mail-enabled security or distribution groups; change it in Exchange Online.')
    }
    if ((Get-GndProperty $Group 'isAssignableToRole') -eq $true) {
        $flags.Add('ROLE-ASSIGNABLE: membership grants Entra roles; changes need Privileged Role Administrator review.')
    }
    if (@(Get-GndProperty $Group 'assignedLicenses').Count -gt 0) {
        $flags.Add('GROUP-BASED LICENSING: licenses are not inherited through nested groups, so the nesting is not granting these licenses today.')
    }
    if ($Consumers.Count -eq 0) {
        $suffix = if ($CoverageComplete) { '' } else { ' (some workloads could not be read; see Coverage)' }
        $flags.Add("NO CONSUMERS FOUND in the checked workloads$suffix. Candidate to retire after a manual check of other services.")
    }
    return $flags.ToArray()
}

#endregion

#region Discovery (Graph reads, cached per run)

function Get-GndGroupMemberCached {
    # Direct members of a group, normalized, cached for the run.
    param([Parameter(Mandatory)] [string] $GroupId)
    if (-not $script:GndCache.Members.ContainsKey($GroupId)) {
        # No $select: Learn documents $select across mixed member types only
        # through type casts, so the default properties of each type are used
        # (users include userPrincipalName; devices include deviceId).
        $uri = 'v1.0/groups/{0}/members?$count=true&$top=999' -f $GroupId
        $script:GndCache.Members[$GroupId] = @(Get-GndGraphCollection -Uri $uri -EventualConsistency | ForEach-Object { ConvertTo-GndDirectoryObject $_ })
    }
    $script:GndCache.Members[$GroupId]
}

function Get-GndParentGroupCached {
    # Direct parent groups of a group (memberOf cast to group), cached.
    param([Parameter(Mandatory)] [string] $GroupId)
    if (-not $script:GndCache.Parents.ContainsKey($GroupId)) {
        $uri = 'v1.0/groups/{0}/memberOf/microsoft.graph.group?$count=true&$select=id,displayName' -f $GroupId
        $script:GndCache.Parents[$GroupId] = @(Get-GndGraphCollection -Uri $uri -EventualConsistency | ForEach-Object {
                [pscustomobject]@{ Id = [string](Get-GndProperty $_ 'id'); DisplayName = [string](Get-GndProperty $_ 'displayName') }
            })
    }
    $script:GndCache.Parents[$GroupId]
}

function Get-GndGroupDetailCached {
    param([Parameter(Mandatory)] [string] $GroupId)
    if (-not $script:GndCache.Groups.ContainsKey($GroupId)) {
        $script:GndCache.Groups[$GroupId] = Invoke-GndGraphGet -Uri ('v1.0/groups/{0}?$select={1}' -f $GroupId, $script:GndGroupSelect)
    }
    $script:GndCache.Groups[$GroupId]
}

function Add-GndCoverage {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Coverage,
        [Parameter(Mandatory)] [string] $Area,
        [Parameter(Mandatory)] [ValidateSet('Read', 'Partial', 'NotRead', 'Skipped')] [string] $Status,
        [int] $Items = 0,
        [string] $Detail = ''
    )
    $Coverage.Add([pscustomobject]@{ Area = $Area; Status = $Status; Items = $Items; Detail = $Detail })
}

function Get-GndIntuneAssignmentRecord {
    <#
    Reads every Intune workload family in -Workloads and returns one record per
    assignment. Coverage (read / partial / not read) is appended to -Coverage.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [object[]] $Workloads,
        [Parameter(Mandatory)] [hashtable] $FilterMap,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.Generic.List[object]] $Coverage
    )
    foreach ($workload in $Workloads) {
        Write-Verbose "Reading Intune: $($workload.Name)"
        try { $items = @(Get-GndGraphCollection -Uri $workload.Uri) }
        catch {
            Add-GndCoverage -Coverage $Coverage -Area "Intune: $($workload.Name)" -Status NotRead -Detail $_.Exception.Message
            continue
        }
        $detail = ''
        $failed = 0
        foreach ($item in $items) {
            try { $assignments = @(Get-GndGraphCollection -Uri ('{0}/{1}/assignments' -f $workload.Uri, (Get-GndProperty $item 'id'))) }
            catch { $failed++; continue }
            foreach ($assignment in $assignments) {
                ConvertTo-GndAssignmentRecord -Workload $workload.Name -Policy $item -Assignment $assignment -FilterMap $FilterMap
            }
        }
        if ($failed -gt 0) {
            Add-GndCoverage -Coverage $Coverage -Area "Intune: $($workload.Name)" -Status Partial -Items $items.Count -Detail "$failed item(s) whose assignments could not be read"
        }
        else {
            Add-GndCoverage -Coverage $Coverage -Area "Intune: $($workload.Name)" -Status Read -Items $items.Count -Detail $detail
        }
    }
}

function Invoke-GndDiscovery {
    <#
    Runs the full read-only discovery for one source group and returns a
    result object (no files are written here). See the README for the meaning
    of each collection.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string] $SourceGroupId,
        [ValidateRange(1, 50)] [int] $MaxDepth = 10,
        [switch] $SkipIntune,
        [switch] $SkipConditionalAccess,
        [switch] $SkipAppRoleAssignment
    )
    $script:GndCache = @{ Members = @{}; Parents = @{}; Groups = @{} }
    $coverage = New-Object System.Collections.Generic.List[object]
    $getMembers = { param($id) Get-GndGroupMemberCached -GroupId $id }
    $getParents = { param($id) Get-GndParentGroupCached -GroupId $id }

    $source = Get-GndGroupDetailCached -GroupId $SourceGroupId
    $sourceName = [string](Get-GndProperty $source 'displayName')

    Write-Verbose "Walking the groups that '$sourceName' is nested in"
    $ancestry = Get-GndAncestry -SourceGroupId $SourceGroupId -GetParents $getParents -MaxDepth $MaxDepth
    $groupNames = @{ $SourceGroupId = $sourceName }
    foreach ($node in $ancestry.Nodes.Values) { $groupNames[$node.Id] = $node.DisplayName }

    Write-Verbose 'Expanding the effective members of the source group'
    $sourceMembers = Get-GndEffectiveMember -GroupId $SourceGroupId -GetMembers $getMembers
    $nestedInSource = @(Get-GndGroupMemberCached -GroupId $SourceGroupId | Where-Object Type -EQ 'Group')

    $directParents = @($ancestry.Nodes.Values | Where-Object IsDirectParent | Sort-Object DisplayName)
    $impact = New-Object System.Collections.Generic.List[object]
    $aboveByParent = @{}
    foreach ($parent in $directParents) {
        Write-Verbose "Calculating impact for '$($parent.DisplayName)'"
        $above = @(Get-GndAncestorId -StartId $parent.Id -ParentMap $ancestry.ParentMap)
        $aboveByParent[$parent.Id] = $above
        foreach ($row in @(Get-GndFlattenImpact -SourceGroupId $SourceGroupId -SourceMembers $sourceMembers -DirectParentId $parent.Id -AboveParentIds $above -GetMembers $getMembers -GroupNames $groupNames)) {
            $impact.Add($row)
        }
    }
    $plan = @(Get-GndFlattenPlan -ImpactRows $impact.ToArray() -SourceGroupId $SourceGroupId -SourceGroupName $sourceName)

    # Consumers of the source group and of every group above it.
    $inScope = New-Object System.Collections.Generic.HashSet[string]
    foreach ($id in $groupNames.Keys) { [void]$inScope.Add($id) }
    $consumers = New-Object System.Collections.Generic.List[object]

    if ($SkipIntune) { Add-GndCoverage -Coverage $coverage -Area 'Intune' -Status Skipped }
    else {
        $filterMap = @{}
        try {
            foreach ($filter in @(Get-GndGraphCollection -Uri 'beta/deviceManagement/assignmentFilters')) { $filterMap[[string](Get-GndProperty $filter 'id')] = $filter }
            Add-GndCoverage -Coverage $coverage -Area 'Intune: assignment filters' -Status Read -Items $filterMap.Count
        }
        catch { Add-GndCoverage -Coverage $coverage -Area 'Intune: assignment filters' -Status NotRead -Detail $_.Exception.Message }
        foreach ($record in @(Get-GndIntuneAssignmentRecord -Workloads $script:GndIntuneWorkloads -FilterMap $filterMap -Coverage $coverage)) {
            if ($record.GroupId -and $inScope.Contains($record.GroupId)) { $consumers.Add($record) }
        }
    }

    if ($SkipConditionalAccess) { Add-GndCoverage -Coverage $coverage -Area 'Conditional Access' -Status Skipped }
    else {
        try {
            $policies = @(Get-GndGraphCollection -Uri 'v1.0/identity/conditionalAccess/policies')
            foreach ($policy in $policies) {
                foreach ($record in @(ConvertTo-GndConditionalAccessRecord -Policy $policy)) {
                    if ($inScope.Contains($record.GroupId)) { $consumers.Add($record) }
                }
            }
            Add-GndCoverage -Coverage $coverage -Area 'Conditional Access' -Status Read -Items $policies.Count
        }
        catch { Add-GndCoverage -Coverage $coverage -Area 'Conditional Access' -Status NotRead -Detail $_.Exception.Message }
    }

    if ($SkipAppRoleAssignment) { Add-GndCoverage -Coverage $coverage -Area 'Enterprise app role assignments' -Status Skipped }
    else {
        $failed = 0
        foreach ($id in $groupNames.Keys) {
            try {
                foreach ($role in @(Get-GndGraphCollection -Uri ('v1.0/groups/{0}/appRoleAssignments' -f $id))) {
                    $consumers.Add([pscustomobject]@{
                            Source = 'Entra'; Workload = 'Enterprise app role'
                            ItemName = [string](Get-GndProperty $role 'resourceDisplayName'); ItemId = [string](Get-GndProperty $role 'resourceId')
                            ItemType = 'appRoleAssignment'; Assignment = 'Include'; Intent = [string](Get-GndProperty $role 'appRoleId')
                            GroupId = $id; FilterType = ''; FilterName = ''
                        })
                }
            }
            catch { $failed++ }
        }
        $status = if ($failed -eq 0) { 'Read' } elseif ($failed -lt $groupNames.Count) { 'Partial' } else { 'NotRead' }
        Add-GndCoverage -Coverage $coverage -Area 'Enterprise app role assignments' -Status $status -Items $groupNames.Count -Detail $(if ($failed) { "$failed group(s) could not be read" } else { '' })
    }

    foreach ($id in $groupNames.Keys) {
        foreach ($license in @(Get-GndProperty (Get-GndGroupDetailCached -GroupId $id) 'assignedLicenses')) {
            if ($null -eq $license) { continue }
            $consumers.Add([pscustomobject]@{
                    Source = 'Entra'; Workload = 'Group-based licensing'
                    ItemName = [string](Get-GndProperty $license 'skuId'); ItemId = [string](Get-GndProperty $license 'skuId')
                    ItemType = 'assignedLicense'; Assignment = 'Include'; Intent = ''
                    GroupId = $id; FilterType = ''; FilterName = ''
                })
        }
    }
    foreach ($record in $consumers) {
        $record | Add-Member -NotePropertyName GroupName -NotePropertyValue $groupNames[$record.GroupId] -Force
    }

    $coverageComplete = @($coverage | Where-Object { $_.Status -eq 'NotRead' -or $_.Status -eq 'Partial' }).Count -eq 0

    # One row per group: the source, its direct parents, and everything above.
    $groupRows = foreach ($id in (@($SourceGroupId) + @($ancestry.Nodes.Values | Sort-Object Depth, DisplayName | ForEach-Object { $_.Id }))) {
        $detail = Get-GndGroupDetailCached -GroupId $id
        $node = if ($id -eq $SourceGroupId) { $null } else { $ancestry.Nodes[$id] }
        $groupConsumers = @($consumers | Where-Object GroupId -EQ $id)
        $isDirect = ($null -ne $node -and $node.IsDirectParent)
        $role = if ($null -eq $node) { 'Source' } elseif ($isDirect) { 'Direct parent' } else { "Above (depth $($node.Depth))" }
        $dynamic = @(Get-GndProperty $detail 'groupTypes') -contains 'DynamicMembership'
        $flags = if ($null -eq $node) { @() } else { @(Get-GndGroupRiskFlag -Group $detail -Consumers $groupConsumers -IsDirectParent $isDirect -CoverageComplete $coverageComplete) }
        [pscustomobject]@{
            Role            = $role
            GroupName       = [string](Get-GndProperty $detail 'displayName')
            GroupId         = $id
            Depth           = $(if ($node) { $node.Depth } else { 0 })
            ReachedVia      = $(if ($node) { ($node.ReachedVia | ForEach-Object { $groupNames[$_] }) -join '; ' } else { '' })
            Membership      = $(if ($dynamic) { 'Dynamic' } else { 'Assigned' })
            Origin          = $(if ((Get-GndProperty $detail 'onPremisesSyncEnabled') -eq $true) { 'Synced from AD' } else { 'Cloud' })
            MailEnabled     = [bool](Get-GndProperty $detail 'mailEnabled')
            RoleAssignable  = [bool](Get-GndProperty $detail 'isAssignableToRole')
            Includes        = @($groupConsumers | Where-Object Assignment -EQ 'Include').Count
            Excludes        = @($groupConsumers | Where-Object Assignment -EQ 'Exclude').Count
            Flags           = ($flags -join ' | ')
        }
    }
    $groupRows = @($groupRows)

    # Count statuses in one pass: with many parents and a large source group
    # the impact list is members x groups rows long.
    $statusCount = @{}
    foreach ($row in $impact) {
        if (-not $row.AffectedIsDirectParent) { continue }
        $key = '{0}|{1}' -f $row.DirectParentId, $row.Status
        if ($statusCount.ContainsKey($key)) { $statusCount[$key]++ } else { $statusCount[$key] = 1 }
    }
    $manualCount = @{}
    foreach ($step in $plan) {
        if ($step.Action -ne 'ManualReview') { continue }
        if ($manualCount.ContainsKey($step.ParentGroupId)) { $manualCount[$step.ParentGroupId]++ } else { $manualCount[$step.ParentGroupId] = 1 }
    }
    $countOf = { param($table, $key) if ($table.ContainsKey($key)) { $table[$key] } else { 0 } }

    $parentSummary = foreach ($parent in $directParents) {
        $above = @($aboveByParent[$parent.Id])
        $scopeIds = @($parent.Id) + $above
        $scopeConsumers = @($consumers | Where-Object { $scopeIds -contains $_.GroupId })
        $flagText = @($groupRows | Where-Object { $scopeIds -contains $_.GroupId -and $_.Flags } | ForEach-Object { '[{0}] {1}' -f $_.GroupName, $_.Flags })
        $composition = Get-GndParentComposition -ParentId $parent.Id -SourceGroupId $SourceGroupId -SourceMembers $sourceMembers -GetMembers $getMembers
        [pscustomobject]@{
            DirectParentName     = $parent.DisplayName
            DirectParentId       = $parent.Id
            Pattern              = $composition.Pattern
            SuggestedApproach    = (Get-GndSuggestedApproach -Pattern $composition.Pattern -DeploymentCount $scopeConsumers.Count -HasGroupsAbove ($above.Count -gt 0) -CoverageComplete $coverageComplete)
            SourceMembers        = $sourceMembers.Count
            MembersOutsideSource = $composition.MembersOutsideSource
            OtherDirectEntries   = $composition.OtherDirectEntries
            AlreadyDirectMember  = (& $countOf $statusCount "$($parent.Id)|AlreadyDirectMember")
            RetainedViaOtherPath = (& $countOf $statusCount "$($parent.Id)|RetainedViaOtherPath")
            LosesMembership      = (& $countOf $statusCount "$($parent.Id)|LosesMembership")
            ManualReview         = (& $countOf $manualCount $parent.Id)
            GroupsAbove          = (($above | ForEach-Object { $groupNames[$_] }) -join '; ')
            Deployments          = $scopeConsumers.Count
            ExclusionUses        = @($scopeConsumers | Where-Object Assignment -EQ 'Exclude').Count
            Flags                = ($flagText -join ' || ')
        }
    }

    [pscustomobject]@{
        GeneratedAt       = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss K')
        SourceGroupId     = $SourceGroupId
        SourceGroupName   = $sourceName
        SourceMemberCount = $sourceMembers.Count
        SourceMemberTypes = (($sourceMembers.Values | Group-Object Type | ForEach-Object { '{0} {1}' -f $_.Count, $_.Name }) -join ', ')
        NestedInSource    = @($nestedInSource | ForEach-Object { $_.DisplayName })
        AncestryTruncated = $ancestry.Truncated
        Groups            = $groupRows
        DirectParents     = @($parentSummary)
        Consumers         = @($consumers.ToArray() | Sort-Object GroupName, Source, Workload, ItemName)
        Impact            = $impact.ToArray()
        Plan              = $plan
        Coverage          = $coverage.ToArray()
    }
}

#endregion

#region Report output

function ConvertTo-GndHtmlTable {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Rows,
        [Parameter(Mandatory)] [string[]] $Columns,
        [Parameter(Mandatory)] [string] $Id,
        [ValidateRange(1, 10000000)] [int] $MaxRows = 2000,
        [string] $CsvName = ''
    )
    $builder = New-Object System.Text.StringBuilder
    if ($Rows.Count -gt $MaxRows) {
        $where = if ($CsvName) { " Open $CsvName for all of them." } else { '' }
        [void]$builder.Append("<p class='alert'>Showing the first $MaxRows of $($Rows.Count) rows.$where</p>")
    }
    [void]$builder.Append("<div class='wrap'><table id='$Id'><thead><tr>")
    foreach ($column in $Columns) { [void]$builder.Append('<th>' + [System.Net.WebUtility]::HtmlEncode($column) + '</th>') }
    [void]$builder.Append('</tr></thead><tbody>')
    if ($Rows.Count -eq 0) {
        [void]$builder.Append("<tr><td colspan='$($Columns.Count)'>None</td></tr>")
    }
    foreach ($row in @($Rows | Select-Object -First $MaxRows)) {
        [void]$builder.Append('<tr>')
        foreach ($column in $Columns) {
            $value = [string](Get-GndProperty $row $column)
            $class = ''
            if ($column -eq 'Flags' -and $value -match 'REVERSE EXCLUSION|SYNCED|MAIL-ENABLED|ROLE-ASSIGNABLE') { $class = " class='warn'" }
            elseif ($column -eq 'Status' -and ($value -eq 'NotRead' -or $value -eq 'Partial' -or $value -eq 'LosesMembership')) { $class = " class='warn'" }
            [void]$builder.Append("<td$class>" + [System.Net.WebUtility]::HtmlEncode($value) + '</td>')
        }
        [void]$builder.Append('</tr>')
    }
    [void]$builder.Append('</tbody></table></div>')
    return $builder.ToString()
}

function ConvertTo-GndHtmlReport {
    # Self-contained, searchable HTML for one discovery result. Each table is
    # capped at -MaxRowsPerTable rows (the CSVs always hold every row), so a
    # large source group with many parents stays usable in a browser.
    param(
        [Parameter(Mandatory)] $Result,
        [ValidateRange(1, 10000000)] [int] $MaxRowsPerTable = 2000
    )
    $e = { param($text) [System.Net.WebUtility]::HtmlEncode([string]$text) }
    $gaps = @($Result.Coverage | Where-Object { $_.Status -eq 'NotRead' -or $_.Status -eq 'Partial' })
    $losing = ($Result.DirectParents | Measure-Object -Property LosesMembership -Sum).Sum
    if ($null -eq $losing) { $losing = 0 }
    $excl = @($Result.Consumers | Where-Object Assignment -EQ 'Exclude').Count
    $gapNote = if ($gaps.Count -gt 0) { "<p class='alert'>Coverage gaps: $($gaps.Count) area(s) could not be fully read. Results for those areas are incomplete; see Coverage.</p>" } else { '' }
    $truncNote = if ($Result.AncestryTruncated) { "<p class='alert'>The parent walk stopped at -MaxDepth. Groups higher up were not analysed.</p>" } else { '' }

    $sections = @(
        @{ Title = 'Direct parents'; Hint = 'One row per group that the source group is nested in directly. SameAsSource: the group reaches exactly the source group''s members, so its assignments can move to the source group with no membership change. LosesMembership: members the flatten-in-place plan would add directly.'; Id = 'parents'; Csv = 'DirectParents.csv'; Rows = $Result.DirectParents; Columns = @('DirectParentName', 'Pattern', 'SuggestedApproach', 'Deployments', 'ExclusionUses', 'MembersOutsideSource', 'OtherDirectEntries', 'AlreadyDirectMember', 'RetainedViaOtherPath', 'LosesMembership', 'ManualReview', 'GroupsAbove', 'Flags') }
        @{ Title = 'Coverage'; Hint = 'What was read. Anything NotRead or Partial is a blind spot in this report.'; Id = 'coverage'; Csv = 'Coverage.csv'; Rows = $Result.Coverage; Columns = @('Area', 'Status', 'Items', 'Detail') }
        @{ Title = 'Groups in the chain'; Hint = 'The source group and every group above it.'; Id = 'groups'; Csv = 'Groups.csv'; Rows = $Result.Groups; Columns = @('Role', 'GroupName', 'Depth', 'ReachedVia', 'Membership', 'Origin', 'MailEnabled', 'RoleAssignable', 'Includes', 'Excludes', 'Flags') }
        @{ Title = 'Deployments and access through these groups'; Hint = 'Intune assignments, Conditional Access, enterprise app roles and group licensing that target any group in the chain.'; Id = 'consumers'; Csv = 'Consumers.csv'; Rows = $Result.Consumers; Columns = @('GroupName', 'Source', 'Workload', 'ItemName', 'ItemType', 'Assignment', 'Intent', 'FilterType', 'FilterName') }
        @{ Title = 'Flatten-in-place plan (proposal only)'; Hint = 'Step 1 adds each member who would lose membership as a direct member; Step 2 removes the nesting. Nothing has been changed. Not needed for SameAsSource groups that are retargeted instead.'; Id = 'plan'; Csv = 'FlattenPlan.csv'; Rows = $Result.Plan; Columns = @('ParentGroupName', 'Step', 'Action', 'MemberType', 'MemberDisplayName', 'UserPrincipalName', 'DeviceId', 'MemberId') }
        @{ Title = 'Member impact detail'; Hint = 'Every source member against each direct parent and each group above it.'; Id = 'impact'; Csv = 'Impact.csv'; Rows = $Result.Impact; Columns = @('DirectParentName', 'AffectedGroupName', 'AffectedIsDirectParent', 'MemberType', 'MemberDisplayName', 'UserPrincipalName', 'Status') }
    )
    $body = foreach ($section in $sections) {
        "<section><h2>$(& $e $section.Title)</h2><p class='hint'>$(& $e $section.Hint)</p><input type='search' placeholder='Filter...' oninput=""f('$($section.Id)',this.value)"">" +
        (ConvertTo-GndHtmlTable -Rows @($section.Rows) -Columns $section.Columns -Id $section.Id -MaxRows $MaxRowsPerTable -CsvName $section.Csv) + '</section>'
    }
    $sameAsSource = @($Result.DirectParents | Where-Object { $_.Pattern -eq 'SameAsSource' }).Count
    $nested = if (@($Result.NestedInSource).Count -gt 0) { & $e (@($Result.NestedInSource) -join ', ') } else { 'none' }
    @"
<!doctype html>
<html lang="en"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>Group nesting impact</title>
<style>
:root{--bg:#f5f7fb;--card:#fff;--ink:#172033;--muted:#5c6b85;--line:#dce3ee;--accent:#1d4ed8;--th:#edf3fa;--warn-bg:#fff4e5;--warn-ink:#8a4b00}
@media (prefers-color-scheme:dark){:root{--bg:#0f141c;--card:#171e29;--ink:#e6ebf2;--muted:#9aa7bb;--line:#2a3443;--accent:#7aa2ff;--th:#1f2835;--warn-bg:#3a2a12;--warn-ink:#ffcf8a}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--ink);font:14px/1.45 "Segoe UI",Arial,sans-serif}
header{padding:24px max(4vw,16px);border-bottom:1px solid var(--line);background:var(--card)}h1{margin:0 0 4px;font-size:24px}header p{margin:2px 0;color:var(--muted)}
main{padding:20px max(4vw,16px) 40px}.cards{display:grid;grid-template-columns:repeat(auto-fit,minmax(150px,1fr));gap:12px;margin-bottom:20px}.card{background:var(--card);border:1px solid var(--line);border-radius:8px;padding:14px}.card b{display:block;font-size:22px;color:var(--accent)}
section{background:var(--card);border:1px solid var(--line);border-radius:8px;margin:0 0 18px;padding:16px}h2{margin:0 0 4px;font-size:18px}.hint{margin:0 0 10px;color:var(--muted)}
.alert{background:var(--warn-bg);color:var(--warn-ink);border-radius:6px;padding:10px 12px;margin:0 0 14px}
input{width:min(480px,100%);padding:8px 10px;border:1px solid var(--line);border-radius:6px;margin:0 0 10px;font:inherit;background:var(--bg);color:var(--ink)}
.wrap{overflow:auto;max-height:65vh;border:1px solid var(--line);border-radius:6px}table{border-collapse:collapse;width:100%;font-size:12px}
th,td{text-align:left;vertical-align:top;border-bottom:1px solid var(--line);padding:7px 8px;max-width:520px;word-break:break-word}th{position:sticky;top:0;background:var(--th)}
td.warn{background:var(--warn-bg);color:var(--warn-ink)}.hidden{display:none}
</style></head><body>
<header><h1>Group nesting impact: $(& $e $Result.SourceGroupName)</h1>
<p>Generated $(& $e $Result.GeneratedAt). Read-only Microsoft Graph discovery: nothing was changed.</p>
<p>Effective members: $(& $e $Result.SourceMemberCount) ($(& $e $Result.SourceMemberTypes)). Groups nested inside the source: $nested.</p></header>
<main>$gapNote$truncNote
<div class="cards"><div class="card"><b>$(@($Result.DirectParents).Count)</b>direct parent groups</div><div class="card"><b>$sameAsSource</b>same members as the source (retarget)</div><div class="card"><b>$([Math]::Max(0, @($Result.Groups).Count - 1))</b>groups in the chain</div><div class="card"><b>$(@($Result.Consumers).Count)</b>deployments and access entries</div><div class="card"><b>$excl</b>used as exclusions</div><div class="card"><b>$losing</b>direct adds proposed</div></div>
$($body -join "`n")
</main>
<script>function f(id,q){q=q.toLowerCase();document.querySelectorAll('#'+id+' tbody tr').forEach(function(r){r.classList.toggle('hidden',r.innerText.toLowerCase().indexOf(q)<0)});}</script>
</body></html>
"@
}

#endregion

#region CSV output

# Fixed column order per CSV. Also lets an empty result still carry its
# header row, so the file opens cleanly and later tooling can read it.
$script:GndCsvColumns = @{
    'DirectParents.csv' = @('DirectParentName', 'DirectParentId', 'Pattern', 'SuggestedApproach', 'SourceMembers', 'MembersOutsideSource', 'OtherDirectEntries', 'AlreadyDirectMember', 'RetainedViaOtherPath', 'LosesMembership', 'ManualReview', 'GroupsAbove', 'Deployments', 'ExclusionUses', 'Flags')
    'Groups.csv'        = @('Role', 'GroupName', 'GroupId', 'Depth', 'ReachedVia', 'Membership', 'Origin', 'MailEnabled', 'RoleAssignable', 'Includes', 'Excludes', 'Flags')
    'Consumers.csv'     = @('GroupName', 'GroupId', 'Source', 'Workload', 'ItemName', 'ItemId', 'ItemType', 'Assignment', 'Intent', 'FilterType', 'FilterName')
    'FlattenPlan.csv'   = @('ParentGroupName', 'ParentGroupId', 'Step', 'Action', 'MemberType', 'MemberId', 'MemberDisplayName', 'UserPrincipalName', 'DeviceId')
    'Impact.csv'        = @('DirectParentName', 'DirectParentId', 'AffectedGroupName', 'AffectedGroupId', 'AffectedIsDirectParent', 'MemberType', 'MemberId', 'MemberDisplayName', 'UserPrincipalName', 'DeviceId', 'Status')
    'Coverage.csv'      = @('Area', 'Status', 'Items', 'Detail')
}

function Export-GndCsv {
    # Writes -Rows with the fixed columns for -Name; an empty set writes the
    # header row only. The caller decides (ShouldProcess) whether to write.
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]] $Rows,
        [Parameter(Mandatory)] [ValidateScript({ $script:GndCsvColumns.ContainsKey($_) })] [string] $Name,
        [Parameter(Mandatory)] [string] $Directory
    )
    $columns = $script:GndCsvColumns[$Name]
    $path = Join-Path $Directory $Name
    if ($Rows.Count -eq 0) {
        $header = '"' + ($columns -join '","') + '"'
        Set-Content -LiteralPath $path -Value $header -Encoding UTF8
        return
    }
    $Rows | Select-Object -Property $columns | Export-Csv -LiteralPath $path -NoTypeInformation -Encoding UTF8
}

#endregion
