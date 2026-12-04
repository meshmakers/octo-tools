#Requires -Modules Pester
<#
    Pester tests for the npm workspace build of a repository without build.ps1 and solution (octo-frontend-libraries):
    the build mode 'npm', Invoke-OctoNpmWorkspaceBuild, the sibling dependency of an app's build.ps1 and the chain
    "the lane's libraries are built first and the lane's Studio build reads exactly their dist". npm is mocked; nothing
    is installed or built for real.

    Run:  Invoke-Pester ./tests/NpmWorkspaceBuild.Tests.ps1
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

    # A repository like octo-frontend-libraries: no build.ps1, no solution, an Angular workspace below src/.
    function New-FakeLibraries([string]$repo, [switch]$withProd) {
        $workspace = Join-Path $repo 'src/frontend-libraries'
        New-Item -ItemType Directory -Force -Path $workspace | Out-Null
        Set-Content -Path (Join-Path $workspace 'angular.json') -Value '{}'
        $scripts = [ordered]@{ build = 'ng build'; test = 'ng test' }
        if ($withProd) { $scripts['build:prod'] = 'ng build --configuration=production' }
        ([ordered]@{ name = 'frontend-libraries'; scripts = $scripts } | ConvertTo-Json) | Set-Content -Path (Join-Path $workspace 'package.json')
        Set-Content -Path (Join-Path $workspace 'package-lock.json') -Value '{}'
        return $workspace
    }
}

Describe 'Build mode of a repository without build.ps1 and solution' {
    It 'is npm for the one Angular workspace below src/, none without one, and build.ps1 or a solution still win' {
        $root = Join-Path $TestDrive 'modes'
        $libraries = Join-Path $root 'octo-frontend-libraries'
        $workspace = New-FakeLibraries $libraries
        $empty = Join-Path $root 'octo-helm-core'
        New-Item -ItemType Directory -Force -Path (Join-Path $empty 'src/charts') | Out-Null
        # A package.json without a build script is no workspace to build.
        $noBuild = Join-Path $root 'octo-docs'
        New-Item -ItemType Directory -Force -Path (Join-Path $noBuild 'src/site') | Out-Null
        Set-Content -Path (Join-Path $noBuild 'src/site/angular.json') -Value '{}'
        Set-Content -Path (Join-Path $noBuild 'src/site/package.json') -Value '{ "scripts": { "test": "ng test" } }'
        # Two workspaces: ambiguous, nothing is guessed.
        $two = Join-Path $root 'octo-two'
        New-FakeLibraries $two | Out-Null
        New-Item -ItemType Directory -Force -Path (Join-Path $two 'src/other') | Out-Null
        Copy-Item (Join-Path $two 'src/frontend-libraries/*') (Join-Path $two 'src/other')
        $studio = Join-Path $root 'octo-frontend-refinery-studio'
        New-FakeLibraries $studio | Out-Null
        Set-Content -Path (Join-Path $studio 'build.ps1') -Value 'exit 0'
        $admin = Join-Path $root 'octo-frontend-admin-panel'
        New-FakeLibraries $admin | Out-Null
        Set-Content -Path (Join-Path $admin 'Admin.sln') -Value ''

        InModuleScope Invoke-BuildRange -Parameters @{ libraries = $libraries; workspace = $workspace; empty = $empty; noBuild = $noBuild; two = $two; studio = $studio; admin = $admin } {
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-frontend-libraries'; Path = $libraries }) | Should -Be 'npm'
            Get-OctoNpmWorkspace -path $libraries | Should -Be $workspace
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-helm-core'; Path = $empty }) | Should -Be 'none'
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-docs'; Path = $noBuild }) | Should -Be 'none'
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-two'; Path = $two }) | Should -Be 'none'
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-frontend-refinery-studio'; Path = $studio }) | Should -Be 'script'
            Get-OctoRepoBuildMode -repo ([pscustomobject]@{ Name = 'octo-frontend-admin-panel'; Path = $admin }) | Should -Be 'frontend'
        }
    }

    It 'plans the npm build with its workspace' {
        $libraries = Join-Path $TestDrive 'plan/octo-frontend-libraries'
        $workspace = New-FakeLibraries $libraries
        InModuleScope Invoke-BuildRange -Parameters @{ libraries = $libraries; workspace = $workspace; cache = (Join-Path $TestDrive 'cache') } {
            $plan = @(Get-OctoBuildRangePlan -repos @([pscustomobject]@{ Name = 'octo-frontend-libraries'; Path = $libraries; Group = 'additional' }) -globalPackagesPath $cache)
            $plan[0].Mode | Should -Be 'npm'
            $plan[0].Target | Should -Be 'npm run build'
            $plan[0].NpmWorkspace | Should -Be $workspace
        }
    }
}

Describe 'Invoke-OctoNpmWorkspaceBuild' {
    BeforeEach {
        $script:calls = [System.Collections.Generic.List[string]]::new()
        $script:failOn = $null
        # Invoke-OctoNpm, not npm: on Windows npm is npm.ps1, which a mock named npm does not replace (AB#10490).
        Mock -ModuleName Invoke-BuildRange Invoke-OctoNpm {
            $line = "$($npmArgs -join ' ') @ $((Get-Location).Path)"
            $script:calls.Add($line)
            $global:LASTEXITCODE = if ($script:failOn -and ($npmArgs -join ' ') -eq $script:failOn) { 1 } else { 0 }
        }
    }

    It 'installs a fresh workspace with npm ci, then runs npm run build inside it' {
        $workspace = New-FakeLibraries (Join-Path $TestDrive 'fresh/octo-frontend-libraries')
        $result = Invoke-OctoNpmWorkspaceBuild -workspace $workspace -configuration DebugL
        $result.Success | Should -BeTrue
        $script:calls | Should -Be @("ci @ $workspace", "run build @ $workspace")
    }

    It 'skips npm ci when node_modules is newer than package-lock.json' {
        $workspace = New-FakeLibraries (Join-Path $TestDrive 'installed/octo-frontend-libraries')
        New-Item -ItemType Directory -Force -Path (Join-Path $workspace 'node_modules') | Out-Null
        Set-Content -Path (Join-Path $workspace 'node_modules/.package-lock.json') -Value '{}'
        (Get-Item (Join-Path $workspace 'package-lock.json')).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(-1)
        Invoke-OctoNpmWorkspaceBuild -workspace $workspace -configuration DebugL | Out-Null
        $script:calls | Should -Be @("run build @ $workspace")

        # A package-lock.json changed after the install: install again.
        $script:calls.Clear()
        (Get-Item (Join-Path $workspace 'package-lock.json')).LastWriteTimeUtc = [DateTime]::UtcNow.AddHours(1)
        Invoke-OctoNpmWorkspaceBuild -workspace $workspace -configuration DebugL | Out-Null
        $script:calls[0] | Should -BeLike 'ci @ *'
    }

    It 'runs build:prod for Release when the workspace has it, build otherwise' {
        $withProd = New-FakeLibraries (Join-Path $TestDrive 'prod/octo-frontend-libraries') -withProd
        Invoke-OctoNpmWorkspaceBuild -workspace $withProd -configuration Release | Out-Null
        $script:calls[-1] | Should -Be "run build:prod @ $withProd"

        $plain = New-FakeLibraries (Join-Path $TestDrive 'plain/octo-frontend-libraries')
        Invoke-OctoNpmWorkspaceBuild -workspace $plain -configuration Release | Out-Null
        $script:calls[-1] | Should -Be "run build @ $plain"
    }

    It 'stops after a failed npm ci and reports the failed step' {
        $workspace = New-FakeLibraries (Join-Path $TestDrive 'failing/octo-frontend-libraries')
        $script:failOn = 'ci'
        $result = Invoke-OctoNpmWorkspaceBuild -workspace $workspace -configuration DebugL
        $result.Success | Should -BeFalse
        $result.Step | Should -Be 'npm ci'
        $script:calls | Should -Be @("ci @ $workspace")
        (Get-Location).Path | Should -Not -Be $workspace
    }
}

Describe 'Get-OctoSiblingBuildDependencies' {
    It 'names the sibling folders a build.ps1 builds, not longer names that contain them' {
        $studio = Join-Path $TestDrive 'siblings/octo-frontend-refinery-studio'
        New-Item -ItemType Directory -Force -Path $studio | Out-Null
        Set-Content -Path (Join-Path $studio 'build.ps1') -Value '$librariesPath = Join-Path $scriptPath "../octo-frontend-libraries/src/frontend-libraries"'
        $candidates = @('octo-frontend-libraries', 'octo-frontend-libraries-x', 'octo-frontend-refinery-studio', 'octo-sdk')
        Get-OctoSiblingBuildDependencies -repositoryPath $studio -candidates $candidates | Should -Be @('octo-frontend-libraries')

        Set-Content -Path (Join-Path $studio 'build.ps1') -Value 'Push-Location ..\octo-frontend-libraries-x'
        Get-OctoSiblingBuildDependencies -repositoryPath $studio -candidates $candidates | Should -Be @('octo-frontend-libraries-x')

        $plain = Join-Path $TestDrive 'siblings/octo-sdk'
        New-Item -ItemType Directory -Force -Path $plain | Out-Null
        @(Get-OctoSiblingBuildDependencies -repositoryPath $plain -candidates $candidates).Count | Should -Be 0
    }
}

Describe 'A lane holding the libraries and Studio' {
    BeforeEach {
        # A lane folder with the two frontend repositories only (rootPath/<lane>).
        $script:root = Join-Path $TestDrive 'meshmakers'
        if (Test-Path $script:root) { Remove-Item $script:root -Recurse -Force }
        $script:lane = Join-Path $script:root 'wt-lane'
        $script:libraries = New-FakeLibraries (Join-Path $script:lane 'octo-frontend-libraries')
        $studio = Join-Path $script:lane 'octo-frontend-refinery-studio'
        New-Item -ItemType Directory -Force -Path $studio | Out-Null
        # The real Studio build.ps1 builds ../octo-frontend-libraries and installs its dist through file: references. This one
        # records which library dist it found next to it and whether the libraries were built before it ran.
        Set-Content -Path (Join-Path $studio 'build.ps1') -Value @'
param([string]$configuration)
$dist = Join-Path $PSScriptRoot '../octo-frontend-libraries/src/frontend-libraries/dist/meshmakers/built-by.txt'
$seen = if (Test-Path $dist) { Get-Content $dist -Raw } else { 'missing' }
Set-Content -Path (Join-Path $PSScriptRoot 'consumed-dist.txt') -Value $seen.Trim()
exit 0
'@
        New-Item -ItemType Directory -Force -Path (Join-Path $script:lane 'nuget') | Out-Null
        $global:rootPath = $script:root
        $global:GLOBALNUGETPACKAGESPATH = Join-Path $TestDrive 'nuget-cache'
        New-Item -ItemType Directory -Force -Path $global:GLOBALNUGETPACKAGESPATH | Out-Null
        $script:order = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        # npm run build writes the dist with the workspace it was built in.
        Mock -ModuleName Invoke-BuildRange Invoke-OctoNpm {
            $here = (Get-Location).Path
            if ($npmArgs[0] -eq 'run') {
                $script:order.Add("npm $($npmArgs -join ' ') @ $(Split-Path -Leaf (Split-Path -Parent (Split-Path -Parent $here)))")
                New-Item -ItemType Directory -Force -Path (Join-Path $here 'dist/meshmakers') | Out-Null
                Set-Content -Path (Join-Path $here 'dist/meshmakers/built-by.txt') -Value $here
            }
            $global:LASTEXITCODE = 0
        }
    }

    It 'builds the libraries dist first and the Studio build reads exactly that dist of the lane' {
        $json = Invoke-BuildRange -branch 'wt-lane' -from octo-frontend-libraries -to octo-frontend-refinery-studio -excludeFrontend $false -Json | ConvertFrom-Json

        $json.data.success | Should -BeTrue
        $script:order | Should -Be @('npm run build @ octo-frontend-libraries')
        ($json.data.repositories | Where-Object repo -eq 'octo-frontend-libraries').status | Should -Be 'built'
        ($json.data.repositories | Where-Object repo -eq 'octo-frontend-refinery-studio').status | Should -Be 'built'
        $json.data.repositories.repo | Should -Be @('octo-frontend-libraries', 'octo-frontend-refinery-studio')
        # The lane's own workspace, not the base lane's and not a registry package.
        Get-Content (Join-Path $script:lane 'octo-frontend-refinery-studio/consumed-dist.txt') | Should -Be $script:libraries
    }

    It 'builds them the same way in a parallel run (-maxParallel 2, the lane build default): npm in this process, Studio after it' {
        $json = Invoke-BuildRange -branch 'wt-lane' -from octo-frontend-libraries -to octo-frontend-refinery-studio -excludeFrontend $false -maxParallel 2 -Json | ConvertFrom-Json

        $json.data.success | Should -BeTrue
        $script:order | Should -Be @('npm run build @ octo-frontend-libraries')
        @($json.data.repositories | Where-Object status -eq 'built').repo | Should -Be @('octo-frontend-libraries', 'octo-frontend-refinery-studio')
        Get-Content (Join-Path $script:lane 'octo-frontend-refinery-studio/consumed-dist.txt') | Should -Be $script:libraries
    }
}

Describe 'The npm build step of a worker entry' {
    It 'finds the workspace again when the entry does not carry it (a request file of a parallel worker)' {
        $libraries = Join-Path $TestDrive 'worker/octo-frontend-libraries'
        $workspace = New-FakeLibraries $libraries
        $script:seen = $null
        Mock -ModuleName Invoke-BuildRange Invoke-OctoNpmWorkspaceBuild { $script:seen = $workspace; [pscustomobject]@{ Success = $true; Step = 'npm run build'; ExitCode = 0 } }
        # As Invoke-BuildRangeRepoWorker.ps1 reads it: JSON without NpmWorkspace.
        $entry = '{ "Name": "octo-frontend-libraries", "Path": "' + ($libraries -replace '\\', '/') + '", "Mode": "npm", "Target": "npm run build" }' | ConvertFrom-Json

        $result = InModuleScope Invoke-BuildRange -Parameters @{ entry = $entry } { Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -Json }

        $result.Success | Should -BeTrue
        $script:seen | Should -Be $workspace

        $empty = '{ "Name": "octo-x", "Path": "' + (($TestDrive -replace '\\', '/') + '/nothing') + '", "Mode": "npm" }' | ConvertFrom-Json
        $failed = InModuleScope Invoke-BuildRange -Parameters @{ entry = $empty } { Invoke-OctoBuildRangeRepo -entry $entry -configuration DebugL -Json }
        $failed.Success | Should -BeFalse
        $failed.FailedIn | Should -BeLike 'no npm workspace below*'
    }
}
