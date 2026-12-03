#requires -Version 5.1
<#
.SYNOPSIS
    Entra step 1 (read-only): find stale device objects in Entra ID and propose an action for each.

.DESCRIPTION
    Makes no changes. Reads every Entra device, matches it to its Intune record by device ID,
    works out how long it has been inactive, and writes a CSV to review.

    Every device is identified by its DeviceId. Display names are never used as identity,
    because several devices can share one name (Citrix). The SameNameCount and NewestOfName
    columns show where that happens.

    Inactive days = days since the newest of:
      - Entra approximateLastSignInDateTime
      - Intune lastSyncDateTime
      - the date the device registered (the floor, so a new device is never called stale)

    Accuracy: Entra only updates its sign-in timestamp when the stored value is about 14 days
    old, and may not update it at all for devices no Conditional Access policy evaluates.
    That is why the Intune check-in is used as a second signal. The log reports how often the
    two signals disagree.

    Proposed Action column:
      Skip       - hybrid joined. These are owned by AD: disable/delete the AD computer and
                   Entra Connect removes the Entra device. Never clean these up from Entra.
      Review     - Entra joined (or any iOS device) that is NOT in Intune; a hybrid device with
                   no AD computer that is still active; or an Autopilot device due for deletion
      Disable    - enabled and inactive for StaleDays or more. Also used for a device that is
                   already disabled but has no recorded disable date: the disable step stamps
                   it, which starts the DisabledDays clock.
      Delete     - stamped as disabled DisabledDays or more ago AND inactive StaleDays or more
      Wait       - disabled, not yet past both thresholds
      Active     - in use
      OutOfScope - operating system not listed in -InScopeOperatingSystem

    Entra does not record when a device was disabled, so the disable step writes
    "STALE-DISABLED <UTC date>" into a device extension attribute (-StampAttribute).

    Entra shows hybrid joined SERVERS with operatingSystem "Windows", the same as clients.
    That is one more reason hybrid devices are left to the AD process.

.PARAMETER AdComputerCsv
    Optional. A CSV of ALL AD computer objects with an ObjectGuid column, used to spot hybrid
    devices whose AD computer no longer exists (orphans). A hybrid device's DeviceId is its AD
    objectGUID. Create it on a domain machine with:
      Get-ADComputer -Filter * | Select-Object Name, ObjectGUID | Export-Csv AllAdComputers.csv -NoTypeInformation
    Do not use the stale-workstation report for this: it only lists client workstations, so
    every hybrid server would look like an orphan.

.EXAMPLE
    .\Get-StaleEntraDevices.ps1 -CitrixNamePattern 'CTX-*' -AdComputerCsv .\AllAdComputers.csv

.EXAMPLE
    # Tenant without Intune (lab)
    .\Get-StaleEntraDevices.ps1 -SkipIntune
#>
[CmdletBinding()]
param(
    # Days of inactivity before a device counts as stale.
    [int]$StaleDays = 90,

    # Days a device must stay disabled before it can be deleted.
    [int]$DisabledDays = 30,

    # Wildcard name patterns that mark Citrix machines (flagged in the IsCitrix column).
    [string[]]$CitrixNamePattern = @(),

    # Entra operatingSystem values that are in scope. Everything else is reported as OutOfScope.
    [string[]]$InScopeOperatingSystem = @('Windows', 'iOS', 'iPadOS', 'iPhone', 'iPad'),

    # Which of those count as iOS for the "all iOS must be in Intune" rule.
    [string[]]$IosOperatingSystem = @('iOS', 'iPadOS', 'iPhone', 'iPad'),

    [string]$AdComputerCsv,

    # Device extension attribute that holds the disable stamp.
    [ValidatePattern('^extensionAttribute([1-9]|1[0-5])$')]
    [string]$StampAttribute = 'extensionAttribute15',

    # Do not query Intune. The "not in Intune" review rule is then NOT evaluated.
    [switch]$SkipIntune,

    # Tenant to sign in to. Not needed if you already ran Connect-MgGraph.
    [string]$TenantId,

    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'Output'),
    [string]$LogDirectory    = (Join-Path $PSScriptRoot 'Logs')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'Common.ps1')

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Get-StaleEntraDevices' -Parameters $PSBoundParameters

try {
    Write-CleanupLog "Thresholds: stale after $StaleDays days inactive, delete after $DisabledDays days disabled"
    Write-CleanupLog "In-scope operating systems: $($InScopeOperatingSystem -join ', ')"
    Write-CleanupLog "Disable stamp attribute: $StampAttribute"
    if ($CitrixNamePattern.Count -gt 0) {
        Write-CleanupLog "Citrix name patterns: $($CitrixNamePattern -join ', ')"
    }

    # --- Sign in ------------------------------------------------------------------------
    $scopes = @('Device.Read.All')
    if (-not $SkipIntune) { $scopes += 'DeviceManagementManagedDevices.Read.All' }
    Connect-CleanupGraph -Scopes $scopes -TenantId $TenantId

    # --- Optional list of AD computers, to spot hybrid orphans ----------------------------
    $adGuids = $null
    if ($AdComputerCsv) {
        if (-not (Test-Path -LiteralPath $AdComputerCsv)) { throw "AD computer CSV not found: $AdComputerCsv" }
        $adRows = @(Import-Csv -LiteralPath $AdComputerCsv)
        if ($adRows.Count -eq 0) { throw "AD computer CSV is empty: $AdComputerCsv" }
        if ($adRows[0].PSObject.Properties.Name -notcontains 'ObjectGuid') {
            throw "AD computer CSV has no ObjectGuid column: $AdComputerCsv"
        }
        $adGuids = New-Object 'System.Collections.Generic.HashSet[string]'
        foreach ($row in $adRows) {
            if ($row.ObjectGuid) { [void]$adGuids.Add($row.ObjectGuid.Trim().ToLowerInvariant()) }
        }
        Write-CleanupLog "Loaded $($adGuids.Count) AD computer GUIDs from $AdComputerCsv"
    }
    else {
        Write-CleanupLog 'No -AdComputerCsv given. Hybrid devices whose AD computer is gone (orphans) cannot be detected.' -Level WARN
    }

    # --- Read Entra devices ---------------------------------------------------------------
    Write-CleanupLog 'Reading Entra devices'
    $devices = @(Get-GraphAll -Uri ('/v1.0/devices?$top=999&$select=' + $DeviceSelect))
    Write-CleanupLog "Found $($devices.Count) Entra devices"

    # --- Read Intune devices --------------------------------------------------------------
    $intuneByDeviceId = @{}
    if ($SkipIntune) {
        Write-CleanupLog 'Intune was NOT queried (-SkipIntune). The "not in Intune" review rule is not evaluated and activity relies on Entra alone.' -Level WARN
    }
    else {
        Write-CleanupLog 'Reading Intune managed devices'
        try {
            $intuneByDeviceId = Get-IntuneIndex
        }
        catch {
            throw "Could not read Intune managed devices: $($_.Exception.Message). Fix the access, or use -SkipIntune if this tenant has no Intune."
        }
    }

    # --- Evaluate each device -------------------------------------------------------------
    $nowUtc  = (Get-Date).ToUniversalTime()
    $results = New-Object System.Collections.Generic.List[object]
    $stampMisuse = 0

    foreach ($d in $devices) {
        $deviceId = "$(Get-PropertyValue $d 'deviceId')".ToLowerInvariant()
        $name     = "$(Get-PropertyValue $d 'displayName')"
        $os       = "$(Get-PropertyValue $d 'operatingSystem')"
        $enabled  = [bool](Get-PropertyValue $d 'accountEnabled')

        switch ("$(Get-PropertyValue $d 'trustType')") {
            'AzureAd'   { $joinType = 'EntraJoined' }
            'ServerAd'  { $joinType = 'HybridJoined' }
            'Workplace' { $joinType = 'Registered' }
            default     { $joinType = 'Unknown' }
        }

        $isAutopilot = Test-Autopilot $d

        $isCitrix = Test-AnyLike -Text $name -Pattern $CitrixNamePattern
        $inScope  = Test-AnyLike -Text $os -Pattern $InScopeOperatingSystem
        $isIos    = Test-AnyLike -Text $os -Pattern $IosOperatingSystem

        # Intune record
        $intune = $null
        if ($intuneByDeviceId.ContainsKey($deviceId)) { $intune = $intuneByDeviceId[$deviceId] }
        if ($SkipIntune)  { $inIntune = 'Unknown' }
        elseif ($intune)  { $inIntune = 'Yes' }
        else              { $inIntune = 'No' }

        $activity       = Get-DeviceActivity -Device $d -IntuneRecord $intune -NowUtc $nowUtc
        $registered     = $activity.RegisteredUtc
        $created        = $activity.CreatedUtc
        $entraSignIn    = $activity.EntraSignInUtc
        $intuneSync     = $activity.IntuneSyncUtc
        $lastActivity   = $activity.LastActivityUtc
        $activitySource = $activity.Source
        $daysInactive   = $activity.DaysInactive
        $signalGapDays  = $activity.SignalGapDays
        $stale          = $daysInactive -ge $StaleDays
        $isPending      = ($joinType -eq 'HybridJoined' -and -not $registered)

        $stamp        = Get-DeviceStamp -Device $d -StampAttribute $StampAttribute -NowUtc $nowUtc
        $disabledDate = $stamp.DisabledDateUtc
        $daysDisabled = $stamp.DaysDisabled
        if ($stamp.Value -and -not $disabledDate) { $stampMisuse++ }

        # AD match (hybrid only)
        $adMatch = ''
        if ($joinType -eq 'HybridJoined') {
            if ($null -eq $adGuids)             { $adMatch = 'NotChecked' }
            elseif ($adGuids.Contains($deviceId)) { $adMatch = 'Yes' }
            else                                { $adMatch = 'No' }
        }

        # --- Decide the proposed action -------------------------------------------------
        $activityText = "inactive $daysInactive days"
        $orphanText   = ''
        if ($adMatch -eq 'No') { $orphanText = 'Hybrid joined but no AD computer (orphan). ' }

        if (-not $inScope) {
            $action = 'OutOfScope'
            $reason = "Operating system '$os' is not in scope"
        }
        elseif ($joinType -eq 'HybridJoined' -and $adMatch -ne 'No') {
            $action = 'Skip'
            if ($adMatch -eq 'Yes') { $reason = 'Hybrid joined, AD computer exists: clean up from AD' }
            else                    { $reason = 'Hybrid joined: clean up from AD (AD match not checked)' }
            if ($isPending) { $reason += '. Registration is still Pending' }
        }
        elseif ($inIntune -eq 'No' -and ($joinType -eq 'EntraJoined' -or $isIos)) {
            $action = 'Review'
            if ($isIos) { $reason = "iOS device not in Intune, $activityText" }
            else        { $reason = "Entra joined but not in Intune, $activityText" }
        }
        elseif (-not $enabled -and $null -ne $daysDisabled) {
            if ($stale -and $daysDisabled -ge $DisabledDays) {
                if ($isAutopilot) {
                    $action = 'Review'
                    $reason = "${orphanText}Due for deletion (disabled $daysDisabled days, $activityText) but Autopilot registered: deregister from Autopilot first"
                }
                else {
                    $action = 'Delete'
                    $reason = "${orphanText}Disabled $daysDisabled days, $activityText"
                    if ($intune) { $reason += '. Intune record is left to the Intune cleanup rule' }
                }
            }
            else {
                $action = 'Wait'
                $reason = "${orphanText}Disabled $daysDisabled days, $activityText - not yet past both thresholds"
            }
        }
        elseif (-not $enabled) {
            if ($stale) {
                $action = 'Disable'
                $reason = "${orphanText}Already disabled with no recorded disable date, ${activityText}: stamp it to start the $DisabledDays-day clock"
            }
            else {
                $action = 'Wait'
                $reason = "${orphanText}Disabled, $activityText"
            }
        }
        elseif ($stale) {
            $action = 'Disable'
            $reason = "${orphanText}Enabled, $activityText"
        }
        elseif ($adMatch -eq 'No') {
            $action = 'Review'
            $reason = "${orphanText}Still active, $activityText"
        }
        else {
            $action = 'Active'
            $reason = "Enabled, $activityText"
        }

        $results.Add([pscustomobject]@{
            DisplayName            = ConvertTo-SafeCsvText $name
            Action                 = $action
            Reason                 = $reason
            JoinType               = $joinType
            OperatingSystem        = $os
            OperatingSystemVersion = Get-PropertyValue $d 'operatingSystemVersion'
            AccountEnabled         = $enabled
            InIntune               = $inIntune
            DaysInactive           = $daysInactive
            LastActivityUtc        = Format-LogDate $lastActivity
            ActivitySource         = $activitySource
            EntraLastSignInUtc     = Format-LogDate $entraSignIn
            IntuneLastSyncUtc      = Format-LogDate $intuneSync
            SignalGapDays          = $signalGapDays
            DaysDisabled           = $daysDisabled
            DisabledDateUtc        = Format-LogDate $disabledDate
            SameNameCount          = 1
            NewestOfName           = $true
            IsCitrix               = $isCitrix
            IsAutopilot            = $isAutopilot
            IsPending              = $isPending
            AdMatch                = $adMatch
            RegisteredUtc          = Format-LogDate $registered
            CreatedUtc             = Format-LogDate $created
            EntraIsManaged         = Get-PropertyValue $d 'isManaged'
            EntraIsCompliant       = Get-PropertyValue $d 'isCompliant'
            IntuneManagementAgent  = Get-PropertyValue $intune 'managementAgent'
            IntuneCompliance       = Get-PropertyValue $intune 'complianceState'
            IntuneUser             = Get-PropertyValue $intune 'userPrincipalName'
            SerialNumber           = Get-PropertyValue $intune 'serialNumber'
            DeviceOwnership        = Get-PropertyValue $d 'deviceOwnership'
            DeviceId               = $deviceId
            ObjectId               = Get-PropertyValue $d 'id'
        })
    }

    # --- Mark devices that share a display name ---------------------------------------------
    $sharedNames = @($results | Group-Object DisplayName | Where-Object { $_.Count -gt 1 })
    foreach ($group in $sharedNames) {
        $newest = $group.Group | Sort-Object DaysInactive | Select-Object -First 1
        foreach ($row in $group.Group) {
            $row.SameNameCount = $group.Count
            $row.NewestOfName  = ($row.DeviceId -eq $newest.DeviceId)
        }
    }

    # --- Write the report -----------------------------------------------------------------
    $csvPath = Join-Path $OutputDirectory "StaleEntraDevices-$RunStamp.csv"
    Export-ReportCsv -Rows @($results | Sort-Object Action, DisplayName, DaysInactive) -Path $csvPath
    Write-CleanupLog "Report written: $csvPath"

    Write-CleanupLog '----- Summary by proposed action -----'
    foreach ($group in ($results | Group-Object Action | Sort-Object Name)) {
        Write-CleanupLog ('{0,-10} {1,6}' -f $group.Name, $group.Count)
    }

    Write-CleanupLog '----- By join type and action -----'
    foreach ($group in ($results | Group-Object JoinType, Action | Sort-Object Name)) {
        Write-CleanupLog ('{0,6}  {1}' -f $group.Count, $group.Name)
    }

    Write-CleanupLog '----- Devices flagged for review -----'
    $review = @($results | Where-Object { $_.Action -eq 'Review' })
    if ($review.Count -eq 0) { Write-CleanupLog 'None' }
    foreach ($row in $review) {
        Write-CleanupLog "$($row.DisplayName) [$($row.DeviceId)]: $($row.Reason)" -Level WARN
    }

    # --- How trustworthy is the activity data? ----------------------------------------------
    Write-CleanupLog '----- Activity data check -----'
    $noSignIn = @($results | Where-Object { -not $_.EntraLastSignInUtc })
    Write-CleanupLog "$($noSignIn.Count) devices have no Entra sign-in timestamp at all"

    $pending = @($results | Where-Object { $_.IsPending })
    Write-CleanupLog "$($pending.Count) hybrid devices are stuck in Pending (never finished registering)"

    if (-not $SkipIntune) {
        $bothSignals = @($results | Where-Object { $null -ne $_.SignalGapDays })
        $entraBehind = @($bothSignals | Where-Object { $_.SignalGapDays -gt 30 })
        $rescued     = @($results | Where-Object {
            $_.ActivitySource -eq 'IntuneSync' -and $_.DaysInactive -lt $StaleDays -and
            $null -ne $_.SignalGapDays -and ($_.DaysInactive + $_.SignalGapDays) -ge $StaleDays
        })
        Write-CleanupLog "$($bothSignals.Count) devices have both an Entra sign-in and an Intune check-in to compare"
        Write-CleanupLog "$($entraBehind.Count) of those: Entra's timestamp is more than 30 days behind Intune's"
        Write-CleanupLog "$($rescued.Count) devices look stale on Entra's timestamp alone but are active in Intune (not proposed for disable)"
    }

    $sharedDeviceCount = 0
    foreach ($group in $sharedNames) { $sharedDeviceCount += $group.Count }
    Write-CleanupLog "$($sharedNames.Count) display names are shared by $sharedDeviceCount devices (see SameNameCount / NewestOfName)"

    if ($stampMisuse -gt 0) {
        Write-CleanupLog "$stampMisuse devices already hold some other value in $StampAttribute. Pick an unused attribute with -StampAttribute before running the disable step." -Level WARN
    }

    Write-CleanupLog '===== Finished. No changes were made to Entra or Intune. ====='
}
catch {
    Write-CleanupLog "Script failed: $($_.Exception.Message)" -Level ERROR
    throw
}
