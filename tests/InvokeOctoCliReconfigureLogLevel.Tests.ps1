#Requires -Modules Pester
<#
    Pester tests for Invoke-OctoCliReconfigureLogLevel.
    octo-cli is mocked; no log level of a running service is changed.

    Run:  Invoke-Pester ./tests/InvokeOctoCliReconfigureLogLevel.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    Import-Module (Join-Path $modules 'OctoJsonOutput.psm1') -Force
    function global:octo-cli { $global:LASTEXITCODE = 0 }
    Import-Module (Join-Path $modules 'Invoke-OctoCliReconfigureLogLevel.psm1') -Force

    $script:Services = @('Identity', 'AssetRepository', 'Bot', 'CommunicationController', 'PlatformServices')

    function script:Install-CliMock {
        $script:Cli = [System.Collections.Generic.List[object]]::new()
        Mock -ModuleName Invoke-OctoCliReconfigureLogLevel octo-cli {
            $script:Cli.Add(@($args))
            $global:LASTEXITCODE = 0
        }
    }

    function script:Get-Arg {
        param([object[]]$Call, [string]$Name)
        $Call[[array]::IndexOf($Call, $Name) + 1]
    }
}

AfterAll {
    Remove-Item function:global:octo-cli -ErrorAction SilentlyContinue
}

Describe 'AC1/AC2: every octo-cli call passes the given -loggerName' {
    It 'passes the given logger name to all five services, with the levels (<Mode>)' -ForEach @(
        @{ Mode = 'plain'; Json = $false }
        @{ Mode = 'Json'; Json = $true }
    ) {
        Install-CliMock
        Invoke-OctoCliReconfigureLogLevel -loggerName 'Microsoft.EntityFrameworkCore' -minLogLevel Debug -maxLogLevel Fatal -Json:$Json 6>$null | Out-Null

        $script:Cli.Count | Should -Be 5
        @($script:Cli | ForEach-Object { Get-Arg $_ '-n' }) | Should -Be $script:Services
        foreach ($call in $script:Cli) {
            Get-Arg $call '-c' | Should -Be 'ReconfigureLogLevel'
            Get-Arg $call '-loggerName' | Should -BeExactly 'Microsoft.EntityFrameworkCore'
            Get-Arg $call '-minL' | Should -Be 'Debug'
            Get-Arg $call '-maxL' | Should -Be 'Fatal'
        }
    }
}

Describe 'AC1/AC3: -loggerName is optional and defaults to "*"' {
    It 'is not mandatory' {
        $param = (Get-Command Invoke-OctoCliReconfigureLogLevel).Parameters['loggerName']
        $param.Attributes.Where({ $_ -is [System.Management.Automation.ParameterAttribute] }).Mandatory | Should -Not -Contain $true
    }

    It 'passes "*" to all five services when -loggerName is left out (<Mode>)' -ForEach @(
        @{ Mode = 'plain'; Json = $false }
        @{ Mode = 'Json'; Json = $true }
    ) {
        Install-CliMock
        Invoke-OctoCliReconfigureLogLevel -minLogLevel Information -maxLogLevel Fatal -Json:$Json 6>$null | Out-Null

        $script:Cli.Count | Should -Be 5
        foreach ($call in $script:Cli) {
            Get-Arg $call '-loggerName' | Should -BeExactly '*'
        }
    }
}

Describe '-Json result' {
    It 'reports success when every call succeeds' {
        Install-CliMock
        $doc = Invoke-OctoCliReconfigureLogLevel -loggerName 'X' -minLogLevel Debug -maxLogLevel Fatal -Json | ConvertFrom-Json
        $doc.command | Should -Be 'Invoke-OctoCliReconfigureLogLevel'
        $doc.data.success | Should -BeTrue
    }
}
