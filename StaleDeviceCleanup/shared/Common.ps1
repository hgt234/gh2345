#requires -Version 5.1
# Common.ps1 (shared)
# Logging and small helpers used by both the AD and the Entra stale-device scripts.
# Dot-sourced. Not run on its own.

function Write-CleanupLog {
    # Writes one timestamped line to the run's log file and to the console.
    # -WhatIf:$false so the log is still written during a -WhatIf run.
    param(
        [Parameter(Mandatory = $true)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0} [{1,-5}] {2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Level, $Message
    Add-Content -LiteralPath $script:LogFile -Value $line -Encoding UTF8 -WhatIf:$false -Confirm:$false
    if ($Level -eq 'INFO') { Write-Information -MessageData $line -InformationAction Continue }
    else                   { Write-Warning -Message $line }
}

function Initialize-CleanupLog {
    # Creates the log file and records who ran what, with which parameters.
    param(
        [Parameter(Mandatory = $true)][string]$LogDirectory,
        [Parameter(Mandatory = $true)][string]$Name,
        [System.Collections.IDictionary]$Parameters = @{}
    )
    if (-not (Test-Path -LiteralPath $LogDirectory)) {
        New-Item -ItemType Directory -Path $LogDirectory -Force -WhatIf:$false -Confirm:$false | Out-Null
    }
    $script:RunStamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $script:LogFile  = Join-Path $LogDirectory "$Name-$($script:RunStamp).log"

    Write-CleanupLog "===== $Name started ====="
    Write-CleanupLog "Run by $env:USERDOMAIN\$env:USERNAME on $env:COMPUTERNAME"
    foreach ($key in ($Parameters.Keys | Sort-Object)) {
        Write-CleanupLog "Parameter: $key = $($Parameters[$key] -join ', ')"
    }
}

function Export-ReportCsv {
    # Writes rows to a CSV, creating the folder if needed.
    # -WhatIf:$false so reports and results are still written during a -WhatIf run.
    param(
        [Parameter(Mandatory = $true)][AllowEmptyCollection()][object[]]$Rows,
        [Parameter(Mandatory = $true)][string]$Path
    )
    $directory = Split-Path -Path $Path -Parent
    if ($directory -and -not (Test-Path -LiteralPath $directory)) {
        New-Item -ItemType Directory -Path $directory -Force -WhatIf:$false -Confirm:$false | Out-Null
    }
    $Rows | Export-Csv -LiteralPath $Path -NoTypeInformation -Encoding UTF8 -WhatIf:$false -Confirm:$false
}

function Get-PropertyValue {
    # Reads a property that may not exist on the object (AD and Graph leave out empty attributes).
    # Returns $null instead of failing under StrictMode.
    param($Object, [string]$Name)
    if ($null -eq $Object) { return $null }
    $property = $Object.PSObject.Properties[$Name]
    if ($property) { return $property.Value }
    return $null
}

function ConvertTo-SafeCsvText {
    # Stops Excel treating free text (e.g. a Description starting with =) as a formula.
    param($Text)
    if ($Text -and "$Text" -match '^[=+\-@\t\r]') { return "'$Text" }
    return $Text
}

function Format-LogDate {
    param($Date)
    if ($Date) { return ([datetime]$Date).ToString('yyyy-MM-dd HH:mm') }
    return ''
}
