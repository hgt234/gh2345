#requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0'; MaximumVersion = '5.99.99' }

# Static checks on the offline technician playbook page. It ships in the
# technician folder and is opened from disk (file://), often on locked-down
# workstations, so it must not depend on the network, and it must stay in
# step with docs/L2-BUILD-PLAYBOOK.md.

BeforeAll {
    $script:repoRoot = Split-Path -Parent $PSScriptRoot
    $script:page = Get-Content -LiteralPath (Join-Path $script:repoRoot 'technician/L2-BUILD-PLAYBOOK.html') -Raw
    $script:markdown = Get-Content -LiteralPath (Join-Path $script:repoRoot 'docs/L2-BUILD-PLAYBOOK.md') -Raw
}

Describe 'Offline L2 playbook page' {
    It 'loads nothing from the network' {
        $script:page | Should -Not -Match '(?i)<link\b'
        $script:page | Should -Not -Match '(?i)<script[^>]+\bsrc='
        $script:page | Should -Not -Match '(?i)@import|url\(\s*["'']?https?:'
        $script:page | Should -Not -Match '(?i)fonts\.googleapis'
    }

    It 'is a standalone ASCII document' {
        $script:page | Should -Match '^<!DOCTYPE html>'
        $script:page | Should -Match '<meta charset="utf-8">'
        $script:page | Should -Not -Match '[^\x00-\x7F]'
    }

    It 'has one section for every numbered section of the Markdown' {
        $mdNumbers = @([regex]::Matches($script:markdown, '(?m)^## (\d+)\.') | ForEach-Object { $_.Groups[1].Value })
        $pageNumbers = @([regex]::Matches($script:page, 'id="s(\d+)"') | ForEach-Object { $_.Groups[1].Value } | Sort-Object { [int]$_ } -Unique)
        $mdNumbers.Count | Should -BeGreaterThan 5
        ($pageNumbers -join ',') | Should -Be ($mdNumbers -join ',')
    }

    It 'carries the current section 5.4 guidance' {
        $script:page | Should -Match 'Azure Virtual Desktop Notice'
        $script:page | Should -Match 'has no links or buttons'
    }

    It 'tracks the request, run, and close-out checklists with unique keys' {
        $keys = @([regex]::Matches($script:page, 'data-check="([a-z-]+)"') | ForEach-Object { $_.Groups[1].Value })
        $keys.Count | Should -Be @($keys | Sort-Object -Unique).Count
        foreach ($prefix in 'req-', 'pool-', 'run-', 'close-') {
            @($keys | Where-Object { $_.StartsWith($prefix) }).Count | Should -BeGreaterThan 0 -Because "the $prefix checklist must exist"
        }
    }

    It 'stores only RITM-keyed ticks, never the UPN field' {
        # One storage probe plus the RITM-keyed write; nothing else is saved.
        @([regex]::Matches($script:page, 'setItem\(')).Count | Should -Be 2
        $script:page | Should -Match ([regex]::Escape("store.setItem(PREFIX + k, json)"))
        $script:page | Should -Match "PREFIX = 'avd-l2-playbook:v1:'"
        $storageCode = $script:page.Substring($script:page.IndexOf('// ---- Per-RITM checklists'))
        $storageCode | Should -Not -Match "f-upn"
    }
}
