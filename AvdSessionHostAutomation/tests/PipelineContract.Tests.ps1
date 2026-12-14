#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0'; MaximumVersion = '5.99.99' }

# Every parameter a pipeline passes must exist on the script it calls, and
# every mandatory parameter must be passed. PowerShell only finds a mismatch
# when the step runs, where it fails the step in every mode. It happens when
# the YAML and the script are copied from different versions.

BeforeDiscovery {
    $repoRoot = Split-Path -Parent $PSScriptRoot
    $script:pipelineCalls = foreach ($file in Get-ChildItem -LiteralPath (Join-Path $repoRoot 'pipelines') -Filter '*.yml') {
        $lines = @(Get-Content -LiteralPath $file.FullName)
        for ($index = 0; $index -lt $lines.Count; $index++) {
            if ($lines[$index] -notmatch "^\s*&\s+'(?<script>scripts/[^']+\.ps1)'") { continue }
            $script = $Matches.script
            $start = $index + 1
            # The call goes on while lines end in a backtick.
            $text = $lines[$index]
            while ($lines[$index].TrimEnd().EndsWith('`') -and $index + 1 -lt $lines.Count) { $index++; $text += "`n" + $lines[$index] }
            @{ Pipeline = $file.Name; Line = $start; Script = $script; Text = $text }
        }
    }
}

Describe 'Pipeline and script parameters' {
    It '<Pipeline> line <Line> matches the parameters of <Script>' -TestCases $script:pipelineCalls {
        $path = Join-Path (Split-Path -Parent $PSScriptRoot) $Script
        $path | Should -Exist
        $tokens = $null; $errors = $null
        $call = [System.Management.Automation.Language.Parser]::ParseInput($Text, [ref]$tokens, [ref]$errors)
        $errors.Count | Should -Be 0
        $command = $call.Find({ $args[0] -is [System.Management.Automation.Language.CommandAst] }, $true)
        $passed = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.CommandParameterAst] } | ForEach-Object ParameterName)
        $splatted = @($command.CommandElements | Where-Object { $_ -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Splatted }).Count -gt 0

        $parameters = (Get-Command -Name $path).Parameters
        foreach ($name in $passed) {
            $parameters.Keys | Should -Contain $name -Because "$Pipeline passes -$name, and $Script would reject it in every mode"
        }
        if (-not $splatted) {
            $mandatory = @($parameters.Values | Where-Object { $_.Attributes.Where({ $_ -is [Parameter] -and $_.Mandatory }) } | ForEach-Object Name)
            foreach ($name in $mandatory) { $passed | Should -Contain $name -Because "$Script requires -$name" }
        }
    }

    It 'finds the calls it is meant to check' -TestCases @{ Count = @($script:pipelineCalls).Count } {
        $Count | Should -BeGreaterThan 10
    }
}
