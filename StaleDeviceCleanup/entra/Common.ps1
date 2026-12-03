#requires -Version 5.1
# Common.ps1 (Entra)
# Graph helpers for the stale Entra device cleanup scripts.
# Dot-sourced by Get-/Disable-/Remove-StaleEntraDevices.ps1. Not run on its own.

# Logging and general helpers (Write-CleanupLog, Initialize-CleanupLog, Get-PropertyValue, ...).
. (Join-Path $PSScriptRoot '../shared/Common.ps1')
Import-Module Microsoft.Graph.Authentication

# Written to a device extension attribute by the disable script (UTC date), read back to get
# the disable date. Entra itself does not record when a device was disabled.
$StampPrefix  = 'STALE-DISABLED'
$StampPattern = "^$StampPrefix (\d{4}-\d{2}-\d{2})"

# Device properties every script reads.
$DeviceSelect = 'id,deviceId,displayName,accountEnabled,operatingSystem,operatingSystemVersion,' +
                'trustType,isManaged,isCompliant,approximateLastSignInDateTime,registrationDateTime,' +
                'createdDateTime,onPremisesSyncEnabled,physicalIds,extensionAttributes,deviceOwnership'

function Connect-CleanupGraph {
    # Uses the existing Graph session if there is one, otherwise signs in interactively.
    param([Parameter(Mandatory = $true)][string[]]$Scopes, [string]$TenantId)
    $context = Get-MgContext
    if (-not $context) {
        $connect = @{ Scopes = $Scopes; NoWelcome = $true }
        if ($TenantId) { $connect.TenantId = $TenantId }
        Write-CleanupLog "Signing in to Microsoft Graph (scopes: $($Scopes -join ', '))"
        Connect-MgGraph @connect
        $context = Get-MgContext
    }
    Write-CleanupLog "Connected to tenant $($context.TenantId) as $($context.Account)"
}

function Get-GraphAll {
    # GET a Graph collection and follow every page.
    param([Parameter(Mandatory = $true)][string]$Uri)
    $items = New-Object System.Collections.Generic.List[object]
    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject
        foreach ($item in @(Get-PropertyValue $page 'value')) {
            if ($null -ne $item) { $items.Add($item) }
        }
        $Uri = Get-PropertyValue $page '@odata.nextLink'
    }
    return $items.ToArray()
}

function ConvertTo-UtcDate {
    # Graph dates arrive as text or as DateTime depending on the PowerShell version.
    # Returns $null for empty values and for Intune's "never" date (year 0001).
    param($Value)
    if ($null -eq $Value -or "$Value" -eq '') { return $null }
    if ($Value -is [datetime]) {
        $date = $Value.ToUniversalTime()
    }
    else {
        $utcStyle = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        $date = [datetime]::Parse("$Value", [cultureinfo]::InvariantCulture, $utcStyle)
    }
    if ($date.Year -lt 2000) { return $null }
    return $date
}

function Test-AnyLike {
    param([string]$Text, [string[]]$Pattern)
    foreach ($p in $Pattern) {
        if ($Text -like $p) { return $true }
    }
    return $false
}

function Test-Autopilot {
    # Autopilot-registered devices carry a [ZTDID] physical ID. Their Entra object must not be
    # deleted until the device is deregistered from Autopilot.
    param($Device)
    foreach ($physicalId in @(Get-PropertyValue $Device 'physicalIds')) {
        if ("$physicalId".StartsWith('[ZTDID]')) { return $true }
    }
    return $false
}

function Get-DeviceActivity {
    # Works out how long a device has been inactive.
    # Used by discovery AND by the action scripts, so the decision is always made the same way.
    # Last activity = newest of Entra sign-in and Intune check-in, never older than registration.
    param(
        [Parameter(Mandatory = $true)]$Device,
        $IntuneRecord,
        [Parameter(Mandatory = $true)][datetime]$NowUtc
    )
    $registered  = ConvertTo-UtcDate (Get-PropertyValue $Device 'registrationDateTime')
    $created     = ConvertTo-UtcDate (Get-PropertyValue $Device 'createdDateTime')
    $entraSignIn = ConvertTo-UtcDate (Get-PropertyValue $Device 'approximateLastSignInDateTime')
    $intuneSync  = ConvertTo-UtcDate (Get-PropertyValue $IntuneRecord 'lastSyncDateTime')

    $lastActivity = $registered
    $source       = 'Registered'
    if (-not $lastActivity) { $lastActivity = $created; $source = 'Created' }
    if (-not $lastActivity) { $lastActivity = [datetime]'2000-01-01'; $source = 'None' }
    if ($entraSignIn -and $entraSignIn -gt $lastActivity) { $lastActivity = $entraSignIn; $source = 'EntraSignIn' }
    if ($intuneSync  -and $intuneSync  -gt $lastActivity) { $lastActivity = $intuneSync;  $source = 'IntuneSync' }

    $signalGapDays = $null   # positive = Intune saw the device more recently than Entra did
    if ($entraSignIn -and $intuneSync) {
        $signalGapDays = [int][math]::Round(($intuneSync - $entraSignIn).TotalDays)
    }

    return [pscustomobject]@{
        RegisteredUtc   = $registered
        CreatedUtc      = $created
        EntraSignInUtc  = $entraSignIn
        IntuneSyncUtc   = $intuneSync
        LastActivityUtc = $lastActivity
        Source          = $source
        DaysInactive    = [int][math]::Floor(($NowUtc - $lastActivity).TotalDays)
        SignalGapDays   = $signalGapDays
    }
}

function Get-DeviceStamp {
    # Reads the disable stamp from the device's extension attribute.
    # Value is whatever the attribute holds; DisabledDateUtc is set only if it is our stamp.
    param(
        [Parameter(Mandatory = $true)]$Device,
        [Parameter(Mandatory = $true)][string]$StampAttribute,
        [Parameter(Mandatory = $true)][datetime]$NowUtc
    )
    $value        = "$(Get-PropertyValue (Get-PropertyValue $Device 'extensionAttributes') $StampAttribute)"
    $disabledDate = $null
    $daysDisabled = $null
    if ($value -match $StampPattern) {
        $utcStyle     = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        $disabledDate = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd', [cultureinfo]::InvariantCulture, $utcStyle)
        $daysDisabled = [int][math]::Floor(($NowUtc - $disabledDate).TotalDays)
    }
    return [pscustomobject]@{
        Value           = $value
        DisabledDateUtc = $disabledDate
        DaysDisabled    = $daysDisabled
    }
}

function Get-LiveDevice {
    # Reads one device as it is right now. Throws if it no longer exists.
    param([Parameter(Mandatory = $true)][string]$ObjectId)
    return Invoke-MgGraphRequest -Method GET -Uri ("/v1.0/devices/$ObjectId" + '?$select=' + $DeviceSelect) -OutputType PSObject
}

function Get-IntuneIndex {
    # Reads every Intune managed device once and returns a lookup of Entra device ID -> Intune
    # record. If one Entra device has several Intune records, the one that checked in last wins.
    # Source: https://learn.microsoft.com/graph/api/intune-devices-manageddevice-list
    $index   = @{}
    $managed = @(Get-GraphAll -Uri ('/v1.0/deviceManagement/managedDevices?$top=999&$select=' +
        'id,azureADDeviceId,deviceName,lastSyncDateTime,managementAgent,complianceState,serialNumber,userPrincipalName'))
    foreach ($m in $managed) {
        $key = "$(Get-PropertyValue $m 'azureADDeviceId')".ToLowerInvariant()
        if (-not $key -or $key -eq '00000000-0000-0000-0000-000000000000') { continue }
        if ($index.ContainsKey($key)) {
            $existing = ConvertTo-UtcDate (Get-PropertyValue $index[$key] 'lastSyncDateTime')
            $current  = ConvertTo-UtcDate (Get-PropertyValue $m 'lastSyncDateTime')
            if (-not $current -or ($existing -and $existing -ge $current)) { continue }
        }
        $index[$key] = $m
    }
    Write-CleanupLog "Found $($managed.Count) Intune devices, $($index.Count) linked to an Entra device ID"
    return $index
}

function Read-EntraActionCsv {
    # Loads the reviewed discovery CSV and returns only the rows marked with the wanted action.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Action
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "Input CSV not found: $Path" }
    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "Input CSV is empty: $Path" }
    foreach ($col in 'DisplayName', 'Action', 'DeviceId', 'ObjectId', 'AdMatch') {
        if ($rows[0].PSObject.Properties.Name -notcontains $col) {
            throw "Input CSV is missing the '$col' column: $Path"
        }
    }
    return @($rows | Where-Object { $_.Action -eq $Action })
}

function Test-AdOwnedHybrid {
    # A hybrid joined device belongs to AD unless discovery proved its AD computer is gone
    # (AdMatch = No in the CSV). AD-owned devices must never be changed from Entra.
    param($Device, $Row)
    return ("$(Get-PropertyValue $Device 'trustType')" -eq 'ServerAd' -and $Row.AdMatch -ne 'No')
}
