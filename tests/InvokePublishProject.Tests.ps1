#Requires -Modules Pester
<#
    Pester tests for AB#11439: Invoke-Publish -project / -outputPath / -logFile, which octo-devstack's lane_publish uses.

    A fake lane in TestDrive holds one repository with a project; dotnet is mocked and writes a fake binary into the
    output folder it is given. No dotnet process is started; the real lanes, NuGet folders and ~/.nuget/packages are never
    read or written.

    Run:  Invoke-Pester ./tests/InvokePublishProject.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    Import-Module (Join-Path $modules 'OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $modules 'Get-OctoLaneBuildSettings.psm1') -Force
    Import-Module (Join-Path $modules 'Invoke-Publish.psm1') -Force

    $lane = Join-Path $TestDrive 'wt-ab11439-publish'
    New-Item -ItemType Directory -Force -Path (Join-Path $lane 'nuget'), (Join-Path $lane 'octo-cli/src/Tool') | Out-Null
    Set-Content -Path (Join-Path $lane 'Octo.User.props') -NoNewline `
        -Value '<Project><PropertyGroup><RestorePackagesPath>$(MSBuildThisFileDirectory).nuget-packages</RestorePackagesPath></PropertyGroup></Project>'
    Set-Content -Path (Join-Path $lane 'octo-cli/src/Tool/Tool.csproj') -Value '<Project Sdk="Microsoft.NET.Sdk" />'
    Set-Content -Path (Join-Path $lane 'octo-cli/README.md') -Value 'not a project'
    $script:Lane = [IO.Path]::TrimEndingDirectorySeparator((Resolve-Path -LiteralPath $lane).ProviderPath)
    $script:Repo = Join-Path $Lane 'octo-cli'
    $script:Output = Join-Path $Lane 'publish/octo-cli/Tool/osx-arm64'
    $script:Log = Join-Path $Lane 'publish/octo-cli/Tool/osx-arm64.log'
}

Describe 'Invoke-Publish -project -outputPath (AB#11439)' {
    BeforeEach {
        $script:dotnetCalls = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName Invoke-Publish dotnet {
            $script:dotnetCalls.Add(@($args))
            $o = [array]::IndexOf($args, '-o')
            if ($args[0] -eq 'publish' -and $o -ge 0) {
                Set-Content -Path (Join-Path $args[$o + 1] 'octo-cli') -Value 'binary' -NoNewline
            }
            $global:LASTEXITCODE = 0
        }
        if (Test-Path -LiteralPath $Output) { Remove-Item -LiteralPath $Output -Recurse -Force }
    }

    It 'publishes the project into the output folder and lists its files with size and SHA-256' {
        $json = Invoke-Publish -repositoryPath $Repo -project 'src/Tool/Tool.csproj' -configuration DebugL -laneIsolation On `
            -publishParameters @('-r', 'osx-arm64') -outputPath $Output -logFile $Log -Json | ConvertFrom-Json

        $json.data.success | Should -BeTrue
        $json.data.outputPath | Should -Be $Output
        $json.data.project | Should -Be (Join-Path $Repo 'src/Tool/Tool.csproj')
        $json.data.logFile | Should -Be $Log
        $json.data.files.Count | Should -Be 1
        $json.data.files[0].name | Should -Be 'octo-cli'
        $json.data.files[0].size | Should -Be 6
        $json.data.files[0].sha256 | Should -Be (Get-FileHash -LiteralPath (Join-Path $Output 'octo-cli') -Algorithm SHA256).Hash.ToLowerInvariant()

        $publish = $dotnetCalls | Where-Object { $_[0] -eq 'publish' }
        $publish[1] | Should -Be (Join-Path $Repo 'src/Tool/Tool.csproj')
        ($publish -join ' ') | Should -Match ([regex]::Escape("-o $Output"))
        ($dotnetCalls | Where-Object { $_[0] -eq 'restore' })[1] | Should -Be (Join-Path $Repo 'src/Tool/Tool.csproj')
        Test-Path -LiteralPath $Log | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $Repo 'Invoke-Build.log') | Should -BeFalse
    }

    It 'refuses a project outside the repository before dotnet' {
        $json = Invoke-Publish -repositoryPath $Repo -project '../octo-other/x.csproj' -configuration DebugL -outputPath $Output -Json 2>$null | ConvertFrom-Json
        $json.data.success | Should -BeFalse
        $json.data.error | Should -Match 'outside the repository'
        Should -Invoke -ModuleName Invoke-Publish dotnet -Times 0
    }

    It 'refuses an absolute project path and a file that is no project' {
        (Invoke-Publish -repositoryPath $Repo -project (Join-Path $Repo 'src/Tool/Tool.csproj') -Json 2>$null | ConvertFrom-Json).data.error | Should -Match 'relative'
        (Invoke-Publish -repositoryPath $Repo -project 'README.md' -Json 2>$null | ConvertFrom-Json).data.error | Should -Match 'no project file'
        Should -Invoke -ModuleName Invoke-Publish dotnet -Times 0
    }

    It 'refuses an output folder inside the repository before dotnet' {
        $json = Invoke-Publish -repositoryPath $Repo -project 'src/Tool/Tool.csproj' -outputPath (Join-Path $Repo 'out') -Json 2>$null | ConvertFrom-Json
        $json.data.success | Should -BeFalse
        $json.data.error | Should -Match 'inside the repository'
        Should -Invoke -ModuleName Invoke-Publish dotnet -Times 0
    }

    It 'lists no files of a failed publish' {
        Mock -ModuleName Invoke-Publish dotnet { $global:LASTEXITCODE = 1 }
        $json = Invoke-Publish -repositoryPath $Repo -project 'src/Tool/Tool.csproj' -outputPath $Output -logFile $Log -Json | ConvertFrom-Json
        $json.data.success | Should -BeFalse
        @($json.data.files).Count | Should -Be 0
    }
}
