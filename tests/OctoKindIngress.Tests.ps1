#Requires -Modules Pester
<#
    Pester tests for the ingress controller choice of the local kind cluster: nginx stays the default,
    traefik installs Traefik instead (same host ports, so the other release is removed first) and deploys the operator
    with ingress class 'traefik'. No helm, kubectl or kind runs: helm is mocked.

    Run:  Invoke-Pester ./tests/OctoKindIngress.Tests.ps1
#>

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../modules/OctoJsonOutput.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Install-OctoKubernetes.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../modules/Deploy-OctoOperator.psm1') -Force
    $script:K8sDir = (Resolve-Path (Join-Path $PSScriptRoot '../kubernetes')).Path
}

AfterAll {
    Remove-Variable -Name KindIngressHelmCalls -Scope Global -ErrorAction SilentlyContinue
    Remove-Variable -Name KindIngressUpgradeExit -Scope Global -ErrorAction SilentlyContinue
}

Describe 'Install-OctoKubernetes -IngressController' {
    It 'defaults to nginx and accepts only nginx or traefik' {
        $p = (Get-Command Install-OctoKubernetes).Parameters['IngressController']
        $p | Should -Not -BeNullOrEmpty
        $p.Attributes.Where({ $_ -is [System.Management.Automation.ValidateSetAttribute] }).ValidValues |
            Should -Be @('nginx', 'traefik')
        $ast = (Get-Command Install-OctoKubernetes).ScriptBlock.Ast
        $param = $ast.Body.ParamBlock.Parameters.Where({ $_.Name.VariablePath.UserPath -eq 'IngressController' })
        $param.DefaultValue.Value | Should -Be 'nginx'
    }

    It 'passes the controller on to Deploy-OctoOperator' {
        $text = (Get-Command Install-OctoKubernetes).ScriptBlock.ToString()
        ([regex]::Matches($text, 'Deploy-OctoOperator [^\r\n]*-IngressController \$IngressController')).Count | Should -Be 2
    }

    It 'rejects an unknown controller' {
        { Install-OctoKubernetes -IngressController haproxy } | Should -Throw
    }
}

Describe 'Get-OctoKindIngressPlan' {
    It 'keeps ingress-nginx 4.15.1 with class nginx as the default plan' {
        $plan = InModuleScope Install-OctoKubernetes { Get-OctoKindIngressPlan -IngressController nginx }
        $plan.Release | Should -Be 'ingress-nginx'
        $plan.Namespace | Should -Be 'ingress-nginx'
        $plan.Chart | Should -Be 'ingress-nginx/ingress-nginx'
        $plan.Version | Should -Be '4.15.1'
        $plan.ValuesFile | Should -Be 'ingress-nginx-values.yaml'
        $plan.ClassName | Should -Be 'nginx'
        $plan.OtherRelease | Should -Be 'traefik'
        $plan.OtherNamespace | Should -Be 'traefik'
    }

    It 'pins the Traefik chart and removes ingress-nginx for traefik' {
        $plan = InModuleScope Install-OctoKubernetes { Get-OctoKindIngressPlan -IngressController traefik }
        $plan.Release | Should -Be 'traefik'
        $plan.Chart | Should -Be 'traefik/traefik'
        $plan.RepoUrl | Should -Be 'https://traefik.github.io/charts'
        $plan.Version | Should -Match '^\d+\.\d+\.\d+$'
        $plan.ValuesFile | Should -Be 'traefik-values.yaml'
        $plan.ClassName | Should -Be 'traefik'
        $plan.OtherRelease | Should -Be 'ingress-nginx'
        $plan.OtherNamespace | Should -Be 'ingress-nginx'
    }

    It 'names a values file that exists for <_>' -ForEach @('nginx', 'traefik') {
        $plan = InModuleScope Install-OctoKubernetes -Parameters @{ c = $_ } { param($c) Get-OctoKindIngressPlan -IngressController $c }
        Test-Path (Join-Path $script:K8sDir $plan.ValuesFile) | Should -BeTrue
    }
}

Describe 'kubernetes/traefik-values.yaml' {
    BeforeAll {
        $script:Traefik = Get-Content (Join-Path $script:K8sDir 'traefik-values.yaml') -Raw
        $script:Kind = Get-Content (Join-Path $script:K8sDir 'kind-cluster.yaml') -Raw
    }

    It 'uses the NodePorts kind maps to host 80 and 443' {
        $script:Kind | Should -Match 'containerPort:\s*30080,\s*hostPort:\s*80\b'
        $script:Kind | Should -Match 'containerPort:\s*30443,\s*hostPort:\s*443\b'
        $script:Traefik | Should -Match '(?ms)^  web:\s*\n\s+nodePort:\s*30080'
        $script:Traefik | Should -Match '(?ms)^  websecure:\s*\n\s+nodePort:\s*30443'
    }

    It 'serves the IngressClass traefik and the CRD and Ingress providers' {
        $script:Traefik | Should -Match '(?ms)^ingressClass:.*?name:\s*traefik'
        $script:Traefik | Should -Match '(?ms)kubernetesCRD:\s*\n\s+enabled:\s*true'
        $script:Traefik | Should -Match '(?ms)kubernetesIngress:\s*\n\s+enabled:\s*true'
    }

    # AB#10485: the HTTP activator under Traefik runs on the Ingress class octo-ondemand of the ingress-nginx provider.
    It 'serves only the Ingress class octo-ondemand through the ingress-nginx provider' {
        $script:Traefik | Should -Match '(?ms)^  kubernetesIngressNGINX:\s*\n\s+enabled:\s*true'
        $script:Traefik | Should -Match '(?m)^    ingressClass:\s*octo-ondemand\s*$'
        $script:Traefik | Should -Match '(?m)^    controllerClass:\s*meshmakers\.io/octo-ondemand\s*$'
        $script:Traefik | Should -Match '(?m)^    ingressClassByName:\s*true\s*$'
        $script:Traefik | Should -Match '(?m)^    watchIngressWithoutClass:\s*false\s*$'
        $script:Traefik | Should -Match '(?m)^    proxyRequestBuffering:\s*true\s*$'
        $script:Traefik | Should -Match '(?m)^    disableSvcExternalName:\s*true\s*$'
    }

    It 'gives <_> the 600 s timeouts a wake by the activator needs' -ForEach @('web', 'websecure') {
        $block = [regex]::Match($script:Traefik, "(?ms)^  $($_):\s*\n(.*?)(?=^  \S|^\S|\z)").Groups[1].Value
        foreach ($key in 'readTimeout', 'writeTimeout', 'idleTimeout') {
            $block | Should -Match "(?m)^\s+$($key):\s*600s\s*$"
        }
    }

    It 'creates the IngressClass octo-ondemand with the controller meshmakers.io/octo-ondemand, not as default' {
        $extra = [regex]::Match($script:Traefik, '(?ms)^extraObjects:\s*\n(.*?)(?=^\S|\z)').Groups[1].Value
        $extra | Should -Match 'kind:\s*IngressClass'
        $extra | Should -Match 'name:\s*octo-ondemand'
        $extra | Should -Match 'controller:\s*meshmakers\.io/octo-ondemand'
        $extra | Should -Not -Match 'is-default-class'
    }
}

Describe 'Install-OctoKindIngressController' {
    BeforeEach {
        $global:KindIngressHelmCalls = [System.Collections.Generic.List[string]]::new()
    }

    It 'removes an installed ingress-nginx before it installs Traefik' {
        Mock -ModuleName Install-OctoKubernetes helm {
            $global:KindIngressHelmCalls.Add(($args -join ' '))
            $global:LASTEXITCODE = 0
        }
        Mock -ModuleName Install-OctoKubernetes Write-Host {}
        $ok = InModuleScope Install-OctoKubernetes -Parameters @{ dir = $script:K8sDir } {
            param($dir)
            Install-OctoKindIngressController -Plan (Get-OctoKindIngressPlan -IngressController traefik) -KubeContext 'kind-kind' -K8sDir $dir
        }
        $ok | Should -BeTrue
        $calls = $global:KindIngressHelmCalls
        $uninstall = [array]::IndexOf($calls.ToArray(), ($calls | Where-Object { $_ -like 'uninstall ingress-nginx *' } | Select-Object -First 1))
        $install = [array]::IndexOf($calls.ToArray(), ($calls | Where-Object { $_ -like 'upgrade --install traefik traefik/traefik *' } | Select-Object -First 1))
        $uninstall | Should -BeGreaterOrEqual 0
        $install | Should -BeGreaterThan $uninstall
        $calls[$install] | Should -Match '--kube-context kind-kind'
        $calls[$install] | Should -Match '--namespace traefik'
        $calls[$install] | Should -Match 'traefik-values\.yaml'
    }

    It 'installs ingress-nginx without uninstalling anything when Traefik is absent' {
        Mock -ModuleName Install-OctoKubernetes helm {
            $global:KindIngressHelmCalls.Add(($args -join ' '))
            # helm status of the other release fails: not installed.
            $global:LASTEXITCODE = if ($args[0] -eq 'status') { 1 } else { 0 }
        }
        Mock -ModuleName Install-OctoKubernetes Write-Host {}
        $ok = InModuleScope Install-OctoKubernetes -Parameters @{ dir = $script:K8sDir } {
            param($dir)
            Install-OctoKindIngressController -Plan (Get-OctoKindIngressPlan -IngressController nginx) -KubeContext 'kind-kind' -K8sDir $dir
        }
        $ok | Should -BeTrue
        ($global:KindIngressHelmCalls | Where-Object { $_ -like 'uninstall *' }) | Should -BeNullOrEmpty
        ($global:KindIngressHelmCalls | Where-Object { $_ -like 'upgrade --install ingress-nginx ingress-nginx/ingress-nginx *--version 4.15.1 *' }) |
            Should -Not -BeNullOrEmpty
    }

    It 'returns false and installs nothing when removing the other controller fails' {
        Mock -ModuleName Install-OctoKubernetes helm {
            $global:KindIngressHelmCalls.Add(($args -join ' '))
            $global:LASTEXITCODE = if ($args[0] -eq 'uninstall') { 1 } else { 0 }
        }
        Mock -ModuleName Install-OctoKubernetes Write-Host {}
        $ok = InModuleScope Install-OctoKubernetes -Parameters @{ dir = $script:K8sDir } {
            param($dir)
            Install-OctoKindIngressController -Plan (Get-OctoKindIngressPlan -IngressController traefik) -KubeContext 'kind-kind' -K8sDir $dir -ErrorAction SilentlyContinue
        }
        $ok | Should -BeFalse
        ($global:KindIngressHelmCalls | Where-Object { $_ -like 'upgrade *' }) | Should -BeNullOrEmpty
    }

    It 'returns exactly <expected> while helm prints output (exit code <code>)' -ForEach @(
        @{ code = 0; expected = $true }
        @{ code = 1; expected = $false }
    ) {
        $global:KindIngressUpgradeExit = $code
        Mock -ModuleName Install-OctoKubernetes helm {
            $global:KindIngressHelmCalls.Add(($args -join ' '))
            "helm says something about $($args[0])"
            $global:LASTEXITCODE = if ($args[0] -eq 'upgrade') { $global:KindIngressUpgradeExit } else { 0 }
        }
        Mock -ModuleName Install-OctoKubernetes Write-Host {}
        Mock -ModuleName Install-OctoKubernetes Out-Host {}
        $ok = InModuleScope Install-OctoKubernetes -Parameters @{ dir = $script:K8sDir } {
            param($dir)
            Install-OctoKindIngressController -Plan (Get-OctoKindIngressPlan -IngressController traefik) -KubeContext 'kind-kind' -K8sDir $dir -ErrorAction SilentlyContinue
        }
        # A non-empty array would be truthy and let Install-OctoKubernetes go on after a failed install.
        $ok | Should -BeOfType [bool]
        @($ok).Count | Should -Be 1
        $ok | Should -Be $expected
    }

    It 'refuses a context that is not a local kind cluster' {
        Mock -ModuleName Install-OctoKubernetes helm { $global:KindIngressHelmCalls.Add(($args -join ' ')); $global:LASTEXITCODE = 0 }
        $ok = InModuleScope Install-OctoKubernetes -Parameters @{ dir = $script:K8sDir } {
            param($dir)
            Install-OctoKindIngressController -Plan (Get-OctoKindIngressPlan -IngressController traefik) -KubeContext 'test-2' -K8sDir $dir -ErrorAction SilentlyContinue
        }
        $ok | Should -BeFalse
        $global:KindIngressHelmCalls.Count | Should -Be 0
    }
}

Describe 'Deploy-OctoOperator -IngressController' {
    It 'adds no helm argument for nginx (operator-dev-values.yaml stays the source)' {
        $a = InModuleScope Deploy-OctoOperator { Get-OctoOperatorIngressArgs -IngressController nginx }
        @($a).Count | Should -Be 0
    }

    It 'sets the operator ingress class traefik for traefik' {
        $a = InModuleScope Deploy-OctoOperator { Get-OctoOperatorIngressArgs -IngressController traefik }
        ($a -join ' ') | Should -Be '--set operator.ingress.className=traefik'
    }

    It 'defaults to nginx and splats the ingress arguments into the helm upgrade' {
        $cmd = Get-Command Deploy-OctoOperator
        $cmd.Parameters['IngressController'] | Should -Not -BeNullOrEmpty
        $param = $cmd.ScriptBlock.Ast.Body.ParamBlock.Parameters.Where({ $_.Name.VariablePath.UserPath -eq 'IngressController' })
        $param.DefaultValue.Value | Should -Be 'nginx'
        $cmd.ScriptBlock.ToString() | Should -Match '(?s)helm upgrade --install \$ReleaseName \$chart.*?@ingressArgs'
    }

    It 'keeps className nginx in operator-dev-values.yaml' {
        Get-Content (Join-Path $script:K8sDir 'operator-dev-values.yaml') -Raw | Should -Match '(?m)^\s+className:\s*nginx\s*$'
    }
}
