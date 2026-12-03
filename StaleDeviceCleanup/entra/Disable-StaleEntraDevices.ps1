#requires -Version 5.1
<#
.SYNOPSIS
    Entra step 2: disable the devices marked 'Disable' in a reviewed discovery CSV.

.DESCRIPTION
    Dry run by default: logs what it would do and changes nothing. Add -Execute to make changes.
    With -Execute, PowerShell asks for confirmation for each object: answer A (Yes to All), or
    pass -Confirm:$false for an unattended run. -WhatIf always forces a dry run.

    For every CSV row with Action = Disable, the device is read again by ObjectId and re-checked
    live. It is only disabled if it is STILL inactive for StaleDays or more (Entra sign-in and
    Intune check-in). A device that came back online since discovery is skipped.

    A hybrid joined device is refused unless discovery marked it AdMatch = No (its AD computer
    is gone). Hybrid devices that still have an AD computer are cleaned up from AD, not here.

    When a device is disabled, "STALE-DISABLED <UTC date>" is written to its extension
    attribute (-StampAttribute). The delete script reads this date to count the disabled days.
    A device that is already disabled but has no stamp just gets the stamp.

    To undo: enable the device in the Entra portal and clear the extension attribute.

.EXAMPLE
    # Dry run
    .\Disable-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20261203-101500.csv

.EXAMPLE
    # For real
    .\Disable-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20261203-101500.csv -Execute

.EXAMPLE
    # Preview the -Execute run without changing anything
    .\Disable-StaleEntraDevices.ps1 -InputCsv .\Output\StaleEntraDevices-20261203-101500.csv -Execute -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)][string]$InputCsv,

    # Must still be inactive this many days at the moment of disabling.
    [int]$StaleDays = 90,

    # Device extension attribute that holds the disable stamp. Use the same one as discovery.
    [ValidatePattern('^extensionAttribute([1-9]|1[0-5])$')]
    [string]$StampAttribute = 'extensionAttribute15',

    # Safety cap: the most devices one run will disable.
    [int]$MaxCount = 250,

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

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Disable-StaleEntraDevices' -Parameters $PSBoundParameters

$results = New-Object System.Collections.Generic.List[object]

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

try {
    # Dry run unless -Execute is given. -WhatIf always forces a dry run.
    $dryRun = (-not $Execute) -or $WhatIfPreference
    if ($dryRun) { Write-CleanupLog 'MODE: DRY RUN - nothing will be changed (add -Execute to make changes)' }
    else         { Write-CleanupLog 'MODE: EXECUTE - Entra devices will be changed' -Level WARN }

    # Directory.AccessAsUser.All is the delegated permission Graph requires to update a device.
    # The account needs the Intune Administrator role: Cloud Device Administrator can enable and
    # disable devices but cannot write the stamp attribute.
    # Source: https://learn.microsoft.com/graph/api/device-update
    $scopes = @('Directory.AccessAsUser.All')
    if (-not $SkipIntune) { $scopes += 'DeviceManagementManagedDevices.Read.All' }
    Connect-CleanupGraph -Scopes $scopes -TenantId $TenantId

    if ($SkipIntune) {
        Write-CleanupLog 'Intune is NOT checked (-SkipIntune). Staleness is re-checked on the Entra sign-in date alone.' -Level WARN
    }

    $rows = Read-EntraActionCsv -Path $InputCsv -Action 'Disable'
    Write-CleanupLog "Input CSV has $($rows.Count) rows marked Disable"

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
    $stamp  = "$StampPrefix $($nowUtc.ToString('yyyy-MM-dd'))"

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

        $enabled  = [bool](Get-PropertyValue $d 'accountEnabled')
        $existing = Get-DeviceStamp -Device $d -StampAttribute $StampAttribute -NowUtc $nowUtc

        if (-not $enabled -and $existing.DisabledDateUtc) {
            Add-Result $row 'Skipped' "Already disabled and stamped ($($existing.Value))"
            continue
        }
        if ($existing.Value -and -not $existing.DisabledDateUtc) {
            Add-Result $row 'Skipped' "$StampAttribute already holds another value ('$($existing.Value)'); not overwriting it" 'WARN'
            continue
        }

        $intune = $intuneByDeviceId[$row.DeviceId.ToLowerInvariant()]

        $activity = Get-DeviceActivity -Device $d -IntuneRecord $intune -NowUtc $nowUtc
        if ($activity.DaysInactive -lt $StaleDays) {
            Add-Result $row 'Skipped' "No longer stale: active $($activity.DaysInactive) days ago ($($activity.Source) $(Format-LogDate $activity.LastActivityUtc) UTC)" 'WARN'
            continue
        }

        $detail = "inactive $($activity.DaysInactive) days ($($activity.Source))"
        if ($enabled) { $outcome = 'Disabled'; $dryOutcome = 'WouldDisable' }
        else          { $outcome = 'Stamped';  $dryOutcome = 'WouldStamp'; $detail = "was already disabled, $detail" }

        if ($dryRun) {
            Add-Result $row $dryOutcome $detail
            continue
        }

        if (-not $PSCmdlet.ShouldProcess("$($row.DisplayName) [$($row.DeviceId)]", 'Disable device')) {
            Add-Result $row 'Skipped' 'Declined at the confirmation prompt' 'WARN'
            continue
        }

        # --- Disable and stamp in one update ----------------------------------------------
        $body = @{
            accountEnabled      = $false
            extensionAttributes = @{ $StampAttribute = $stamp }
        } | ConvertTo-Json

        try {
            Invoke-MgGraphRequest -Method PATCH -Uri "/v1.0/devices/$($row.ObjectId)" -Body $body -ContentType 'application/json' | Out-Null
            Add-Result $row $outcome "$detail, stamped '$stamp'"
        }
        catch {
            Add-Result $row 'Failed' "Update failed: $($_.Exception.Message)" 'ERROR'
        }
    }
}
catch {
    Write-CleanupLog "Script failed: $($_.Exception.Message)" -Level ERROR
    throw
}
finally {
    if ($results.Count -gt 0) {
        $resultPath = Join-Path $OutputDirectory "DisableResults-$RunStamp.csv"
        Export-ReportCsv -Rows $results.ToArray() -Path $resultPath
        Write-CleanupLog "Results written: $resultPath"

        Write-CleanupLog '----- Summary -----'
        foreach ($group in ($results | Group-Object Outcome | Sort-Object Name)) {
            Write-CleanupLog ('{0,-13} {1,6}' -f $group.Name, $group.Count)
        }
    }
    Write-CleanupLog '===== Finished ====='
}
