#requires -Version 5.1
<#
.SYNOPSIS
    Step 2: disable the workstations marked 'Disable' in a reviewed discovery CSV.

.DESCRIPTION
    Dry run by default: logs what it would do and changes nothing. Add -Execute to make changes.
    With -Execute, PowerShell asks for confirmation for each object: answer A (Yes to All), or
    pass -Confirm:$false for an unattended run. -WhatIf always forces a dry run.

    For every CSV row with Action = Disable, the computer is looked up again by ObjectGuid and
    re-checked live. It is only disabled if it is STILL enabled, STILL a client OS and STILL
    inactive for StaleDays or more. Anything that came back online since discovery is skipped.

    When a computer is disabled:
      - Description is stamped:  STALE-DISABLED <UTC date> | From: <original OU> | <old description>
        (the delete script reads this date to count the disabled days)
      - it is moved to -DisabledOU, if one is given

.EXAMPLE
    # Dry run
    .\Disable-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv -DisabledOU 'OU=Disabled Computers,DC=corp,DC=local'

.EXAMPLE
    # For real
    .\Disable-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv -DisabledOU 'OU=Disabled Computers,DC=corp,DC=local' -Execute

.EXAMPLE
    # Preview the -Execute run without changing anything
    .\Disable-StaleAdWorkstations.ps1 -InputCsv .\Output\StaleAdWorkstations-20261202-101500.csv -DisabledOU 'OU=Disabled Computers,DC=corp,DC=local' -Execute -WhatIf
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory = $true)][string]$InputCsv,

    # OU to move disabled workstations into. Leave out to disable in place.
    [string]$DisabledOU,

    # Must still be inactive this many days at the moment of disabling.
    [int]$StaleDays = 90,

    [string[]]$OperatingSystemPattern = @('Windows 7*', 'Windows 10*', 'Windows 11*'),

    # Safety cap: the most computers one run will disable.
    [int]$MaxCount = 250,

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

Initialize-CleanupLog -LogDirectory $LogDirectory -Name 'Disable-StaleAdWorkstations' -Parameters $PSBoundParameters

$results = New-Object System.Collections.Generic.List[object]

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

try {
    # Dry run unless -Execute is given. -WhatIf always forces a dry run.
    $dryRun = (-not $Execute) -or $WhatIfPreference
    if ($dryRun) { Write-CleanupLog 'MODE: DRY RUN - nothing will be changed (add -Execute to make changes)' }
    else         { Write-CleanupLog 'MODE: EXECUTE - AD will be changed' -Level WARN }

    if (-not $Server) { $Server = (Get-ADDomain).PDCEmulator }
    Write-CleanupLog "Domain controller: $Server"

    if ($DisabledOU) {
        # Fails here, before any change, if the OU does not exist.
        Get-ADOrganizationalUnit -Identity $DisabledOU -Server $Server | Out-Null
        Write-CleanupLog "Disabled workstations will be moved to: $DisabledOU"
    }
    else {
        Write-CleanupLog 'No -DisabledOU given. Workstations will be disabled in place.' -Level WARN
    }

    $rows = Read-ActionCsv -Path $InputCsv -Action 'Disable'
    Write-CleanupLog "Input CSV has $($rows.Count) rows marked Disable"

    if ($rows.Count -gt $MaxCount) {
        Write-CleanupLog "More rows than -MaxCount ($MaxCount). Only the first $MaxCount will be processed; run again for the rest." -Level WARN
        $rows = @($rows | Select-Object -First $MaxCount)
    }
    if ($rows.Count -eq 0) {
        Write-CleanupLog 'Nothing to do.'
        return
    }

    $nowUtc = (Get-Date).ToUniversalTime()
    $today  = $nowUtc.ToString('yyyy-MM-dd')   # the stamp is a UTC date

    foreach ($row in $rows) {
        # --- Look the computer up again and re-check it ---------------------------------
        try {
            $c = Get-ADComputer -Identity $row.ObjectGuid -Properties (Get-WorkstationPropertyName) -Server $Server
        }
        catch {
            Add-Result $row 'Skipped' "Not found in AD: $($_.Exception.Message)" 'WARN'
            continue
        }

        if (-not $c.Enabled) {
            Add-Result $row 'Skipped' 'Already disabled'
            continue
        }
        $os = Get-PropertyValue $c 'OperatingSystem'
        if (-not (Test-ClientOperatingSystem -OperatingSystem $os -Pattern $OperatingSystemPattern)) {
            Add-Result $row 'Skipped' "Not a client OS: '$os'" 'WARN'
            continue
        }

        $state = Get-WorkstationState -Computer $c -Server $Server -NowUtc $nowUtc
        if ($state.DaysInactive -lt $StaleDays) {
            Add-Result $row 'Skipped' "No longer stale: active $($state.DaysInactive) days ago (last activity $(Format-LogDate $state.LastActivityUtc) UTC)" 'WARN'
            continue
        }

        $originalOu = Get-ParentOu $c.DistinguishedName
        $detail     = "inactive $($state.DaysInactive) days, was in '$originalOu'"

        if ($dryRun) {
            Add-Result $row 'WouldDisable' $detail
            continue
        }

        if (-not $PSCmdlet.ShouldProcess($c.DistinguishedName, 'Disable computer')) {
            Add-Result $row 'Skipped' 'Declined at the confirmation prompt' 'WARN'
            continue
        }

        # --- Disable and stamp ----------------------------------------------------------
        $newDescription = "$StampPrefix $today | From: $originalOu | $(Get-PropertyValue $c 'Description')"
        if ($newDescription.Length -gt 1024) { $newDescription = $newDescription.Substring(0, 1024) }

        try {
            Set-ADComputer -Identity $c.ObjectGUID -Enabled $false -Description $newDescription -Server $Server -Confirm:$false
        }
        catch {
            Add-Result $row 'Failed' "Disable failed: $($_.Exception.Message)" 'ERROR'
            continue
        }

        # --- Move -----------------------------------------------------------------------
        if ($DisabledOU -and $originalOu -ne $DisabledOU) {
            try {
                Move-ADObject -Identity $c.ObjectGUID -TargetPath $DisabledOU -Server $Server -Confirm:$false
            }
            catch {
                Add-Result $row 'DisabledNotMoved' "Disabled, but the move failed: $($_.Exception.Message)" 'ERROR'
                continue
            }
        }

        Add-Result $row 'Disabled' $detail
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
            Write-CleanupLog ('{0,-17} {1,6}' -f $group.Name, $group.Count)
        }
    }
    Write-CleanupLog '===== Finished ====='
}
