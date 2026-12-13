#Requires -Modules Pester
<#
    Pester tests for consumer apps (AB#8819): repositories that are neither mm-* nor octo-* (energy-community,
    voest-app) in the build order of a feature environment, and their frontend tests in Invoke-OctoTestRun.

    Nothing real runs: the lane and the environment are folders in TestDrive, `ng test` is the mocked seam
    Invoke-OctoFrontendTest (it copies a canned JUnit report from tests/fixtures/junit), no npm, no node.

    Run:  Invoke-Pester ./tests/OctoConsumerApps.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    foreach ($module in 'OctoJsonOutput', 'Get-OctoLaneBuildSettings', 'OctoBuildOrder', 'Copy-NuGetPackages', 'Invoke-KillDotnet', 'Stop-Octo', 'Invoke-Publish',
        'Invoke-BuildAll', 'Sync-OctoCkIntermediateVersions', 'OctoBuildStamp', 'OctoCkCatalogRefresh', 'Invoke-BuildRange', 'OctoEnvironment', 'OctoTests') {
        Import-Module (Join-Path $modules "$module.psm1") -Force
    }

    $script:Fixtures = Join-Path $PSScriptRoot 'fixtures/junit'
    $script:PreviousRootPath = Get-Variable -Name rootPath -Scope Global -ValueOnly -ErrorAction SilentlyContinue
    $script:SavedLockPath = $env:OCTO_TEST_LOCK_PATH
    # A run never reaches the real machine-wide lock.
    $env:OCTO_TEST_LOCK_PATH = Join-Path $TestDrive 'locks/default.lock'

    function Get-Doc([object[]]$output) { return (($output -join "`n") | ConvertFrom-Json) }

    # An app repository: build.ps1 and an Angular workspace with a "test" script below src/<name>.
    function New-TestApp([string]$path, [string]$workspace = 'web', [switch]$noTestScript) {
        $app = Join-Path $path "src/$workspace"
        New-Item -ItemType Directory -Force -Path $app, (Join-Path $path '.git'), (Join-Path $app 'node_modules/some-package') | Out-Null
        Set-Content -Path (Join-Path $path 'build.ps1') -Value '# builds ../octo-frontend-libraries, then the app'
        Set-Content -Path (Join-Path $app 'angular.json') -Value '{ "projects": {} }'
        $scripts = if ($noTestScript) { '{ "start": "ng serve" }' } else { '{ "start": "ng serve", "test": "ng test" }' }
        Set-Content -Path (Join-Path $app 'package.json') -Value "{ ""name"": ""$workspace"", ""scripts"": $scripts }"
        # A package below node_modules with its own workspace files: never a test project.
        Set-Content -Path (Join-Path $app 'node_modules/some-package/angular.json') -Value '{}'
        Set-Content -Path (Join-Path $app 'node_modules/some-package/package.json') -Value '{ "scripts": { "test": "x" } }'
        return $app
    }

    function New-TestLane {
        $root = Join-Path $TestDrive ([Guid]::NewGuid().ToString('N').Substring(0, 8))
        $main = Join-Path $root 'branches/main'
        foreach ($repo in 'mm-common', 'octo-sdk', 'octo-frontend-libraries', 'octo-zebra') { New-Item -ItemType Directory -Force -Path (Join-Path $main $repo) | Out-Null }
        Set-Content -Path (Join-Path $main 'Octo.User.props') -Value '<Project />'
        $app = New-TestApp (Join-Path $main 'my-app')
        # A folder that is neither a repository of the build order nor an app.
        New-Item -ItemType Directory -Force -Path (Join-Path $main 'notes') | Out-Null
        $global:rootPath = $root
        return [pscustomobject]@{ Root = $root; Main = $main; AppRepo = (Join-Path $main 'my-app'); App = $app }
    }

    # An environment folder with a manifest that names its repositories.
    function New-TestEnvironment([string]$root, [string]$name, [string[]]$repos) {
        $path = Join-Path $root "wt-$name"
        New-Item -ItemType Directory -Force -Path (Join-Path $path '.octo') | Out-Null
        Set-Content -Path (Join-Path $path 'Octo.User.props') -Value '<Project />'
        $entries = foreach ($repo in $repos) {
            if ($repo -like 'octo-*' -or $repo -like 'mm-*') { New-Item -ItemType Directory -Force -Path (Join-Path $path $repo) | Out-Null }
            else { [void](New-TestApp (Join-Path $path $repo)) }
            [ordered]@{ name = $repo; role = 'feature'; path = (Join-Path $path $repo); branch = 'x'; baseCommit = 'abc' }
        }
        $manifest = [ordered]@{ schemaVersion = 1; name = $name; base = 'branches/main'; repos = @($entries) }
        Set-Content -Path (Join-Path $path '.octo/environment.json') -Value (ConvertTo-Json -InputObject $manifest -Depth 5)
        return $path
    }
}

AfterAll {
    $env:OCTO_TEST_LOCK_PATH = $script:SavedLockPath
    if ($null -ne $script:PreviousRootPath) { $global:rootPath = $script:PreviousRootPath } else { Remove-Variable -Name rootPath -Scope Global -ErrorAction SilentlyContinue }
}

Describe 'Get-OctoBuildOrder with consumer apps' {
    It 'never builds an app of a lane (branches/main holds the app repositories too)' {
        $lane = New-TestLane

        $names = @(Get-OctoBuildOrder -branchRootPath $lane.Main).Name

        $names | Should -Be @('mm-common', 'octo-sdk', 'octo-frontend-libraries', 'octo-zebra')
    }

    It 'builds the apps of an environment manifest last, in manifest order' {
        $lane = New-TestLane
        $environment = New-TestEnvironment $lane.Root 'ab1-apps' @('voest-app', 'octo-zebra', 'energy-community', 'octo-frontend-libraries')

        $order = @(Get-OctoBuildOrder -branchRootPath $environment)

        @($order.Name) | Should -Be @('octo-frontend-libraries', 'octo-zebra', 'voest-app', 'energy-community')
        @($order | Where-Object { $_.Group -eq 'app' } | ForEach-Object Name) | Should -Be @('voest-app', 'energy-community')
        ($order | Where-Object Name -eq 'voest-app').Path | Should -Be (Join-Path $environment 'voest-app')
        @(Get-OctoBuildOrder -branchRootPath $environment -excludeAdditional $true).Name | Should -Not -Contain 'voest-app'
    }

    It 'keeps the manifest order when an app is an in-place worktree (-additionalRepos)' {
        $lane = New-TestLane
        $elsewhere = Join-Path $lane.Root 'elsewhere/zz-inplace-app'
        [void](New-TestApp $elsewhere)
        # The manifest names the in-place app first, then two apps of the environment folder.
        $environment = New-TestEnvironment $lane.Root 'ab5-apps' @('voest-app', 'energy-community')
        $manifestPath = Join-Path $environment '.octo/environment.json'
        $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json -AsHashtable
        $manifest['repos'] = @([ordered]@{ name = 'zz-inplace-app'; role = 'feature'; path = $elsewhere; branch = 'x'; baseCommit = 'abc' }) + @($manifest['repos'])
        Set-Content -Path $manifestPath -Value (ConvertTo-Json -InputObject $manifest -Depth 5)

        $order = @(Get-OctoBuildOrder -branchRootPath $environment -additionalRepos @{ 'zz-inplace-app' = $elsewhere; 'aa-unlisted-app' = $elsewhere })

        @($order | Where-Object { $_.Group -eq 'app' } | ForEach-Object Name) | Should -Be @('zz-inplace-app', 'voest-app', 'energy-community', 'aa-unlisted-app')
    }

    It 'leaves out a manifest repository without build.ps1 and a folder the manifest does not name' {
        $lane = New-TestLane
        $environment = New-TestEnvironment $lane.Root 'ab2-apps' @('my-app', 'docs-only')
        Remove-Item (Join-Path $environment 'docs-only/build.ps1')
        [void](New-TestApp (Join-Path $environment 'not-in-manifest'))

        @(Get-OctoBuildOrder -branchRootPath $environment).Name | Should -Be @('my-app')
    }

    It 'takes an app from -additionalRepos (in-place worktree) and refuses a folder without build.ps1' {
        $lane = New-TestLane
        $elsewhere = Join-Path $lane.Root 'elsewhere/my-app'
        [void](New-TestApp $elsewhere)
        $plain = Join-Path $lane.Root 'elsewhere/plain'
        New-Item -ItemType Directory -Force -Path $plain | Out-Null

        $order = @(Get-OctoBuildOrder -branchRootPath $lane.Main -additionalRepos @{ 'other-app' = $elsewhere })
        $order[-1].Name | Should -Be 'other-app'
        $order[-1].Group | Should -Be 'app'
        $order[-1].Path | Should -Be $elsewhere

        { Get-OctoBuildOrder -branchRootPath $lane.Main -additionalRepos @{ 'plain' = $plain } } | Should -Throw '*no build.ps1*'
    }
}

Describe 'Frontend test projects' {
    It 'finds the Angular workspace with a test script, not node_modules and not a workspace without one' {
        $lane = New-TestLane
        [void](New-TestApp $lane.AppRepo 'tools' -noTestScript)

        InModuleScope OctoTests -Parameters @{ repo = $lane.AppRepo } {
            $projects = @(Get-OctoFrontendTestProjects -repositoryPath $repo)
            @($projects.Name) | Should -Be @('web')
            $projects[0].Kind | Should -Be 'frontend'
            $projects[0].Path | Should -Be (Join-Path $repo 'src/web/package.json')
            $projects[0].RelativePath | Should -Be 'src/web/package.json'
            $projects[0].Docker | Should -BeFalse
            Test-OctoFrontendTestProject $projects[0] | Should -BeTrue
            Test-OctoFrontendTestProject ([pscustomobject]@{ Name = 'Sample.UnitTests' }) | Should -BeFalse
        }
    }

    It 'reads a JUnit report: counts, and each failed test with its spec file, message and place' {
        InModuleScope OctoTests -Parameters @{ file = (Join-Path $script:Fixtures 'mixed.junit.xml') } {
            $report = Read-OctoJUnitFile -path $file
            $report.Total | Should -Be 4
            $report.Passed | Should -Be 1
            $report.Failed | Should -Be 2
            $report.Skipped | Should -Be 1
            $report.DurationSeconds | Should -BeGreaterThan 0.29
            @($report.FailedTests.Name) | Should -Be @('src/app/orders/order.service.spec.ts :: OrderService > rejects an empty order', 'src/app/config/mail.spec.ts')
            $report.FailedTests[0].Message | Should -Be 'expected 4 to be 5 // Object.is equality'
            $report.FailedTests[0].StackFrame | Should -Be 'src/app/orders/order.service.spec.ts:42:18'
            $report.FailedTests[1].Message | Should -BeLike "ENOENT*'../../data/template.yaml'"
        }
    }
}

Describe 'Frontend test projects in unusual layouts' {
    It 'gives two workspaces in folders of the same name distinct names, and looks below a workspace without a test script' {
        $lane = New-TestLane
        $repo = Join-Path $lane.Main 'multi-app'
        New-Item -ItemType Directory -Force -Path (Join-Path $repo '.git') | Out-Null
        foreach ($folder in 'apps/web', 'tools/web', 'shell', 'shell/projects/inner') {
            New-Item -ItemType Directory -Force -Path (Join-Path $repo $folder) | Out-Null
            Set-Content -Path (Join-Path $repo "$folder/angular.json") -Value '{}'
            $scripts = if ($folder -eq 'shell') { '{ "start": "ng serve" }' } else { '{ "test": "ng test" }' }
            Set-Content -Path (Join-Path $repo "$folder/package.json") -Value "{ ""scripts"": $scripts }"
        }

        InModuleScope OctoTests -Parameters @{ repo = $repo } {
            $projects = @(Get-OctoFrontendTestProjects -repositoryPath $repo)
            @($projects.Name | Sort-Object) | Should -Be @('apps.web', 'inner', 'tools.web')
            ($projects | Where-Object Name -eq 'tools.web').Directory | Should -Be (Join-Path $repo 'tools/web')
            (Resolve-OctoTestProject -name 'apps.web' -projects $projects).Directory | Should -Be (Join-Path $repo 'apps/web')
        }

        # Each one keeps its own results folder and last-result.json.
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest {
            $output = @($arguments | Where-Object { $_ -like '--output-file=*' }) | Select-Object -First 1
            Copy-Item -Path (Join-Path $script:Fixtures 'mixed.junit.xml') -Destination $output.Substring('--output-file='.Length)
            return 1
        }
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo multi-app -Json)
        @($doc.data.projects.project | Sort-Object) | Should -Be @('apps.web', 'inner', 'tools.web')
        foreach ($name in 'apps.web', 'tools.web') {
            Test-Path (Join-Path $lane.Main "logFiles/test-results/multi-app/$name/last-result.json") | Should -BeTrue
        }
    }
}

Describe 'A consumer app and the frontend libraries it builds against' {
    BeforeAll {
        $script:SavedGit = @{}
        $gitEnv = @{
            GIT_CONFIG_GLOBAL = (Join-Path $TestDrive 'gitconfig'); GIT_CONFIG_NOSYSTEM = '1'
            GIT_AUTHOR_NAME = 'Pester'; GIT_AUTHOR_EMAIL = 'pester@example.invalid'; GIT_COMMITTER_NAME = 'Pester'; GIT_COMMITTER_EMAIL = 'pester@example.invalid'
        }
        foreach ($name in $gitEnv.Keys) { $script:SavedGit[$name] = [Environment]::GetEnvironmentVariable($name); [Environment]::SetEnvironmentVariable($name, $gitEnv[$name]) }
        Set-Content -Path $gitEnv.GIT_CONFIG_GLOBAL -Value "[init]`n`tdefaultBranch = main"
        function Initialize-TestGitRepo([string]$path) {
            if (Test-Path (Join-Path $path '.git')) { Remove-Item (Join-Path $path '.git') -Recurse -Force }
            Set-Content -Path (Join-Path $path '.gitignore') -Value "node_modules/`nbin/`ndist/"
            foreach ($arguments in @(@('init', '-q'), @('add', '-A'), @('commit', '-q', '-m', 'initial'))) {
                $output = & git -C $path @arguments 2>&1
                if ($LASTEXITCODE -ne 0) { throw "git $($arguments -join ' ') failed in ${path}: $output" }
            }
        }
    }
    AfterAll {
        foreach ($name in $script:SavedGit.Keys) { [Environment]::SetEnvironmentVariable($name, $script:SavedGit[$name]) }
    }

    It 'builds the unchanged app again when octo-frontend-libraries was built after it' {
        $lane = New-TestLane
        $environment = New-TestEnvironment $lane.Root 'ab6-apps' @('octo-frontend-libraries', 'my-app')
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/build.ps1') -Value '# builds the libraries'
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/index.ts') -Value 'export const a = 1;'
        Initialize-TestGitRepo (Join-Path $environment 'octo-frontend-libraries')
        Initialize-TestGitRepo (Join-Path $environment 'my-app')
        $script:built = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo { $script:built.Add($entry.Name); [pscustomobject]@{ Success = $true; LogFile = $null } }
        $run = { param([string]$from = 'octo-frontend-libraries') Get-Doc (Invoke-BuildRange -branch 'wt-ab6-apps' -from $from -to my-app -excludeFrontend $false -skipUnchanged -Json) }

        @((& $run).data.repositories.status) | Should -Be @('built', 'built')
        @((& $run).data.repositories.status) | Should -Be @('skipped', 'skipped')

        # The libraries change (no NuGet package involved) and are built alone; the app was left out of that run.
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/index.ts') -Value 'export const a = 2;'
        $only = Get-Doc (Invoke-BuildRange -branch 'wt-ab6-apps' -from octo-frontend-libraries -excludeFrontend $false -skipUnchanged -Json)
        $only.data.repositories[0].status | Should -Be 'built'

        $after = & $run
        $app = $after.data.repositories | Where-Object repo -eq 'my-app'
        $app.status | Should -Be 'built'
        $app.reason | Should -Be 'librariesBuilt'
        ($after.data.repositories | Where-Object repo -eq 'octo-frontend-libraries').status | Should -Be 'skipped'
        # and it is quiet again afterwards
        @((& $run).data.repositories.status) | Should -Be @('skipped', 'skipped')
        @($script:built) | Should -Be @('octo-frontend-libraries', 'my-app', 'octo-frontend-libraries', 'my-app')
    }
    It 'builds Studio again in the run that rebuilds the changed libraries it builds as a sibling (an octo-* repository, not an app)' {
        $lane = New-TestLane
        $environment = New-TestEnvironment $lane.Root 'ab7-studio' @('octo-frontend-libraries', 'octo-frontend-refinery-studio')
        # The libraries: an npm workspace (no build.ps1, no solution). Studio: a build.ps1 that builds ../octo-frontend-libraries.
        $workspace = Join-Path $environment 'octo-frontend-libraries/src/frontend-libraries'
        New-Item -ItemType Directory -Force -Path $workspace | Out-Null
        Set-Content -Path (Join-Path $workspace 'angular.json') -Value '{}'
        Set-Content -Path (Join-Path $workspace 'package.json') -Value '{ "scripts": { "build": "ng build" } }'
        Set-Content -Path (Join-Path $workspace 'index.ts') -Value 'export const a = 1;'
        Set-Content -Path (Join-Path $environment 'octo-frontend-refinery-studio/build.ps1') -Value 'Push-Location (Join-Path $PSScriptRoot "../octo-frontend-libraries/src/frontend-libraries")'
        Initialize-TestGitRepo (Join-Path $environment 'octo-frontend-libraries')
        Initialize-TestGitRepo (Join-Path $environment 'octo-frontend-refinery-studio')
        $script:built = [System.Collections.Generic.List[string]]::new()
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo {
            $script:built.Add($entry.Name)
            if ($entry.Mode -eq 'npm') { New-Item -ItemType Directory -Force -Path (Join-Path $entry.NpmWorkspace 'dist') | Out-Null }
            [pscustomobject]@{ Success = $true; LogFile = $null }
        }
        $run = { Get-Doc (Invoke-BuildRange -branch 'wt-ab7-studio' -from octo-frontend-libraries -to octo-frontend-refinery-studio -excludeFrontend $false -skipUnchanged -Json) }

        @((& $run).data.repositories.status) | Should -Be @('built', 'built')
        @((& $run).data.repositories.status) | Should -Be @('skipped', 'skipped')

        # A library changes: the same run rebuilds the libraries and then Studio, whose own sources and packages did not change.
        Set-Content -Path (Join-Path $workspace 'index.ts') -Value 'export const a = 2;'
        $after = & $run
        ($after.data.repositories | Where-Object repo -eq 'octo-frontend-libraries').status | Should -Be 'built'
        $studio = $after.data.repositories | Where-Object repo -eq 'octo-frontend-refinery-studio'
        $studio.status | Should -Be 'built'
        $studio.reason | Should -Be 'librariesBuilt'
        @((& $run).data.repositories.status) | Should -Be @('skipped', 'skipped')
        @($script:built) | Should -Be @('octo-frontend-libraries', 'octo-frontend-refinery-studio', 'octo-frontend-libraries', 'octo-frontend-refinery-studio')
    }

    It 'a parallel run (-maxParallel) treats apps like the sequential run: alone, in this process, after the libraries, librariesBuilt included' {
        $lane = New-TestLane
        $environment = New-TestEnvironment $lane.Root 'ab7-apps' @('octo-frontend-libraries', 'my-app', 'other-app')
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/build.ps1') -Value '# builds the libraries'
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/index.ts') -Value 'export const a = 1;'
        foreach ($repo in 'octo-frontend-libraries', 'my-app', 'other-app') { Initialize-TestGitRepo (Join-Path $environment $repo) }
        $script:built = [System.Collections.Generic.List[string]]::new()
        $script:overlap = 0
        $script:inBuild = 0
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo {
            $script:inBuild++; $script:overlap = [Math]::Max($script:overlap, $script:inBuild)
            $script:built.Add($entry.Name)
            $script:inBuild--
            [pscustomobject]@{ Success = $true; LogFile = $null }
        }
        # No child process may be started for a build.ps1 repository.
        Mock -ModuleName Invoke-BuildRange Start-OctoRepoBuildJob { throw "a child process was started for $($entry.Name)" }
        # The dependency information Invoke-BuildEnvironment passes: no package dependencies between these repositories.
        $inputs = @{ 'octo-frontend-libraries' = @{ packages = @(); dependsOn = @() }; 'my-app' = @{ packages = @(); dependsOn = @() }; 'other-app' = @{ packages = @(); dependsOn = @() } }
        $run = { param([int]$maxParallel) Get-Doc (Invoke-BuildRange -branch 'wt-ab7-apps' -from octo-frontend-libraries -to other-app -excludeFrontend $false -skipUnchanged -repoInputs $inputs -maxParallel $maxParallel -Json) }
        $summary = { param($doc) @($doc.data.repositories | ForEach-Object { "$($_.repo):$($_.status):$($_.reason)" }) }

        $first = & $run 3
        $first.data.parallel | Should -BeTrue
        @($first.data.repositories.status) | Should -Be @('built', 'built', 'built')
        @($script:built) | Should -Be @('octo-frontend-libraries', 'my-app', 'other-app')     # the libraries first, the apps in manifest order
        $script:overlap | Should -Be 1
        @((& $run 3).data.repositories.status) | Should -Be @('skipped', 'skipped', 'skipped')

        # The libraries change: in the same run both unchanged apps are built again, because the libraries were built before them.
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/index.ts') -Value 'export const a = 2;'
        $script:built.Clear()
        $parallel = & $summary (& $run 3)
        $parallel | Should -Be @('octo-frontend-libraries:built:sourcesChanged', 'my-app:built:librariesBuilt', 'other-app:built:librariesBuilt')
        @($script:built) | Should -Be @('octo-frontend-libraries', 'my-app', 'other-app')

        # Exactly what the sequential run does with the same change.
        Set-Content -Path (Join-Path $environment 'octo-frontend-libraries/index.ts') -Value 'export const a = 3;'
        $script:built.Clear()
        $sequential = & $summary (& $run 1)
        $sequential | Should -Be $parallel
        @($script:built) | Should -Be @('octo-frontend-libraries', 'my-app', 'other-app')

        # The plan marks them as building alone.
        $plan = Get-Doc (Invoke-BuildRange -branch 'wt-ab7-apps' -from octo-frontend-libraries -to other-app -excludeFrontend $false -skipUnchanged -repoInputs $inputs -maxParallel 3 -WhatIf -Json)
        @($plan.data.repositories.exclusive | Select-Object -Unique) | Should -Be @($true)
        Should -Invoke -ModuleName Invoke-BuildRange Start-OctoRepoBuildJob -Times 0
    }
}


Describe 'Invoke-OctoTestRun for an app' {
    BeforeEach {
        $script:lane = New-TestLane
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Report = 'mixed.junit.xml'
        $script:ExitCode = 1
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest {
            $script:Calls.Add([pscustomobject]@{ Directory = $directory; Arguments = @($arguments); LogFile = $logFile })
            $output = @($arguments | Where-Object { $_ -like '--output-file=*' }) | Select-Object -First 1
            if ($script:Report) { Copy-Item -Path (Join-Path $script:Fixtures $script:Report) -Destination $output.Substring('--output-file='.Length) }
            return [int]$script:ExitCode
        }
        Mock -ModuleName OctoTests Invoke-OctoDotnetTest { throw 'dotnet test must not run for a frontend project' }
    }

    It 'runs ng test headless with a JUnit report in the app folder of a lane and reports the failed tests' {
        $events = Join-Path $TestDrive "events-$([Guid]::NewGuid().ToString('N')).jsonl"

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -EventsFile $events -Json)

        $doc.data.success | Should -BeFalse
        $doc.data.failedStep | Should -Be 'tests'
        $doc.data.failedProject | Should -Be 'web'
        $doc.data.repo | Should -Be 'my-app'
        $doc.data.repoPath | Should -Be $lane.AppRepo
        $doc.data.totals.total | Should -Be 4
        $doc.data.totals.failed | Should -Be 2
        $doc.data.lock.required | Should -BeFalse

        $script:Calls | Should -HaveCount 1
        $script:Calls[0].Directory | Should -Be $lane.App
        ($script:Calls[0].Arguments -join ' ') | Should -Match '^ng test --watch=false --reporters=junit --output-file=.+results\.junit\.xml --reporters=default$'

        $project = $doc.data.projects[0]
        $project.project | Should -Be 'web'
        $project.state | Should -Be 'failed'
        $project.noBuild | Should -BeFalse
        $project.buildReason | Should -BeLike 'frontend tests*'
        $project.docker | Should -BeFalse
        @($project.failedTests.name) | Should -Be @('src/app/orders/order.service.spec.ts :: OrderService > rejects an empty order', 'src/app/config/mail.spec.ts')
        $project.failedTests[0].stackFrame | Should -Be 'src/app/orders/order.service.spec.ts:42:18'
        $project.logFile | Should -BeLike '*ng-test.log'
        @($project.trx)[0] | Should -BeLike '*results.junit.xml'

        $lines = @(Get-Content $events | ForEach-Object { $_ | ConvertFrom-Json })
        @($lines.event) | Should -Be @('plan', 'testProjectStart', 'testProjectDone', 'done')
        $lines[2].failed | Should -Be 2
        $lines[2].logFile | Should -BeLike '*ng-test.log'
    }

    It 'passes -filter on and reruns only the spec files that failed' {
        $null = Invoke-OctoTestRun -branch branches/main -repo my-app -filter 'OrderService' -Json
        ($script:Calls[0].Arguments -join ' ') | Should -Match ' --filter OrderService$'

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -rerunFailed -Json)

        $doc.data.projects[0].rerunCount | Should -Be 2
        ($script:Calls[1].Arguments -join ' ') | Should -Match ' --include src/app/config/mail\.spec\.ts --include src/app/orders/order\.service\.spec\.ts$'

        # -WhatIf names the spec files a rerun would run, and runs nothing
        $plan = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -rerunFailed -WhatIf -Json)
        @($plan.data.projects[0].rerunFiles) | Should -Be @('src/app/config/mail.spec.ts', 'src/app/orders/order.service.spec.ts')
        $text = @(Invoke-OctoTestRun -branch branches/main -repo my-app -rerunFailed -WhatIf 6>&1 | ForEach-Object { "$_" }) -join "`n"
        $text | Should -Match 'npx ng test with --include for 2 spec file\(s\)'
        $text | Should -Match '--include src/app/config/mail\.spec\.ts'
        $text | Should -Not -Match 'dotnet test call'
        $script:Calls | Should -HaveCount 2
    }

    It 'runs the app of an environment from its worktree' {
        $environment = New-TestEnvironment $lane.Root 'ab3-app' @('my-app', 'octo-frontend-libraries')

        $doc = Get-Doc (Invoke-OctoTestRun -env ab3-app -repo my-app -Json)

        $doc.data.environment | Should -Be 'ab3-app'
        $doc.data.repoPath | Should -Be (Join-Path $environment 'my-app')
        $script:Calls[0].Directory | Should -Be (Join-Path $environment 'my-app/src/web')
    }

    It 'reports a run without a report as an error with the lines of the log' {
        $script:Report = $null
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest { Add-Content -LiteralPath $logFile -Value 'error TS2304: Cannot find name foo.'; return 1 }

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $doc.data.projects[0].state | Should -Be 'error'
        $doc.data.projects[0].errors | Should -Contain 'error TS2304: Cannot find name foo.'
    }

    It 'still refuses a lane folder that is no repository' {
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo notes -Json -ErrorAction SilentlyContinue)

        $doc.data.success | Should -BeFalse
        $doc.data.failedStep | Should -Be 'preflight'
        $doc.data.error | Should -BeLike '*notes*'
    }
}

Describe 'A workspace with several ng projects (AB#10972)' {
    # agent-incident: AB#10972 - one `ng test` call for a workspace of ten library projects reported only the last
    # project's JUnit file: every project wrote the same --output-file (b1195 hid 2 failed tests of octo-ui).
    BeforeEach {
        $script:lane = New-TestLane
        Set-Content -Path (Join-Path $lane.App 'angular.json') -Value @'
{
  "projects": {
    "@meshmakers/shared-ui": { "root": "projects/meshmakers/shared-ui", "architect": { "build": {}, "test": {} } },
    "@meshmakers/shared-ui-legacy": { "root": "projects/meshmakers/shared-ui-legacy", "architect": { "build": {} } },
    "@meshmakers/octo-ui": { "root": "projects/meshmakers/octo-ui", "architect": { "build": {}, "test": {} } },
    "@meshmakers/octo-meshboard": { "root": "projects/meshmakers/octo-meshboard", "targets": { "test": {} } }
  }
}
'@
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        $script:Reports = @{ '@meshmakers/shared-ui' = 'workspace-shared-ui.junit.xml'; '@meshmakers/octo-ui' = 'workspace-octo-ui-failed.junit.xml'; '@meshmakers/octo-meshboard' = 'workspace-octo-meshboard.junit.xml' }
        $script:ExitCodes = @{ '@meshmakers/octo-ui' = 1 }
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest {
            $name = if ($arguments.Count -gt 2 -and $arguments[2] -notlike '--*') { [string]$arguments[2] } else { $null }
            $script:Calls.Add([pscustomobject]@{ Project = $name; Arguments = @($arguments) })
            $output = (@($arguments | Where-Object { $_ -like '--output-file=*' }) | Select-Object -First 1).Substring('--output-file='.Length)
            if ($name -and $script:Reports[$name]) { Copy-Item -Path (Join-Path $script:Fixtures $script:Reports[$name]) -Destination $output }
            return [int]$script:ExitCodes[$name]
        }
        Mock -ModuleName OctoTests Invoke-OctoDotnetTest { throw 'dotnet test must not run for a frontend project' }
    }

    It 'calls ng test once per project with a test target, each with its own report, and sums every project' {
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        @($script:Calls.Project) | Should -Be @('@meshmakers/shared-ui', '@meshmakers/octo-ui', '@meshmakers/octo-meshboard')
        ($script:Calls[1].Arguments -join ' ') | Should -Match '^ng test @meshmakers/octo-ui --watch=false --reporters=junit --output-file=.+results\.meshmakers_octo-ui\.junit\.xml --reporters=default$'
        # The failure of octo-ui does not stop the projects after it, and the last (green) project does not hide it.
        $doc.data.totals.total | Should -Be 19
        $doc.data.totals.passed | Should -Be 15
        $doc.data.totals.failed | Should -Be 2
        $doc.data.totals.skipped | Should -Be 2
        $doc.data.success | Should -BeFalse
        $project = $doc.data.projects[0]
        $project.state | Should -Be 'failed'
        @($project.trx) | Should -HaveCount 3
        @($project.failedTests.name) | Should -Be @(
            'projects/meshmakers/octo-ui/entity-forms/src/core/entity-form-seed-labels.spec.ts :: entity form seed labels > translates the seeded attribute labels',
            'projects/meshmakers/octo-ui/entity-forms/src/core/entity-form-seed-labels.spec.ts :: entity form seed labels > translates the seeded group titles')
        @($project.ngProjects.project) | Should -Be @('@meshmakers/shared-ui', '@meshmakers/octo-ui', '@meshmakers/octo-meshboard')
        ($project.ngProjects | Where-Object project -eq '@meshmakers/octo-ui').failed | Should -Be 2
        $project.note | Should -Be '3 ng projects: @meshmakers/shared-ui 3 passed; @meshmakers/octo-ui 1 passed, 2 failed; @meshmakers/octo-meshboard 11 passed, 2 skipped'

        # last-result.json carries the counts and failed names of all projects (-rerunFailed reads it).
        $last = Get-Content (Join-Path $lane.Main 'logFiles/test-results/my-app/web/last-result.json') -Raw | ConvertFrom-Json
        $last.total | Should -Be 19
        @($last.failedTests) | Should -HaveCount 2
    }

    It 'reruns only the projects that hold a failed spec file' {
        $null = Invoke-OctoTestRun -branch branches/main -repo my-app -Json
        $script:Calls.Clear()

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -rerunFailed -Json)

        @($script:Calls.Project) | Should -Be @('@meshmakers/octo-ui')
        ($script:Calls[0].Arguments -join ' ') | Should -Match ' --include projects/meshmakers/octo-ui/entity-forms/src/core/entity-form-seed-labels\.spec\.ts$'
        $doc.data.projects[0].rerunCount | Should -Be 2
        @($doc.data.projects[0].ngProjects.project) | Should -Be @('@meshmakers/octo-ui')
    }

    It 'names a project that wrote no report, and the run is an error without failed tests' {
        $script:Reports.Remove('@meshmakers/octo-ui')
        $script:ExitCodes = @{ '@meshmakers/octo-ui' = 1 }

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $doc.data.projects[0].state | Should -Be 'error'
        $doc.data.projects[0].exitCode | Should -Be 1
        $doc.data.projects[0].note | Should -BeLike '*@meshmakers/octo-ui no report (exit 1)*'
        $doc.data.totals.passed | Should -Be 14
    }

    It 'lists one call per project in the plan' {
        $plan = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -WhatIf -Json)
        @($plan.data.projects[0].ngProjects) | Should -Be @('@meshmakers/shared-ui', '@meshmakers/octo-ui', '@meshmakers/octo-meshboard')
        $script:Calls | Should -HaveCount 0
    }

    It 'keeps the single call without a project name for a workspace with one test project' {
        Set-Content -Path (Join-Path $lane.App 'angular.json') -Value '{ "projects": { "web": { "root": "", "architect": { "test": {} } }, "lib": { "root": "projects/lib", "architect": { "build": {} } } } }'
        $script:Reports = @{}
        $script:ExitCodes = @{}
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest {
            $script:Calls.Add([pscustomobject]@{ Project = $null; Arguments = @($arguments) })
            $output = (@($arguments | Where-Object { $_ -like '--output-file=*' }) | Select-Object -First 1).Substring('--output-file='.Length)
            Copy-Item -Path (Join-Path $script:Fixtures 'workspace-shared-ui.junit.xml') -Destination $output
            return 0
        }

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $script:Calls | Should -HaveCount 1
        ($script:Calls[0].Arguments -join ' ') | Should -Match '^ng test --watch=false --reporters=junit --output-file=.+results\.junit\.xml --reporters=default$'
        $doc.data.projects[0].state | Should -Be 'passed'
        @($doc.data.projects[0].ngProjects) | Should -HaveCount 0
    }

    It 'gives a rerun spec file no project root holds to one call with every file, as before' {
        InModuleScope OctoTests -Parameters @{ app = $lane.App } {
            $calls = @(Get-OctoNgTestCalls -directory $app -rerun $true -rerunFiles @('projects/meshmakers/octo-ui/a.spec.ts', 'src/elsewhere.spec.ts'))
            $calls | Should -HaveCount 1
            $calls[0].Project | Should -BeNullOrEmpty
            @($calls[0].Files) | Should -Be @('projects/meshmakers/octo-ui/a.spec.ts', 'src/elsewhere.spec.ts')
            # The longest root holds the file: projects/meshmakers/shared-ui-x is not projects/meshmakers/shared-ui.
            (Get-OctoAngularTestTargets -directory $app).Name | Should -Be @('@meshmakers/shared-ui', '@meshmakers/octo-ui', '@meshmakers/octo-meshboard')
            @(Get-OctoNgTestCalls -directory $app -rerun $true -rerunFiles @('projects/meshmakers/shared-ui-x/a.spec.ts')) | ForEach-Object Project | Should -BeNullOrEmpty
        }
    }
}

Describe 'Check projects of an Angular workspace (AB#10969)' {
    BeforeEach {
        $script:lane = New-TestLane
        Set-Content -Path (Join-Path $lane.App 'package.json') -Value '{ "name": "web", "scripts": { "test": "ng test", "lint": "npm run i18n:check && ng lint", "i18n:check": "node scripts/i18n-check.mjs" } }'
        $script:CheckFixtures = Join-Path $PSScriptRoot 'fixtures/frontend-checks'
        $script:CheckCalls = [System.Collections.Generic.List[string]]::new()
        $script:CheckLogs = @{ 'lint' = 'lint-failed.txt'; 'i18n:check' = 'i18n-check-failed.txt' }
        $script:CheckExit = @{ 'lint' = 1; 'i18n:check' = 1 }
        $script:TestCalls = 0
        Mock -ModuleName OctoTests Invoke-OctoFrontendCheck {
            $script:CheckCalls.Add($script)
            $fixture = $script:CheckLogs[$script]
            if ($fixture -and (Test-Path -LiteralPath $fixture)) { $text = Get-Content -LiteralPath $fixture -Raw }
            elseif ($fixture) { $text = (Get-Content -LiteralPath (Join-Path $script:CheckFixtures $fixture) -Raw) -replace '\{workspace\}', $directory }
            else { $text = '' }
            Add-Content -LiteralPath $logFile -Value $text
            return [int]$script:CheckExit[$script]
        }
        Mock -ModuleName OctoTests Invoke-OctoFrontendTest {
            $script:TestCalls++
            $output = (@($arguments | Where-Object { $_ -like '--output-file=*' }) | Select-Object -First 1).Substring('--output-file='.Length)
            Copy-Item -Path (Join-Path $script:Fixtures 'workspace-shared-ui.junit.xml') -Destination $output
            return 0
        }
        Mock -ModuleName OctoTests Invoke-OctoDotnetTest { throw 'dotnet test must not run for a frontend project' }
    }

    It 'finds <workspace>.lint and <workspace>.i18n-check, also in a workspace without a test script' {
        $tools = New-TestApp $lane.AppRepo 'tools' -noTestScript
        Set-Content -Path (Join-Path $tools 'package.json') -Value '{ "name": "tools", "scripts": { "lint": "ng lint" } }'

        InModuleScope OctoTests -Parameters @{ repo = $lane.AppRepo } {
            $checks = @(Get-OctoFrontendCheckProjects -repositoryPath $repo)
            @($checks.Name) | Should -Be @('tools.lint', 'web.lint', 'web.i18n-check')
            ($checks | Where-Object Name -eq 'web.i18n-check').Script | Should -Be 'i18n:check'
            ($checks | Where-Object Name -eq 'web.lint').RelativePath | Should -Be 'src/web/package.json#lint'
            Test-OctoFrontendCheckProject $checks[0] | Should -BeTrue
            Test-OctoFrontendTestProject $checks[0] | Should -BeFalse
            # The package.json path still names the test project.
            (Resolve-OctoTestProject -name 'src/web/package.json' -projects (@(Get-OctoFrontendTestProjects -repositoryPath $repo) + $checks)).Name | Should -Be 'web'
        }
    }

    It 'runs the tests, the lint and the i18n check in a plain run and reports every finding like a build error' {
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $script:TestCalls | Should -Be 1
        @($script:CheckCalls) | Should -Be @('lint', 'i18n:check')
        $doc.data.success | Should -BeFalse
        $doc.data.failedProject | Should -Be 'web.lint'
        $doc.data.failedStep | Should -Be 'tests'
        $doc.data.totals.failed | Should -Be 4
        $doc.data.totals.passed | Should -Be 3

        $lint = $doc.data.projects | Where-Object project -eq 'web.lint'
        $lint.runner | Should -Be 'npm'
        $lint.state | Should -Be 'failed'
        $lint.noBuild | Should -BeTrue
        $lint.logFile | Should -BeLike '*npm-check.log'
        @($lint.failedTests.name) | Should -Be @(
            'src/app/tenants/data/files/files-page.component.ts:12:10 @typescript-eslint/no-unused-vars',
            'src/app/tenants/data/files/files-page.component.html:6:4 @meshmakers/i18n-text')
        $lint.failedTests[0].message | Should -Be "'unusedHelper' is defined but never used"
        $lint.failedTests[0].stackFrame | Should -Be 'src/app/tenants/data/files/files-page.component.ts:12:10'
        $lint.note | Should -Be 'npm run lint failed (exit 1) with 2 finding(s)'

        $i18n = $doc.data.projects | Where-Object project -eq 'web.i18n-check'
        $i18n.state | Should -Be 'failed'
        @($i18n.failedTests.name) | Should -Be @(
            'i18n-check :: missing: "files.uploadHint" (used in src/app/tenants/data/files/files-page.component.html) is in no en.json namespace file',
            'i18n-check :: ratchet: src/app/tenants has 412 hard-coded UI strings, baseline 410 — externalise new texts (<namespace>/en.json + de.json)')

        ($doc.data.projects | Where-Object project -eq 'web').state | Should -Be 'passed'
    }

    It 'counts a passing check as one passed test and names its warnings' {
        $script:CheckLogs = @{ 'lint' = 'lint-passed.txt'; 'i18n:check' = $null }
        $script:CheckExit = @{}

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $doc.data.success | Should -BeTrue
        $lint = $doc.data.projects | Where-Object project -eq 'web.lint'
        $lint.state | Should -Be 'passed'
        $lint.total | Should -Be 1
        $lint.passed | Should -Be 1
        @($lint.failedTests) | Should -HaveCount 0
        $lint.note | Should -Be 'npm run lint passed (1 warning(s))'
        ($doc.data.projects | Where-Object project -eq 'web.i18n-check').note | Should -Be 'npm run i18n:check passed'
    }

    It 'runs only the lint with -project lint' {
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -project lint -Json)

        @($doc.data.projects.project) | Should -Be @('web.lint')
        @($script:CheckCalls) | Should -Be @('lint')
        $script:TestCalls | Should -Be 0
    }

    It 'leaves the checks out of a run with a filter' {
        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -filter 'TreeView' -Json)

        $script:CheckCalls | Should -HaveCount 0
        $lint = $doc.data.projects | Where-Object project -eq 'web.lint'
        $lint.state | Should -Be 'skipped'
        $lint.note | Should -BeLike 'a check runs whole; -filter does not apply*'
        $doc.data.success | Should -BeTrue
    }

    It 'reports a failed check without a finding in a known format as an error with the lines of its log' {
        $odd = Join-Path $TestDrive "odd-$([Guid]::NewGuid().ToString('N')).log"
        Set-Content -Path $odd -Value "> web@0.0.0 check:dialog-actions`nError: check-dialog-actions: 1 dialog without actions in src/app/a.component.html"
        $script:CheckLogs = @{ 'lint' = $odd; 'i18n:check' = $null }
        $script:CheckExit = @{ 'lint' = 1 }

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $lint = $doc.data.projects | Where-Object project -eq 'web.lint'
        $lint.state | Should -Be 'error'
        $lint.errors | Should -Contain 'Error: check-dialog-actions: 1 dialog without actions in src/app/a.component.html'
        $lint.note | Should -BeLike '*no finding in a known format*'
        $doc.data.success | Should -BeFalse
    }

    It 'reads the i18n check of the libraries, which counts problem(s) instead of error(s)' {
        $script:CheckLogs = @{ 'lint' = 'lint-passed.txt'; 'i18n:check' = 'i18n-check-libraries-failed.txt' }
        $script:CheckExit = @{ 'i18n:check' = 1 }

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -Json)

        $doc.data.success | Should -BeFalse
        $i18n = $doc.data.projects | Where-Object project -eq 'web.i18n-check'
        $i18n.state | Should -Be 'failed'
        @($i18n.failedTests.name) | Should -Be @(
            'i18n-check :: octo-ui: "octo.ui.entityForm.seedLabel" is in en.json but not in de.json',
            'i18n-check :: shared-ui: "shared.ui.list.count" placeholders differ (en: count, de: -)')
        $i18n.note | Should -Be 'npm run i18n:check failed (exit 1) with 2 finding(s)'
    }

    It 'reruns a failed check and skips a passed one' {
        $script:CheckExit = @{ 'lint' = 1 }
        $script:CheckLogs = @{ 'lint' = 'lint-failed.txt'; 'i18n:check' = $null }
        $null = Invoke-OctoTestRun -branch branches/main -repo my-app -Json
        $script:CheckCalls.Clear()

        $doc = Get-Doc (Invoke-OctoTestRun -branch branches/main -repo my-app -rerunFailed -Json)

        @($script:CheckCalls) | Should -Be @('lint')
        ($doc.data.projects | Where-Object project -eq 'web.i18n-check').note | Should -Be 'the check passed in the last result'
    }
}

Describe 'Invoke-OctoFrontendCheck without npm (AB#10969)' {
    It 'fails a check closed when npm is not on PATH, whatever the last exit code was' {
        $workspace = Join-Path $TestDrive "ws-$([Guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path (Join-Path $workspace 'node_modules') -Force
        $emptyBin = Join-Path $TestDrive "bin-$([Guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $emptyBin -Force
        $log = Join-Path $TestDrive "check-$([Guid]::NewGuid().ToString('N')).log"
        $savedPath = $env:PATH
        try {
            $env:PATH = $emptyBin
            $global:LASTEXITCODE = 0
            $exit = InModuleScope OctoTests -Parameters @{ d = $workspace; l = $log } {
                Invoke-OctoFrontendCheck -directory $d -script 'lint' -logFile $l
            }
        }
        finally { $env:PATH = $savedPath }

        $exit | Should -Not -Be 0
        Get-Content -LiteralPath $log -Raw | Should -BeLike '*npm is not on PATH*'
    }
}
