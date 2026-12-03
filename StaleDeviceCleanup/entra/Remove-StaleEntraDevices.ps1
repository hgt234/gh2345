#requires -Version 5.1
<#
.SYNOPSIS
    Entra step 3: delete the devices marked 'Delete' in a reviewed discovery CSV.

.DESCRIPTION
    Dry run by default: logs what it would do and changes nothing. Add -Execute to delete.
    With -Execute, PowerShell asks for confirmation for each object: answer A (Yes to All), or
    pass -Confirm:$false for an unattended run. -WhatIf always forces a dry run.

    For every CSV row with Action = Delete, the device is read again by ObjectId and re-checked
    live. It is only deleted if it is STILL disabled, carries a disable stamp that is
    DisabledDays or more old, and is still inactive for StaleDays or more.
    A device that was re-enabled since discovery is skipped.

    Never deleted:
      - Autopilot-registered devices (deregister them from Autopilot first)
      - hybrid joined devices, unless discovery marked them AdMatch = No (AD computer is gone)

    Before each delete of a Windows device, its BitLocker recovery keys and LAPS password are
    read from Entra and saved to a Recovery CSV. If they cannot be read, the device is NOT
    deleted. Use -SkipRecoveryExport to turn this off. Reading a BitLocker key is recorded in
    the Entra audit log.

    THE RECOVERY CSV CONTAINS SECRETS. Move it somewhere access-controlled after the run.

    Deleting an Entra device cannot be undone.
    This script does not touch Intune. A leftover Intune record is left to Intune's own device
    cleanup rule, and is logged here for reference.

.EXAMPLE
    # Dry run
    .\Remove-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20270105-101500.csv

.EXAMPLE
    # For real
    .\Remove-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20270105-101500.csv -Execute

.EXAMPLE
    # Preview the -Execute run without changing anything
    .\Remove-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20270105-101500.csv -Execute -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)][string]$InputCsv,

    # Must still be inactive this many days at the moment of deletion.
    [int]$StaleDays = 90,

    # The disable stamp must be at least this many days old.
    [int]$DisabledDays = 30,

    # Device extension attribute that holds the disable stamp. Use the same one as discovery.
    [ValidatePattern('^extensionAttribute([1-9]|1[0-5])$')]
    [string]$StampAttribute = 'extensionAttribute15',

    # Safety cap: the most devices one run will delete.
    [int]$MaxCount = 250,

    # Do not save BitLocker / LAPS secrets before deleting.
    [switch]$SkipRecoveryExport,

    # Do not check Intune for a recent check-in (tenant without Intune).
    [switch]$SkipIntune,

    # Tenant to sign in to. Not needed if you already ran Connect-MgGraph.
    [string]$TenantId,

    [string]$OutputDirectory = (Join-Path $PSScriptRoot 'Output'),
    [string]$LogDirectory    = (Join-Path $PSScriptRoot 'Logs'),

    # Without this switch nothing is changed.
    [switch]$Execute
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 3.0
. (Join-Path $PSScriptRoot 'Common.ps1')

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Remove-StaleEntraDevices' -Parameters $PSBoundParameters

$results  = New-Object System.Collections.Generic.List[object]
$recovery = New-Object System.Collections.Generic.List[object]

function Add-Result {
    param($Row, [string]$Outcome, [string]$Detail, [string]$Level = 'INFO')
    Write-CleanupLog "$($Row.DisplayName) [$($Row.DeviceId)]: $Outcome - $Detail" -Level $Level
    $results.Add([pscustomobject]@{
        DisplayName = $Row.DisplayName
        Outcome     = $Outcome
        Detail      = $Detail
        DeviceId    = $Row.DeviceId
        ObjectId    = $Row.ObjectId
    })
}

function Get-RecoverySecret {
    # Returns the BitLocker recovery keys and LAPS passwords Entra holds for one device.
    # Throws if they cannot be read, so the caller does not delete the device.
    param([string]$DisplayName, [string]$DeviceId)

    $found = @()

    # BitLocker: list the key IDs for the device, then read each key.
    $keys = @(Get-GraphAll -Uri ('/v1.0/informationProtection/bitlocker/recoveryKeys?$filter=' + "deviceId eq '$DeviceId'"))
    foreach ($k in $keys) {
        $keyId = Get-PropertyValue $k 'id'
        $full  = Invoke-MgGraphRequest -Method GET -Uri ("/v1.0/informationProtection/bitlocker/recoveryKeys/$keyId" + '?$select=key') -OutputType PSObject
        $key   = Get-PropertyValue $full 'key'
        if (-not $key) { throw "BitLocker key $keyId exists but its value could not be read" }
        $found += [pscustomobject]@{
            DisplayName = $DisplayName; DeviceId = $DeviceId; Type = 'BitLocker'
            Identifier = $keyId; Secret = $key; Created = Get-PropertyValue $k 'createdDateTime'
        }
    }

    # Windows LAPS. The Graph docs do not say what is returned when a device has no LAPS password
    # stored; "not found" is treated as "none". Any other error stops the delete of this device.
    $laps = $null
    try {
        $laps = Invoke-MgGraphRequest -Method GET -Uri ("/v1.0/directory/deviceLocalCredentials/$DeviceId" + '?$select=credentials') -OutputType PSObject
    }
    catch {
        if ("$($_.Exception.Message)" -notmatch 'NotFound|404') { throw }
    }
    foreach ($credential in @(Get-PropertyValue $laps 'credentials')) {
        if ($null -eq $credential) { continue }
        $encoded = Get-PropertyValue $credential 'passwordBase64'
        if (-not $encoded) { continue }
        $found += [pscustomobject]@{
            DisplayName = $DisplayName; DeviceId = $DeviceId; Type = 'LAPS'
            Identifier = Get-PropertyValue $credential 'accountName'
            Secret     = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String($encoded))
            Created    = Get-PropertyValue $credential 'backupDateTime'
        }
    }

    return $found
}

try {
    # Dry run unless -Execute is given. -WhatIf always forces a dry run.
    $dryRun = (-not $Execute) -or $WhatIfPreference
    if ($dryRun) { Write-CleanupLog 'MODE: DRY RUN - nothing will be changed (add -Execute to delete)' }
    else         { Write-CleanupLog 'MODE: EXECUTE - devices will be DELETED from Entra. This cannot be undone.' -Level WARN }

    # Directory.AccessAsUser.All is the delegated permission Graph requires to delete a device.
    # The account needs the Intune Administrator or Cloud Device Administrator role; the same
    # roles can read BitLocker keys and LAPS passwords.
    # Sources: https://learn.microsoft.com/graph/api/device-delete
    #          https://learn.microsoft.com/graph/api/bitlockerrecoverykey-get
    #          https://learn.microsoft.com/graph/api/devicelocalcredentialinfo-get
    $scopes = @('Directory.AccessAsUser.All')
    if (-not $SkipIntune)         { $scopes += 'DeviceManagementManagedDevices.Read.All' }
    if (-not $SkipRecoveryExport) { $scopes += 'BitLockerKey.Read.All', 'DeviceLocalCredential.Read.All' }
    Connect-CleanupGraph -Scopes $scopes -TenantId $TenantId

    Write-CleanupLog "Thresholds: disabled $DisabledDays+ days and inactive $StaleDays+ days"
    if ($SkipIntune) {
        Write-CleanupLog 'Intune is NOT checked (-SkipIntune). Staleness is re-checked on the Entra sign-in date alone.' -Level WARN
    }
    if ($SkipRecoveryExport) {
        Write-CleanupLog 'BitLocker / LAPS secrets will NOT be saved before deletion (-SkipRecoveryExport).' -Level WARN
    }

    $rows = Read-EntraActionCsv -Path $InputCsv -Action 'Delete'
    Write-CleanupLog "Input CSV has $($rows.Count) rows marked Delete"

    if ($rows.Count -gt $MaxCount) {
        Write-CleanupLog "More rows than -MaxCount ($MaxCount). Only the first $MaxCount will be processed; run again for the rest." -Level WARN
        $rows = @($rows | Select-Object -First $MaxCount)
    }
    if ($rows.Count -eq 0) {
        Write-CleanupLog 'Nothing to do.'
        return
    }

    $intuneByDeviceId = @{}
    if (-not $SkipIntune) {
        Write-CleanupLog 'Reading Intune managed devices'
        $intuneByDeviceId = Get-IntuneIndex
    }

    $nowUtc = (Get-Date).ToUniversalTime()

    foreach ($row in $rows) {
        # --- Read the device again and re-check it ----------------------------------------
        try {
            $d = Get-LiveDevice -ObjectId $row.ObjectId
        }
        catch {
            Add-Result $row 'Skipped' "Not found in Entra: $($_.Exception.Message)" 'WARN'
            continue
        }

        if (Test-AdOwnedHybrid -Device $d -Row $row) {
            Add-Result $row 'Skipped' "Hybrid joined and not marked as an orphan (AdMatch = '$($row.AdMatch)'): clean up from AD" 'WARN'
            continue
        }
        if ([bool](Get-PropertyValue $d 'accountEnabled')) {
            Add-Result $row 'Skipped' 'Device is enabled (re-enabled since discovery?)' 'WARN'
            continue
        }
        if (Test-Autopilot $d) {
            Add-Result $row 'Skipped' 'Autopilot registered: deregister from Autopilot first' 'WARN'
            continue
        }

        $stamp = Get-DeviceStamp -Device $d -StampAttribute $StampAttribute -NowUtc $nowUtc
        if ($null -eq $stamp.DaysDisabled) {
            Add-Result $row 'Skipped' "No disable stamp in $StampAttribute, so the disable date is unknown" 'WARN'
            continue
        }
        if ($stamp.DaysDisabled -lt $DisabledDays) {
            Add-Result $row 'Skipped' "Disabled only $($stamp.DaysDisabled) days ($($stamp.Value))" 'WARN'
            continue
        }

        $intune = $intuneByDeviceId[$row.DeviceId.ToLowerInvariant()]

        $activity = Get-DeviceActivity -Device $d -IntuneRecord $intune -NowUtc $nowUtc
        if ($activity.DaysInactive -lt $StaleDays) {
            Add-Result $row 'Skipped' "Inactive only $($activity.DaysInactive) days ($($activity.Source) $(Format-LogDate $activity.LastActivityUtc) UTC)" 'WARN'
            continue
        }

        $detail = "disabled $($stamp.DaysDisabled) days, inactive $($activity.DaysInactive) days ($($activity.Source))"

        if ($dryRun) {
            Add-Result $row 'WouldDelete' $detail
            continue
        }

        if (-not $PSCmdlet.ShouldProcess("$($row.DisplayName) [$($row.DeviceId)]", 'Delete device')) {
            Add-Result $row 'Skipped' 'Declined at the confirmation prompt' 'WARN'
            continue
        }

        # --- Save recovery secrets (Windows only) ---------------------------------------
        if (-not $SkipRecoveryExport -and "$(Get-PropertyValue $d 'operatingSystem')" -like 'Windows*') {
            try {
                $secrets = @(Get-RecoverySecret -DisplayName $row.DisplayName -DeviceId $row.DeviceId)
                foreach ($s in $secrets) { $recovery.Add($s) }
                Write-CleanupLog "$($row.DisplayName) [$($row.DeviceId)]: saved $($secrets.Count) recovery secret(s)"
            }
            catch {
                Add-Result $row 'Failed' "Not deleted - recovery export failed: $($_.Exception.Message)" 'ERROR'
                continue
            }
        }

        # --- Delete ---------------------------------------------------------------------
        try {
            Invoke-MgGraphRequest -Method DELETE -Uri "/v1.0/devices/$($row.ObjectId)" | Out-Null
            Add-Result $row 'Deleted' $detail
        }
        catch {
            Add-Result $row 'Failed' "Delete failed: $($_.Exception.Message)" 'ERROR'
            continue
        }

        if ($intune) {
            Write-CleanupLog "$($row.DisplayName) [$($row.DeviceId)]: an Intune record still exists (id $(Get-PropertyValue $intune 'id')). Intune's device cleanup rule will remove it."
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
