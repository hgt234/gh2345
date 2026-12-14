#Requires -Version 7.2

<#
.SYNOPSIS
    Decommissions the personal desktops whose reclaim notice period has passed.

.DESCRIPTION
    Acts only on plan entries with Action Decommission, and only in Enforce
    mode. Before touching a host it reads the VM and session host again and
    re-runs the same decision on the fresh data, so a user who signed in after
    the plan was written, or a technician who exempted the host, wins. A host
    that is running, has a session, or is covered by a resource lock is
    skipped. The same check runs again after the drain and once more just
    before the session host and VM are removed.

    In every mode but Enforce, and with -WhatIf, the request function itself
    refuses anything but a read.

    Steps, in order. The VM is deleted last on purpose: its reclaim tags are
    the only work queue, so if any earlier step fails the VM stays, the next
    run sees it as still due, and the remaining steps run again. Every step is
    idempotent; a 404 counts as already done.
      1. Drain the session host (allowNewSession=false).
      2. Remove the VM-scoped role assignments this automation granted
         (Virtual Machine User Login to the user, the self-deallocate role to
         the VM's identity). Non-fatal: a missing delete permission leaves an
         orphaned assignment, reported as a warning.
      3. When the user AVD has assigned to the host has no other desktop in
         the subscription: remove their Desktop Virtualization User grant on
         the application group (Direct mode, non-fatal), and their membership
         of the workload access group (fatal, since it grants access). Other
         desktops are found from the assignments in every personal host pool,
         not from tags. With no assigned user in AVD, no access is removed.
      4. Delete the Intune managed device, matched to the Entra device ID.
      5. Delete the Entra device.
      6. Retire the ServiceNow CMDB CI (only when ServiceNowEnabled is true).
      7. Remove the session host from the host pool. This comes after step 3
         because the registration holds the assigned user, which a retry
         still needs.
      8. Delete the VM. The build sets deleteOption=Delete on the OS disk and
         NIC, so Azure removes them with the VM. A disk or NIC without that
         option is deleted explicitly after the VM is gone.
      9. Add a work note to the original RITM (non-fatal).

    The number of decommissions per run is capped (MaxDecomPerRun). Hosts over
    the cap wait for the next run. This is a circuit breaker: a fault in the
    usage signal cannot delete the whole estate in one run.

    With -WhatIf every read and re-check runs, the result says whose access
    would be removed or why it would stay, and nothing is changed.

.PARAMETER PlanPath
    Plan JSON from Get-AvdReclaimPlan.ps1.

.PARAMETER ResultPath
    Where to write the per-host step ledger.

.PARAMETER Mode
    Report, Notify, or Enforce. Only Enforce deletes anything.

.PARAMETER DesktopAppGroupName
    Desktop application group in the host pool's resource group.

.PARAMETER UserAccessMode
    Direct or Group, as for the build. Direct mode removes the user's
    Desktop Virtualization User grant on the application group.

.PARAMETER AccessGroupId
    Workload access group object ID, or empty.

.PARAMETER SelfDeallocateRoleId
    Self-deallocate role definition GUID, or empty.

.PARAMETER DeleteDevices
    'true' (default) deletes the Intune and Entra device records. 'EntraOnly'
    deletes only the Entra device, for a tenant without Intune, where the
    Intune API cannot be called. 'false' keeps both.

.PARAMETER MaxDecomPerRun
    Most decommissions per run. Default 10.

.PARAMETER ServiceNowEnabled
    'true' turns on the ServiceNow steps (retire the CMDB CI, note the RITM).
    Anything else, including undefined, turns them off: the decommission then
    skips them and records why. This is the switch
    (AVD_RECLAIM_SERVICENOW_ENABLED) for keeping retirement out of ServiceNow
    until the ServiceNow side is ready, independent of whether the ServiceNow
    variable group exists for the build.

.PARAMETER ServiceNowInstanceUrl
    ServiceNow instance URL. Empty skips the ServiceNow steps.

.PARAMETER CmdbTable
    CMDB table holding the computer CI. Default cmdb_ci_computer.

.PARAMETER CmdbRetiredField
    Field set on retirement. Default install_status.

.PARAMETER CmdbRetiredValue
    Value meaning Retired. Default 7. Check sys_choice on the instance.

.PARAMETER VmDeletePolls
    Polls (30 seconds apart) to wait for a VM deletion. Default 30.

.EXAMPLE
    ./Remove-AvdReclaimedSessionHost.ps1 -PlanPath ./reclaim-plan.json -Mode Enforce -DesktopAppGroupName vdag-prod -AccessGroupId $groupId -WhatIf

.NOTES
    Host Pools - List: https://learn.microsoft.com/rest/api/desktopvirtualization/host-pools/list
    Session Hosts - Delete: https://learn.microsoft.com/rest/api/desktopvirtualization/session-hosts/delete
    Delete a VM and its resources: https://learn.microsoft.com/azure/virtual-machines/delete
    Delete device: https://learn.microsoft.com/graph/api/device-delete
    Delete managedDevice: https://learn.microsoft.com/graph/api/intune-devices-manageddevice-delete
    Remove group member: https://learn.microsoft.com/graph/api/group-delete-members
    Role assignments - Delete by ID: https://learn.microsoft.com/rest/api/authorization/role-assignments/delete-by-id
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingPlainTextForPassword', 'ServiceNowPassword', Justification = 'The value arrives from a protected Azure DevOps secret variable; a SecureString parameter adds no protection in a non-interactive step.')]
param(
    [Parameter(Mandatory)][string]$PlanPath,
    [string]$ResultPath = (Join-Path $PWD 'reclaim-decom.json'),
    [string]$Mode = 'Report',
    [Parameter(Mandatory)][string]$DesktopAppGroupName,
    [string]$UserAccessMode = 'Direct',
    [string]$AccessGroupId = '',
    [string]$SelfDeallocateRoleId = '',
    [string]$DeleteDevices = 'true',
    [string]$MaxDecomPerRun = '10',
    [string]$ServiceNowEnabled = 'false',
    [string]$ServiceNowInstanceUrl = '',
    [string]$ServiceNowClientId = '',
    [string]$ServiceNowClientSecret = '',
    [string]$ServiceNowUserName = '',
    [string]$ServiceNowPassword = '',
    [string]$CmdbTable = 'cmdb_ci_computer',
    [string]$CmdbRetiredField = 'install_status',
    [string]$CmdbRetiredValue = '7',
    [ValidateRange(1, 120)][int]$VmDeletePolls = 30
)

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'AvdReclaim.Common.ps1')

$vmUserLoginRoleId = 'fb879df8-f326-4884-b1cf-06f3ad86be52'
$desktopUserRoleId = '1d18fff3-a72a-46b5-b4a9-0b38a3cd7e63'
$guidPattern = '\A[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\z'

$Mode = ConvertFrom-AdoMacro $Mode
if (-not $Mode) { $Mode = 'Report' }
if ($Mode -inotin @('Report', 'Notify', 'Enforce')) { throw "Mode '$Mode' is not valid. Use Report, Notify, or Enforce." }
# Only a real Enforce run may send anything but reads. This holds whatever the
# rest of the script does.
$script:AvdReadOnly = $Mode -ne 'Enforce' -or [bool]$WhatIfPreference
$UserAccessMode = ConvertFrom-AdoMacro $UserAccessMode
if (-not $UserAccessMode) { $UserAccessMode = 'Direct' }
if ($UserAccessMode -inotin @('Direct', 'Group')) { throw "UserAccessMode '$UserAccessMode' is not valid. Use Direct or Group." }
$AccessGroupId = ConvertFrom-AdoMacro $AccessGroupId
if ($AccessGroupId -and $AccessGroupId -notmatch $guidPattern) { throw "AccessGroupId '$AccessGroupId' is not a group object ID (GUID)." }
$SelfDeallocateRoleId = ConvertFrom-AdoMacro $SelfDeallocateRoleId
if ($SelfDeallocateRoleId -and $SelfDeallocateRoleId -notmatch $guidPattern) { throw "SelfDeallocateRoleId '$SelfDeallocateRoleId' is not a role-definition GUID." }
$deviceMode = ConvertFrom-AdoMacro $DeleteDevices
if (-not $deviceMode) { $deviceMode = 'true' }
if ($deviceMode -inotin @('true', 'false', 'EntraOnly')) { throw "DeleteDevices '$deviceMode' is not valid. Use true, false, or EntraOnly." }
$deviceCleanup = $deviceMode -ine 'false'
$intuneCleanup = $deviceMode -ieq 'true'
$maxDecom = 10
$capText = ConvertFrom-AdoMacro $MaxDecomPerRun
if ($capText -and (-not [int]::TryParse($capText, [ref]$maxDecom) -or $maxDecom -lt 0 -or $maxDecom -gt 500)) {
    throw "MaxDecomPerRun '$capText' must be a whole number from 0 to 500."
}
$ServiceNowInstanceUrl = (ConvertFrom-AdoMacro $ServiceNowInstanceUrl).TrimEnd('/')
$serviceNowOn = (ConvertFrom-AdoMacro $ServiceNowEnabled) -ieq 'true'
if ($serviceNowOn -and -not $ServiceNowInstanceUrl) {
    $serviceNowProblem = 'ServiceNow retirement is turned on (AVD_RECLAIM_SERVICENOW_ENABLED is true), but no ServiceNow instance is configured. Run the pipeline with serviceNowEnabled so the avd-prod-servicenow group is loaded, or turn the switch off.'
    # Report and Notify never call ServiceNow, so they only warn. Enforce
    # stops before it touches any host.
    if ($Mode -eq 'Enforce') { throw $serviceNowProblem }
    Write-Warning "$serviceNowProblem Enforce mode would stop here."
}
$serviceNowSkipReason = if (-not $serviceNowOn) { 'ServiceNow retirement is turned off (AVD_RECLAIM_SERVICENOW_ENABLED is not true).' } else { '' }
$CmdbTable = ConvertFrom-AdoMacro $CmdbTable
$CmdbRetiredField = ConvertFrom-AdoMacro $CmdbRetiredField
$CmdbRetiredValue = ConvertFrom-AdoMacro $CmdbRetiredValue
if (-not $CmdbTable) { $CmdbTable = 'cmdb_ci_computer' }
if (-not $CmdbRetiredField) { $CmdbRetiredField = 'install_status' }
if (-not $CmdbRetiredValue) { $CmdbRetiredValue = '7' }
foreach ($name in $CmdbTable, $CmdbRetiredField) {
    if ($name -notmatch '\A[a-z0-9_]+\z') { throw "ServiceNow table or field name '$name' is not valid." }
}

$plan = Get-Content -LiteralPath $PlanPath -Raw -Encoding utf8 | ConvertFrom-Json -Depth 20
$today = ConvertTo-AvdReclaimDate -Value ([string]$plan.asOfDate)
if (-not $today) { throw "Plan '$PlanPath' has no valid asOfDate." }
# A plan for a future date shortens the notice period. The pipeline only makes
# one when the lab-only override allows it, and then marks the plan.
$simulated = [bool](Get-ObjectProperty -InputObject $plan -Path 'simulatedDate')
if (-not $script:AvdReadOnly -and $today -gt [DateTime]::UtcNow.Date -and -not $simulated) {
    throw "The plan is dated $($plan.asOfDate), which is in the future. Enforce does not act on it."
}
$subscriptionId = [string]$plan.subscriptionId
$hostPoolId = [string]$plan.hostPoolId
$platformResourceGroupId = ($hostPoolId -split '/providers/')[0]
$appGroupId = "$platformResourceGroupId/providers/Microsoft.DesktopVirtualization/applicationGroups/$DesktopAppGroupName"
$arm = $script:AvdArmUrl
$graph = "$script:AvdGraphUrl/v1.0"

$due = @($plan.hosts | Where-Object Action -EQ 'Decommission' | Sort-Object VmName)
$selected = @($due | Select-Object -First $maxDecom)
$deferred = @($due | Select-Object -Skip $maxDecom)
$results = [System.Collections.Generic.List[object]]::new()
Write-Output "Mode $Mode. Due for decommission: $($due.Count); this run: $(if ($Mode -eq 'Enforce') { $selected.Count } else { 0 }); cap $maxDecom."

function Add-HostResult {
    param($Decision, [string]$Outcome, [string]$Detail, $Steps = @())
    $results.Add([pscustomobject]@{
        vmName = $Decision.VmName
        assignedUser = $Decision.AssignedUser
        ritm = $Decision.Ritm
        tagCount = $Decision.TagCount
        outcome = $Outcome
        detail = $Detail
        steps = @($Steps)
    })
    Write-Output ("  {0,-12} {1,-16} {2}" -f $Outcome, $Decision.VmName, $Detail)
}

# Session hosts and VMs this run has already removed. The assignment list below
# is read once, so without this two desktops of one user, both removed in this
# run, would each keep the other's access alive.
$removedIds = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
$assignmentCache = @{ Loaded = $false; Items = @() }

function Get-DesktopAssignment {
    # Every session host of every personal host pool in the subscription, with
    # the user AVD has assigned to it. Read once per run, on first use: one
    # call for the pools and one per personal pool.
    if (-not $assignmentCache.Loaded) {
        $pools = @(Get-AvdPagedValue -Resource Arm -Uri "$arm/subscriptions/$subscriptionId/providers/Microsoft.DesktopVirtualization/hostPools?api-version=2024-04-03" |
            Where-Object { [string](Get-ObjectProperty -InputObject $_ -Path 'properties.hostPoolType') -ieq 'Personal' })
        $assignmentCache.Items = @(foreach ($pool in $pools) {
            foreach ($item in @(Get-AvdPagedValue -Resource Arm -Uri "$arm$([string]$pool.id)/sessionHosts?api-version=2024-04-03")) {
                [pscustomobject]@{
                    SessionHostId = [string]$item.id
                    VmId = [string](Get-ObjectProperty -InputObject $item -Path 'properties.resourceId')
                    VmName = Get-AvdSessionHostLeafName -Name ([string]$item.name)
                    Pool = [string]$pool.name
                    User = [string](Get-ObjectProperty -InputObject $item -Path 'properties.assignedUser')
                }
            }
        })
        $assignmentCache.Loaded = $true
    }
    return $assignmentCache.Items
}

function Get-OtherDesktop {
    # Describes another desktop the user still has, or returns ''. Access that
    # is shared across workloads must survive the removal of one desktop.
    #
    # The assignment in AVD decides, because that is what gives the user the
    # desktop; a RequestedFor tag can be wrong or out of date. The tag is used
    # for one case only: a VM with no assigned user yet. The build adds the
    # user to the access group before it assigns the desktop, so a desktop
    # still being built shows up in the tag alone.
    param([Parameter(Mandatory)][string]$Upn, [Parameter(Mandatory)][string]$VmId, [string]$SessionHostId)
    $assignments = @(Get-DesktopAssignment)
    $other = $assignments | Where-Object {
        $_.User -ieq $Upn -and $_.VmId -ine $VmId -and $_.SessionHostId -ine $SessionHostId -and
        -not $removedIds.Contains($_.SessionHostId)
    } | Select-Object -First 1
    if ($other) { return "$($other.VmName) in $($other.Pool), assigned in AVD" }

    $assignedVmIds = @($assignments | Where-Object User | ForEach-Object VmId)
    $filter = [Uri]::EscapeDataString("tagName eq 'RequestedFor' and tagValue eq '$($Upn.Replace("'", "''"))'")
    $building = Get-AvdPagedValue -Resource Arm -Uri "$arm/subscriptions/$subscriptionId/resources?`$filter=$filter&api-version=2021-04-01" | Where-Object {
        [string]$_.type -ieq 'Microsoft.Compute/virtualMachines' -and
        [string]$_.id -ine $VmId -and
        -not $removedIds.Contains([string]$_.id) -and
        $assignedVmIds -inotcontains [string]$_.id -and
        (Get-TagValue -Resource $_ -Name 'ManagedBy') -ceq 'AvdProduction'
    } | Select-Object -First 1
    if ($building) { return "$(([string]$building.id -split '/')[-1]), requested for the user and not assigned yet" }
    return ''
}

$lockCache = @{ Loaded = $false; Items = @() }
function Get-ResourceLock {
    # Names a lock that covers one of the resources, or returns ''. A lock is
    # inherited from the resource group and the subscription. It would stop the
    # VM delete only after access and device records were already gone, and
    # somebody set it to keep the desktop.
    # https://learn.microsoft.com/azure/azure-resource-manager/management/lock-resources
    param([Parameter(Mandatory)][string[]]$ResourceId)
    if (-not $lockCache.Loaded) {
        $lockCache.Items = @(Get-AvdPagedValue -Resource Arm -Uri "$arm/subscriptions/$subscriptionId/providers/Microsoft.Authorization/locks?api-version=2020-05-01" | ForEach-Object { [string]$_.id })
        $lockCache.Loaded = $true
    }
    foreach ($lockId in $lockCache.Items) {
        $scope = ($lockId -split '/providers/Microsoft.Authorization/locks/')[0]
        foreach ($id in $ResourceId) {
            if ($id -ieq $scope -or $id.StartsWith("$scope/", [StringComparison]::OrdinalIgnoreCase)) { return ($lockId -split '/')[-1] }
        }
    }
    return ''
}

function Get-PowerState {
    param([Parameter(Mandatory)]$Vm)
    return [string](@(Get-ObjectProperty -InputObject $Vm -Path 'properties.instanceView.statuses') |
        Where-Object { [string]$_.code -like 'PowerState/*' } | Select-Object -First 1 | ForEach-Object { $_.code })
}

function Test-StillDue {
    # Reads the VM and session host again and returns why the desktop must no
    # longer be removed, or ''.
    param([Parameter(Mandatory)][string]$VmId, [string]$SessionHostId)
    $liveVm = Invoke-AvdRest -Method GET -Uri "$arm${VmId}?api-version=2024-07-01&`$expand=instanceView" -Resource Arm
    $liveHost = if ($SessionHostId) { Invoke-AvdRest -Method GET -Uri "$arm${SessionHostId}?api-version=2024-04-03" -Resource Arm } else { $null }
    $check = Get-AvdReclaimDecision -Vm $liveVm -SessionHost $liveHost -Today $today `
        -IdleDays ([int]$plan.settings.idleDays) -NoticeDays ([int]$plan.settings.noticeDays) -CamperThreshold ([int]$plan.settings.camperThreshold)
    if ($check.Action -ne 'Decommission') { return "it is now $($check.Action) ($($check.Reason))" }
    $state = Get-PowerState -Vm $liveVm
    if ($state -inotin @('PowerState/deallocated', 'PowerState/stopped')) { return "the VM is '$state'" }
    return ''
}

function Remove-ScopedRoleAssignment {
    # Deletes assignments made exactly at Scope (not inherited) whose role is
    # in RoleId, optionally for one principal.
    [CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'Medium')]
    param([Parameter(Mandatory)][string]$Scope, [Parameter(Mandatory)][string[]]$RoleId, [string]$PrincipalId)
    $filter = if ($PrincipalId) { "principalId eq '$PrincipalId'" } else { 'atScope()' }
    $assignments = Get-AvdPagedValue -Resource Arm -Uri "$arm$Scope/providers/Microsoft.Authorization/roleAssignments?api-version=2022-04-01&`$filter=$([Uri]::EscapeDataString($filter))"
    $removed = 0
    foreach ($assignment in $assignments) {
        $assignmentScope = [string](Get-ObjectProperty -InputObject $assignment -Path 'properties.scope')
        $roleDefinition = ([string](Get-ObjectProperty -InputObject $assignment -Path 'properties.roleDefinitionId') -split '/')[-1]
        if ($assignmentScope -ine $Scope -or $roleDefinition -inotin $RoleId) { continue }
        if (-not $PSCmdlet.ShouldProcess($Scope, "Delete role assignment '$([string]$assignment.name)' ($roleDefinition)")) { continue }
        [void](Invoke-AvdRest -Method DELETE -Uri "$arm$([string]$assignment.id)?api-version=2022-04-01" -Resource Arm -AllowNotFound)
        $removed++
    }
    return $removed
}

function Restore-SessionHost {
    # Puts the new-session setting back to what it was before the drain.
    param([Parameter(Mandatory)]$SessionHost)
    $before = (Get-ObjectProperty -InputObject $SessionHost -Path 'properties.allowNewSession') -ne $false
    [void](Invoke-AvdRest -Method PATCH -Uri "$arm$([string]$SessionHost.id)?api-version=2024-04-03" -Resource Arm -Body @{ properties = @{ allowNewSession = $before } } -AllowNotFound)
}

foreach ($decision in $deferred) {
    $outcome = if ($Mode -eq 'Enforce') { 'Deferred' } else { 'WouldDo' }
    Add-HostResult -Decision $decision -Outcome $outcome -Detail "Over the cap of $maxDecom decommissions per run; the next run picks it up."
}

foreach ($decision in $selected) {
    if ($Mode -ne 'Enforce') {
        Add-HostResult -Decision $decision -Outcome 'WouldDo' -Detail "$Mode mode: would decommission. $($decision.Reason)"
        continue
    }
    $steps = [System.Collections.Generic.List[object]]::new()
    # The session host this run has drained and not yet removed.
    $drained = $null
    function Add-Step([string]$Name, [string]$Outcome, [string]$Detail = '') {
        $steps.Add([pscustomobject]@{ step = $Name; outcome = $Outcome; detail = $Detail })
    }
    $vmId = [string]$decision.VmId
    $vmName = [string]$decision.VmName
    try {
        # --- Re-check on fresh data -------------------------------------
        $vm = Invoke-AvdRest -Method GET -Uri "$arm${vmId}?api-version=2024-07-01&`$expand=instanceView" -Resource Arm -AllowNotFound
        if (-not $vm) {
            Add-HostResult -Decision $decision -Outcome 'Skipped' -Detail 'The VM no longer exists.'
            continue
        }
        $sessionHost = $null
        if ($decision.SessionHostId) {
            $sessionHost = Invoke-AvdRest -Method GET -Uri "$arm$($decision.SessionHostId)?api-version=2024-04-03" -Resource Arm -AllowNotFound
        }
        $fresh = Get-AvdReclaimDecision -Vm $vm -SessionHost $sessionHost -Today $today `
            -IdleDays ([int]$plan.settings.idleDays) -NoticeDays ([int]$plan.settings.noticeDays) -CamperThreshold ([int]$plan.settings.camperThreshold)
        if ($fresh.Action -ne 'Decommission') {
            Add-HostResult -Decision $decision -Outcome 'Skipped' -Detail "State changed since the plan: now $($fresh.Action) ($($fresh.Reason))"
            continue
        }
        $powerState = Get-PowerState -Vm $vm
        if ($powerState -inotin @('PowerState/deallocated', 'PowerState/stopped')) {
            Add-HostResult -Decision $decision -Outcome 'Skipped' -Detail "The VM is '$powerState'; only a stopped VM is decommissioned."
            continue
        }

        $attached = @($vmId, [string](Get-ObjectProperty -InputObject $vm -Path 'properties.storageProfile.osDisk.managedDisk.id')) +
            @(@(Get-ObjectProperty -InputObject $vm -Path 'properties.networkProfile.networkInterfaces') | Where-Object { $_ } | ForEach-Object { [string]$_.id }) +
            @([string](Get-ObjectProperty -InputObject $sessionHost -Path 'id'))
        $lock = Get-ResourceLock -ResourceId @($attached | Where-Object { $_ })
        if ($lock) {
            Add-HostResult -Decision $decision -Outcome 'Skipped' -Detail "The resource lock '$lock' protects this desktop. Remove the lock, or exempt the desktop."
            continue
        }

        # --- Whose access goes, decided before anything changes ------------
        # Only the user AVD has assigned counts. The RequestedFor tag never
        # decides whose access is removed.
        $upn = ([string](Get-ObjectProperty -InputObject $sessionHost -Path 'properties.assignedUser')).ToLowerInvariant()
        $requestedFor = (Get-TagValue -Resource $vm -Name 'RequestedFor').ToLowerInvariant()
        $userId = ''
        $keepAccess = ''
        $keepOutcome = 'Skipped'
        if ($upn) {
            $user = Invoke-AvdRest -Method GET -Uri "$graph/users/$([Uri]::EscapeDataString($upn))?`$select=id" -Resource Graph -AllowNotFound
            $userId = [string](Get-ObjectProperty -InputObject $user -Path 'id')
            $otherDesktop = Get-OtherDesktop -Upn $upn -VmId $vmId -SessionHostId ([string]$sessionHost.id)
            if ($otherDesktop) { $keepAccess = "$upn has another desktop: $otherDesktop." }
            elseif (-not $userId) { $keepAccess = "$upn no longer exists in Entra." }
        }
        elseif (-not $sessionHost) { $keepAccess = 'Handled by the earlier run that removed the session host.' }
        elseif ($requestedFor) {
            $keepOutcome = 'Warning'
            $keepAccess = "AVD has no assigned user for this desktop. The RequestedFor tag names $requestedFor, but a tag does not prove who used it; check that user's access by hand."
        }
        else { $keepAccess = 'No assigned user.' }
        $accessPlan = if ($keepAccess) { "User access stays: $keepAccess" } else { "User access of $upn would be removed." }

        if (-not $PSCmdlet.ShouldProcess($vmName, 'Decommission: remove access, device records, CMDB CI, and the session host, and delete the VM, OS disk, and NIC')) {
            Add-HostResult -Decision $decision -Outcome 'WouldDo' -Detail "Would decommission. $($fresh.Reason) $accessPlan"
            continue
        }
        if ($upn -and $requestedFor -and $upn -ne $requestedFor) {
            Add-Step 'CheckRequestedForTag' 'Warning' "The RequestedFor tag names $requestedFor, but AVD has the desktop assigned to $upn. The AVD assignment was used."
        }

        # --- 1. Drain -------------------------------------------------------
        if ($sessionHost) {
            [void](Invoke-AvdRest -Method PATCH -Uri "$arm$([string]$sessionHost.id)?api-version=2024-04-03" -Resource Arm -Body @{ properties = @{ allowNewSession = $false } } -AllowNotFound)
            $drained = $sessionHost
            Add-Step 'Drain' 'Done'
            # The user may have connected between the check above and the
            # drain. New sessions are refused from here on, so checking once
            # more closes that gap.
            $changed = Test-StillDue -VmId $vmId -SessionHostId ([string]$sessionHost.id)
            if ($changed) {
                Restore-SessionHost -SessionHost $drained
                $drained = $null
                Add-HostResult -Decision $decision -Outcome 'Skipped' -Detail "Stopped before anything was removed: $changed. New sessions are allowed again." -Steps $steps
                continue
            }
        }

        # --- 2. VM-scoped role assignments (non-fatal) ---------------------
        $vmRoles = @($vmUserLoginRoleId)
        if ($SelfDeallocateRoleId) { $vmRoles += $SelfDeallocateRoleId }
        try {
            $count = Remove-ScopedRoleAssignment -Scope $vmId -RoleId $vmRoles -Confirm:$false
            Add-Step 'RemoveVmRoleAssignments' 'Done' "$count removed"
        }
        catch {
            Add-Step 'RemoveVmRoleAssignments' 'Warning' "Left as orphaned assignments: $($_.Exception.Message)"
            Write-Warning "${vmName}: VM role assignments were not removed and will be orphaned. $($_.Exception.Message)"
        }

        # --- 3. User access, only when this was their last desktop ---------
        if ($keepAccess) {
            Add-Step 'RemoveUserAccess' $keepOutcome $keepAccess
            if ($keepOutcome -eq 'Warning') { Write-Warning "${vmName}: $keepAccess" }
        }
        else {
            if ($UserAccessMode -eq 'Direct') {
                try {
                    $count = Remove-ScopedRoleAssignment -Scope $appGroupId -RoleId @($desktopUserRoleId) -PrincipalId $userId -Confirm:$false
                    Add-Step 'RemoveDesktopUserRole' 'Done' "$count removed"
                }
                catch {
                    Add-Step 'RemoveDesktopUserRole' 'Warning' $_.Exception.Message
                    Write-Warning "${vmName}: the Desktop Virtualization User grant for $upn was not removed. $($_.Exception.Message)"
                }
            }
            if ($AccessGroupId) {
                # /$ref removes the membership only; without it Graph would
                # delete the user object itself.
                [void](Invoke-AvdRest -Method DELETE -Uri "$graph/groups/$AccessGroupId/members/$userId/`$ref" -Resource Graph -AllowNotFound)
                Add-Step 'RemoveAccessGroupMember' 'Done'
            }
        }

        # --- 4-5. Intune and Entra device records -------------------------
        if ($deviceCleanup) {
            $nameFilter = [Uri]::EscapeDataString("displayName eq '$vmName'")
            $devices = @(Get-AvdPagedValue -Resource Graph -Uri "$graph/devices?`$filter=$nameFilter&`$select=id,deviceId,displayName,trustType" |
                Where-Object { [string]$_.displayName -ceq $vmName -and [string]$_.trustType -ieq 'AzureAd' })
            if ($devices.Count -gt 1) {
                # The name is all that ties a device record to this VM, so
                # with several there is no telling which one is right.
                Add-Step 'DeleteDevices' 'Warning' "$($devices.Count) Entra devices are named '$vmName'; none was deleted from Entra or Intune. Remove the right one by hand."
                Write-Warning "${vmName}: several Entra devices share this name; none was deleted."
                $devices = @()
            }
            $deviceIds = @($devices | ForEach-Object { [string]$_.deviceId })
            if ($intuneCleanup) {
                $managedFilter = [Uri]::EscapeDataString("deviceName eq '$vmName'")
                $managed = @(Get-AvdPagedValue -Resource Graph -Uri "$graph/deviceManagement/managedDevices?`$filter=$managedFilter&`$select=id,deviceName,azureADDeviceId" |
                    Where-Object { [string]$_.deviceName -ieq $vmName -and $deviceIds -icontains [string]$_.azureADDeviceId })
                foreach ($record in $managed) {
                    [void](Invoke-AvdRest -Method DELETE -Uri "$graph/deviceManagement/managedDevices/$([string]$record.id)" -Resource Graph -AllowNotFound)
                }
                Add-Step 'DeleteIntuneDevice' 'Done' "$($managed.Count) removed"
            }
            else { Add-Step 'DeleteIntuneDevice' 'Skipped' 'DeleteDevices is EntraOnly.' }
            foreach ($device in $devices) {
                [void](Invoke-AvdRest -Method DELETE -Uri "$graph/devices/$([string]$device.id)" -Resource Graph -AllowNotFound)
            }
            Add-Step 'DeleteEntraDevice' 'Done' "$($devices.Count) removed"
        }
        else { Add-Step 'DeleteDevices' 'Skipped' 'Device cleanup is turned off.' }

        # --- 6. ServiceNow CMDB CI ----------------------------------------
        $snHeaders = $null
        if ($serviceNowOn) {
            $snHeaders = Get-ServiceNowHeader -InstanceUrl $ServiceNowInstanceUrl -ClientId $ServiceNowClientId -ClientSecret $ServiceNowClientSecret -UserName $ServiceNowUserName -Password $ServiceNowPassword
            $query = [Uri]::EscapeDataString("name=$vmName")
            $cis = @((Invoke-RestMethod -Method Get -Headers $snHeaders -Uri "$ServiceNowInstanceUrl/api/now/table/${CmdbTable}?sysparm_query=$query&sysparm_fields=sys_id,name,$CmdbRetiredField&sysparm_limit=5").result |
                Where-Object { [string]$_.name -ieq $vmName })
            if ($cis.Count -eq 1) {
                if ([string]$cis[0].$CmdbRetiredField -ne $CmdbRetiredValue) {
                    $ciBody = @{ $CmdbRetiredField = $CmdbRetiredValue } | ConvertTo-Json -Compress
                    [void](Invoke-RestMethod -Method Patch -Headers $snHeaders -ContentType 'application/json' -Body $ciBody -Uri "$ServiceNowInstanceUrl/api/now/table/$CmdbTable/$([string]$cis[0].sys_id)")
                }
                Add-Step 'RetireCmdbCi' 'Done'
            }
            elseif ($cis.Count -eq 0) {
                Add-Step 'RetireCmdbCi' 'Warning' "No CI named '$vmName' in $CmdbTable."
                Write-Warning "${vmName}: no CMDB CI found in $CmdbTable; retire it by hand if it exists under another name."
            }
            else {
                Add-Step 'RetireCmdbCi' 'Warning' "$($cis.Count) CIs named '$vmName'; none changed."
                Write-Warning "${vmName}: several CMDB CIs share this name; none was retired automatically."
            }
        }
        else { Add-Step 'RetireCmdbCi' 'Skipped' $serviceNowSkipReason }

        # --- 7. Session host ------------------------------------------------
        # Removed only after the access steps: the registration holds the
        # assigned user, and a retry after a failed step still needs it.
        $changed = Test-StillDue -VmId $vmId -SessionHostId ([string](Get-ObjectProperty -InputObject $sessionHost -Path 'id'))
        if ($changed) { throw "The VM is not deleted: $changed." }
        # Marks that the registration goes because of this decommission. A due
        # VM with no registration and no marker is never deleted.
        Set-AvdResourceTag -ResourceId $vmId -Operation Merge -Tags @{ $script:AvdReclaimTag.DecomStartedOn = (Format-AvdReclaimDate -Date $today) } -Confirm:$false
        if ($sessionHost) {
            [void](Invoke-AvdRest -Method DELETE -Uri "$arm$([string]$sessionHost.id)?api-version=2024-04-03&force=true" -Resource Arm -AllowNotFound)
            $drained = $null
            [void]$removedIds.Add([string]$sessionHost.id)
            Add-Step 'RemoveSessionHost' 'Done'
        }
        else { Add-Step 'RemoveSessionHost' 'AlreadyDone' }

        # --- 8. VM, then any disk or NIC not set to delete with it ----------
        $leftovers = @()
        $osDisk = Get-ObjectProperty -InputObject $vm -Path 'properties.storageProfile.osDisk'
        if ($osDisk -and [string](Get-ObjectProperty -InputObject $osDisk -Path 'deleteOption') -ine 'Delete') {
            $leftovers += [string](Get-ObjectProperty -InputObject $osDisk -Path 'managedDisk.id')
        }
        foreach ($nic in @(Get-ObjectProperty -InputObject $vm -Path 'properties.networkProfile.networkInterfaces')) {
            if ($nic -and [string](Get-ObjectProperty -InputObject $nic -Path 'properties.deleteOption') -ine 'Delete') { $leftovers += [string]$nic.id }
        }
        [void](Invoke-AvdRest -Method DELETE -Uri "$arm${vmId}?api-version=2024-07-01" -Resource Arm -AllowNotFound)
        $gone = $false
        for ($poll = 0; $poll -lt $VmDeletePolls; $poll++) {
            if (-not (Invoke-AvdRest -Method GET -Uri "$arm${vmId}?api-version=2024-07-01" -Resource Arm -AllowNotFound)) { $gone = $true; break }
            Start-Sleep -Seconds 30
        }
        if (-not $gone) { throw "The VM was still being deleted after $VmDeletePolls polls; the next run finishes it." }
        [void]$removedIds.Add($vmId)
        Add-Step 'DeleteVm' 'Done' 'OS disk and NIC deleted with the VM (deleteOption=Delete).'
        foreach ($resourceId in $leftovers | Where-Object { $_ }) {
            $apiVersion = if ($resourceId -match '/networkInterfaces/') { '2024-05-01' } else { '2024-03-02' }
            [void](Invoke-AvdRest -Method DELETE -Uri "$arm${resourceId}?api-version=$apiVersion" -Resource Arm -AllowNotFound)
            Add-Step 'DeleteLeftover' 'Done' $resourceId
        }

        # --- 9. RITM work note (non-fatal) ----------------------------------
        if ($snHeaders -and $fresh.Ritm) {
            try {
                $query = [Uri]::EscapeDataString("number=$($fresh.Ritm)")
                $ritm = @((Invoke-RestMethod -Method Get -Headers $snHeaders -Uri "$ServiceNowInstanceUrl/api/now/table/sc_req_item?sysparm_query=$query&sysparm_fields=sys_id,number&sysparm_limit=1").result) | Where-Object { [string]$_.number -ieq $fresh.Ritm } | Select-Object -First 1
                if ($ritm) {
                    $note = "Virtual desktop $vmName was decommissioned on $(Format-AvdReclaimDate -Date $today) after the unused-desktop notice period. $($fresh.Reason)"
                    $noteBody = @{ work_notes = $note } | ConvertTo-Json -Compress
                    [void](Invoke-RestMethod -Method Patch -Headers $snHeaders -ContentType 'application/json' -Body $noteBody -Uri "$ServiceNowInstanceUrl/api/now/table/sc_req_item/$([string]$ritm.sys_id)")
                    Add-Step 'RitmWorkNote' 'Done'
                }
                else { Add-Step 'RitmWorkNote' 'Warning' "RITM $($fresh.Ritm) was not found." }
            }
            catch { Add-Step 'RitmWorkNote' 'Warning' $_.Exception.Message }
        }

        Add-HostResult -Decision $decision -Outcome 'Done' -Detail "Decommissioned. $($fresh.Reason)" -Steps $steps
    }
    catch {
        $problem = $_.Exception.Message
        if ($drained) {
            # Otherwise the user could not sign in to keep the desktop.
            try { Restore-SessionHost -SessionHost $drained }
            catch { $problem += " New sessions are still blocked on the session host: $($_.Exception.Message)" }
        }
        $removed = @($steps | Where-Object { $_.outcome -eq 'Done' -and $_.step -ne 'Drain' } | ForEach-Object step)
        if ($removed.Count -gt 0) { $problem += " Already done: $($removed -join ', ')." }
        Add-HostResult -Decision $decision -Outcome 'Failed' -Detail "Stopped; the VM is kept and the next run retries: $problem" -Steps $steps
    }
}

$parent = Split-Path -Parent $ResultPath
if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Path $parent -Force -WhatIf:$false -Confirm:$false | Out-Null }
[ordered]@{ mode = $Mode; asOfDate = [string]$plan.asOfDate; results = @($results) } | ConvertTo-Json -Depth 10 |
    Set-Content -LiteralPath $ResultPath -Encoding utf8 -WhatIf:$false -Confirm:$false

$failed = @($results | Where-Object outcome -EQ 'Failed')
if ($failed.Count -gt 0) {
    Write-Warning "$($failed.Count) decommission(s) failed; see the results file."
    if ($env:TF_BUILD) { Write-Output '##vso[task.complete result=SucceededWithIssues;]Some decommissions failed.' }
}
