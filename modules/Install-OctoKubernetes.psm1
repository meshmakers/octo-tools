# Install-OctoKubernetes — local kind dev cluster (CRDs, in-cluster infra, ingress-nginx or Traefik +
# cert-manager). Extracted from Install-OctoInfrastructure.psm1; the docker-compose infra
# (Install-OctoInfrastructure) stays there. Test-DockerComposeInfraRunning moved here because
# it is only used to refuse the kind bring-up while the compose stack is up.

function Test-DockerComposeInfraRunning {
    # Returns $true if any of the docker-compose infra containers are running,
    # which would collide on host ports 27017/5672/5432 with the kind infra.
    $names = @("mongo-0.mongo", "rabbitmq", "cratedb01")
    $running = docker ps --format '{{.Names}}' 2>$null
    foreach ($n in $names) {
        if ($running -contains $n) { return $true }
    }
    return $false
}

function Get-OctoKindIngressPlan {
    <#
.SYNOPSIS
Returns what Install-OctoKubernetes installs for one ingress controller of the local kind cluster.

.DESCRIPTION
Pure function (no helm, no kubectl): the Helm repository, chart, pinned version, release, namespace and values file of
the chosen controller, the IngressClass it serves, and the release of the other controller. Both controllers use the
NodePorts 30080/30443 that kind-cluster.yaml maps to host 80/443, so only one of them may run at a time:
Install-OctoKubernetes removes the other release before it installs this one.

.PARAMETER IngressController
nginx (ingress-nginx, the default) or traefik.
#>
    param(
        [Parameter(Mandatory)] [ValidateSet('nginx', 'traefik')] [string]$IngressController
    )

    $nginx = [ordered]@{
        Controller = 'nginx'
        RepoName   = 'ingress-nginx'
        RepoUrl    = 'https://kubernetes.github.io/ingress-nginx'
        Chart      = 'ingress-nginx/ingress-nginx'
        Version    = '4.15.1'
        Release    = 'ingress-nginx'
        Namespace  = 'ingress-nginx'
        ValuesFile = 'ingress-nginx-values.yaml'
        ClassName  = 'nginx'
        Label      = 'ingress-nginx'
    }
    # Chart 43.4.0 = Traefik v3.8.3; the octo-mesh chart's Traefik objects (IngressRoute, Middleware) need v3.6.2+.
    $traefik = [ordered]@{
        Controller = 'traefik'
        RepoName   = 'traefik'
        RepoUrl    = 'https://traefik.github.io/charts'
        Chart      = 'traefik/traefik'
        Version    = '43.4.0'
        Release    = 'traefik'
        Namespace  = 'traefik'
        ValuesFile = 'traefik-values.yaml'
        ClassName  = 'traefik'
        Label      = 'Traefik'
    }

    if ($IngressController -eq 'traefik') { $plan = $traefik; $other = $nginx } else { $plan = $nginx; $other = $traefik }
    $plan['OtherRelease'] = $other.Release
    $plan['OtherNamespace'] = $other.Namespace
    $plan['OtherLabel'] = $other.Label
    return [pscustomobject]$plan
}

function Install-OctoKindIngressController {
    <#
.SYNOPSIS
Installs the ingress controller of a plan from Get-OctoKindIngressPlan into the kind cluster; returns $true on success.

.DESCRIPTION
Removes the release of the other controller first when it exists (both bind the NodePorts 30080/30443), then runs
'helm upgrade --install' with the pinned chart version and the values file of the plan. Only the local kind context
passed in is touched.
#>
    param(
        [Parameter(Mandatory)] $Plan,
        [Parameter(Mandatory)] [string]$KubeContext,
        [Parameter(Mandatory)] [string]$K8sDir
    )

    if ($KubeContext -notlike 'kind-*') {
        Write-Error "Install-OctoKindIngressController only installs into a local kind context (kind-*), not '$KubeContext'."
        return $false
    }

    & helm status $Plan.OtherRelease --kube-context $KubeContext --namespace $Plan.OtherNamespace 2>$null | Out-Null
    if ($LASTEXITCODE -eq 0) {
        Write-Host "Removing $($Plan.OtherLabel) (it uses the same host ports 80/443 as $($Plan.Label))" -ForegroundColor Yellow
        # Out-Host: the output of helm must not become part of the returned value (a non-empty array is truthy).
        & helm uninstall $Plan.OtherRelease --kube-context $KubeContext --namespace $Plan.OtherNamespace --wait --timeout 180s | Out-Host
        if ($LASTEXITCODE -ne 0) { Write-Error "Removing $($Plan.OtherLabel) failed"; return $false }
    }

    & helm repo add $Plan.RepoName $Plan.RepoUrl 2>$null | Out-Null
    & helm repo update $Plan.RepoName | Out-Null

    Write-Host "Installing $($Plan.Label) ($($Plan.Version))" -ForegroundColor Green
    & helm upgrade --install $Plan.Release $Plan.Chart `
        --kube-context $KubeContext --namespace $Plan.Namespace --create-namespace `
        --version $Plan.Version -f (Join-Path $K8sDir $Plan.ValuesFile) --wait --timeout 180s | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Error "$($Plan.Label) install failed"; return $false }
    return $true
}

function Install-OctoKubernetes {
    <#
.SYNOPSIS
Sets up the local Kubernetes prerequisites for OctoMesh: a kind cluster, the
octo-mesh-crds Helm chart, and the default 'octo' pool namespace.

.DESCRIPTION
The Install-OctoKubernetes function ensures that the local Kubernetes
environment expected by the Communication Operator (and the E2E smoke test) is
in place. Each step is idempotent: a missing kind cluster is created, an
existing one is left alone; the CRDs chart is installed via 'helm upgrade
--install'; the 'octo' namespace is created only if absent.

This function does NOT switch the current kubectl context if it already points
elsewhere — it only ensures the target cluster exists and prints the context
in use at the end. Run it once per workstation; re-running is safe.

.PARAMETER branch
Branch sub-folder under `$rootPath` containing the repository checkouts.
Matches the convention of Start-Octo / Invoke-BuildAll. Defaults to "" (the
plain `$rootPath`).

.PARAMETER ClusterName
Name of the kind cluster to create or use. Defaults to "kind".

.PARAMETER CrdReleaseName
Helm release name for the CRDs chart. Defaults to "octo-mesh-crds".

.PARAMETER CrdNamespace
Namespace into which the CRDs Helm release is installed. Defaults to
"octo-operator-system".

.PARAMETER SkipS3Store
Do not add the local S3-compatible object store (SeaweedFS) and its CrateDB job log filter. The store
holds the staging area of the archive COPY TO / COPY FROM dump; without it the dump uses the row path.

.PARAMETER SkipCrateDbSnapshot
An existing CrateDB is upgraded by Update-OctoCrateDb (never a downgrade, snapshot first, 5.9 -> 6.x via
5.10.16). Pass this to upgrade without the snapshot, e.g. when the disk is too small for it.

.PARAMETER AssumeFreshCrateDbVolume
A CrateDB volume (data-cratedb-0) without a StatefulSet is refused, because its data may be newer than the manifest; this treats it as empty.

.PARAMETER NonInteractive
Never ask a question; where one would be needed (CrateDB snapshot without enough disk space) the install aborts.

.PARAMETER ExposeLan
Bind the infra + ingress host ports on 0.0.0.0 instead of the default 127.0.0.1
(loopback), so other machines on the LAN can reach them. Exposes MongoDB / CrateDB /
RabbitMQ (dev creds, CrateDB auth-less) to the network — only use on a trusted network.
Takes effect only when the cluster is created (recreate to change).

.PARAMETER IngressController
The ingress controller of the cluster: nginx (ingress-nginx, class 'nginx', the default) or traefik (Traefik, class
'traefik', kubernetes/traefik-values.yaml). Both use the host ports 80/443, so the release of the other controller is
removed first. With traefik the operator is deployed with ingress class 'traefik', so the workloads it deploys get
Traefik ingresses without nginx annotations.

.EXAMPLE
Install-OctoKubernetes

.EXAMPLE
Install-OctoKubernetes -branch dev/feature-x

.EXAMPLE
Install-OctoKubernetes -IngressController traefik

.NOTES
Requires kind, helm, and kubectl on PATH. The CRDs chart is read from
"$rootPath/<branch>/octo-helm-core/src/octo-mesh-crds".
#>

    param(
        [Parameter()] [string]$branch = "",
        [Parameter()] [string]$ClusterName = "kind",
        [Parameter()] [string]$CrdReleaseName = "octo-mesh-crds",
        [Parameter()] [string]$CrdNamespace = "octo-operator-system",
        [Parameter()] [switch]$SkipInfra,
        # Skip the local S3-compatible object store (SeaweedFS) that the archive COPY TO / COPY FROM
        # staging area uses, and the CrateDB job log filter that belongs to it. Without the store the
        # stack behaves as before (row path); it can be added later with Install-OctoKubernetesS3Store.
        [Parameter()] [switch]$SkipS3Store,
        # Upgrade an existing CrateDB without the pre-upgrade snapshot (see Update-OctoCrateDb).
        [Parameter()] [switch]$SkipCrateDbSnapshot,
        # Treat an existing CrateDB volume without a StatefulSet as empty (see Update-OctoCrateDb).
        [Parameter()] [switch]$AssumeFreshCrateDbVolume,
        # Never ask a question (CrateDB snapshot without enough disk space aborts instead). Use it for agents and CI.
        [Parameter()] [switch]$NonInteractive,
        # Skip installing the ingress controller + cert-manager + the mm-cloud-issuer CA ClusterIssuer.
        # By default they are installed so the local cluster exposes web workloads like staging.
        [Parameter()] [switch]$SkipIngress,
        # Ingress controller: nginx (default, unchanged) or traefik. Only one runs (same host ports).
        [Parameter()] [ValidateSet('nginx', 'traefik')] [string]$IngressController = 'nginx',
        # By default the infra + ingress host ports bind to 127.0.0.1 (loopback only). Pass
        # -ExposeLan to bind them on 0.0.0.0 so other machines on the LAN can reach them —
        # this exposes Mongo/CrateDB/RabbitMQ (dev creds) to the network, so only use it on a
        # trusted network. Only takes effect when the cluster is created (recreate to change).
        [Parameter()] [switch]$ExposeLan,
        # By default the exported local root CA is added to the OS trust store (Add-OctoLocalCaTrust)
        # so browsers/tools accept the mm-cloud-issuer certs without warnings. This prompts for
        # sudo on macOS/Linux. Pass -SkipTrustCa for unattended/CI runs.
        [Parameter()] [switch]$SkipTrustCa,
        # The Communication Operator is deployed by default, pulled from the dev registry
        # configured in your octo-tools config (`registry.url`) at the rolling :main-latest
        # tag — same place adapter/app images come from. Pass -SkipOperator to skip it.
        [Parameter()] [switch]$SkipOperator,
        # Skip the upfront check that the dev registry is reachable, and the matching
        # node-level check in Deploy-OctoOperator. Use when images are pre-loaded
        # (kind load) so an unreachable registry must not block the install.
        [Parameter()] [switch]$SkipRegistryCheck,
        # Dev container registry the kind node should be able to pull adapter images from.
        # If its TLS cert is signed by an internal CA the kind node doesn't trust we
        # configure containerd to skip verification for it. Defaults to the `registry.url`
        # value from your octo-tools config (~/.config/octo-tools/installations.json).
        # Pass "" to skip the registry hook entirely.
        [Parameter()] [string]$DevRegistry,
        [Parameter()] [switch]$Json
    )

    if (-not $PSBoundParameters.ContainsKey('DevRegistry')) {
        $DevRegistry = $(try { (Get-OctoToolsConfig).registry.url } catch { "" })
    }

    # Namespaces are fixed by the static manifests (namespaces.yaml, the infra YAML which is
    # applied without -n, and operator-dev-values.yaml). They are locals, not parameters,
    # because overriding only some of those would split the install across namespaces and
    # break it — changing a namespace means editing those manifests too.
    $InfraNamespace = "octo-infra"
    $PoolNamespace = "octo"

    if (!(Test-Path $rootPath)) {
        Write-Error "Root path $rootPath does not exist"
        return
    }

    $branchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
    if (!(Test-Path $branchRootPath)) {
        Write-Error "Branch root path $branchRootPath does not exist"
        return
    }

    foreach ($tool in @("kind", "helm", "kubectl", "docker")) {
        if (-not (Get-Command $tool -ErrorAction SilentlyContinue)) {
            Write-Error "$tool is not on PATH. Install it before running Install-OctoKubernetes."
            return
        }
    }

    if (-not $SkipInfra -and (Test-DockerComposeInfraRunning)) {
        Write-Error "docker-compose infrastructure is running and will collide on host ports 27017/5672/5432. Run 'Stop-OctoInfrastructure' first, or pass '-SkipInfra -SkipOperator' to install only the cluster/CRDs/ingress (the operator needs the in-cluster infra, so -SkipInfra alone leaves it pointed at nothing)."
        return
    }

    $crdChartPath = Join-Path $branchRootPath "octo-helm-core/src/octo-mesh-crds"
    if (!(Test-Path $crdChartPath)) {
        Write-Error "CRDs chart not found at $crdChartPath. Make sure octo-helm-core is checked out next to the other repositories."
        return
    }

    # === Prerequisite: fail fast BEFORE building anything if the dev registry isn't
    # reachable. The operator (and later every adapter/app) image is pulled from it, so
    # otherwise we stand up the whole cluster and only hit ImagePullBackOff at the
    # operator step. A TCP probe works the same whether the registry is reached over the
    # office network or remotely (Tailscale) — we don't care how the name resolves, only
    # that it does. Re-checked from the kind node in Deploy-OctoOperator once it exists. ===
    if (-not $SkipRegistryCheck -and -not $SkipOperator -and -not [string]::IsNullOrWhiteSpace($DevRegistry)) {
        Write-Host "Checking dev registry '$DevRegistry' is reachable..." -ForegroundColor Green
        if (-not (Test-Connection -TargetName $DevRegistry -TcpPort 443 -Quiet -TimeoutSeconds 5)) {
            Write-Error (@(
                "Dev registry '$DevRegistry' is not reachable on port 443, so cluster images can't be pulled."
                "Aborting before building the cluster (the operator step would otherwise fail with ImagePullBackOff)."
                "If you're off the office network, connect Tailscale ('tailscale up') and re-run."
                "(Pass -SkipRegistryCheck to bypass, e.g. images pre-loaded with 'kind load'; or -SkipOperator to set up only the cluster.)"
            ) -join [Environment]::NewLine)
            return
        }
        Write-Host "Prerequisite OK: dev registry '$DevRegistry' is reachable." -ForegroundColor DarkGray
    }

    $existingClusters = (& kind get clusters 2>$null) -split "`n" | Where-Object { $_ -ne "" }
    if ($existingClusters -contains $ClusterName) {
        Write-Host "kind cluster '$ClusterName' already exists, leaving it untouched" -ForegroundColor Yellow
        $hostPorts = Get-OctoKindHostPortStatus -ClusterName $ClusterName
        foreach ($line in @($hostPorts.reason, $hostPorts.nextStep, $hostPorts.note)) {
            if ($line) { Write-Warning $line }
        }
    }
    else {
        $kindConfig = Join-Path $kubernetesPath "kind-cluster.yaml"
        if (!(Test-Path $kindConfig)) {
            Write-Error "kind config not found at $kindConfig"
            return
        }
        # The config binds host ports to 127.0.0.1 (loopback) by default. -ExposeLan rewrites
        # them to 0.0.0.0 (LAN-reachable) into a temp config — kind reads listenAddress from
        # the file, so this is the only place the choice can be made (recreate to change it).
        $configToUse = $kindConfig
        if ($ExposeLan) {
            $configToUse = Join-Path ([System.IO.Path]::GetTempPath()) "octo-kind-cluster-lan.yaml"
            ConvertTo-OctoKindLanConfig -Text (Get-Content $kindConfig -Raw) | Set-Content -Path $configToUse -NoNewline
            Write-Host "  -ExposeLan: binding host ports on 0.0.0.0 (LAN-reachable; this exposes the dev infra to the network)" -ForegroundColor Yellow
        }
        Write-Host "Creating kind cluster '$ClusterName' from $configToUse" -ForegroundColor Green
        & kind create cluster --name $ClusterName --config $configToUse
        $createExit = $LASTEXITCODE
        if ($configToUse -ne $kindConfig) { Remove-Item $configToUse -ErrorAction SilentlyContinue }
        if ($createExit -ne 0) {
            Write-Error "kind create cluster failed with exit code $createExit"
            return
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($DevRegistry)) {
        Write-Host "Configuring containerd to pull from dev registry '$DevRegistry' (skip TLS verify)" -ForegroundColor Green
        $node = "$ClusterName-control-plane"
        # config_path is normally set by kind-cluster.yaml (containerdConfigPatches). Add it
        # + restart containerd for any pre-existing cluster created before that was added.
        $hasCfg = (& docker exec $node sh -c "grep -q 'config_path' /etc/containerd/config.toml && echo yes" 2>$null)
        if ($hasCfg -ne "yes") {
            & docker exec $node sh -c "printf '\n[plugins.`"io.containerd.grpc.v1.cri`".registry]\n  config_path = `"/etc/containerd/certs.d`"\n' >> /etc/containerd/config.toml"
            & docker exec $node systemctl restart containerd
            Start-Sleep -Seconds 5
        }
        # certs.d hosts.toml: skip TLS verify for the (anonymous, internal-CA) dev registry.
        $tmpToml = Join-Path ([System.IO.Path]::GetTempPath()) "octo-hosts.toml"
        @"
server = "https://$DevRegistry"

[host."https://$DevRegistry"]
  capabilities = ["pull", "resolve"]
  skip_verify = true
"@ | Set-Content -Path $tmpToml -NoNewline
        & docker exec $node mkdir -p "/etc/containerd/certs.d/$DevRegistry"
        & docker cp $tmpToml "${node}:/etc/containerd/certs.d/$DevRegistry/hosts.toml"
        Remove-Item $tmpToml -ErrorAction SilentlyContinue
    }

    Write-Host "Installing/upgrading Helm release '$CrdReleaseName' in namespace '$CrdNamespace' from $crdChartPath" -ForegroundColor Green
    & helm upgrade --install $CrdReleaseName $crdChartPath `
        --kube-context "kind-$ClusterName" `
        --namespace $CrdNamespace `
        --create-namespace
    if ($LASTEXITCODE -ne 0) {
        Write-Error "helm upgrade --install failed with exit code $LASTEXITCODE"
        return
    }

    $k8sDir = $kubernetesPath
    Write-Host "Applying namespaces" -ForegroundColor Green
    & kubectl --context "kind-$ClusterName" apply -f (Join-Path $k8sDir "namespaces.yaml")
    if ($LASTEXITCODE -ne 0) { Write-Error "kubectl apply namespaces failed"; return }

    if (-not $SkipInfra) {
        $ctx = "kind-$ClusterName"
        $infraDir = Join-Path $k8sDir "infra"

        # 1) keyFile secret (generate once; reuse infrastructure/file.key if present)
        $keyFile = Join-Path $infrastructurePath "file.key"
        if (!(Test-Path $keyFile)) {
            Write-Host "Generating Mongo keyFile" -ForegroundColor Green
            $randBytes = New-Object byte[] 741
            [System.Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($randBytes)
            [Convert]::ToBase64String($randBytes) > $keyFile
        }
        & kubectl --context $ctx -n $InfraNamespace delete secret mongodb-keyfile --ignore-not-found | Out-Null
        & kubectl --context $ctx -n $InfraNamespace create secret generic mongodb-keyfile "--from-file=file.key=$keyFile"
        if ($LASTEXITCODE -ne 0) { Write-Error "create mongodb-keyfile secret failed"; return }

        # 2) Mongo init scripts configmap
        & kubectl --context $ctx -n $InfraNamespace delete configmap mongodb-init --ignore-not-found | Out-Null
        & kubectl --context $ctx -n $InfraNamespace create configmap mongodb-init "--from-file=$(Join-Path $infraDir "mongo-init")"
        if ($LASTEXITCODE -ne 0) { Write-Error "create mongodb-init configmap failed"; return }

        # 2b) RabbitMQ definitions configmap (vhost, guest and the restricted adapter user, AB#7338)
        & kubectl --context $ctx -n $InfraNamespace delete configmap rabbitmq-definitions --ignore-not-found | Out-Null
        & kubectl --context $ctx -n $InfraNamespace create configmap rabbitmq-definitions "--from-file=$(Join-Path $infrastructurePath "rabbitmq/definitions.json")" "--from-file=$(Join-Path $infrastructurePath "rabbitmq/20-octo-definitions.conf")"
        if ($LASTEXITCODE -ne 0) { Write-Error "create rabbitmq-definitions configmap failed"; return }

        # 3) Apply infra workloads
        foreach ($m in @("rabbitmq.yaml", "cratedb.yaml", "mongodb.yaml")) {
            if ($m -eq "cratedb.yaml") {
                # Never a plain apply: an existing CrateDB data volume is upgraded step by step
                # (snapshot first, 5.9 -> 6.x via 5.10.16) and is never downgraded (AB#7139).
                try {
                    $null = Update-OctoCrateDb -Context $ctx -ManifestPath (Join-Path $infraDir $m) -SkipSnapshot:$SkipCrateDbSnapshot -NonInteractive:($NonInteractive -or $Json) -AssumeFreshVolume:$AssumeFreshCrateDbVolume
                }
                catch { Write-Error "CrateDB install/upgrade failed: $($_.Exception.Message)"; return }
                continue
            }
            & kubectl --context $ctx apply -f (Join-Path $infraDir $m)
            if ($LASTEXITCODE -ne 0) { Write-Error "kubectl apply $m failed"; return }
        }

        # 4) Wait for readiness
        Write-Host "Waiting for infra to become ready..." -ForegroundColor Green
        & kubectl --context $ctx -n $InfraNamespace rollout status deploy/rabbitmq --timeout=180s
        if ($LASTEXITCODE -ne 0) { Write-Error "rabbitmq did not become ready within the timeout (rollout status failed). Aborting before host services connect to a half-ready infra."; return }
        & kubectl --context $ctx -n $InfraNamespace rollout status statefulset/cratedb --timeout=300s
        if ($LASTEXITCODE -ne 0) { Write-Error "cratedb did not become ready within the timeout (rollout status failed). Aborting before host services connect to a half-ready infra."; return }
        & kubectl --context $ctx -n $InfraNamespace rollout status statefulset/mongodb --timeout=300s
        if ($LASTEXITCODE -ne 0) { Write-Error "mongodb did not become ready within the timeout (rollout status failed). Aborting before the replica-set init."; return }

        # 5) Initialize the replica set (retry on transient network error), then seed admin user.
        #    The init scripts are idempotent and exit 0 on a re-run; a non-zero exit whose
        #    output is a benign "already initialized / already exists / requires auth" re-run
        #    message is tolerated, but any OTHER failure aborts the install instead of falsely
        #    reporting success (a wrong context, missing pod, or mongosh crash must not pass).
        Write-Host "Initializing Mongo replica set" -ForegroundColor Green
        $benignMongo = "already initialized|already exists|requires authentication|not authorized|Unauthorized"
        $mongoErr = Join-Path ([System.IO.Path]::GetTempPath()) "octo-k8s-mongo-init.stderr.txt"
        try {
            $initExit = 0
            $err = ""
            while ($true) {
                & { & kubectl --context $ctx -n $InfraNamespace exec mongodb-0 -- mongosh admin /scripts/init-replicaset.js } 2>$mongoErr
                $initExit = $LASTEXITCODE
                $err = Get-Content $mongoErr -Raw
                if (-not [string]::IsNullOrWhiteSpace($err)) { Write-Host $err }
                if (($initExit -ne 0) -and ($err -match "MongoNetworkError|not running|ECONNREFUSED")) {
                    Start-Sleep -s 3
                    continue
                }
                break
            }
            if ($initExit -ne 0 -and ($err -notmatch $benignMongo)) {
                Write-Error "Mongo replica-set init failed (exit code $initExit). See the output above."
                return
            }

            & { & kubectl --context $ctx -n $InfraNamespace exec mongodb-0 -- mongosh admin /scripts/create-admin-user.js } 2>$mongoErr
            $userExit = $LASTEXITCODE
            $userErr = Get-Content $mongoErr -Raw
            if (-not [string]::IsNullOrWhiteSpace($userErr)) { Write-Host $userErr }
            if ($userExit -ne 0 -and ($userErr -notmatch $benignMongo)) {
                Write-Error "Mongo admin-user seeding failed (exit code $userExit). See the output above."
                return
            }
        }
        finally {
            Remove-Item $mongoErr -ErrorAction SilentlyContinue
        }

        # 6) Seed the CrateDB application user workloads connect with (AB#5232).
        #    The operator injects clusterDependencies.streamDataUser ("octo-system",
        #    mirroring the production octo-mesh values) into every deployed adapter, but
        #    CrateDB's trust authentication still requires the user to EXIST — without
        #    this every archive write from a kind-deployed adapter fails with
        #    "trust authentication failed for user octo-system". Host-run services are
        #    unaffected: they connect as the built-in superuser "crate".
        Write-Host "Seeding CrateDB application user" -ForegroundColor Green
        if (-not (Initialize-OctoKindCrateDbUser)) {
            Write-Error "CrateDB application-user seeding failed. Aborting — kind-deployed adapters could not write stream data archives."
            return
        }

        # 7) Local S3 store for the archive COPY TO / COPY FROM staging area (AB#5967): pod, bucket,
        #    host port 8333, the CrateDB job log filter that keeps the S3 key out of sys.jobs_log.
        #    Without it the stack works as before (archive dump on the row path).
        if (-not $SkipS3Store) {
            if (-not (Install-OctoKubernetesS3Store -ClusterName $ClusterName)) {
                Write-Error "Local S3 store setup failed. Aborting — re-run Install-OctoKubernetesS3Store, or pass -SkipS3Store to go on without it."
                return
            }
        }
    }

    $caTrustNote = $null
    if (-not $SkipIngress) {
        $ctx = "kind-$ClusterName"
        $ingressPlan = Get-OctoKindIngressPlan -IngressController $IngressController
        if (-not (Install-OctoKindIngressController -Plan $ingressPlan -KubeContext $ctx -K8sDir $k8sDir)) { return }

        & helm repo add jetstack https://charts.jetstack.io 2>$null | Out-Null
        & helm repo update jetstack | Out-Null

        Write-Host "Installing cert-manager (v1.20.2)" -ForegroundColor Green
        & helm upgrade --install cert-manager jetstack/cert-manager `
            --kube-context $ctx --namespace cert-manager --create-namespace `
            --version v1.20.2 -f (Join-Path $k8sDir "cert-manager-values.yaml") --wait --timeout 180s
        if ($LASTEXITCODE -ne 0) { Write-Error "cert-manager install failed"; return }

        & kubectl --context $ctx -n cert-manager rollout status deploy/cert-manager-webhook --timeout=120s
        if ($LASTEXITCODE -ne 0) { Write-Error "cert-manager webhook did not become ready (rollout status failed). Aborting before applying the cluster issuer."; return }

        Write-Host "Applying mm-cloud-issuer (local root CA)" -ForegroundColor Green
        & kubectl --context $ctx apply -f (Join-Path $k8sDir "cluster-issuer.yaml")
        if ($LASTEXITCODE -ne 0) { Write-Error "cluster-issuer apply failed"; return }
        & kubectl --context $ctx wait --for=condition=Ready clusterissuer/mm-cloud-issuer --timeout=120s
        if ($LASTEXITCODE -ne 0) { Write-Error "mm-cloud-issuer did not become Ready (kubectl wait failed). Aborting before exporting the local root CA."; return }

        # Export the local root CA so the host/browser can optionally trust it.
        $caPath = Join-Path $infrastructurePath "local-root-ca.crt"
        $caB64 = (& kubectl --context $ctx get secret local-root-ca-tls -n cert-manager -o "jsonpath={.data.ca\.crt}")
        if ($caB64) {
            [IO.File]::WriteAllBytes($caPath, [Convert]::FromBase64String($caB64))
            Write-Host "Local root CA written to $caPath" -ForegroundColor Cyan
            if (-not $SkipTrustCa) {
                # Non-fatal: a declined/failed sudo (or a non-elevated Windows session) must
                # not abort the whole setup. Capture the reason in $caTrustNote so it is
                # surfaced in the final summary, where it is visible instead of buried mid-run.
                try {
                    Add-OctoLocalCaTrust -CaPath $caPath
                } catch {
                    Write-Warning "CA trust skipped: $($_.Exception.Message)"
                    $caTrustNote = "Could not auto-trust the local root CA ($($_.Exception.Message)). Trust it manually with 'Add-OctoLocalCaTrust' (on Windows, from an elevated PowerShell)."
                }
            } else {
                $caTrustNote = "Local root CA not trusted (-SkipTrustCa). Trust it with 'Add-OctoLocalCaTrust'."
            }
        }
    }

    if (-not $SkipOperator) {
        if ($SkipInfra) {
            Write-Warning ("Deploying the operator with -SkipInfra: it expects in-cluster infra at " +
                "mongodb-0.mongodb.$InfraNamespace / rabbitmq.$InfraNamespace. If that infra isn't already " +
                "present from a prior install, the operator's managed pools won't reach the DB/broker. " +
                "Pass -SkipOperator as well if you only want the cluster/CRDs/ingress.")
        }
        if (-not $Json) { Write-Host "Deploying Communication Operator (dev registry, :main-latest)" -ForegroundColor Green }
        # Do NOT pass -Json to the sub-call: it would emit its own JSON object onto
        # stream 1 and corrupt this function's single envelope. Capture its stream-1
        # output (native helm/kubectl stdout) under -Json so only our envelope reaches
        # stream 1; let it stream normally otherwise.
        if ($Json) {
            Deploy-OctoOperator -branch $branch -ClusterName $ClusterName -SkipRegistryCheck:$SkipRegistryCheck -IngressController $IngressController 6>&1 | Out-Null
        }
        else {
            Deploy-OctoOperator -branch $branch -ClusterName $ClusterName -SkipRegistryCheck:$SkipRegistryCheck -IngressController $IngressController
        }
    }

    $currentContext = (& kubectl config current-context).Trim()

    if ($Json) {
        Write-OctoJson -Command 'Install-OctoKubernetes' -Data (New-OctoActionResult -Success $true -Extra @{ action = 'install' })
        return
    }

    Write-Host ""
    Write-Host "Octo Kubernetes setup complete." -ForegroundColor Green
    Write-Host "  kind cluster:      $ClusterName" -ForegroundColor Cyan
    Write-Host "  CRDs release:      $CrdReleaseName in namespace $CrdNamespace" -ForegroundColor Cyan
    Write-Host "  Pool namespace:    $PoolNamespace" -ForegroundColor Cyan
    if (-not $SkipInfra -and -not $SkipS3Store) {
        $s3 = Get-OctoKubernetesS3StoreInfo
        Write-Host "  S3 store:          $($s3.HostEndpoint) (cluster: $($s3.InClusterEndpoint), bucket $($s3.Bucket))" -ForegroundColor Cyan
    }
    if (-not $SkipOperator) {
        Write-Host "  Operator:          deployed (dev registry, :main-latest)" -ForegroundColor Cyan
    }
    if (-not $SkipIngress) {
        $ingressPlan = Get-OctoKindIngressPlan -IngressController $IngressController
        Write-Host "  Ingress:           $($ingressPlan.Label) (class '$($ingressPlan.ClassName)'), apps at https://<name>.localhost" -ForegroundColor Cyan
        Write-Host "  TLS issuer:        mm-cloud-issuer (local root CA)" -ForegroundColor Cyan
    }
    Write-Host "  Current context:   $currentContext" -ForegroundColor Cyan
    if ($currentContext -ne "kind-$ClusterName") {
        Write-Host ""
        Write-Host "Note: current kubectl context is not 'kind-$ClusterName'." -ForegroundColor Yellow
        Write-Host "Run 'kubectl config use-context kind-$ClusterName' before running the operator." -ForegroundColor Yellow
    }

    if ($caTrustNote) {
        Write-Host ""
        Write-Host "  CA trust:          $caTrustNote" -ForegroundColor Yellow
    }
}

function Initialize-OctoKindCrateDbUser {
    <#
.SYNOPSIS
Seeds the CrateDB application user that kind-deployed workloads connect with.
Idempotent — an already-existing user is left in place.

.DESCRIPTION
The local kind CrateDB (octo-infra/cratedb-0) is the ONE stream-data store both
sides share: host-run services reach it via the NodePort on 127.0.0.1:5432 and
connect as the built-in superuser "crate" (their compiled-in default), while the
Communication Operator injects clusterDependencies.streamDataUser — "octo-system",
mirroring the production octo-mesh chart values — into every adapter it deploys.
CrateDB's trust authentication accepts any password but the user must EXIST, so
without this seed every archive write from a kind-deployed adapter fails with
"trust authentication failed for user octo-system" (AB#5232).

User name and password default to what kubernetes/operator-dev-values.yaml
carries (clusterDependencies.streamDataUser / clusterSecrets.streamDataPassword),
so the seeded user always matches what the operator hands the workloads.
The password is set for consistency with the projected secret; local CrateDB
runs trust-authenticated and never checks it. GRANT ALL PRIVILEGES is re-applied
on every run (idempotent).

.PARAMETER CrateHttpUri
CrateDB HTTP endpoint. Defaults to http://127.0.0.1:4301 — the kind
extraPortMapping for the CrateDB HTTP NodePort (see kubernetes/kind-cluster.yaml).

.PARAMETER UserName
User to ensure. Empty (default) reads streamDataUser from operator-dev-values.yaml,
falling back to "octo-system".

.PARAMETER Password
Password to set on creation. Empty (default) reads streamDataPassword from
operator-dev-values.yaml, falling back to "OctoStream1".

.PARAMETER RetrySeconds
How long to retry reaching CrateDB before giving up. Defaults to 60.
#>
    param(
        [Parameter()] [string]$CrateHttpUri = "http://127.0.0.1:4301",
        [Parameter()] [string]$UserName = "",
        [Parameter()] [string]$Password = "",
        [Parameter()] [int]$RetrySeconds = 60
    )

    $valuesFile = Join-Path $kubernetesPath "operator-dev-values.yaml"
    if ([string]::IsNullOrWhiteSpace($UserName)) {
        $m = Select-String -Path $valuesFile -Pattern '^\s*streamDataUser:\s*"?([^"\s]+)"?' -ErrorAction SilentlyContinue | Select-Object -First 1
        $UserName = if ($m) { $m.Matches[0].Groups[1].Value } else { "octo-system" }
    }
    if ([string]::IsNullOrWhiteSpace($Password)) {
        $m = Select-String -Path $valuesFile -Pattern '^\s*streamDataPassword:\s*"?([^"\s]+)"?' -ErrorAction SilentlyContinue | Select-Object -First 1
        $Password = if ($m) { $m.Matches[0].Groups[1].Value } else { "OctoStream1" }
    }

    $invokeSql = {
        param([string]$Stmt)
        Invoke-RestMethod -Method Post -Uri "$CrateHttpUri/_sql" -ContentType 'application/json' `
            -Body (@{ stmt = $Stmt } | ConvertTo-Json -Compress) -TimeoutSec 15
    }
    # Single quotes in SQL string literals are escaped by doubling; identifiers are
    # double-quoted verbatim (dev values contain no quotes, this is defensive only).
    $userEsc = $UserName -replace '"', ''
    $pwEsc = $Password -replace "'", "''"

    # CrateDB just passed its rollout, but the HTTP endpoint can lag a moment — retry.
    $deadline = (Get-Date).AddSeconds($RetrySeconds)
    $existsResult = $null
    while ($true) {
        try {
            $existsResult = & $invokeSql "SELECT count(*) FROM sys.users WHERE name = '$($userEsc -replace "'", "''")'"
            break
        }
        catch {
            if ((Get-Date) -gt $deadline) {
                Write-Warning "CrateDB at $CrateHttpUri is not reachable: $($_.Exception.Message)"
                return $false
            }
            Start-Sleep -Seconds 3
        }
    }

    if ([int]$existsResult.rows[0][0] -gt 0) {
        Write-Host "CrateDB: user '$UserName' already exists — leaving it untouched." -ForegroundColor DarkGray
    }
    else {
        try {
            & $invokeSql "CREATE USER `"$userEsc`" WITH (password = '$pwEsc')" | Out-Null
            Write-Host "CrateDB: created user '$UserName'." -ForegroundColor Cyan
        }
        catch {
            # Tolerate a concurrently/pre-created user; anything else is a real failure.
            $msg = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
            if ($msg -notmatch 'already exists') {
                Write-Warning "CrateDB: creating user '$UserName' failed: $msg"
                return $false
            }
            Write-Host "CrateDB: user '$UserName' already exists — leaving it untouched." -ForegroundColor DarkGray
        }
    }

    try {
        & $invokeSql "GRANT ALL PRIVILEGES TO `"$userEsc`"" | Out-Null
        Write-Host "CrateDB: GRANT ALL PRIVILEGES ensured for '$UserName'." -ForegroundColor DarkGray
    }
    catch {
        $msg = if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $_.ErrorDetails.Message } else { $_.Exception.Message }
        Write-Warning "CrateDB: granting privileges to '$UserName' failed: $msg"
        return $false
    }
    return $true
}

# Common name of the local root CA — matches `commonName` in kubernetes/cluster-issuer.yaml.
# Used as the identifiable handle for trust/untrust in the OS store, and the on-disk filename.
$Script:OctoLocalCaName = "OctoMesh Local Dev Root CA"
$Script:OctoLocalCaFile = "octo-mesh-local-dev-root-ca.crt"   # Linux trust-store filename

function Add-OctoLocalCaTrust {
<#
.SYNOPSIS
Trust the local kind root CA ("OctoMesh Local Dev Root CA") so browsers and CLI tools accept
the mm-cloud-issuer certificates without warnings.

.DESCRIPTION
Idempotent: any previously trusted "OctoMesh Local Dev Root CA" (e.g. from an earlier cluster)
is removed first, then the current CA is trusted — so re-runs and cluster recreations never pile
up duplicates. macOS uses the System keychain (sudo); Windows uses Cert:\LocalMachine\Root;
Linux uses update-ca-certificates (sudo). Restart the browser afterwards.
#>
    [CmdletBinding()]
    param(
        [Parameter()] [string]$CaPath = (Join-Path $infrastructurePath "local-root-ca.crt")
    )

    if (!(Test-Path $CaPath)) {
        Write-Error "Local root CA not found at $CaPath. Run Install-OctoKubernetes first."
        return
    }

    $name = $Script:OctoLocalCaName
    Write-Host "Trusting '$name' from $CaPath ..." -ForegroundColor Green
    if ($IsMacOS) {
        # Idempotent: drop any prior cert with this name first (sudo caches the credential,
        # so the delete + add are a single prompt), then add the current one.
        & sudo security delete-certificate -c $name /Library/Keychains/System.keychain *> $null
        & sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain $CaPath
    }
    elseif ($IsWindows) {
        Get-ChildItem 'Cert:\LocalMachine\Root' | Where-Object { $_.Subject -match [regex]::Escape($name) } |
            Remove-Item -ErrorAction SilentlyContinue
        Import-Certificate -FilePath $CaPath -CertStoreLocation 'Cert:\LocalMachine\Root' -ErrorAction Stop | Out-Null
    }
    elseif ($IsLinux) {
        & sudo cp $CaPath "/usr/local/share/ca-certificates/$($Script:OctoLocalCaFile)"
        & sudo update-ca-certificates | Out-Null
    }
    else {
        Write-Warning "Unsupported OS; trust $CaPath manually."
        return
    }
    Write-Host "Trusted '$name'. Restart the browser to pick it up." -ForegroundColor Cyan
}

function Remove-OctoLocalCaTrust {
    [CmdletBinding()]
    param()
    $name = $Script:OctoLocalCaName
    if ($IsMacOS) {
        & sudo security delete-certificate -c $name /Library/Keychains/System.keychain *> $null
    }
    elseif ($IsWindows) {
        Get-ChildItem 'Cert:\LocalMachine\Root' | Where-Object { $_.Subject -match [regex]::Escape($name) } |
            Remove-Item -ErrorAction SilentlyContinue
    }
    elseif ($IsLinux) {
        & sudo rm -f "/usr/local/share/ca-certificates/$($Script:OctoLocalCaFile)"
        & sudo update-ca-certificates | Out-Null
    }
    Write-Host "Untrusted '$name'." -ForegroundColor Cyan
}

Export-ModuleMember -Function @('Install-OctoKubernetes')
Export-ModuleMember -Function @('Initialize-OctoKindCrateDbUser')
Export-ModuleMember -Function @('Add-OctoLocalCaTrust')
Export-ModuleMember -Function @('Remove-OctoLocalCaTrust')
