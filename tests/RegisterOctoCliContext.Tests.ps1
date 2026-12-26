#Requires -Modules Pester
<#
    Pester tests for Register-OctoCliContext, single and multi-tenant (AB#6840).
    octo-cli and the installations config are mocked; nothing is registered for real.

    Run:  Invoke-Pester ./tests/RegisterOctoCliContext.Tests.ps1
#>

BeforeAll {
    $modules = Join-Path $PSScriptRoot '../modules'
    Import-Module (Join-Path $modules 'OctoJsonOutput.psm1') -Force
    # Stubs the module under test resolves through the global scope.
    function global:octo-cli { $global:LASTEXITCODE = 0 }
    function global:Get-OctoInstallation {
        param($Name)
        [pscustomobject]@{ services = [pscustomobject]@{
                assets = 'https://assets{0}.example.test/'; identity = 'https://id{0}.example.test/'
                bots = 'https://bots{0}.example.test/'; communication = 'https://comm{0}.example.test/'
                reporting = 'https://rep{0}.example.test/'; ai = 'https://ai{0}.example.test/'; mcp = 'https://mcp{0}.example.test/' } }
    }
    Import-Module (Join-Path $modules 'Register-OctoCliContext.psm1') -Force

    function script:Install-CliMock {
        param([scriptblock]$Behavior = { $global:LASTEXITCODE = 0 })
        $script:Cli = [System.Collections.Generic.List[object]]::new()
        $script:Behavior = $Behavior
        Mock -ModuleName Register-OctoCliContext octo-cli {
            $script:Cli.Add(@($args))
            & $script:Behavior @($args)
        }
    }
}

AfterAll {
    Remove-Item function:global:octo-cli, function:global:Get-OctoInstallation -ErrorAction SilentlyContinue
}

Describe 'single tenant (unchanged behaviour)' {
    It 'adds the context, switches to it and logs in' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId meshtest 6>$null | Out-Null
        $script:Cli.Count | Should -Be 3
        $script:Cli[0] | Should -Be '-c', 'AddContext', '-n', 'inst_meshtest', '-asu', 'https://assets.example.test/', '-isu', 'https://id.example.test/', '-bsu', 'https://bots.example.test/', '-csu', 'https://comm.example.test/', '-tid', 'meshtest'
        $script:Cli[1] | Should -Be '-c', 'UseContext', '-n', 'inst_meshtest'
        $script:Cli[2] | Should -Be '--context', 'inst_meshtest', '-c', 'Login', '-i'
    }
    It '-NoSwitch -NoLogin only adds the context' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId meshtest -NoSwitch -NoLogin 6>$null | Out-Null
        $script:Cli.Count | Should -Be 1
    }
    It '-UriSuffix is part of the context name and the URIs' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId t -UriSuffix pr1 -NoSwitch -NoLogin 6>$null | Out-Null
        $script:Cli[0] | Should -Contain 'inst_pr1_t'
        $script:Cli[0] | Should -Contain 'https://assets-pr1.example.test/'
    }
    It '-IncludeAi and -IncludeMcp add the AI and MCP URIs' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId t -IncludeAi -IncludeMcp -NoSwitch -NoLogin 6>$null | Out-Null
        $add = $script:Cli[0]
        $add[[array]::IndexOf($add, '-aisu') + 1] | Should -Be 'https://ai.example.test/'
        $add[[array]::IndexOf($add, '-msu') + 1] | Should -Be 'https://mcp.example.test/'
    }
    It 'without -IncludeMcp the context gets no MCP URI' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId t -IncludeAi -NoSwitch -NoLogin 6>$null | Out-Null
        $script:Cli[0] | Should -Not -Contain '-msu'
    }
    It 'throws when AddContext fails' {
        Install-CliMock { $global:LASTEXITCODE = 3 }
        { Register-OctoCliContext -Installation inst -TenantId t -NoLogin 6>$null | Out-Null } | Should -Throw '*AddContext failed*'
    }
    It '-Json keeps the single action result' {
        Install-CliMock
        $doc = Register-OctoCliContext -Installation inst -TenantId t -NoLogin -Json | ConvertFrom-Json
        $doc.command | Should -Be 'Register-OctoCliContext'
        $doc.data.success | Should -BeTrue
        $doc.data.PSObject.Properties.Name | Should -Not -Contain 'contexts'
    }
}

Describe 'several tenants in one call' {
    It 'registers one context per tenant and never switches the active context' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId a, b, c -NoLogin 6>$null | Out-Null
        $adds = @($script:Cli | Where-Object { $_ -contains 'AddContext' })
        $adds.Count | Should -Be 3
        ($adds | ForEach-Object { $_[3] }) | Should -Be 'inst_a', 'inst_b', 'inst_c'
        ($script:Cli | ForEach-Object { $_ }) | Should -Not -Contain 'UseContext'
    }
    It 'logs into each new context by name, not into whichever context is active' {
        Install-CliMock
        Register-OctoCliContext -Installation inst -TenantId a, b 6>$null | Out-Null
        $logins = @($script:Cli | Where-Object { $_ -contains 'Login' })
        $logins.Count | Should -Be 2
        $logins[0] | Should -Be '--context', 'inst_a', '-c', 'Login', '-i'
        $logins[1] | Should -Be '--context', 'inst_b', '-c', 'Login', '-i'
    }
    It 'removes duplicates and keeps going after a failing tenant, then reports it' {
        Install-CliMock { if ($args[0] -contains 'inst_b') { $global:LASTEXITCODE = 2 } else { $global:LASTEXITCODE = 0 } }
        { Register-OctoCliContext -Installation inst -TenantId a, b, c, a -NoLogin 6>$null | Out-Null } | Should -Throw '*1 of 3 tenants*b:*'
        @($script:Cli | Where-Object { $_ -contains 'AddContext' }).Count | Should -Be 3
    }
    It '-Json lists every tenant with its result' {
        Install-CliMock { if ($args[0] -contains 'inst_b') { $global:LASTEXITCODE = 2 } else { $global:LASTEXITCODE = 0 } }
        $doc = Register-OctoCliContext -Installation inst -TenantId a, b, c -NoLogin -Json | ConvertFrom-Json
        $doc.data.success | Should -BeFalse
        $doc.data.contexts.context | Should -Be 'inst_a', 'inst_b', 'inst_c'
        $doc.data.contexts.success | Should -Be $true, $false, $true
    }
}

Describe '-Json names why octo-cli failed (AB#11764)' {
    BeforeAll {
        # What the .NET host prints when the apphost finds no runtime it can use (exit 150), on stderr.
        $script:HostMissing = {
            Write-Output 'Octo Mesh Management Tool, Version 999.0.0.0'
            Write-Error 'You must install or update .NET to run this application.' -ErrorAction Continue 2>&1
            Write-Output "Framework: 'Microsoft.NETCore.App', version '10.0.0' (arm64)"
            $global:LASTEXITCODE = 150
        }
    }
    It 'a single tenant carries octo-cli''s error line and exit code in data.error' {
        Install-CliMock $script:HostMissing
        $doc = Register-OctoCliContext -Installation inst -TenantId t -NoSwitch -NoLogin -Json | ConvertFrom-Json
        $doc.data.success | Should -BeFalse
        $doc.data.exitCode | Should -Be 150
        $doc.data.error | Should -Be 'octo-cli AddContext failed (exit 150): You must install or update .NET to run this application.'
    }
    It 'several tenants: every failed context has its error and data.error names the first' {
        Install-CliMock { if ($args[0] -contains 'inst_b') { Write-Output 'Error: context file is locked'; $global:LASTEXITCODE = 4 } else { $global:LASTEXITCODE = 0 } }
        $doc = Register-OctoCliContext -Installation inst -TenantId a, b -NoLogin -Json | ConvertFrom-Json
        $doc.data.error | Should -Be 'b: octo-cli AddContext failed (exit 4): Error: context file is locked'
        $doc.data.exitCode | Should -Be 4
        ($doc.data.contexts | Where-Object context -EQ 'inst_b').error | Should -Be 'octo-cli AddContext failed (exit 4): Error: context file is locked'
        ($doc.data.contexts | Where-Object context -EQ 'inst_a').PSObject.Properties.Name | Should -Not -Contain 'error'
    }
    It 'a failed UseContext names its step' {
        Install-CliMock { if ($args[0] -contains 'UseContext') { Write-Output 'Context not found'; $global:LASTEXITCODE = 5 } else { $global:LASTEXITCODE = 0 } }
        $doc = Register-OctoCliContext -Installation inst -TenantId t -NoLogin -Json | ConvertFrom-Json
        $doc.data.error | Should -Be 'octo-cli UseContext failed (exit 5): Context not found'
    }
    It 'without an error-like line the last output line is shown, cut to 300 characters' {
        $text = InModuleScope Register-OctoCliContext { Get-OctoCliFailureText -Step AddContext -ExitCode 1 -Output @('banner', ('x' * 400)) }
        $text | Should -BeLike 'octo-cli AddContext failed (exit 1): xxx*...'
        ($text -replace '^octo-cli AddContext failed \(exit 1\): ').Length | Should -Be 300
        InModuleScope Register-OctoCliContext { Get-OctoCliFailureText -Step AddContext -ExitCode 1 -Output @() } | Should -Be 'octo-cli AddContext failed (exit 1)'
    }
}
