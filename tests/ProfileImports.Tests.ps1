#Requires -Modules Pester
<#
    Every module in modules/ must be imported by modules/profile.ps1, otherwise its cmdlets are missing in a fresh
    profile shell (Invoke-IdentityOverlay was, AB#8700). The check reads profile.ps1; it does not load the profile
    (which changes PATH and loads the private profile).

    Run:  Invoke-Pester ./tests/ProfileImports.Tests.ps1
#>

BeforeAll {
    $script:Modules = Join-Path $PSScriptRoot '../modules'
    $script:Profile = Get-Content -Raw -Path (Join-Path $script:Modules 'profile.ps1')
    # Modules that are deliberately not imported, with the reason.
    $script:NotImported = @{
        # Older copy of AspNetDeveloperCertificate.psm1 (same three functions); importing it would shadow the
        # imported, newer module.
        'New-DeveloperCertificate.psm1' = 'superseded by AspNetDeveloperCertificate.psm1'
    }
    $script:Imported = @([regex]::Matches($script:Profile, '(?m)^\s*Import-Module\s+"\$modulePath/([^"]+\.psm1)"') | ForEach-Object { $_.Groups[1].Value })
}

Describe 'profile.ps1 imports every module' {
    It 'imports each modules/*.psm1 except the documented exceptions' {
        $missing = @(Get-ChildItem -Path $script:Modules -Filter '*.psm1' | ForEach-Object Name |
            Where-Object { $_ -notin $script:Imported -and -not $script:NotImported.ContainsKey($_) })
        $missing | Should -BeNullOrEmpty -Because 'a module that profile.ps1 does not import has no cmdlets in a profile shell'
    }

    It 'imports only modules that exist, each once' {
        foreach ($name in $script:Imported) { Test-Path (Join-Path $script:Modules $name) | Should -BeTrue -Because "$name is imported" }
        @($script:Imported | Group-Object | Where-Object Count -gt 1 | ForEach-Object Name) | Should -BeNullOrEmpty
    }

    It 'lists no exception that is imported anyway or no longer exists' {
        foreach ($name in $script:NotImported.Keys) {
            Test-Path (Join-Path $script:Modules $name) | Should -BeTrue
            $script:Imported | Should -Not -Contain $name
        }
    }

    It 'keeps the optional Codex roles loader outside the $modulePath import list' {
        $script:Imported | Should -Not -Contain 'CodexRoles.psm1'
    }

    It 'exposes Invoke-IdentityOverlay' {
        $script:Imported | Should -Contain 'Invoke-IdentityOverlay.psm1'
        Import-Module (Join-Path $script:Modules 'OctoJsonOutput.psm1') -Force
        $module = Import-Module (Join-Path $script:Modules 'Invoke-IdentityOverlay.psm1') -Force -PassThru
        $module.ExportedFunctions.Keys | Should -Contain 'Invoke-IdentityOverlay'
    }
}

Describe 'profile.ps1 loads the optional Codex roles module' {
    # Runs only the loader loop of profile.ps1 (found by its AST) against a temporary root folder, never the profile.
    BeforeAll {
        $ast = [System.Management.Automation.Language.Parser]::ParseInput($script:Profile, [ref]$null, [ref]$null)
        $script:Loader = @($ast.FindAll({
                    param($node)
                    $node -is [System.Management.Automation.Language.ForEachStatementAst] -and
                    $node.Extent.Text -match 'CodexRoles\.psm1'
                }, $false))
        function Invoke-CodexLoader([string]$root) {
            $rootPath = $root
            . ([scriptblock]::Create($script:Loader[0].Extent.Text))
        }
        function New-FakeCodexRoles([string]$root, [string]$relativeDir, [string]$marker) {
            $dir = Join-Path $root $relativeDir
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
            Set-Content -Path (Join-Path $dir 'CodexRoles.psm1') -Value "function Get-FakeCodexMarker { '$marker' }; Export-ModuleMember -Function Get-FakeCodexMarker"
        }
    }

    BeforeEach {
        $script:Root = Join-Path ([System.IO.Path]::GetTempPath()) ("codex-loader-" + [guid]::NewGuid().ToString('N'))
        New-Item -ItemType Directory -Path $script:Root | Out-Null
        Remove-Module CodexRoles -ErrorAction SilentlyContinue
    }

    AfterEach {
        Remove-Module CodexRoles -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $script:Root -Recurse -Force -ErrorAction SilentlyContinue
    }

    It 'has exactly one loader loop' {
        $script:Loader.Count | Should -Be 1
    }

    It 'imports nothing and fails nothing without an octo-claude-pm checkout' {
        { Invoke-CodexLoader $script:Root } | Should -Not -Throw
        Get-Module CodexRoles | Should -BeNullOrEmpty
    }

    It 'imports the module of a checkout under <dir>' -ForEach @(
        @{ dir = 'octo-claude-pm/scripts' }
        @{ dir = 'main/octo-claude-pm/scripts' }
        @{ dir = 'branches/main/octo-claude-pm/scripts' }
    ) {
        New-FakeCodexRoles $script:Root $dir 'found'
        Invoke-CodexLoader $script:Root
        (Get-Module CodexRoles).Path | Should -Be (Join-Path (Join-Path $script:Root $dir) 'CodexRoles.psm1')
    }

    It 'imports only the first checkout found, beside octo-tools before main' {
        New-FakeCodexRoles $script:Root 'octo-claude-pm/scripts' 'beside'
        New-FakeCodexRoles $script:Root 'main/octo-claude-pm/scripts' 'main'
        Invoke-CodexLoader $script:Root
        @(Get-Module CodexRoles).Count | Should -Be 1
        (Get-Module CodexRoles).Path | Should -Be (Join-Path $script:Root 'octo-claude-pm/scripts/CodexRoles.psm1')
    }
}
