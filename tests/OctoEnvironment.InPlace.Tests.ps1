#Requires -Modules Pester
<#
    Pester tests for feature environments (OctoEnvironment.psm1): in-place worktrees - build, build order, restore sources and private feed credentials.

    Part of the OctoEnvironment tests, split over several files so they can run in parallel
    (tests/Invoke-ParallelPester.ps1). Setup and fixtures: tests/OctoEnvironment.TestHelpers.ps1 - everything runs in
    TestDrive, see OctoEnvironment.Tests.ps1.

    Run:  Invoke-Pester ./tests/OctoEnvironment.InPlace.Tests.ps1
#>

BeforeAll { . (Join-Path $PSScriptRoot 'OctoEnvironment.TestHelpers.ps1') }

AfterAll { Restore-OctoEnvironmentTestState }

Describe 'Invoke-BuildEnvironment with in-place worktrees' {
    BeforeEach {
        $script:ws = New-FakeLaneWorkspace 'inplace-env-p' {
            New-OctoEnvironment -env env-p -repos octo-construction-kit-engine -branchName 'feature/p' -Json
            $lane = Join-Path $global:rootPath 'wt-odysseus-kind-octo-sdk'
            Invoke-TestGit (Join-Path $global:rootPath 'branches/main/octo-sdk') worktree add -q -b 'feature/in-place-p' $lane
            Add-OctoEnvironmentRepo -env env-p -path $lane -inPlace -Json
        }
        $script:envPath = Join-Path $ws.Root 'wt-env-p'
        $script:inPlace = Join-Path $ws.Root 'wt-odysseus-kind-octo-sdk'
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        $script:killCalls = [System.Collections.Generic.List[object]]::new()
        $script:killSucceeds = $true
        Mock -ModuleName OctoEnvironment Invoke-KillDotnet {
            $script:killCalls.Add([pscustomobject]@{ Root = $branchRootPath; Additional = @($additionalRoots) })
            if ($script:killSucceeds) { Write-OctoJson -Command 'Invoke-KillDotnet' -Data ([ordered]@{ success = $true; exitCode = 0; killedCount = 1; processes = @([ordered]@{ pid = 9; name = 'dotnet'; reason = 'cwd' }) }) }
            else { Write-OctoJson -Command 'Invoke-KillDotnet' -Data ([ordered]@{ success = $false; exitCode = 1; error = 'access denied'; killedCount = 0; processes = @() }) }
        }
        $script:built = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo {
            $script:built.Add([pscustomobject]@{ Repo = $entry.Name; Path = $entry.Path; Properties = $msbuildProperties })
            [pscustomobject]@{ Success = $true; LogFile = $null }
        }
    }

    It 'builds the in-place worktree from its folder at its build-order position with the environment''s feed, cache and catalog' {
        $doc = Get-Doc (Invoke-BuildEnvironment -env env-p -Json)
        $doc.data.success | Should -BeTrue
        @($script:built.Repo) | Should -Be @('octo-construction-kit-engine', 'octo-sdk')
        $script:built[0].Path | Should -Be (Join-Path $envPath 'octo-construction-kit-engine')
        $script:built[0].Properties.Count | Should -Be 0
        $sdk = $script:built[1]
        $sdk.Path | Should -Be $inPlace
        $sdk.Properties.RestoreSources | Should -Be "$(Join-Path $envPath 'nuget');https://api.nuget.org/v3/index.json"
        $sdk.Properties.RestorePackagesPath | Should -Be (Join-Path $envPath '.nuget-packages')
        $sdk.Properties.OctoLocalCatalogRootPath | Should -Be (Join-Path $envPath '.octo/local-catalog')
        $doc.data.environment.inPlace.'octo-sdk' | Should -Be $inPlace
    }

    It 'keeps the own feeds of an in-place repository that declares RestoreSources (Telerik), with the environment feed instead of ../nuget' {
        Set-Content -Path (Join-Path $inPlace 'Directory.Build.props') -Value @'
<Project>
    <PropertyGroup>
        <RestoreSources Condition="'$(RestoreSources)'==''">https://api.nuget.org/v3/index.json;https://nuget.telerik.com/v3/index.json</RestoreSources>
        <RestoreSources Condition="'$(OctoNugetPrivateServer)'!=''">$(OctoNugetPrivateServer);https://nuget.telerik.com/v3/index.json</RestoreSources>
        <RestoreSources Condition="'$(Configuration)'=='DebugL'">$(OctoRepoRootPath)../nuget;$(RestoreSources)</RestoreSources>
    </PropertyGroup>
</Project>
'@
        Invoke-BuildEnvironment -env env-p -Json | Out-Null
        ($script:built | Where-Object Repo -eq 'octo-sdk').Properties.RestoreSources |
            Should -Be "$(Join-Path $envPath 'nuget');https://api.nuget.org/v3/index.json;https://nuget.telerik.com/v3/index.json"
    }

    It 'clears the kill scope of wt-<env> and every in-place worktree before the build; -skipKill and -DryRun do not' {
        $doc = Get-Doc (Invoke-BuildEnvironment -env env-p -Json)
        $script:killCalls.Count | Should -Be 1
        $script:killCalls[0].Root | Should -Be $envPath
        @($script:killCalls[0].Additional) | Should -Be @($inPlace)
        @($doc.data.killDotnet.roots) | Should -Be @($envPath, $inPlace)
        $doc.data.killDotnet.killedCount | Should -Be 1

        Invoke-BuildEnvironment -env env-p -skipKill -Json | Out-Null
        Invoke-BuildEnvironment -env env-p -DryRun -Json | Out-Null
        $script:killCalls.Count | Should -Be 1
    }

    It 'does not build when the kill scope cannot be cleared' {
        $script:killSucceeds = $false
        $doc = Get-Doc (Invoke-BuildEnvironment -env env-p -Json)
        $doc.data.success | Should -BeFalse
        $doc.data.error | Should -Match 'access denied'
        $script:built.Count | Should -Be 0
    }

    It 'fails when the in-place worktree is gone' {
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree remove --force $inPlace | Out-Null
        (Get-Doc (Invoke-BuildEnvironment -env env-p -Json)).data.error | Should -Match 'does not exist'
    }
}

Describe 'Get-OctoBuildOrder -additionalRepos' {
    BeforeEach { $script:ws = New-FakeWorkspace }

    It 'orders a repository from another folder like a lane folder of that name; a lane folder wins' {
        $lane = Join-Path $TestDrive 'lane-order'
        if (Test-Path $lane) { Remove-Item $lane -Recurse -Force }
        New-Item -ItemType Directory -Force -Path (Join-Path $lane 'octo-construction-kit-engine'), (Join-Path $lane 'octo-cli') | Out-Null
        $order = @(Get-OctoBuildOrder -branchRootPath $lane -additionalRepos @{ 'octo-sdk' = (Join-Path $ws.Main 'octo-sdk'); 'octo-cli' = (Join-Path $ws.Main 'octo-cli') })
        @($order.Name) | Should -Be @('octo-construction-kit-engine', 'octo-sdk', 'octo-cli')
        ($order | Where-Object Name -eq 'octo-sdk').Path | Should -Be (Join-Path $ws.Main 'octo-sdk')
        ($order | Where-Object Name -eq 'octo-cli').Path | Should -Be (Join-Path $lane 'octo-cli')
        { Get-OctoBuildOrder -branchRootPath $lane -additionalRepos @{ 'something' = $lane } } | Should -Throw '*not an mm-* or octo-*'
    }
}

Describe 'Get-OctoInPlaceRestoreSources' {
    It 'resolves the DebugL sources of a repository: own defaults kept, ../nuget replaced, macros dropped' {
        InModuleScope OctoEnvironment -Parameters @{ root = (Join-Path $TestDrive 'restore-sources') } {
            $feed = '/env/nuget'
            $repo = Join-Path $root 'plain'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed $feed | Should -Be "$feed;https://api.nuget.org/v3/index.json"

            $repo = Join-Path $root 'sdk-like'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            Set-Content -Path (Join-Path $repo 'Directory.Build.props') -Value '<Project><PropertyGroup><RestoreSources Condition="''$(OctoNugetPrivateServer)''!=''''">$(OctoNugetPrivateServer)</RestoreSources><RestoreSources Condition="''$(Configuration)''==''DebugL''">$(OctoRepoRootPath)../nuget;$(RestoreSources)</RestoreSources></PropertyGroup></Project>'
            Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed $feed | Should -Be "$feed;https://api.nuget.org/v3/index.json"

            $repo = Join-Path $root 'feed-last'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            Set-Content -Path (Join-Path $repo 'Directory.Build.props') -Value '<Project><PropertyGroup><RestoreSources Condition=" ''$(RestoreSources)'' == '''' ">https://a.example/v3/index.json</RestoreSources><RestoreSources Condition="''$(Configuration)''==''DebugL''">$(RestoreSources);$(OctoRepoRootPath)../nuget</RestoreSources></PropertyGroup></Project>'
            Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed $feed | Should -Be "https://a.example/v3/index.json;$feed"
        }
    }
}

Describe 'In-place RestoreSources with private feeds (macros from Octo.User.props)' {
    BeforeAll {
        $script:reportProps = @'
<Project>
    <PropertyGroup>
        <RestoreSources Condition="'$(RestoreSources)'==''">https://api.nuget.org/v3/index.json;https://nuget.telerik.com/v3/index.json</RestoreSources>
        <RestoreSources Condition="'$(OctoNugetPrivateServer)'!=''">$(OctoNugetPrivateServer);https://nuget.telerik.com/v3/index.json</RestoreSources>
        <RestoreSources Condition="'$(Configuration)'=='DebugL'">$(OctoRepoRootPath)../nuget;$(RestoreSources)</RestoreSources>
    </PropertyGroup>
</Project>
'@
        $script:privateFeed = 'https://builder:topsecret@nuget.example.invalid/v3/index.json'
    }

    It 'substitutes OctoNugetPrivateServer from the base lane''s Octo.User.props (the environment''s wins) and keeps it' {
        InModuleScope OctoEnvironment -Parameters @{ root = (Join-Path $TestDrive 'private-feed'); props = $reportProps; privateFeed = $privateFeed } {
            $repo = Join-Path $root 'octo-report-services'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            Set-Content -Path (Join-Path $repo 'Directory.Build.props') -Value $props
            $base = Join-Path $root 'base.props'
            Set-Content -Path $base -Value "<Project><PropertyGroup><OctoNugetPrivateServer>https://old.example.invalid/v3/index.json</OctoNugetPrivateServer></PropertyGroup></Project>"
            $envProps = Join-Path $root 'env.props'
            Set-Content -Path $envProps -Value "<Project><PropertyGroup><OctoNugetPrivateServer>$privateFeed</OctoNugetPrivateServer></PropertyGroup></Project>"

            Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed '/env/nuget' -userPropsPaths @($base, $envProps) |
                Should -Be "/env/nuget;$privateFeed;https://nuget.telerik.com/v3/index.json"
            # without a private server the default applies
            Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed '/env/nuget' -userPropsPaths @() |
                Should -Be '/env/nuget;https://api.nuget.org/v3/index.json;https://nuget.telerik.com/v3/index.json'
        }
    }

    It 'drops a source with an unresolvable macro with a warning that names the macro and shows no credentials' {
        InModuleScope OctoEnvironment -Parameters @{ root = (Join-Path $TestDrive 'unresolved') } {
            $repo = Join-Path $root 'octo-x'
            New-Item -ItemType Directory -Force -Path $repo | Out-Null
            Set-Content -Path (Join-Path $repo 'Directory.Build.props') -Value '<Project><PropertyGroup><RestoreSources Condition="''$(RestoreSources)''==''''">https://api.nuget.org/v3/index.json;https://u:topsecret@feed.example.invalid/$(FeedPath)</RestoreSources><RestoreSources Condition="''$(Configuration)''==''DebugL''">$(OctoRepoRootPath)../nuget;$(RestoreSources)</RestoreSources></PropertyGroup></Project>'
            $result = Get-OctoInPlaceRestoreSources -repositoryPath $repo -environmentFeed '/env/nuget' -WarningVariable warnings -WarningAction SilentlyContinue
            $result | Should -Be '/env/nuget;https://api.nuget.org/v3/index.json'
            "$warnings" | Should -Match '\$\(FeedPath\)'
            "$warnings" | Should -Not -Match 'topsecret'
        }
    }

    It 'Hide-OctoUrlCredentials masks user:password in URLs, also inside -p arguments' {
        Hide-OctoUrlCredentials 'https://builder:topsecret@nuget.example.invalid/v3/index.json' | Should -Be 'https://***@nuget.example.invalid/v3/index.json'
        Hide-OctoUrlCredentials '-p:RestoreSources=/env/nuget%3Bhttps://a:b@x.invalid/v3' | Should -Be '-p:RestoreSources=/env/nuget%3Bhttps://***@x.invalid/v3'
        Hide-OctoUrlCredentials 'https://api.nuget.org/v3/index.json' | Should -Be 'https://api.nuget.org/v3/index.json'
    }
}

Describe 'Invoke-BuildEnvironment keeps private feed credentials off the command line' {
    BeforeEach {
        $script:ws = New-FakeWorkspace
        New-OctoEnvironment -env env-c2 -repos octo-construction-kit-engine -branchName 'feature/c2' -Json | Out-Null
        $script:inPlace = Join-Path $ws.Root 'wt-lane-octo-sdk'
        Invoke-TestGit (Join-Path $ws.Main 'octo-sdk') worktree add -q -b 'reimar/AB#7_c' $inPlace | Out-Null
        Set-Content -Path (Join-Path $inPlace 'Directory.Build.props') -Value @'
<Project><PropertyGroup>
  <RestoreSources Condition="'$(RestoreSources)'==''">https://api.nuget.org/v3/index.json;https://nuget.telerik.com/v3/index.json</RestoreSources>
  <RestoreSources Condition="'$(OctoNugetPrivateServer)'!=''">$(OctoNugetPrivateServer);https://nuget.telerik.com/v3/index.json</RestoreSources>
  <RestoreSources Condition="'$(Configuration)'=='DebugL'">$(OctoRepoRootPath)../nuget;$(RestoreSources)</RestoreSources>
</PropertyGroup></Project>
'@
        Set-Content -Path (Join-Path $ws.Main 'Octo.User.props') -Value '<Project><PropertyGroup><OctoNugetPrivateServer>https://builder:top%40secret@nuget.example.invalid/v3/index.json</OctoNugetPrivateServer></PropertyGroup></Project>'
        # user-level NuGet.Config with the Telerik credentials (never the developer's real one)
        $script:userConfig = Join-Path $TestDrive 'user-NuGet.Config'
        Set-Content -Path $userConfig -Value '<configuration><packageSources><add key="Telerik Feed" value="https://nuget.telerik.com/v3/index.json" /></packageSources><packageSourceCredentials><Telerik_x0020_Feed><add key="Username" value="api-key" /><add key="ClearTextPassword" value="telerik-secret" /></Telerik_x0020_Feed></packageSourceCredentials></configuration>'
        Mock -ModuleName OctoEnvironment Get-OctoUserNuGetConfigFile { $script:userConfig }
        Add-OctoEnvironmentRepo -env env-c2 -path $inPlace -inPlace -Json | Out-Null
        Mock -ModuleName Invoke-BuildRange Get-OctoRunningRepoProcesses { @() }
        Mock -ModuleName OctoEnvironment Invoke-KillDotnet { Write-OctoJson -Command 'Invoke-KillDotnet' -Data ([ordered]@{ success = $true; exitCode = 0; killedCount = 0; processes = @() }) }
        $script:seen = $null
        $script:buildFails = $false
        $script:buildThrows = $false
        Mock -ModuleName Invoke-BuildRange Invoke-OctoBuildRangeRepo {
            if ($entry.Name -eq 'octo-sdk') {
                $config = [string]$msbuildProperties.RestoreConfigFile
                $script:seen = [pscustomobject]@{
                    Arguments     = (ConvertTo-OctoMsBuildPropertyArgs -properties $msbuildProperties) -join ' '
                    Sources       = $msbuildProperties.RestoreSources
                    Config        = $config
                    ConfigExisted = (Test-Path -LiteralPath $config)
                    ConfigText    = if (Test-Path -LiteralPath $config) { Get-Content -LiteralPath $config -Raw } else { '' }
                    Mode          = if (-not $IsWindows -and (Test-Path -LiteralPath $config)) { [IO.File]::GetUnixFileMode($config) } else { $null }
                    FolderMode    = if (-not $IsWindows -and (Test-Path -LiteralPath $config)) { [IO.File]::GetUnixFileMode((Split-Path -Parent $config)) } else { $null }
                }
                if ($script:buildThrows) { throw 'build crashed' }
                return [pscustomobject]@{ Success = -not $script:buildFails; LogFile = $null }
            }
            [pscustomobject]@{ Success = $true; LogFile = $null }
        }
    }

    It 'passes the sources without credentials and the credentials in an owner-only RestoreConfigFile that is gone afterwards' {
        $json = (Invoke-BuildEnvironment -env env-c2 -Json) -join "`n"
        $feed = Join-Path $ws.Root 'wt-env-c2/nuget'
        $seen.Sources | Should -Be "$feed;https://nuget.example.invalid/v3/index.json;https://nuget.telerik.com/v3/index.json"
        $seen.Arguments | Should -Not -Match 'secret'
        $seen.Arguments | Should -Match '-p:RestoreConfigFile='
        $seen.ConfigExisted | Should -BeTrue
        [xml]$config = $seen.ConfigText
        @($config.configuration.packageSources.add.value) | Should -Be @($feed, 'https://nuget.example.invalid/v3/index.json', 'https://nuget.telerik.com/v3/index.json')
        $config.configuration.packageSourceCredentials.'octo-source-2'.add[0].value | Should -Be 'builder'
        $config.configuration.packageSourceCredentials.'octo-source-2'.add[1].value | Should -Be 'top@secret'
        $config.configuration.packageSourceCredentials.'octo-source-3'.add[1].value | Should -Be 'telerik-secret'   # carried over from the user-level config
        if (-not $IsWindows) {
            $seen.Mode | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite')
            $seen.FolderMode | Should -Be ([IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
        Test-Path -LiteralPath $seen.Config | Should -BeFalse
        Test-Path -LiteralPath (Split-Path -Parent $seen.Config) | Should -BeFalse
        $json | Should -Not -Match 'secret'
    }

    It 'removes the credentials file after a failing and after a throwing build' {
        $script:buildFails = $true
        (Get-Doc (Invoke-BuildEnvironment -env env-c2 -Json)).data.success | Should -BeFalse
        $seen.ConfigExisted | Should -BeTrue
        Test-Path -LiteralPath $seen.Config | Should -BeFalse

        $script:buildFails = $false
        $script:buildThrows = $true
        { Invoke-BuildEnvironment -env env-c2 -Json } | Should -Throw
        $seen.ConfigExisted | Should -BeTrue
        Test-Path -LiteralPath $seen.Config | Should -BeFalse
    }

    It '-DryRun creates no credentials file and prints no credential' {
        $text = (Invoke-BuildEnvironment -env env-c2 -DryRun -Json) -join "`n"
        $text | Should -Not -Match 'secret'
        $text | Should -Match 'generated at build time'
        (Invoke-BuildEnvironment -env env-c2 -DryRun *>&1 | Out-String) | Should -Not -Match 'secret'
    }

    It 'Split-OctoSourceCredentials unescapes credentials and keeps the order' {
        InModuleScope OctoEnvironment {
            $split = Split-OctoSourceCredentials -restoreSources '/feed;https://u%3Ax:p%40ss@a.invalid/v3;https://b.invalid/v3'
            @($split.Sources) | Should -Be @('/feed', 'https://a.invalid/v3', 'https://b.invalid/v3')
            $split.Credentials['https://a.invalid/v3'].User | Should -Be 'u:x'
            $split.Credentials['https://a.invalid/v3'].Password | Should -Be 'p@ss'
        }
    }
}
