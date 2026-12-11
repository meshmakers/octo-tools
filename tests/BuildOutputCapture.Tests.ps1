#Requires -Modules Pester
<#
    Pester tests for the output of a non-dotnet repository build in Invoke-BuildRange: the stdout of a build.ps1
    (ng lint prints its eslint findings there) goes to the host - never into the caller's `$build = ...` - and a failed
    build's output is kept in <lane>/.octo/build-logs/<repo>-<time>.log, which the range run names as the repo's logFile so
    that octo-devstack parses the findings into job_status diagnostics. Nothing is installed or built for real.

    Run:  Invoke-Pester ./tests/BuildOutputCapture.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    Import-Module (Join-Path $modules 'OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $modules 'Get-OctoLaneBuildSettings.psm1') -Force
    Import-Module (Join-Path $modules 'OctoBuildOrder.psm1') -Force
    Import-Module (Join-Path $modules 'Copy-NuGetPackages.psm1') -Force
    Import-Module (Join-Path $modules 'Copy-AllNuGetPackages.psm1') -Force
    Import-Module (Join-Path $modules 'Invoke-KillDotnet.psm1') -Force
    Import-Module (Join-Path $modules 'Remove-GlobalNuGetPackages.psm1') -Force
    Import-Module (Join-Path $modules 'Invoke-Publish.psm1') -Force
    Import-Module (Join-Path $modules 'Sync-OctoCkIntermediateVersions.psm1') -Force
    Import-Module (Join-Path $modules 'OctoBuildStamp.psm1') -Force
    Import-Module (Join-Path $modules 'OctoCkCatalogRefresh.psm1') -Force
    Import-Module (Join-Path $modules 'Invoke-BuildRange.psm1') -Force

    # A planted secret-looking line: built from parts, so that only the build's output - not this test or the fake
    # build.ps1 - holds it in one piece.
    $script:token = 'ghp_' + 'FAKE0TOKEN0LINT0FINDINGS' + '0doNotLeak'

    # A build.ps1 like Studio's at its lint gate: npm/ng output on stdout (eslint findings via console.info), the summary on
    # stderr, Write-Host around it, exit code 1 when -fail.
    function New-FakeScriptRepo([string]$repo, [switch]$fail) {
        New-Item -ItemType Directory -Force -Path $repo | Out-Null
        $exit = if ($fail) { 1 } else { 0 }
        Set-Content -Path (Join-Path $repo 'build.ps1') -Value @"
param([string]`$configuration)
Write-Host 'Building application...'
Write-Output 'Linting "octo-mesh-refinery-studio"...'
Write-Output '/abs/src/app/a.component.ts'
Write-Output '  12:10  error  ''x'' is defined but never used  @typescript-eslint/no-unused-vars'
Write-Output ('token=' + 'ghp_' + 'FAKE0TOKEN0LINT0FINDINGS' + '0doNotLeak')
[Console]::Error.WriteLine('Lint errors found in the listed files.')
exit $exit
"@
        return $repo
    }
}

Describe 'A build.ps1 repository of a range build' {
    BeforeEach {
        $script:hostLines = [System.Collections.Generic.List[string]]::new()
        # Out-Host is the host, i.e. the job log of an octo-devstack build.
        Mock -ModuleName Invoke-BuildRange Out-Host { foreach ($item in @($InputObject)) { $script:hostLines.Add([string]$item) } }
        $script:logRoot = Join-Path $TestDrive 'lane/.octo/build-logs'
        if (Test-Path $script:logRoot) { Remove-Item $script:logRoot -Recurse -Force }
    }

    It 'returns exactly its result object, sends stdout to the host and names a failed build''s log as LogFile' {
        $repo = New-FakeScriptRepo (Join-Path $TestDrive 'lane/octo-frontend-refinery-studio') -fail
        $entry = [pscustomobject]@{ Name = 'octo-frontend-refinery-studio'; Path = $repo; Mode = 'script' }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
            Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
        }

        # Before, $build was [stdout lines..., result]: the callers' `$build = ...` swallowed the findings.
        @($build).Count | Should -Be 1
        $build | Should -BeOfType [pscustomobject]
        $build.Success | Should -BeFalse
        $script:hostLines | Should -Contain '  12:10  error  ''x'' is defined but never used  @typescript-eslint/no-unused-vars'
        Split-Path -Parent $build.LogFile | Should -Be $script:logRoot
        Split-Path -Leaf $build.LogFile | Should -Match '^octo-frontend-refinery-studio-\d{8}-\d{6}-\d{3}\.log$'
        $log = Get-Content -LiteralPath $build.LogFile
        $log | Should -Contain 'Linting "octo-mesh-refinery-studio"...'
        $log | Should -Contain '/abs/src/app/a.component.ts'
        $log | Should -Contain '  12:10  error  ''x'' is defined but never used  @typescript-eslint/no-unused-vars'
    }

    It 'reports a passing build as before: success, no LogFile, its log deleted' {
        $repo = New-FakeScriptRepo (Join-Path $TestDrive 'lane/octo-ok')
        $entry = [pscustomobject]@{ Name = 'octo-ok'; Path = $repo; Mode = 'script' }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
            Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
        }

        @($build).Count | Should -Be 1
        $build.Success | Should -BeTrue
        $build.LogFile | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:logRoot -File).Count | Should -Be 0
        $script:hostLines | Should -Contain '/abs/src/app/a.component.ts'
    }

    It 'keeps at most the last log per repository and leaves other repositories'' logs alone' {
        New-Item -ItemType Directory -Force -Path $script:logRoot | Out-Null
        $older = Join-Path $script:logRoot 'octo-x-20261201-101010-001.log'
        $other = Join-Path $script:logRoot 'octo-x-y-20261201-101010-001.log'
        Set-Content -Path $older, $other -Value 'old'
        $repo = New-FakeScriptRepo (Join-Path $TestDrive 'lane/octo-x') -fail
        $entry = [pscustomobject]@{ Name = 'octo-x'; Path = $repo; Mode = 'script' }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
            Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
        }

        Test-Path -LiteralPath $older | Should -BeFalse
        Test-Path -LiteralPath $other | Should -BeTrue
        (Get-ChildItem -LiteralPath $script:logRoot -File).FullName | Sort-Object | Should -Be (@($build.LogFile, $other) | Sort-Object)
    }

    It 'writes no log without -outputLogRoot (a worker entry, a direct call) and still keeps the pipeline clean' {
        $repo = New-FakeScriptRepo (Join-Path $TestDrive 'lane/octo-direct') -fail
        $entry = [pscustomobject]@{ Name = 'octo-direct'; Path = $repo; Mode = 'script' }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry } { Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -Json }

        @($build).Count | Should -Be 1
        $build.Success | Should -BeFalse
        $build.LogFile | Should -BeNullOrEmpty
        Test-Path -LiteralPath $script:logRoot | Should -BeFalse
    }

    It 'puts a secret-looking stdout line only where the job log goes: the host and the lane''s build log, no other file' {
        $repo = New-FakeScriptRepo (Join-Path $TestDrive 'lane/octo-secret') -fail
        $entry = [pscustomobject]@{ Name = 'octo-secret'; Path = $repo; Mode = 'script' }
        # The temp folder points into TestDrive for this run, so that a temp file holding the line would be found below.
        $tempDir = Join-Path $TestDrive 'tmp'
        New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
        $saved = @{ TMPDIR = $env:TMPDIR; TEMP = $env:TEMP; TMP = $env:TMP }
        try {
            $env:TMPDIR = $tempDir; $env:TEMP = $tempDir; $env:TMP = $tempDir
            $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
                Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
            }
        }
        finally {
            $env:TMPDIR = $saved.TMPDIR; $env:TEMP = $saved.TEMP; $env:TMP = $saved.TMP
        }

        ($build | ConvertTo-Json -Depth 3) | Should -Not -Match $script:token
        $script:hostLines | Should -Contain "token=$($script:token)"
        # -Force: the lane's .octo folder is hidden on macOS/Linux. Only regular files of this test are read.
        $holders = @(Get-ChildItem -LiteralPath $TestDrive -File -Recurse -Force | Where-Object { (Get-Content -LiteralPath $_.FullName -Raw) -match $script:token })
        $holders.FullName | Should -Be @($build.LogFile)
        @(Get-ChildItem -LiteralPath $tempDir -Recurse -Force).Count | Should -Be 0
    }
}

Describe 'An npm workspace repository of a range build' {
    BeforeEach {
        $script:logRoot = Join-Path $TestDrive 'npm-lane/.octo/build-logs'
        if (Test-Path $script:logRoot) { Remove-Item $script:logRoot -Recurse -Force }
        $script:workspace = Join-Path $TestDrive 'npm-lane/octo-frontend-libraries/src/frontend-libraries'
        New-Item -ItemType Directory -Force -Path $script:workspace | Out-Null
        Set-Content -Path (Join-Path $script:workspace 'angular.json') -Value '{}'
        ([ordered]@{ name = 'frontend-libraries'; scripts = [ordered]@{ build = 'ng lint x && ng build x' } } | ConvertTo-Json) |
            Set-Content -Path (Join-Path $script:workspace 'package.json')
        Set-Content -Path (Join-Path $script:workspace 'package-lock.json') -Value '{}'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:workspace 'node_modules') | Out-Null
        Mock -ModuleName Invoke-BuildRange Out-Host { }
    }

    It 'copies npm''s output of a failed build into the log it names, and the sink is reset afterwards' {
        # The real Invoke-OctoNpm pipes npm into Write-OctoBuildOutput; this one does the same with ng lint's lines (in the
        # module's scope, where the sink and its log file live).
        Mock -ModuleName Invoke-BuildRange Invoke-OctoNpm {
            & (Get-Module Invoke-BuildRange) {
                @('Linting "shared-ui"...', '/abs/src/b.ts', '  7:1  error  Missing return type  @typescript-eslint/explicit-function-return-type') |
                    Write-OctoBuildOutput -logFile $script:OctoBuildOutputLogFile
            }
            $global:LASTEXITCODE = 1
        }
        $entry = [pscustomobject]@{ Name = 'octo-frontend-libraries'; Path = (Join-Path $TestDrive 'npm-lane/octo-frontend-libraries'); Mode = 'npm'; NpmWorkspace = $script:workspace }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
            Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
        }

        @($build).Count | Should -Be 1
        $build.Success | Should -BeFalse
        Get-Content -LiteralPath $build.LogFile | Should -Contain '  7:1  error  Missing return type  @typescript-eslint/explicit-function-return-type'
        InModuleScope Invoke-BuildRange { $script:OctoBuildOutputLogFile } | Should -BeNullOrEmpty
    }

    It 'names no log for a passing npm build' {
        Mock -ModuleName Invoke-BuildRange Invoke-OctoNpm {
            & (Get-Module Invoke-BuildRange) { 'All files pass linting.' | Write-OctoBuildOutput -logFile $script:OctoBuildOutputLogFile }
            $global:LASTEXITCODE = 0
        }
        $entry = [pscustomobject]@{ Name = 'octo-frontend-libraries'; Path = (Join-Path $TestDrive 'npm-lane/octo-frontend-libraries'); Mode = 'npm'; NpmWorkspace = $script:workspace }

        $build = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry; root = $script:logRoot } {
            Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -outputLogRoot $root -Json
        }

        $build.Success | Should -BeTrue
        $build.LogFile | Should -BeNullOrEmpty
        @(Get-ChildItem -LiteralPath $script:logRoot -File).Count | Should -Be 0
    }
}

Describe 'Invoke-BuildRange over a lane with a failing build.ps1' {
    It 'names <lane>/.octo/build-logs/<repo>-<time>.log as the failed repo''s logFile, with its stdout' {
        $root = Join-Path $TestDrive 'meshmakers'
        $lane = Join-Path $root 'wt-lane'
        New-FakeScriptRepo (Join-Path $lane 'octo-frontend-refinery-studio') -fail | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $lane 'nuget') | Out-Null
        $global:rootPath = $root
        $global:GLOBALNUGETPACKAGESPATH = Join-Path $TestDrive 'nuget-cache'
        New-Item -ItemType Directory -Force -Path $global:GLOBALNUGETPACKAGESPATH | Out-Null
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName Invoke-BuildRange Out-Host { }

        $json = Invoke-BuildRange -branch 'wt-lane' -from octo-frontend-refinery-studio -excludeFrontend $false -Json -ErrorAction SilentlyContinue | ConvertFrom-Json

        $json.data.success | Should -BeFalse
        $studio = $json.data.repositories | Where-Object repo -eq 'octo-frontend-refinery-studio'
        $studio.status | Should -Be 'failed'
        $studio.logFile | Should -BeLike (Join-Path $lane '.octo/build-logs/octo-frontend-refinery-studio-*.log')
        Get-Content -LiteralPath $studio.logFile | Should -Contain '/abs/src/app/a.component.ts'
    }
}
