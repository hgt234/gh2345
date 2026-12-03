#requires -Version 5.1
#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
<#
Offline Pester tests for GroupNestingDiscovery. Graph is replaced by a fake
router behind a mocked Invoke-MgGraphRequest. No network, no tenant.

Fixture (mirrors "Entra group A nested in App groups A/B/C"):

  SRC  Entra group A    members: u1, u2, u3, d1 (device), SUB (group)
  SUB  Sub group        members: u4
  APA  App group A      members: SRC, u1 (direct already)
  APB  App group B      members: SRC, OTH (group), u9 (not in SRC)
  OTH  Other group      members: u2
  APC  App group C      members: SRC
  TOP  Top group        members: APC, u3       (one level above App group C)
#>

BeforeAll {
    . (Join-Path $PSScriptRoot 'GroupNestingDiscovery.Common.ps1')
    $script:scriptPath = Join-Path $PSScriptRoot 'Get-GroupNestingImpact.ps1'

    function Get-FakeUser { param([string] $Id) [pscustomobject]@{ '@odata.type' = '#microsoft.graph.user'; id = $Id; displayName = "User $Id"; userPrincipalName = "$Id@example.test" } }
    function Get-FakeDevice { param([string] $Id) [pscustomobject]@{ '@odata.type' = '#microsoft.graph.device'; id = $Id; displayName = "Device $Id"; deviceId = "dev-$Id" } }
    function Get-FakeGroupRef { param([string] $Id, [string] $Name) [pscustomobject]@{ '@odata.type' = '#microsoft.graph.group'; id = $Id; displayName = $Name } }

    function Get-FakeName { @{ SRC = 'Entra group A'; SUB = 'Sub group'; APA = 'App group A'; APB = 'App group B'; OTH = 'Other group'; APC = 'App group C'; TOP = 'Top group' } }
    $script:names = Get-FakeName

    function Get-FakeTenant {
        $n = Get-FakeName
        @{
            Members = @{
                SRC = @((Get-FakeUser 'u1'), (Get-FakeUser 'u2'), (Get-FakeUser 'u3'), (Get-FakeDevice 'd1'), (Get-FakeGroupRef 'SUB' $n.SUB))
                SUB = @((Get-FakeUser 'u4'))
                APA = @((Get-FakeGroupRef 'SRC' $n.SRC), (Get-FakeUser 'u1'))
                APB = @((Get-FakeGroupRef 'SRC' $n.SRC), (Get-FakeGroupRef 'OTH' $n.OTH), (Get-FakeUser 'u9'))
                OTH = @((Get-FakeUser 'u2'))
                APC = @((Get-FakeGroupRef 'SRC' $n.SRC))
                TOP = @((Get-FakeGroupRef 'APC' $n.APC), (Get-FakeUser 'u3'))
            }
            Parents = @{
                SRC = @((Get-FakeGroupRef 'APA' $n.APA), (Get-FakeGroupRef 'APB' $n.APB), (Get-FakeGroupRef 'APC' $n.APC))
                APA = @(); APB = @(); APC = @((Get-FakeGroupRef 'TOP' $n.TOP)); TOP = @(); SUB = @((Get-FakeGroupRef 'SRC' $n.SRC)); OTH = @((Get-FakeGroupRef 'APB' $n.APB))
            }
            Details = @{
                SRC = [pscustomobject]@{ id = 'SRC'; displayName = $n.SRC; groupTypes = @(); onPremisesSyncEnabled = $null; mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; assignedLicenses = @() }
                APA = [pscustomobject]@{ id = 'APA'; displayName = $n.APA; groupTypes = @(); onPremisesSyncEnabled = $null; mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; assignedLicenses = @() }
                APB = [pscustomobject]@{ id = 'APB'; displayName = $n.APB; groupTypes = @(); onPremisesSyncEnabled = $true; mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; assignedLicenses = @() }
                APC = [pscustomobject]@{ id = 'APC'; displayName = $n.APC; groupTypes = @(); onPremisesSyncEnabled = $null; mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; assignedLicenses = @([pscustomobject]@{ skuId = 'sku-1' }) }
                TOP = [pscustomobject]@{ id = 'TOP'; displayName = $n.TOP; groupTypes = @(); onPremisesSyncEnabled = $null; mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; assignedLicenses = @() }
            }
        }
    }

    # Fake Graph: routes a request URI to fixture data.
    function Get-FakeGraphResponse {
        param([string] $Uri)
        # Built per call: mock bodies can run in another script's scope.
        $tenant = Get-FakeTenant
        $parsed = [uri]$Uri
        $path = $parsed.AbsolutePath
        $query = [uri]::UnescapeDataString($parsed.Query)
        switch -Regex ($path) {
            '^/v1\.0/groups/([^/]+)/members$' {
                $id = $Matches[1]
                $all = @($tenant.Members[$id])
                # Page the source group's members to prove nextLink is followed.
                if ($id -eq 'SRC') {
                    if ($query -match 'page=2') { return [pscustomobject]@{ value = @($all | Select-Object -Skip 2) } }
                    return [pscustomobject]@{ value = @($all | Select-Object -First 2); '@odata.nextLink' = 'https://graph.microsoft.com/v1.0/groups/SRC/members?page=2' }
                }
                return [pscustomobject]@{ value = $all }
            }
            '^/v1\.0/groups/([^/]+)/memberOf/microsoft\.graph\.group$' { return [pscustomobject]@{ value = @($tenant.Parents[$Matches[1]]) } }
            '^/v1\.0/groups/([^/]+)/appRoleAssignments$' {
                if ($Matches[1] -eq 'APA') { return [pscustomobject]@{ value = @([pscustomobject]@{ resourceDisplayName = 'Contoso HR'; resourceId = 'sp-1'; appRoleId = 'role-1' }) } }
                return [pscustomobject]@{ value = @() }
            }
            '^/v1\.0/groups/([^/]+)$' { return $tenant.Details[$Matches[1]] }
            '^/v1\.0/groups$' {
                if ($query -match "displayName eq 'Entra group A'") { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'SRC'; displayName = 'Entra group A' }) } }
                if ($query -match "displayName eq 'Duplicate'") { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'X1'; displayName = 'Duplicate' }, [pscustomobject]@{ id = 'X2'; displayName = 'Duplicate' }) } }
                return [pscustomobject]@{ value = @() }
            }
            '^/v1\.0/identity/conditionalAccess/policies$' {
                return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'ca-1'; displayName = 'Require MFA'; state = 'enabled'; conditions = [pscustomobject]@{ users = [pscustomobject]@{ includeGroups = @('APA'); excludeGroups = @('TOP') } } }) }
            }
            '^/beta/deviceManagement/assignmentFilters$' { return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'flt-1'; displayName = 'AVD session hosts'; rule = '(device.deviceName -startsWith "AVD")' }) } }
            '^/beta/deviceAppManagement/mobileApps$' {
                return [pscustomobject]@{ value = @([pscustomobject]@{ '@odata.type' = '#microsoft.graph.win32LobApp'; id = 'app-1'; displayName = 'Adobe Reader' }) }
            }
            '^/beta/deviceAppManagement/mobileApps/app-1/assignments$' {
                return [pscustomobject]@{ value = @(
                        [pscustomobject]@{ intent = 'required'; target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = 'APA'; deviceAndAppManagementAssignmentFilterId = 'flt-1'; deviceAndAppManagementAssignmentFilterType = 'exclude' } }
                        [pscustomobject]@{ intent = 'required'; target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = 'UNRELATED'; deviceAndAppManagementAssignmentFilterId = $null; deviceAndAppManagementAssignmentFilterType = 'none' } }
                    )
                }
            }
            '^/beta/deviceManagement/configurationPolicies$' {
                return [pscustomobject]@{ value = @([pscustomobject]@{ id = 'cp-1'; name = 'Edge baseline'; platforms = 'windows10' }, [pscustomobject]@{ id = 'cp-broken'; name = 'Unreadable' }) }
            }
            '^/beta/deviceManagement/configurationPolicies/cp-broken/assignments$' { throw 'Forbidden (fake)' }
            '^/beta/deviceManagement/configurationPolicies/cp-1/assignments$' {
                return [pscustomobject]@{ value = @([pscustomobject]@{ target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget'; groupId = 'APB' } }) }
            }
            '^/beta/deviceManagement/deviceCompliancePolicies$' { throw 'Forbidden (fake)' }
            default { return [pscustomobject]@{ value = @() } }
        }
    }

    function Get-FakeGetter {
        param([hashtable] $Map)
        # Returns a scriptblock over normalized fixture members/parents.
        $tenant = Get-FakeTenant
        if ($Map) { $tenant.Members = $Map }
        $script:getterTenant = $tenant
        { param($id) @($script:getterTenant.Members[$id]) | ForEach-Object { ConvertTo-GndDirectoryObject $_ } }
    }
}

Describe 'Test-GndReadOnlyScope' {
    It 'accepts read scopes and OpenID scopes' {
        @(Test-GndReadOnlyScope -Scope @('openid', 'profile', 'offline_access', 'email', 'User.Read', 'Group.Read.All', 'GroupMember.Read.All', 'User.ReadBasic.All', 'Policy.Read.All', 'Policy.Read.ConditionalAccess', 'DeviceManagementApps.Read.All')).Count | Should -Be 0
    }
    It 'returns every scope that is not read-only' {
        $result = @(Test-GndReadOnlyScope -Scope @('Group.Read.All', 'DeviceManagementApps.ReadWrite.All', 'Directory.AccessAsUser.All', 'User.ReadWrite'))
        $result | Should -Be @('DeviceManagementApps.ReadWrite.All', 'Directory.AccessAsUser.All', 'User.ReadWrite')
    }
    It 'handles an empty scope list' {
        @(Test-GndReadOnlyScope -Scope @()).Count | Should -Be 0
    }
}

Describe 'Get-GndAncestry' {
    BeforeAll {
        $script:fakeTenant = Get-FakeTenant
        $script:parents = { param($id) @($script:fakeTenant.Parents[$id]) | ForEach-Object { [pscustomobject]@{ Id = $_.id; DisplayName = $_.displayName } } }
    }
    It 'finds direct parents and groups above them' {
        $result = Get-GndAncestry -SourceGroupId 'SRC' -GetParents $script:parents
        @($result.Nodes.Keys | Sort-Object) | Should -Be @('APA', 'APB', 'APC', 'TOP')
        $result.Nodes['APA'].IsDirectParent | Should -BeTrue
        $result.Nodes['TOP'].IsDirectParent | Should -BeFalse
        $result.Nodes['TOP'].Depth | Should -Be 2
        @($result.Nodes['TOP'].ReachedVia) | Should -Be @('APC')
        $result.Truncated | Should -BeFalse
    }
    It 'ignores a cycle back to the source group' {
        $script:fakeTenant.Parents['TOP'] = @((Get-FakeGroupRef 'SRC' 'Entra group A'))
        $result = Get-GndAncestry -SourceGroupId 'SRC' -GetParents $script:parents
        $result.Nodes.ContainsKey('SRC') | Should -BeFalse
        $script:fakeTenant.Parents['TOP'] = @()
    }
    It 'reports truncation when MaxDepth stops the walk' {
        $result = Get-GndAncestry -SourceGroupId 'SRC' -GetParents $script:parents -MaxDepth 1
        $result.Nodes.ContainsKey('TOP') | Should -BeFalse
        $result.Truncated | Should -BeTrue
    }
    It 'lists every ancestor of a group from the parent map' {
        $result = Get-GndAncestry -SourceGroupId 'SRC' -GetParents $script:parents
        @(Get-GndAncestorId -StartId 'APC' -ParentMap $result.ParentMap) | Should -Be @('TOP')
        @(Get-GndAncestorId -StartId 'APA' -ParentMap $result.ParentMap).Count | Should -Be 0
    }
}

Describe 'Get-GndEffectiveMember' {
    It 'expands nested groups and returns only non-group members' {
        $members = Get-GndEffectiveMember -GroupId 'SRC' -GetMembers (Get-FakeGetter)
        @($members.Keys | Sort-Object) | Should -Be @('d1', 'u1', 'u2', 'u3', 'u4')
        $members['d1'].Type | Should -Be 'Device'
    }
    It 'removes exactly one nesting edge when asked' {
        $members = Get-GndEffectiveMember -GroupId 'TOP' -GetMembers (Get-FakeGetter) -SkipParentId 'APC' -SkipChildId 'SRC'
        @($members.Keys) | Should -Be @('u3')
    }
    It 'survives a membership cycle' {
        $map = (Get-FakeTenant).Members
        $map['SUB'] = @((Get-FakeUser 'u4'), (Get-FakeGroupRef 'SRC' 'Entra group A'))
        $members = Get-GndEffectiveMember -GroupId 'SRC' -GetMembers (Get-FakeGetter -Map $map)
        $members.Count | Should -Be 5
    }
}

Describe 'Get-GndFlattenImpact and Get-GndFlattenPlan' {
    BeforeAll {
        $script:getter = Get-FakeGetter
        $script:source = Get-GndEffectiveMember -GroupId 'SRC' -GetMembers $script:getter
        function Get-Impact { param([string] $Parent, [string[]] $Above = @())
            @(Get-GndFlattenImpact -SourceGroupId 'SRC' -SourceMembers $script:source -DirectParentId $Parent -AboveParentIds $Above -GetMembers $script:getter -GroupNames $script:names)
        }
        function Get-Status { param($Rows, [string] $Group, [string] $Member)
            ($Rows | Where-Object { $_.AffectedGroupId -eq $Group -and $_.MemberId -eq $Member }).Status
        }
    }
    It 'marks a member who is already direct' {
        $rows = Get-Impact 'APA'
        Get-Status $rows 'APA' 'u1' | Should -Be 'AlreadyDirectMember'
        Get-Status $rows 'APA' 'u4' | Should -Be 'LosesMembership'
        Get-Status $rows 'APA' 'd1' | Should -Be 'LosesMembership'
    }
    It 'marks a member who keeps membership through another nested group' {
        $rows = Get-Impact 'APB'
        Get-Status $rows 'APB' 'u2' | Should -Be 'RetainedViaOtherPath'
        Get-Status $rows 'APB' 'u1' | Should -Be 'LosesMembership'
    }
    It 'evaluates groups above the direct parent' {
        $rows = Get-Impact 'APC' @('TOP')
        Get-Status $rows 'APC' 'u3' | Should -Be 'LosesMembership'
        Get-Status $rows 'TOP' 'u3' | Should -Be 'RetainedViaOtherPath'
        Get-Status $rows 'TOP' 'u1' | Should -Be 'LosesMembership'
        @($rows | Where-Object AffectedGroupId -EQ 'TOP').Count | Should -Be 5
    }
    It 'plans adds for losing users and devices, then the nesting removal last' {
        $plan = @(Get-GndFlattenPlan -ImpactRows (Get-Impact 'APA') -SourceGroupId 'SRC' -SourceGroupName 'Entra group A')
        @($plan | Where-Object Action -EQ 'AddDirectMember' | ForEach-Object { $_.MemberId } | Sort-Object) | Should -Be @('d1', 'u2', 'u3', 'u4')
        $plan[-1].Action | Should -Be 'RemoveNestedGroup'
        $plan[-1].Step | Should -Be 2
        $plan[-1].MemberId | Should -Be 'SRC'
        @($plan | Where-Object Step -EQ 1 | Where-Object Action -EQ 'RemoveNestedGroup').Count | Should -Be 0
    }
    It 'marks non-user, non-device members for manual review' {
        $map = (Get-FakeTenant).Members
        $map['SUB'] = @((Get-FakeUser 'u4'), [pscustomobject]@{ '@odata.type' = '#microsoft.graph.orgContact'; id = 'c1'; displayName = 'Contact' })
        $getter = Get-FakeGetter -Map $map
        $source = Get-GndEffectiveMember -GroupId 'SRC' -GetMembers $getter
        $rows = @(Get-GndFlattenImpact -SourceGroupId 'SRC' -SourceMembers $source -DirectParentId 'APA' -AboveParentIds @() -GetMembers $getter -GroupNames $script:names)
        $plan = @(Get-GndFlattenPlan -ImpactRows $rows -SourceGroupId 'SRC' -SourceGroupName 'Entra group A')
        ($plan | Where-Object MemberId -EQ 'c1').Action | Should -Be 'ManualReview'
    }
    It 'leaves every affected group with the same effective members after the plan is applied' {
        foreach ($case in @(@{ Parent = 'APA'; Above = @() }, @{ Parent = 'APB'; Above = @() }, @{ Parent = 'APC'; Above = @('TOP') })) {
            $rows = Get-Impact $case.Parent $case.Above
            $plan = @(Get-GndFlattenPlan -ImpactRows $rows -SourceGroupId 'SRC' -SourceGroupName 'Entra group A')

            # Apply the plan to a copy of the membership map.
            $after = (Get-FakeTenant).Members
            foreach ($step in $plan) {
                if ($step.Action -eq 'AddDirectMember') {
                    $original = @($script:source[$step.MemberId])[0]
                    $raw = if ($original.Type -eq 'Device') { Get-FakeDevice $step.MemberId } else { Get-FakeUser $step.MemberId }
                    $after[$step.ParentGroupId] = @($after[$step.ParentGroupId]) + $raw
                }
                if ($step.Action -eq 'RemoveNestedGroup') {
                    $after[$step.ParentGroupId] = @($after[$step.ParentGroupId] | Where-Object { $_.id -ne 'SRC' })
                }
            }
            $afterGetter = Get-FakeGetter -Map $after
            foreach ($groupId in @($case.Parent) + $case.Above) {
                $beforeIds = @((Get-GndEffectiveMember -GroupId $groupId -GetMembers $script:getter).Keys | Sort-Object)
                $afterIds = @((Get-GndEffectiveMember -GroupId $groupId -GetMembers $afterGetter).Keys | Sort-Object)
                $afterIds | Should -Be $beforeIds -Because "flattening $($case.Parent) must not change $groupId"
            }
            # The nesting is gone from the direct parent.
            @($after[$case.Parent] | Where-Object { $_.id -eq 'SRC' }).Count | Should -Be 0
            $script:getter = Get-FakeGetter
        }
    }
}

Describe 'Consumer records' {
    It 'maps include, exclude and all-users targets and resolves filters' {
        $filters = @{ 'flt-1' = [pscustomobject]@{ displayName = 'AVD session hosts' } }
        $policy = [pscustomobject]@{ id = 'p1'; name = 'Settings catalog policy' }
        $include = ConvertTo-GndAssignmentRecord -Workload 'W' -Policy $policy -FilterMap $filters -Assignment ([pscustomobject]@{ target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = 'g1'; deviceAndAppManagementAssignmentFilterId = 'flt-1'; deviceAndAppManagementAssignmentFilterType = 'exclude' } })
        $exclude = ConvertTo-GndAssignmentRecord -Workload 'W' -Policy $policy -FilterMap $filters -Assignment ([pscustomobject]@{ target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.exclusionGroupAssignmentTarget'; groupId = 'g2' } })
        $allUsers = ConvertTo-GndAssignmentRecord -Workload 'W' -Policy $policy -FilterMap $filters -Assignment ([pscustomobject]@{ target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.allLicensedUsersAssignmentTarget' } })
        $include.Assignment | Should -Be 'Include'
        $include.FilterName | Should -Be 'AVD session hosts'
        $include.FilterType | Should -Be 'exclude'
        $include.ItemName | Should -Be 'Settings catalog policy'
        $exclude.Assignment | Should -Be 'Exclude'
        $allUsers.Assignment | Should -Be 'AllUsers'
    }
    It 'reports an unknown filter id instead of dropping it' {
        $record = ConvertTo-GndAssignmentRecord -Workload 'W' -Policy ([pscustomobject]@{ id = 'p'; displayName = 'P' }) -FilterMap @{} -Assignment ([pscustomobject]@{ target = [pscustomobject]@{ '@odata.type' = '#microsoft.graph.groupAssignmentTarget'; groupId = 'g'; deviceAndAppManagementAssignmentFilterId = 'missing'; deviceAndAppManagementAssignmentFilterType = 'include' } })
        $record.FilterName | Should -Be 'Unresolved filter [missing]'
    }
    It 'splits Conditional Access include and exclude groups' {
        $records = @(ConvertTo-GndConditionalAccessRecord -Policy ([pscustomobject]@{ id = 'ca'; displayName = 'CA'; state = 'enabled'; conditions = [pscustomobject]@{ users = [pscustomobject]@{ includeGroups = @('g1'); excludeGroups = @('g2', 'g3') } } }))
        @($records | Where-Object Assignment -EQ 'Include').GroupId | Should -Be 'g1'
        @($records | Where-Object Assignment -EQ 'Exclude' | ForEach-Object { $_.GroupId }) | Should -Be @('g2', 'g3')
    }
}

Describe 'Get-GndGroupRiskFlag' {
    It 'warns about reverse exclusion, AD sync and missing coverage' {
        $group = [pscustomobject]@{ onPremisesSyncEnabled = $true; mailEnabled = $false; isAssignableToRole = $false; assignedLicenses = @() }
        $consumers = @([pscustomobject]@{ Assignment = 'Exclude'; Workload = 'Conditional Access'; ItemName = 'Block legacy auth' })
        $flags = @(Get-GndGroupRiskFlag -Group $group -Consumers $consumers -IsDirectParent $true)
        ($flags -join ' ') | Should -Match 'REVERSE EXCLUSION.*Block legacy auth'
        ($flags -join ' ') | Should -Match 'SYNCED FROM ON-PREM AD'
        $none = @(Get-GndGroupRiskFlag -Group $group -Consumers @() -IsDirectParent $false -CoverageComplete $false)
        ($none -join ' ') | Should -Match 'NO CONSUMERS FOUND.*could not be read'
        ($none -join ' ') | Should -Not -Match 'SYNCED'
    }
}

Describe 'Invoke-GndDiscovery (mocked Graph)' {
    BeforeAll {
        $script:fakeTenant = Get-FakeTenant
        Mock Invoke-MgGraphRequest { Get-FakeGraphResponse -Uri $Uri }
        $script:result = Invoke-GndDiscovery -SourceGroupId 'SRC'
    }
    It 'only ever sends GET requests' {
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -ParameterFilter { $Method -eq 'GET' }
    }
    It 'follows paging and finds every source member' {
        $script:result.SourceMemberCount | Should -Be 5
        $script:result.NestedInSource | Should -Be @('Sub group')
    }
    It 'summarizes each direct parent' {
        $apa = $script:result.DirectParents | Where-Object DirectParentId -EQ 'APA'
        $apa.AlreadyDirectMember | Should -Be 1
        $apa.LosesMembership | Should -Be 4
        $apc = $script:result.DirectParents | Where-Object DirectParentId -EQ 'APC'
        $apc.GroupsAbove | Should -Be 'Top group'
        @($script:result.DirectParents).Count | Should -Be 3
    }
    It 'collects Intune, Conditional Access, app role and licensing consumers for in-scope groups only' {
        $c = $script:result.Consumers
        @($c | Where-Object { $_.Workload -eq 'App' -and $_.GroupId -eq 'APA' }).Count | Should -Be 1
        @($c | Where-Object GroupId -EQ 'UNRELATED').Count | Should -Be 0
        ($c | Where-Object Workload -EQ 'Settings catalog / endpoint security').Assignment | Should -Be 'Exclude'
        @($c | Where-Object Workload -EQ 'Conditional Access').Count | Should -Be 2
        ($c | Where-Object Workload -EQ 'Enterprise app role').ItemName | Should -Be 'Contoso HR'
        ($c | Where-Object Workload -EQ 'Group-based licensing').GroupId | Should -Be 'APC'
        ($c | Where-Object Workload -EQ 'App').FilterName | Should -Be 'AVD session hosts'
    }
    It 'reads assignments with the documented per-item call, never $expand' {
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -ParameterFilter { $Uri -like '*/configurationPolicies/cp-1/assignments' }
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -ParameterFilter { $Uri -like '*/mobileApps/app-1/assignments' }
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -Times 0 -Exactly -ParameterFilter { $Uri -like '*expand*' }
    }
    It 'marks a workload Partial when some items cannot be read' {
        $row = $script:result.Coverage | Where-Object Area -EQ 'Intune: Settings catalog / endpoint security'
        $row.Status | Should -Be 'Partial'
        $row.Detail | Should -Match '1 item'
    }
    It 'sends the advanced-query header and $count for members and memberOf' {
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -Times 0 -Exactly -ParameterFilter {
            ($Uri -match '/members\?|/memberOf/') -and -not ($Headers -and $Headers['ConsistencyLevel'] -eq 'eventual' -and ($Uri -match 'count=true' -or $Uri -match 'page=2'))
        }
        Should -Invoke Invoke-MgGraphRequest -Scope Describe -ParameterFilter { $Uri -match '/memberOf/microsoft\.graph\.group\?' -and $Headers['ConsistencyLevel'] -eq 'eventual' }
    }
    It 'records an unreadable workload as a coverage gap instead of failing' {
        ($script:result.Coverage | Where-Object Area -EQ 'Intune: Compliance policy').Status | Should -Be 'NotRead'
    }
    It 'flags reverse exclusion and AD-synced parents' {
        ($script:result.Groups | Where-Object GroupId -EQ 'APB').Flags | Should -Match 'REVERSE EXCLUSION'
        ($script:result.Groups | Where-Object GroupId -EQ 'APB').Flags | Should -Match 'SYNCED FROM ON-PREM AD'
        ($script:result.Groups | Where-Object GroupId -EQ 'TOP').Flags | Should -Match 'REVERSE EXCLUSION.*Require MFA'
    }
    It 'classifies parents whose effective members equal the source as SameAsSource' {
        $apa = $script:result.DirectParents | Where-Object DirectParentId -EQ 'APA'
        $apa.Pattern | Should -Be 'SameAsSource'
        $apa.MembersOutsideSource | Should -Be 0
        $apa.OtherDirectEntries | Should -Be 1
        $apa.SuggestedApproach | Should -Match '^Retarget'
        $apb = $script:result.DirectParents | Where-Object DirectParentId -EQ 'APB'
        $apb.Pattern | Should -Be 'Mixed'
        $apb.MembersOutsideSource | Should -Be 1
        $apb.OtherDirectEntries | Should -Be 2
        $apb.SuggestedApproach | Should -Match '^Flatten in place'
        $apc = $script:result.DirectParents | Where-Object DirectParentId -EQ 'APC'
        $apc.Pattern | Should -Be 'SameAsSource'
        $apc.SuggestedApproach | Should -Match 'nested in other groups'
    }
    It 'builds one removal step per direct parent' {
        @($script:result.Plan | Where-Object Action -EQ 'RemoveNestedGroup').Count | Should -Be 3
    }
}

Describe 'Get-GroupNestingImpact.ps1' {
    BeforeAll {
        function Get-FakeSecureToken {
            # Built char by char: a fixture, not a secret.
            $secure = New-Object System.Security.SecureString
            foreach ($char in 'fake-token'.ToCharArray()) { $secure.AppendChar($char) }
            $secure.MakeReadOnly()
            return $secure
        }
        function Get-ReadScope { @('openid', 'profile', 'User.Read', 'Group.Read.All', 'User.ReadBasic.All', 'Device.Read.All', 'DeviceManagementApps.Read.All', 'DeviceManagementConfiguration.Read.All', 'DeviceManagementScripts.Read.All', 'DeviceManagementServiceConfig.Read.All', 'Policy.Read.All', 'Directory.Read.All') }
    }
    BeforeEach {
        Mock Connect-MgGraph { }
        Mock Get-MgContext { [pscustomobject]@{ Scopes = @(Get-ReadScope) } }
        Mock Invoke-MgGraphRequest { Get-FakeGraphResponse -Uri $Uri }
        $script:out = Join-Path $TestDrive ([guid]::NewGuid().ToString())
    }
    It 'requests only read-only scopes' {
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -WarningAction SilentlyContinue
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { @(Test-GndReadOnlyScope -Scope $Scopes).Count -eq 0 -and $ContextScope -eq 'Process' }
    }
    It 'passes device code sign-in through only when asked' {
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -UseDeviceCode -WarningAction SilentlyContinue
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -WarningAction SilentlyContinue
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { $UseDeviceCode -eq $true }
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { -not $UseDeviceCode }
    }
    It 'connects with a supplied access token and still applies the scope guard' {
        $token = Get-FakeSecureToken
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -AccessToken $token -WarningAction SilentlyContinue
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { $null -ne $AccessToken -and $null -eq $Scopes }
        Mock Get-MgContext { [pscustomobject]@{ Scopes = @('Group.ReadWrite.All', 'Directory.AccessAsUser.All') } }
        { & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -AccessToken $token } | Should -Throw '*not read-only: Group.ReadWrite.All, Directory.AccessAsUser.All*'
    }
    It 'refuses an access token combined with sign-in options' {
        $token = Get-FakeSecureToken
        { & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -AccessToken $token -TenantId 'example.test' } | Should -Throw '*cannot be combined with: -TenantId*'
        Should -Invoke Connect-MgGraph -Times 0 -Exactly
    }
    It 'drops the optional scopes when their areas are skipped' {
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -SkipIntune -SkipConditionalAccess -SkipAppRoleAssignment -WarningAction SilentlyContinue
        Should -Invoke Connect-MgGraph -Times 1 -Exactly -ParameterFilter { (@($Scopes) -join ',') -eq 'Group.Read.All,User.ReadBasic.All,Device.Read.All' }
    }
    It 'writes no files with -WhatIf but still returns the full discovery' {
        # Regression: ForEach-Object <MemberName> honors -WhatIf and returned
        # nothing, which silently emptied parts of the result.
        $result = & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -PassThru -WarningAction SilentlyContinue
        Test-Path -LiteralPath $script:out | Should -BeFalse
        @($result.Groups).Count | Should -Be 5
        @($result.Groups | Where-Object { $_.GroupId -eq 'TOP' }).Count | Should -Be 1
        $result.NestedInSource | Should -Be @('Sub group')
        @($result.Plan).Count | Should -BeGreaterThan 3
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
    }
    It 'writes the report files' {
        $result = & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -PassThru -WarningAction SilentlyContinue
        $run = @(Get-ChildItem -LiteralPath $script:out -Directory)
        $run.Count | Should -Be 1
        $run[0].Name | Should -Match '^Entra-group-A_\d{8}_\d{6}$'
        foreach ($name in @('Report.html', 'DirectParents.csv', 'Groups.csv', 'Consumers.csv', 'FlattenPlan.csv', 'Impact.csv', 'Coverage.csv', 'Summary.json')) {
            Test-Path -LiteralPath (Join-Path $run[0].FullName $name) | Should -BeTrue -Because $name
        }
        @(Import-Csv -LiteralPath (Join-Path $run[0].FullName 'FlattenPlan.csv') | Where-Object Action -EQ 'RemoveNestedGroup').Count | Should -Be 3
        (Get-Content -LiteralPath (Join-Path $run[0].FullName 'Report.html') -Raw) | Should -Match 'Group nesting impact: Entra group A'
        $result.SourceGroupId | Should -Be 'SRC'
    }
    It 'stops when the token holds a write scope' {
        Mock Get-MgContext { [pscustomobject]@{ Scopes = @(Get-ReadScope) + 'DeviceManagementApps.ReadWrite.All' } }
        { & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf } | Should -Throw '*not read-only: DeviceManagementApps.ReadWrite.All*'
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly
    }
    It 'continues with a warning when broader scopes are explicitly allowed' {
        Mock Get-MgContext { [pscustomobject]@{ Scopes = @(Get-ReadScope) + 'Directory.AccessAsUser.All' } }
        $warnings = $null
        & $script:scriptPath -GroupName 'Entra group A' -OutputDirectory $script:out -WhatIf -AllowBroaderTokenScopes -WarningVariable warnings -WarningAction SilentlyContinue
        ($warnings -join ' ') | Should -Match 'Directory.AccessAsUser.All'
        Should -Invoke Invoke-MgGraphRequest -Times 0 -Exactly -ParameterFilter { $Method -ne 'GET' }
    }
    It 'stops when a group name matches more than one group' {
        { & $script:scriptPath -GroupName 'Duplicate' -OutputDirectory $script:out -WhatIf } | Should -Throw '*More than one group*X1, X2*'
    }
    It 'stops when a group name matches nothing' {
        { & $script:scriptPath -GroupName 'Missing' -OutputDirectory $script:out -WhatIf } | Should -Throw "*No group has the display name 'Missing'*"
    }
    It 'escapes single quotes in a group name filter' {
        { & $script:scriptPath -GroupName "O'Brien team" -OutputDirectory $script:out -WhatIf } | Should -Throw '*No group*'
        Should -Invoke Invoke-MgGraphRequest -ParameterFilter { [uri]::UnescapeDataString($Uri) -match "displayName eq 'O''Brien team'" }
    }
}

Describe 'Get-GndSuggestedApproach' {
    It 'suggests retiring a group nothing targets, with a coverage caveat when needed' {
        Get-GndSuggestedApproach -Pattern Mixed -DeploymentCount 0 -HasGroupsAbove $false | Should -Match '^Retire'
        Get-GndSuggestedApproach -Pattern SameAsSource -DeploymentCount 0 -HasGroupsAbove $false -CoverageComplete $false | Should -Match 'check Coverage'
    }
}

Describe 'ConvertTo-GndHtmlTable' {
    It 'caps rows and points to the CSV' {
        $rows = @(1..3 | ForEach-Object { [pscustomobject]@{ Name = "row$_" } })
        $html = ConvertTo-GndHtmlTable -Rows $rows -Columns @('Name') -Id 't' -MaxRows 2 -CsvName 'Impact.csv'
        $html | Should -Match 'Showing the first 2 of 3 rows\. Open Impact\.csv'
        ([regex]::Matches($html, '<td>row')).Count | Should -Be 2
    }
    It 'encodes HTML in values' {
        $html = ConvertTo-GndHtmlTable -Rows @([pscustomobject]@{ Name = '<script>x</script>' }) -Columns @('Name') -Id 't'
        $html | Should -Not -Match '<script>'
        $html | Should -Match '&lt;script&gt;'
    }
}

Describe 'Export-GndCsv' {
    It 'writes the header row for an empty result' {
        Export-GndCsv -Rows @() -Name 'Consumers.csv' -Directory $TestDrive
        $lines = @(Get-Content -LiteralPath (Join-Path $TestDrive 'Consumers.csv'))
        $lines.Count | Should -Be 1
        $lines[0] | Should -Match '^"GroupName","GroupId","Source","Workload"'
        @(Import-Csv -LiteralPath (Join-Path $TestDrive 'Consumers.csv')).Count | Should -Be 0
    }
    It 'writes rows in the fixed column order' {
        Export-GndCsv -Rows @([pscustomobject]@{ Detail = 'd'; Area = 'a'; Status = 'Read'; Items = 1; Extra = 'x' }) -Name 'Coverage.csv' -Directory $TestDrive
        (Get-Content -LiteralPath (Join-Path $TestDrive 'Coverage.csv'))[0] | Should -Be '"Area","Status","Items","Detail"'
    }
    It 'rejects an unknown file name' {
        { Export-GndCsv -Rows @() -Name 'Other.csv' -Directory $TestDrive } | Should -Throw
    }
}
