#requires -Version 5.1
<#
.SYNOPSIS
    Step 3: delete the workstations marked 'Delete' in a reviewed discovery CSV.

.DESCRIPTION
    Dry run by default: logs what it would do and changes nothing. Add -Execute to delete.
    With -Execute, PowerShell asks for confirmation for each object: answer A (Yes to All), or
    pass -Confirm:$false for an unattended run. -WhatIf always forces a dry run.

    For every CSV row with Action = Delete, the computer is looked up again by ObjectGuid and
    re-checked live. It is only deleted if it is STILL disabled, STILL a client OS, has been
    disabled for DisabledDays or more, and has been inactive for StaleDays or more.
    A computer that was re-enabled since discovery is skipped.

    The disable date is read the same way as discovery (stamp, then whenChanged). Only when a
    reviewed row would be refused because whenChanged is too recent does this script ask the DC
    for the userAccountControl change date, so it agrees with a discovery run that used
    -UseReplicationMetadata. That is at most -MaxCount extra DC calls.

    Before each delete, the computer's BitLocker recovery passwords and LAPS password are saved
    to a Recovery CSV. If a BitLocker recovery object exists but its password cannot be read
    (missing rights), the computer is NOT deleted. Use -SkipRecoveryExport to turn this off.

    THE RECOVERY CSV CONTAINS SECRETS. Move it somewhere access-controlled after the run.

.EXAMPLE
    # Dry run
    .\Remove-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv

.EXAMPLE
    # For real
    .\Remove-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv -Execute

.EXAMPLE
    # Preview the -Execute run without changing anything
    .\Remove-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv -Execute -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)][string]$InputCsv,

    # Must still be inactive this many days at the moment of deletion.
    [int]$StaleDays = 90,

    # Must have been disabled at least this many days.
    [int]$DisabledDays = 30,

    [string[]]$OperatingSystemPattern = @('Windows 7*', 'Windows 10*', 'Windows 11*'),

    # Safety cap: the most computers one run will delete.
    [int]$MaxCount = 250,

    # Do not save BitLocker / LAPS secrets before deleting.
    [switch]$SkipRecoveryExport,

    [string]$Server,
    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'Output'),
    [string]$LogDirectory    = (Join-Path $PSScriptRoot 'Logs'),

    # Without this switch nothing is changed.
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'Common.ps1')
Import-Module ActiveDirectory

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Remove-StaleAdWorkstations' -Parameters $PSBoundParameters

$results  = New-Object System.Collections.Generic.List[object]
$recovery = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param($Row, [string]$Outcome, [string]$Detail, [string]$Level = 'INFO')
    Write-CleanupLog "$($Row.Name): $Outcome - $Detail" -Level $Level
    $results.Add([pscustomobject]@{
        Name              = $Row.Name
        Outcome           = $Outcome
        Detail            = $Detail
        DistinguishedName = $Row.DistinguishedName
        ObjectGuid        = $Row.ObjectGuid
    })
}

function Get-RecoverySecret {
    # Returns the BitLocker and LAPS secrets stored on one computer object.
    # Throws if a BitLocker recovery object exists but its password is not readable.
    param($Computer, [string]$Server)

    $found = @()

    $bitlocker = @(Get-ADObject -SearchBase $Computer.DistinguishedName -SearchScope OneLevel `
                    -LDAPFilter '(objectClass=msFVE-RecoveryInformation)' `
                    -Properties 'msFVE-RecoveryPassword', 'whenCreated' -Server $Server)
    foreach ($b in $bitlocker) {
        $recoveryPassword = Get-PropertyValue $b 'msFVE-RecoveryPassword'
        if (-not $recoveryPassword) {
            throw "BitLocker recovery object '$($b.Name)' exists but its password is not readable with this account"
        }
        $found += [pscustomobject]@{
            Name = $Computer.Name; ObjectGuid = $Computer.ObjectGUID; Type = 'BitLocker'
            Identifier = $b.Name; Secret = $recoveryPassword; Created = Get-PropertyValue $b 'whenCreated'
        }
    }

    # -Properties * returns only the attributes that exist and are readable, so this is safe
    # whether the forest has legacy LAPS, Windows LAPS, both or neither.
    $full = Get-ADComputer -Identity $Computer.ObjectGUID -Properties * -Server $Server
    $legacyLaps  = Get-PropertyValue $full 'ms-Mcs-AdmPwd'
    $windowsLaps = Get-PropertyValue $full 'msLAPS-Password'
    if ($legacyLaps) {
        $found += [pscustomobject]@{
            Name = $Computer.Name; ObjectGuid = $Computer.ObjectGUID; Type = 'LAPS-Legacy'
            Identifier = ''; Secret = $legacyLaps; Created = ''
        }
    }
    if ($windowsLaps) {
        $found += [pscustomobject]@{
            Name = $Computer.Name; ObjectGuid = $Computer.ObjectGUID; Type = 'LAPS-Windows'
            Identifier = ''; Secret = $windowsLaps; Created = ''
        }
    }
    if (Get-PropertyValue $full 'msLAPS-EncryptedPassword') {
        Write-CleanupLog "$($Computer.Name): has an ENCRYPTED Windows LAPS password, which this script cannot export" -Level WARN
    }

    return $found
}

try {
    # Dry run unless -Execute is given. -WhatIf always forces a dry run.
    $dryRun = (-not $Execute) -or $WhatIfPreference
    if ($dryRun) { Write-CleanupLog 'MODE: DRY RUN - nothing will be changed (add -Execute to delete)' }
    else         { Write-CleanupLog 'MODE: EXECUTE - computers will be DELETED from AD' -Level WARN }

    if (-not $Server) { $Server = (Get-ADDomain).PDCEmulator }
    Write-CleanupLog "Domain controller: $Server"
    Write-CleanupLog "Thresholds: disabled $DisabledDays+ days and inactive $StaleDays+ days"

    $recycleBin = Get-ADOptionalFeature -Filter "Name -eq 'Recycle Bin Feature'" -Server $Server
    if ($recycleBin -and $recycleBin.EnabledScopes) {
        Write-CleanupLog 'AD Recycle Bin is enabled: deleted computers can be restored.'
    }
    else {
        Write-CleanupLog 'AD Recycle Bin is NOT enabled: deletions cannot be easily undone.' -Level WARN
    }

    if ($SkipRecoveryExport) {
        Write-CleanupLog 'BitLocker / LAPS secrets will NOT be saved before deletion (-SkipRecoveryExport).' -Level WARN
    }

    $rows = Read-ActionCsv -Path $InputCsv -Action 'Delete'
    Write-CleanupLog "Input CSV has $($rows.Count) rows marked Delete"

    if ($rows.Count -gt $MaxCount) {
        Write-CleanupLog "More rows than -MaxCount ($MaxCount). Only the first $MaxCount will be processed; run again for the rest." -Level WARN
        $rows = @($rows | Select-Object -First $MaxCount)
    }
    if ($rows.Count -eq 0) {
        Write-CleanupLog 'Nothing to do.'
        return
    }

    $nowUtc = (Get-Date).ToUniversalTime()

    foreach ($row in $rows) {
        # --- Look the computer up again and re-check it ---------------------------------
        try {
            $c = Get-ADComputer -Identity $row.ObjectGuid -Properties (Get-WorkstationPropertyName) -Server $Server
        }
        catch {
            Add-Result $row 'Skipped' "Not found in AD: $($_.Exception.Message)" 'WARN'
            continue
        }

        if ($c.Enabled) {
            Add-Result $row 'Skipped' 'Computer is enabled (re-enabled since discovery?)' 'WARN'
            continue
        }
        $os = Get-PropertyValue $c 'OperatingSystem'
        if (-not (Test-ClientOperatingSystem -OperatingSystem $os -Pattern $OperatingSystemPattern)) {
            Add-Result $row 'Skipped' "Not a client OS: '$os'" 'WARN'
            continue
        }

        $state = Get-WorkstationState -Computer $c -Server $Server -NowUtc $nowUtc
        # whenChanged can be later than the real disable date. Only for a row that would be
        # refused for that reason, ask the DC for the userAccountControl change date (at most
        # -MaxCount lookups, so the same answer as a discovery run with -UseReplicationMetadata).
        if ($state.DisabledSource -ne 'Stamp' -and
            ($null -eq $state.DaysDisabled -or $state.DaysDisabled -lt $DisabledDays)) {
            $state = Get-WorkstationState -Computer $c -Server $Server -NowUtc $nowUtc -UseReplicationMetadata
        }
        if ($null -eq $state.DaysDisabled) {
            Add-Result $row 'Skipped' 'Disable date could not be read' 'WARN'
            continue
        }
        if ($state.DaysDisabled -lt $DisabledDays) {
            Add-Result $row 'Skipped' "Disabled only $($state.DaysDisabled) days (since $(Format-LogDate $state.DisabledDateUtc), source $($state.DisabledSource))" 'WARN'
            continue
        }
        if ($state.DaysInactive -lt $StaleDays) {
            Add-Result $row 'Skipped' "Inactive only $($state.DaysInactive) days (last activity $(Format-LogDate $state.LastActivityUtc) UTC)" 'WARN'
            continue
        }

        $detail = "disabled $($state.DaysDisabled) days ($($state.DisabledSource)), inactive $($state.DaysInactive) days, DN '$($c.DistinguishedName)'"

        if ($dryRun) {
            Add-Result $row 'WouldDelete' $detail
            continue
        }

        if (-not $PSCmdlet.ShouldProcess($c.DistinguishedName, 'Delete computer')) {
            Add-Result $row 'Skipped' 'Declined at the confirmation prompt' 'WARN'
            continue
        }

        # --- Save recovery secrets ------------------------------------------------------
        if (-not $SkipRecoveryExport) {
            try {
                $secrets = @(Get-RecoverySecret -Computer $c -Server $Server)
                foreach ($s in $secrets) { $recovery.Add($s) }
                Write-CleanupLog "$($c.Name): saved $($secrets.Count) recovery secret(s)"
            }
            catch {
                Add-Result $row 'Failed' "Not deleted - recovery export failed: $($_.Exception.Message)" 'ERROR'
                continue
            }
        }

        # --- Delete ---------------------------------------------------------------------
        # Remove-ADObject -Recursive because computers hold child objects (BitLocker keys etc.)
        # and a plain Remove-ADComputer fails on those.
        try {
            Remove-ADObject -Identity $c.ObjectGUID -Recursive -Confirm:$false -Server $Server
            Add-Result $row 'Deleted' $detail
        }
        catch {
            Add-Result $row 'Failed' "Delete failed: $($_.Exception.Message)" 'ERROR'
        }
    }
}
catch {
    Write-CleanupLog "Script failed: $($_.Exception.Message)" -Level ERROR
    throw
}
finally {
    if ($recovery.Count -gt 0) {
        $recoveryPath = Join-Path $OutputDirectory "Recovery-$RunStamp.csv"
        Export-ReportCsv -Rows $recovery.ToArray() -Path $recoveryPath
        Write-CleanupLog "Recovery secrets written: $recoveryPath - CONTAINS SECRETS, move it to a secured location" -Level WARN
    }
    if ($results.Count -gt 0) {
        $resultPath = Join-Path $OutputDirectory "RemoveResults-$RunStamp.csv"
        Export-ReportCsv -Rows $results.ToArray() -Path $resultPath
        Write-CleanupLog "Results written: $resultPath"

        Write-CleanupLog '----- Summary -----'
        foreach ($group in ($results | Group-Object Outcome | Sort-Object Name)) {
            Write-CleanupLog ('{0,-12} {1,6}' -f $group.Name, $group.Count)
        }
    }
    Write-CleanupLog '===== Finished ====='
}
