#Requires -Modules Pester
<#
    Pester tests for the lookup of the published octo-ckc (AB#9580): the engine's target framework folder is not fixed
    (net10.0 in the base lane, net11.0 in a lane that already moved), so Resolve-OctoCkc takes the newest published build
    of the lane, then of its base lane. Folders in TestDrive, no real build.

    Run:  Invoke-Pester ./tests/CkcPublishedLocation.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoCkCatalogRefresh.psm1') -Force
    $script:Exe = if ($IsWindows) { 'octo-ckc.exe' } else { 'octo-ckc' }

    function script:New-Ckc([string]$Root, [string]$Tfm, [datetime]$When) {
        $dir = Join-Path $Root "octo-construction-kit-engine/bin/DebugL/$Tfm/publish"
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
        $file = Join-Path $dir $script:Exe
        Set-Content -LiteralPath $file -Value 'fake'
        (Get-Item -LiteralPath $file).LastWriteTimeUtc = $When
        return $file
    }
}

Describe 'Resolve-OctoCkc finds the published octo-ckc of any target framework' {
    BeforeEach {
        $script:Ws = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:Lane = Join-Path $script:Ws 'wt-lane'
        $script:Base = Join-Path $script:Ws 'main'
        New-Item -ItemType Directory -Force -Path (Join-Path $script:Lane '.octo') | Out-Null
        New-Item -ItemType Directory -Force -Path $script:Base | Out-Null
        Set-Content -LiteralPath (Join-Path $script:Lane '.octo/environment.json') -Value '{ "base": "main" }'
    }

    It 'keeps working on net10.0 (nothing changes before the engine moves)' {
        $ckc = New-Ckc $script:Lane 'net10.0' ([datetime]'2026-12-01')
        Resolve-OctoCkc -laneRootPath $script:Lane | Should -Be $ckc
    }
    It 'takes net11.0 of the lane when the engine moved' {
        New-Ckc $script:Lane 'net10.0' ([datetime]'2026-12-01') | Out-Null
        $ckc = New-Ckc $script:Lane 'net11.0' ([datetime]'2027-01-02')
        Resolve-OctoCkc -laneRootPath $script:Lane | Should -Be $ckc
    }
    It 'prefers the lane over its base lane' {
        New-Ckc $script:Base 'net10.0' ([datetime]'2027-01-05') | Out-Null
        $ckc = New-Ckc $script:Lane 'net11.0' ([datetime]'2027-01-02')
        Resolve-OctoCkc -laneRootPath $script:Lane | Should -Be $ckc
    }
    It 'falls back to the base lane when the lane has no engine build' {
        $ckc = New-Ckc $script:Base 'net11.0' ([datetime]'2027-01-02')
        Resolve-OctoCkc -laneRootPath $script:Lane | Should -Be $ckc
    }
}
