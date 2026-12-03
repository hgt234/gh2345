#requires -Version 5.1
<#
.SYNOPSIS
    Step 1 (read-only): find stale Windows client workstations in AD and propose an action for each.

.DESCRIPTION
    Makes no changes to AD. Reads every computer object whose OperatingSystem is a Windows client
    (7 / 10 / 11 by default), works out how long it has been inactive, and writes a CSV to review.

    Inactive days = days since the newest of lastLogonTimestamp, pwdLastSet and whenCreated.

    Accuracy: AD only replicates lastLogonTimestamp when it is 9-14 days out of date, so a
    machine can look up to 14 days more inactive than it really is. That is why pwdLastSet is
    checked as well, and why the disable script re-checks every machine before acting.

    For a DISABLED machine, DaysInactive stops at its last activity before it was disabled.
    DaysDisabled is how long ago it was disabled.

    Disable date and DC load: machines disabled by this toolset carry a dated stamp in Description.
    For machines disabled some other way, the date comes from whenChanged, which is returned by
    the single bulk query - so the whole run is one paged LDAP search plus one small search for
    objects with no OperatingSystem, with no per-object calls to the DC. whenChanged is never
    earlier than the real disable date, so it can only make a machine wait longer, never delete
    it early. If something touched a disabled object later (a move, a description edit), use
    -UseReplicationMetadata to look up the real userAccountControl change date, only for the
    stale, disabled machines that whenChanged says are not old enough yet.

    The query goes to a nearby DC in the local site (not the PDC emulator) unless -Server is given.
    lastLogonTimestamp, pwdLastSet and userAccountControl are replicated, so any DC gives the same
    answer, give or take normal replication delay.

    Windows 8 / 8.1 are deliberately not in the default -OperatingSystemPattern.

    Proposed Action column:
      Disable  - enabled and inactive for StaleDays or more
      Delete   - disabled for DisabledDays or more AND inactive for StaleDays or more
      Wait     - disabled, but not long enough yet (or the disable date could not be read)
      Active   - enabled and in use
      Excluded - in an -ExcludeOu OU, or name matches -ExcludeNamePattern (Citrix)

    Review the CSV, remove or re-mark any rows you do not want actioned, then feed it to
    Disable-StaleAdWorkstations.ps1 and Remove-StaleAdWorkstations.ps1.

.EXAMPLE
    .\Get-StaleAdWorkstations.ps1 -ExcludeOu 'OU=Citrix,DC=corp,DC=local' -ExcludeNamePattern 'CTX-*'

.EXAMPLE
    .\Get-StaleAdWorkstations.ps1 -StaleDays 120 -ExcludeOu 'OU=Citrix,DC=corp,DC=local' -ExcludeNamePattern 'CTX-*','VDI*'
#>
[CmdletBinding()]
param(
    # Days of inactivity before a workstation counts as stale.
    [int]$StaleDays = 90,

    # Days a workstation must stay disabled before it can be deleted.
    [int]$DisabledDays = 30,

    # OUs to exclude, including everything beneath them (the Citrix OU).
    [string[]]$ExcludeOu = @(),

    # Wildcard name patterns to exclude (Citrix non-persistent machines).
    [string[]]$ExcludeNamePattern = @(),

    # Which OperatingSystem values count as a client workstation. Server OS never matches these.
    [string[]]$OperatingSystemPattern = @('Windows 7*', 'Windows 10*', 'Windows 11*'),

    # Limit the search to one OU. Default is the whole domain.
    [string]$SearchBase,

    # Domain controller to query. Default is a nearby DC in this computer's AD site.
    [string]$Server,

    # Look up the real disable date from replication metadata (one extra DC call each) for
    # stale, disabled, unstamped machines that whenChanged says are not old enough to delete.
    [switch]$UseReplicationMetadata,

    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'Output'),
    [string]$LogDirectory    = (Join-Path $PSScriptRoot 'Logs')
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'Common.ps1')
Import-Module ActiveDirectory

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Get-StaleAdWorkstations' -Parameters $PSBoundParameters

try {
    if (-not $Server) { $Server = "$((Get-ADDomainController -Discover -Service ADWS).HostName)" }
    Write-CleanupLog "Domain controller: $Server"
    if ($UseReplicationMetadata) {
        Write-CleanupLog 'Replication metadata lookups ON for stale, disabled, unstamped machines that whenChanged says are too recent'
    }
    Write-CleanupLog "Thresholds: stale after $StaleDays days inactive, delete after $DisabledDays days disabled"
    Write-CleanupLog "Client OS patterns: $($OperatingSystemPattern -join ', ')"

    if ($ExcludeOu.Count -eq 0 -and $ExcludeNamePattern.Count -eq 0) {
        Write-CleanupLog 'No -ExcludeOu or -ExcludeNamePattern given. Citrix machines will NOT be excluded.' -Level WARN
    }

    # Fails here if an excluded OU is mistyped, rather than silently excluding nothing.
    $excludedOus = @()
    foreach ($ou in $ExcludeOu) {
        $excludedOus += (Get-ADOrganizationalUnit -Identity $ou -Server $Server).DistinguishedName
        Write-CleanupLog "Excluded OU: $ou"
    }
    if ($ExcludeNamePattern.Count -gt 0) {
        Write-CleanupLog "Excluded name patterns: $($ExcludeNamePattern -join ', ')"
    }

    # --- Query AD -------------------------------------------------------------------------
    $osClauses = ($OperatingSystemPattern | ForEach-Object { "(operatingSystem=$_)" }) -join ''
    $query = @{
        LDAPFilter = "(&(objectCategory=computer)(|$osClauses))"
        Properties = (Get-WorkstationPropertyName)
        Server     = $Server
    }
    if ($SearchBase) { $query.SearchBase = $SearchBase }

    Write-CleanupLog "Querying AD: $($query.LDAPFilter)"
    $computers = @(Get-ADComputer @query)
    Write-CleanupLog "Found $($computers.Count) client workstation objects"

    # --- Evaluate each computer -----------------------------------------------------------
    $nowUtc  = (Get-Date).ToUniversalTime()
    $results = New-Object System.Collections.Generic.List[object]
    $i = 0
    $metadataLookups = 0

    foreach ($c in $computers) {
        $i++
        if ($i % 200 -eq 0) {
            Write-Progress -Activity 'Evaluating workstations' -Status "$i of $($computers.Count)" `
                -PercentComplete (100 * $i / $computers.Count)
        }

        # Exclusions first, so excluded machines are never evaluated.
        $excludedOu   = $excludedOus | Where-Object {
            $c.DistinguishedName.EndsWith(",$_", [System.StringComparison]::OrdinalIgnoreCase)
        } | Select-Object -First 1
        $excludedName = $ExcludeNamePattern | Where-Object { $c.Name -like $_ } | Select-Object -First 1

        if ($excludedOu -or $excludedName) {
            if ($excludedOu) { $reason = "In excluded OU '$excludedOu'" }
            else             { $reason = "Name matches excluded pattern '$excludedName'" }
            $results.Add([pscustomobject]@{
                Name                   = $c.Name
                Action                 = 'Excluded'
                Reason                 = $reason
                Enabled                = $c.Enabled
                OperatingSystem        = $c.OperatingSystem
                OperatingSystemVersion = Get-PropertyValue $c 'OperatingSystemVersion'
                DaysInactive           = ''
                LastActivityUtc        = ''
                LastLogonTimestampUtc  = ''
                PwdLastSetUtc          = ''
                WhenCreatedUtc         = ''
                DaysDisabled           = ''
                DisabledDateUtc        = ''
                DisabledDateSource     = ''
                ParentOU               = Get-ParentOu $c.DistinguishedName
                Description            = ConvertTo-SafeCsvText (Get-PropertyValue $c 'Description')
                DistinguishedName      = $c.DistinguishedName
                ObjectGuid             = $c.ObjectGUID
            })
            continue
        }

        $state = Get-WorkstationState -Computer $c -Server $Server -NowUtc $nowUtc
        $stale = $state.DaysInactive -ge $StaleDays

        # Only ask the DC when the answer could turn a Wait into a Delete.
        if ($UseReplicationMetadata -and $stale -and -not $c.Enabled -and
            $state.DisabledSource -ne 'Stamp' -and
            ($null -eq $state.DaysDisabled -or $state.DaysDisabled -lt $DisabledDays)) {
            $metadataLookups++
            $state = Get-WorkstationState -Computer $c -Server $Server -NowUtc $nowUtc -UseReplicationMetadata
        }

        if ($c.Enabled -and $stale) {
            $action = 'Disable'
            $reason = "Enabled, inactive $($state.DaysInactive) days"
        }
        elseif ($c.Enabled) {
            $action = 'Active'
            $reason = "Enabled, inactive $($state.DaysInactive) days"
        }
        elseif ($null -eq $state.DaysDisabled) {
            $action = 'Wait'
            $reason = 'Disabled, but the disable date could not be read'
            Write-CleanupLog "$($c.Name): could not work out the disable date" -Level WARN
        }
        elseif ($stale -and $state.DaysDisabled -ge $DisabledDays) {
            $action = 'Delete'
            $reason = "Disabled $($state.DaysDisabled) days, inactive $($state.DaysInactive) days"
        }
        else {
            $action = 'Wait'
            $reason = "Disabled $($state.DaysDisabled) days, inactive $($state.DaysInactive) days - not yet past both thresholds"
        }

        $results.Add([pscustomobject]@{
            Name                   = $c.Name
            Action                 = $action
            Reason                 = $reason
            Enabled                = $c.Enabled
            OperatingSystem        = $c.OperatingSystem
            OperatingSystemVersion = Get-PropertyValue $c 'OperatingSystemVersion'
            DaysInactive           = $state.DaysInactive
            LastActivityUtc        = Format-LogDate $state.LastActivityUtc
            LastLogonTimestampUtc  = Format-LogDate $state.LastLogonUtc
            PwdLastSetUtc          = Format-LogDate $state.PwdLastSetUtc
            WhenCreatedUtc         = Format-LogDate $state.WhenCreatedUtc
            DaysDisabled           = $state.DaysDisabled
            DisabledDateUtc        = Format-LogDate $state.DisabledDateUtc
            DisabledDateSource     = $state.DisabledSource
            ParentOU               = Get-ParentOu $c.DistinguishedName
            Description            = ConvertTo-SafeCsvText (Get-PropertyValue $c 'Description')
            DistinguishedName      = $c.DistinguishedName
            ObjectGuid             = $c.ObjectGUID
        })
    }
    Write-Progress -Activity 'Evaluating workstations' -Completed
    if ($UseReplicationMetadata) { Write-CleanupLog "Replication metadata lookups made: $metadataLookups" }

    # --- Write the report -----------------------------------------------------------------
    $csvPath = Join-Path $OutputDirectory "StaleAdWorkstations-$RunStamp.csv"
    Export-ReportCsv -Rows @($results | Sort-Object Action, Name) -Path $csvPath
    Write-CleanupLog "Report written: $csvPath"

    Write-CleanupLog '----- Summary by proposed action -----'
    foreach ($group in ($results | Group-Object Action | Sort-Object Name)) {
        Write-CleanupLog ('{0,-9} {1,6}' -f $group.Name, $group.Count)
    }

    Write-CleanupLog '----- Where the Disable / Delete candidates live -----'
    $candidates = $results | Where-Object { $_.Action -in 'Disable', 'Delete' }
    foreach ($group in ($candidates | Group-Object Action, ParentOU | Sort-Object Count -Descending)) {
        Write-CleanupLog ('{0,6}  {1}' -f $group.Count, $group.Name)
    }

    # --- Objects we cannot classify -------------------------------------------------------
    # Computers with no OperatingSystem value (pre-staged, never joined) are out of scope
    # because we cannot tell what they are. List them so they are not forgotten.
    $blankQuery = @{
        LDAPFilter = '(&(objectCategory=computer)(!(operatingSystem=*)))'
        Properties = 'whenCreated'
        Server     = $Server
    }
    if ($SearchBase) { $blankQuery.SearchBase = $SearchBase }
    $blankOs = @(Get-ADComputer @blankQuery)
    if ($blankOs.Count -gt 0) {
        $blankPath = Join-Path $OutputDirectory "NoOperatingSystem-$RunStamp.csv"
        Export-ReportCsv -Rows @($blankOs | Select-Object Name, Enabled, whenCreated, DistinguishedName) -Path $blankPath
        Write-CleanupLog "$($blankOs.Count) computer objects have no OperatingSystem value and were NOT evaluated. Listed in: $blankPath" -Level WARN
    }

    Write-CleanupLog '===== Finished. No changes were made to AD. ====='
}
catch {
    Write-CleanupLog "Script failed: $($_.Exception.Message)" -Level ERROR
    throw
}
