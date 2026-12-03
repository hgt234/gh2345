#requires -Version 5.1
# Common.ps1
# AD-specific helpers for the stale AD workstation cleanup scripts.
# Dot-sourced by Get-/Disable-/Remove-StaleAdWorkstations.ps1. Not run on its own.

# Logging and general helpers (Write-CleanupLog, Initialize-CleanupLog, Get-PropertyValue, ...).
. (Join-Path $PSScriptRoot '../shared/Common.ps1')

function Get-WorkstationPropertyName {
    # Extra attributes every script needs to judge a workstation.
    # (Name, DistinguishedName, ObjectGUID and Enabled are returned by default.)
    return @(
        'Description', 'OperatingSystem', 'OperatingSystemVersion',
        'lastLogonTimestamp', 'pwdLastSet', 'whenCreated', 'whenChanged'
    )
}

# Written to the start of Description by the disable script (UTC date), read back to get the disable date.
$StampPrefix  = 'STALE-DISABLED'
$StampPattern = "^$StampPrefix (\d{4}-\d{2}-\d{2})"

function ConvertFrom-AdFileTime {
    # lastLogonTimestamp / pwdLastSet are FILETIME integers. 0 or empty means "never".
    param($Value)
    if ($null -eq $Value -or [int64]$Value -le 0) { return $null }
    return [DateTime]::FromFileTimeUtc([int64]$Value)
}

function Test-ClientOperatingSystem {
    param([string]$OperatingSystem, [string[]]$Pattern)
    foreach ($p in $Pattern) {
        if ($OperatingSystem -like $p) { return $true }
    }
    return $false
}

function Get-ParentOu {
    param([string]$DistinguishedName)
    return $DistinguishedName.Substring($DistinguishedName.IndexOf(',') + 1)
}

function Get-WorkstationState {
    # Works out how long a computer has been inactive and (if disabled) how long it has been disabled.
    # Used by discovery AND by the action scripts, so the decision is always made the same way.
    #
    # Disable date for a computer WITHOUT our stamp:
    #   - Default: whenChanged, which is already in the bulk query (no extra DC calls). Disabling
    #     changes the object, so whenChanged is always on or after the disable date. Any later
    #     change (move, description edit) makes it later still, which only makes us wait longer.
    #   - -UseReplicationMetadata: also asks the DC when userAccountControl last changed (one extra
    #     DC call per object) and uses that if it is earlier. Callers only pass this for the few
    #     objects where whenChanged is too recent to allow a delete.
    param(
        [Parameter(Mandatory = $true)]$Computer,
        [Parameter(Mandatory = $true)][string]$Server,
        [Parameter(Mandatory = $true)][datetime]$NowUtc,
        [switch]$UseReplicationMetadata
    )

    $lastLogon  = ConvertFrom-AdFileTime (Get-PropertyValue $Computer 'lastLogonTimestamp')
    $pwdLastSet = ConvertFrom-AdFileTime (Get-PropertyValue $Computer 'pwdLastSet')
    $created    = ([datetime]$Computer.whenCreated).ToUniversalTime()

    # Last activity = the newest of last logon, machine password change, and creation.
    # Creation is the floor so a freshly pre-staged object is never called stale.
    $lastActivity = $created
    foreach ($d in @($lastLogon, $pwdLastSet)) {
        if ($d -and $d -gt $lastActivity) { $lastActivity = $d }
    }

    $disabledDate   = $null
    $disabledSource = ''
    if (-not $Computer.Enabled) {
        if ("$(Get-PropertyValue $Computer 'Description')" -match $StampPattern) {
            # Disabled by this toolset: trust our own stamp (a UTC date).
            $utcStyle       = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
            $disabledDate   = [datetime]::ParseExact($Matches[1], 'yyyy-MM-dd',
                                  [cultureinfo]::InvariantCulture, $utcStyle)
            $disabledSource = 'Stamp'
        }
        else {
            # Disabled by someone else: AD has no "disabled on" date (see the notes above).
            $changed = Get-PropertyValue $Computer 'whenChanged'
            if ($changed) {
                $disabledDate   = ([datetime]$changed).ToUniversalTime()
                $disabledSource = 'WhenChanged'
            }
            if ($UseReplicationMetadata) {
                try {
                    $meta = Get-ADReplicationAttributeMetadata -Object $Computer.DistinguishedName `
                                -Server $Server -Properties userAccountControl -ErrorAction Stop
                    if ($meta) {
                        $metaDate = ([datetime]$meta.LastOriginatingChangeTime).ToUniversalTime()
                        if (-not $disabledDate -or $metaDate -lt $disabledDate) {
                            $disabledDate   = $metaDate
                            $disabledSource = 'ReplMetadata'
                        }
                    }
                }
                catch {
                    Write-CleanupLog "$($Computer.Name): replication metadata lookup failed, keeping whenChanged: $($_.Exception.Message)" -Level WARN
                }
            }
            if (-not $disabledDate) { $disabledSource = 'Unknown' }
        }
    }

    $daysDisabled = $null
    if ($disabledDate) { $daysDisabled = [int][math]::Floor(($NowUtc - $disabledDate).TotalDays) }

    return [pscustomobject]@{
        LastLogonUtc    = $lastLogon
        PwdLastSetUtc   = $pwdLastSet
        WhenCreatedUtc  = $created
        LastActivityUtc = $lastActivity
        DaysInactive    = [int][math]::Floor(($NowUtc - $lastActivity).TotalDays)
        DisabledDateUtc = $disabledDate
        DisabledSource  = $disabledSource
        DaysDisabled    = $daysDisabled
    }
}

function Read-ActionCsv {
    # Loads the reviewed discovery CSV and returns only the rows marked with the wanted action.
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$Action
    )
    if (-not (Test-Path -LiteralPath $Path)) { throw "Input CSV not found: $Path" }
    $rows = @(Import-Csv -LiteralPath $Path)
    if ($rows.Count -eq 0) { throw "Input CSV is empty: $Path" }
    foreach ($col in 'Name', 'Action', 'ObjectGuid', 'DistinguishedName') {
        if ($rows[0].PSObject.Properties.Name -notcontains $col) {
            throw "Input CSV is missing the '$col' column: $Path"
        }
    }
    return @($rows | Where-Object { $_.Action -eq $Action })
}
