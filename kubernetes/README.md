# OctoMesh Local Kubernetes Dev Environment

A local [kind](https://kind.sigs.k8s.io/) cluster that runs the OctoMesh **infrastructure**
(MongoDB / RabbitMQ / CrateDB, single-node) plus the **CRDs** and the **Communication
Operator**, so you can exercise the Helm-/operator-driven per-tenant deployment of
mesh-adapters and arbitrary applications locally. The core .NET services stay host
processes (`Start-Octo`); only what's needed to deploy adapters/apps runs in the cluster.

Design spec: `../docs/superpowers/specs/2026-05-30-octomesh-local-k8s-infra-design.md`
Implementation plan: `../docs/superpowers/plans/2026-05-30-local-k8s-dev-env.md`

## Architecture

```
HOST (macOS / Windows)                       kind cluster "kind" (Docker)
─────────────────────────────────           ─────────────────────────────────────────────
Start-Octo host processes (HTTPS):           ns octo-infra:
  identity 5003 · asset-repo 5001              mongodb (1-member RS "rs", keyFile)
  communication-controller 5015 · bot 5009     rabbitmq · cratedb (single-node)
                                                 seaweedfs (local S3 store, archive COPY staging)
Refinery Studio (ng serve 4200)              ns octo-operator-system:
octo-cli                                       CRDs + communication-operator (central)
                                             ns octo:
  ── localhost:27017/5672/5432/4301 ─────▶     adapter / application pods
     (NodePort + kind extraPortMappings)       (helm-deployed per tenant by the operator)
  operator/adapters ── https://<host-LAN-IP>:5015 ──▶ host controller
```

- **Host → in-cluster infra:** NodePort Services + kind `extraPortMappings` pin the infra to
  the *same* localhost ports used today, so `Start-Octo` services connect with **no config
  change** (they already run with `OCTO_SYSTEM__USEDIRECTCONNECTION=true`).
- **Cluster → host controller:** the operator and adapter pods reach the host-process
  Communication Controller via the kind node's **Docker host-gateway** (`host.docker.internal`,
  e.g. `192.168.65.254`) — a stable address that does *not* change with your LAN/VPN/Tailscale IP.
  **On Docker CE / Linux** the node has no `host.docker.internal` entry, so
  `Deploy-OctoOperator` falls back to the node's default-route gateway (the kind bridge gateway,
  e.g. `172.18.0.1`) — equally stable for the cluster's lifetime and routes to the host. For this
  to work the host services must listen on all interfaces (they bind `*:5015` etc., so they do).
- **Controller TLS — neither the operator nor the adapters have a bypass.** (The former
  `adapterIgnoreCertificateValidation` knob was a no-op — never projected into workloads, and no
  workload chart consumes it — and has been dropped from `operator-dev-values.yaml`, AB#5232.)
  Every in-cluster client validates the host's certificate, and locally that fails twice over: the
  host serves a self-signed ASP.NET dev certificate nothing in the cluster trusts, *and* the
  host-gateway address is not one of its SANs, so even trusting it leaves hostname validation
  failing. `Deploy-OctoOperator` handles both automatically — it reads the certificate off the
  running controller (by definition the one it will present) or, when the controller is not up
  (the normal case during `Install-OctoKubernetes`, which runs before `Start-Octo`), exports the
  same certificate from the local dev-cert store (`dotnet dev-certs https`, public part only).
  Either way it hands the PEM to the chart as `secrets.rootCa` and connects by a hostname the
  certificate actually names (`host.docker.internal` on a standard dev cert). It says which name
  and source it chose. Pass `-SkipControllerTlsTrust` where the controller already serves a
  trusted certificate.
- **Workload identity: trust + issuer both flow from the operator (AB#5232).** The operator
  projects `secrets.rootCa` into **every** workload it deploys (the adapter chart's trust
  initContainer splices it into `/etc/ssl/certs`), and `authUri` — the same SAN hostname as
  above, e.g. `https://host.docker.internal:5003` — becomes the adapter's
  `OCTO_ADAPTER__AUTHORITYURL`/`ISSUERURI`. Host-side callers (octo-cli, curl, E2E scripts) mint
  their tokens via `https://localhost:5003`, so those tokens carry issuer
  `https://localhost:5003/`; `operator-dev-values.yaml` therefore sets
  `operator.additionalValidIssuers: ["https://localhost:5003/"]`, which the operator projects as
  the workload's `additionalValidIssuers` (→ `OCTO_ADAPTER__ADDITIONALVALIDISSUERS__0`). Only the
  issuer string comparison is widened — signing keys still come from `authUri`'s discovery
  document. Requires an operator image with AB#5232 support; older images ignore the env var.
  Workloads deployed **before** the operator had correct values keep their old values until their
  next deploy (redeploy the workload, or bounce it via Studio).
- **That hostname has to resolve cluster-wide, not just in the operator pod.** The operator
  publishes its own `communicationControllerUri` into the Helm values of every workload it deploys
  (`WorkloadContextValuesBuilder`), so the name the operator connects by is also the name every
  adapter connects by — and adapter pods get no `hostAlias`. Left to normal DNS, a name like
  `mac.local` resolves through the host's mDNS to whichever interface answers first (a
  Parallels/VPN address in practice), which pods cannot reach; the adapters then sit at
  `Unregistered` forever while the operator itself is happily connected. `Deploy-OctoOperator`
  therefore adds a `hosts` block to **CoreDNS** mapping the name to the reachable address for the
  whole cluster (idempotent, marked `# octo-tools: controller alias`, with `fallthrough` so every
  other name resolves normally), in addition to the operator pod's own `hostAlias`.

### In-cluster DNS + host-port contract

| Component | In-cluster DNS | Host port |
|---|---|---|
| MongoDB | `mongodb-0.mongodb.octo-infra.svc.cluster.local:27017` (RS `rs`) | `localhost:27017` |
| RabbitMQ | `rabbitmq.octo-infra.svc.cluster.local:5672` | `localhost:5672` (AMQP) / `15672` (mgmt) |
| CrateDB | `cratedb.octo-infra.svc.cluster.local` (psql 5432 / http 4200) | `localhost:5432` (psql) / `4301` (http UI) |
| S3 store (SeaweedFS) | `seaweedfs.octo-infra:8333` (plain http) | `localhost:8333` |

RabbitMQ users (AB#7338): the broker loads `infrastructure/rabbitmq/definitions.json` (ConfigMap `rabbitmq-definitions`, created
by `Install-OctoKubernetes`). `guest`/`guest` is unchanged; `octo-adapter-mq-user`/`adapter` is the restricted adapter user of the
clusters (no access to the CK method queues `octo::method::`), so an adapter started with it behaves as on a cluster. The broker
reads the definitions at start: an already running local broker gets them after `kubectl -n octo-infra rollout restart
deploy/rabbitmq` (its queues are not persisted anyway). Check with `infrastructure/scripts/verify-adapter-broker-user.sh kind`.

There is exactly **one** CrateDB — host-run services and in-cluster adapters share it. The host
services connect as the built-in superuser `crate` (their compiled-in default), while deployed
adapters connect as the application user **`octo-system`** (injected by the operator from
`operator-dev-values.yaml`, mirroring the production octo-mesh chart). CrateDB's trust
authentication requires that user to *exist*, so `Install-OctoKubernetes` seeds it idempotently
after the CrateDB rollout (`Initialize-OctoKindCrateDbUser`: `CREATE USER "octo-system"` with the
password from `clusterSecrets.streamDataPassword` + `GRANT ALL PRIVILEGES`; an existing user is
left untouched). On a cluster created before this step existed, run
`Initialize-OctoKindCrateDbUser` once (or re-run `Install-OctoKubernetes`).

### CrateDB upgrades (Update-OctoCrateDb)

`kubernetes/infra/cratedb.yaml` pins the CrateDB version (`image: crate:<x.y.z>`). A newer CrateDB cannot be
undone: a data directory that a newer version has opened does not start under an older one. So
`Install-OctoKubernetes` never applies the manifest blindly over an existing volume, it runs
`Update-OctoCrateDb -Context kind-<name>` (the context is always explicit):

| Situation | Result |
|---|---|
| No CrateDB yet | the manifest is applied |
| Running version = manifest version | nothing to upgrade (the manifest is applied, the image does not change) |
| Running version **newer** than the manifest | error, the manifest is **not** applied. Update octo-tools (`git pull`) instead |
| Running version older | free disk space is checked, a snapshot is taken into the local backup repository (`/data/backup`, `path.repo`), then the upgrade runs step by step |

CrateDB 6.x can only be reached from 5.10.1 or later, so a volume below 5.10.1 goes 5.9.x -> 5.10.16 -> 6.x.
After each step the cmdlet waits for the rollout, the expected version and all tables GREEN, and compares
the row count of every table with the count before the upgrade (fewer rows or a missing table is a loud warning, not an abort). The snapshot
(`upgrade_<timestamp>.pre_upgrade`) holds the data of the version you came from; there is no downgrade, to go back
you restore it into a fresh CrateDB of that version. If the disk is too small for the snapshot the cmdlet asks (`-NonInteractive` aborts instead);
`-SkipCrateDbSnapshot` (on `Install-OctoKubernetes`) or `-SkipSnapshot` (on `Update-OctoCrateDb`) upgrades without it.
`Update-OctoCrateDb` only works on a local kind cluster (`kind-…` context, kind nodes). A volume without a StatefulSet is refused (its data may be newer than the manifest) unless `-AssumeFreshCrateDbVolume`/`-AssumeFreshVolume` is given. A row-count difference after a step is a warning naming the tables, not an abort. Only 5.x and 6.x paths are known; anything else is refused.

The same logic ships as `scripts/om-upgrade-cratedb.ps1` in getting-started (AB#7139).

#### Going back: restore the snapshot

An upgrade cannot be undone in place, but the pre-upgrade snapshot lets you return to the old version. **The snapshot
lives in the same volume as the data (`/data/backup` inside `data-cratedb-0`): deleting the volume
(`kubectl delete pvc data-cratedb-0`, or deleting the cluster) deletes the snapshot with it.** Copy it out first if it
matters. The script prints the snapshot location and the old version when it takes the snapshot
(`CrateDB: snapshot upgrade_<timestamp>.pre_upgrade (/data/backup/upgrade-<timestamp>-from-<old version>, CrateDB <old version>)`).

```pwsh
$ctx = "kind-kind"; $old = "5.9.10"          # the version from the snapshot line
kubectl --context $ctx -n octo-infra scale statefulset cratedb --replicas=0
# remove the data the newer version has opened, keep /data/backup (the snapshot):
@"
apiVersion: v1
kind: Pod
metadata: { name: cratedb-wipe, namespace: octo-infra }
spec:
  restartPolicy: Never
  containers:
    - name: wipe
      image: busybox:1.36
      command: ["sh", "-c", "rm -rf /data/data && ls /data"]
      volumeMounts: [{ name: data, mountPath: /data }]
  volumes:
    - { name: data, persistentVolumeClaim: { claimName: data-cratedb-0 } }
"@ | kubectl --context $ctx apply -f -
kubectl --context $ctx -n octo-infra wait --for=jsonpath='{.status.phase}'=Succeeded pod/cratedb-wipe --timeout=120s
kubectl --context $ctx -n octo-infra delete pod cratedb-wipe
# start the OLD version on the now empty data directory:
kubectl --context $ctx -n octo-infra set image statefulset/cratedb cratedb=crate:$old
kubectl --context $ctx -n octo-infra scale statefulset cratedb --replicas=1
kubectl --context $ctx -n octo-infra rollout status statefulset/cratedb
# register the snapshot directory and restore everything:
kubectl --context $ctx -n octo-infra exec cratedb-0 -c cratedb -- crash -c "CREATE REPOSITORY restore_repo TYPE fs WITH (location='/data/backup/upgrade-<timestamp>-from-$old')"
kubectl --context $ctx -n octo-infra exec cratedb-0 -c cratedb -- crash -c "RESTORE SNAPSHOT restore_repo.pre_upgrade ALL WITH (wait_for_completion = true)"
```

The restore was verified on a throwaway kind cluster (5.9.10 snapshot, 6.4.6 data: counts and GREEN as before). Afterwards the next `Install-OctoKubernetes` upgrades again, because the manifest pins 6.4.6; to stay on the old version use a checkout whose `kubernetes/infra/cratedb.yaml` pins it.

### Local S3 store (archive COPY staging)

The archive part of a tenant dump uses CrateDB `COPY TO` / `COPY FROM`, which address a location
every CrateDB node and the bot can reach (concept:
`octo-construction-kit-engine/docs/concept-tenant-backup-native-archive-dump.md`, §5 and §10).
Locally that location is an S3-compatible store in `octo-infra`: **SeaweedFS** (`weed mini`, image
`chrislusf/seaweedfs:4.48`; Garage is the second candidate and is not built). It is the same code
path as on test-2 and prod-1, which use S3 as well.

| | |
|---|---|
| Pod / volume | StatefulSet `seaweedfs`, PVC `data-seaweedfs-0` (20 Gi, `local-path`), manifest `infra/s3-store.yaml` |
| Bucket | `octo-artifacts` (created at pod start) |
| Endpoint for the bot (host process) | `http://localhost:8333` (kind mapping `30333` -> `8333`, or the relay container, see below) |
| Endpoint for CrateDB (inside the cluster) | `http://seaweedfs.octo-infra:8333`; in a statement `s3://<key>:<secret>@seaweedfs.octo-infra:8333/octo-artifacts/<prefix>/` with `WITH (protocol = 'http')` |
| Credential | generated once at install time into the Secret **`octo-infra/seaweedfs-s3`** (keys `accessKey`, `secretKey`, `s3.json`). It exists nowhere else: not in a repository, not in a file, never printed. Anonymous requests are refused. By hand: `kubectl -n octo-infra get secret seaweedfs-s3 -o jsonpath='{.data.accessKey}'` (base64). |

`Install-OctoKubernetes` adds the store as the last infra step (`-SkipS3Store` leaves it out; without
the store the stack behaves exactly as before and the archive dump stays on the row path). On a
cluster that already exists, add it without touching anything else:

```powershell
Install-OctoKubernetesS3Store          # idempotent; additive: no restart, recreate or delete of anything existing (except the relay, below)
Test-OctoKubernetesS3Store             # the check below
```

**Host port on an existing cluster.** kind cannot add a host port mapping to a running cluster.
`kind-cluster.yaml` maps `8333` for clusters created from now on; on an older cluster
`Install-OctoKubernetesS3Store` starts a small relay container, `octo-kind-s3-relay` (`alpine/socat`,
`--restart unless-stopped`, bound to `127.0.0.1:8333`, on the docker network `kind`, labelled
`octo-tools.cluster=<name>`) that forwards to the node port. It is not part of the cluster;
`Uninstall-OctoKubernetes` removes it. Another cluster that maps the same host ports (`octomesh` of
getting-started) cannot run at the same time, as for all other infra ports.

The relay has fixed addresses on the `kind` network, both read from `docker network inspect kind`
(the `IPAM.Config` entries):

| Family | Fixed address (`docker run` option) | Example |
|--------|-------------------------------------|---------|
| IPv4 | `--ip`: the last host address of the IPv4 subnet | `172.23.0.0/16` -> `172.23.255.254` |
| IPv6 | `--ip6`: the last address but one of the IPv6 subnet (the all-ones address is never used); only when the network has an IPv6 subnet | `fc00:f853:ccd:e793::/64` -> `fc00:f853:ccd:e793:ffff:ffff:ffff:fffe` |

A gateway at that address is skipped (the address below it is taken). The `kind` network is dual-stack,
and Docker hands out dynamic addresses from the start of each subnet, where the kind node has its
addresses (`172.23.0.2` and `fc00:f853:ccd:e793::2`). A relay without fixed addresses in both families
could take one of them when Docker starts it first after a reboot, and the node would not start
(`Address already in use`). `Install-OctoKubernetesS3Store` removes and recreates a relay of this cluster
whose fixed IPv4 or IPv6 address is missing or another one, even while it runs, so older machines heal
on the next run; a relay with both expected addresses is left running. The relay is the only thing the
setup ever recreates.

**Job log filter.** CrateDB records every finished statement with its full text in `sys.jobs_log`,
which for a `COPY` includes the S3 secret key. The persistent cluster setting
`stats.jobs_log_filter = 'stmt NOT ILIKE ''copy %'''` keeps `COPY` statements out; every other
statement is recorded as before. `Install-OctoKubernetesS3Store` sets it **before** the store is
usable (`Set-OctoKubernetesCrateDbJobLogFilter`, also callable on its own). A value that is not the
default is left untouched and reported. It is a cluster setting; no restart is needed.

**Status check.** `Get-OctoKubernetesStatus` ends with the S3 section; `Test-OctoKubernetesS3Store`
runs it alone (`-Json` for scripts, `-SkipCopyProbe` for the read-only variant). It reports, without
printing a key:

| Check | Passes when |
|---|---|
| `pod` | `seaweedfs-0` is ready |
| `host` | the store answers on `localhost:8333`, refuses an anonymous request and lists the bucket with the credential |
| `inCluster` | the CrateDB pod reaches `seaweedfs.octo-infra:8333` (TCP and HTTP answer) |
| `jobLogFilter` | `stats.jobs_log_filter` is the expected filter |
| `copy`, `objects`, `jobsLog` | a `COPY TO` of a three-row probe table (own schema `octo_tools_check`, dropped again) runs on the CrateDB node into the store under the cluster name, the objects are visible through the host port and are deleted again, and no `COPY` entry appears in `sys.jobs_log` while an ordinary `SELECT` does. The `COPY` with the real key only runs when the filter is active and a `COPY` with a canary key left no trace. |

`Get-OctoKubernetesStatus -SkipS3Probe` keeps the whole status read-only (no probe table, no object).

**Settings of the locally started bot.** `Start-Octo` calls `Set-OctoLocalS3StoreEnvironment` before
the services start (`-s3Store $false` opts out): when the Secret exists and the store answers on the
host port, the bot gets `OCTO_ARTIFACTSTORAGE__PROVIDER=S3`, `...__S3__SERVICEURL=http://localhost:8333`,
`...__S3__BUCKET=octo-artifacts`, `...__S3__REGION`, `...__S3__FORCEPATHSTYLE=true`, the credential from
the Secret (`...__S3__ACCESSKEYID`, `...__S3__SECRETACCESSKEY`) and the second endpoint
`...__S3__CRATEDBSERVICEURL=http://seaweedfs.octo-infra:8333`, under which CrateDB reaches the same
store. **With the S3 provider the bot keeps tenant dumps and restore uploads in the store instead of
on its disk**, as on test-2 and prod-1. Without the store (or with `-s3Store $false`) the bot keeps its
file system store.

Memory: the pod has a 4 Gi limit (request 1 Gi). Reading a multi-GB object makes `weed mini` buffer in
memory: a 5.5 GB read took the process from ~200 MiB to about 1.1 GiB and killed the former 1 Gi pod
(OOMKilled). The manifest therefore sets `-s3.readerCacheSizeMB=256` (the default 0 leaves in-flight GET
buffers unlimited) and `GOMEMLIMIT=2560MiB` (the Go heap otherwise keeps growing with every read). Measured
with the 5.5 GB object read three times in a row: peak process memory 1.5 GiB, no restart. The pod's page
cache also fills toward the limit while large objects are read; that is reclaimable and not a leak.

Persistence: objects survive a restart of the store pod (PVC); they do not survive
`Uninstall-OctoKubernetes`. The staged objects are working files of a dump or restore run, not a backup.
Remove only the store (destructive for the staged objects): `Uninstall-OctoKubernetesS3Store`.

### Infrastructure probes

The infrastructure keeps running while no service does, so its probes are what an idle cluster pays for.
Every workload in `infra/` has a readiness probe and none has a liveness or startup probe:

| Workload | Probe | Period / failures / timeout |
|---|---|---|
| `rabbitmq` | `tcpSocket` 5672 (AMQP) | 5 s / 2 / 5 s |
| `mongodb` | `tcpSocket` 27017 | 5 s / 2 / 5 s |
| `cratedb` | `httpGet /` on 4200 | 10 s / 3 (default) / 1 s (default) |
| `seaweedfs` | `tcpSocket` 8333 (the S3 port answers 403 to unsigned requests) | 10 s / 3 (default) / 1 s (default) |

**Why TCP and not exec.** RabbitMQ and MongoDB used exec probes (`rabbitmq-diagnostics -q ping`,
`mongosh --eval ping`). Each run starts a runtime in the pod: an Erlang VM of about 5 CPU seconds, a
Node.js process. Every 10 s that kept an idle kind node at about 0.74 core (cgroup of the node container,
3 x 20 s), about 0.55 core of it for the two probes alone. With TCP probes the same node idled at about
0.19 core; the rest is the cluster itself (seaweedfs, API server, etcd, CrateDB). A TCP probe is a
connect by the kubelet: nothing starts in the pod.

**What they still catch.** A stopped broker or database closes its port: `rabbitmqctl stop_app` or a
crashed node closes 5672, a mongod that crashes restarts the container (it is the main process) and
refuses 27017 meanwhile. A refused connect fails at once, so the pod leaves the Service endpoints after
two failed periods, about 10 s, and local services fail visibly instead of hanging. Not caught: a process
that keeps the port open but no longer answers. The exec probes caught that; for a local development
cluster that is the accepted trade for the idle cost.

**Why 5 s timeout and two failures.** With the default timeout of 1 s the former exec probes cut off a
healthy database and broker while the host was saturated: the pod left the endpoints and every client saw
END_OF_STREAM at once. A TCP connect is answered by the kernel from the listen backlog and needs far less,
but the 5 s headroom stays, and one lost probe alone never takes a pod out. `tests/KubernetesInfraProbes.Tests.ps1`
pins the probe type, the timeout and the detection time.

## Prerequisites

On PATH: `kind` (v0.31+), `kubectl`, `helm` (v3), `docker` (daemon running), `openssl`,
and `mongosh` (optional, for host verification). Install kind on macOS with `brew install kind`;
on **Windows** (Docker Desktop) with `winget install Kubernetes.kind` — then **restart your shell**
so `kind` resolves on PATH (winget updates the persisted user PATH, not running processes).
On **Linux** (Docker CE/Engine) there is no bundled installer — drop the `kind`/`kubectl`/`helm`
binaries on PATH manually (see QUICKSTART → Prerequisites; use the `arm64` URLs on ARM hosts).
The cmdlets run under `pwsh` on Linux exactly as on macOS/Windows. **PowerShell 7.4+** is
required — the dev-registry pre-flight uses `Test-Connection -TcpPort`, which was added in 7.4.
`octo-helm-core` must be checked out next to the other repos (it ships the CRDs + operator chart).

> **Port collision with docker-compose infra.** The kind infra binds the *same* host ports
> (27017/5672/15672/5432/4301/8333) as the legacy `Start-OctoInfrastructure` docker-compose stack.
> They **cannot run at the same time.** `Install-OctoKubernetes` refuses to run while the
> docker-compose containers (`mongo-0.mongo`, `rabbitmq`, `cratedb01`) are up — stop them first
> with `Stop-OctoInfrastructure`.

Load the cmdlets:
```powershell
. ./octo-tools/modules/profile.ps1
```

## One-time / cluster bring-up

```powershell
# kind cluster + CRDs + namespaces + in-cluster infra (mongo/rabbit/crate) + Mongo RS init +
# ingress-nginx + cert-manager (mm-cloud-issuer, CA trusted) + the Communication Operator.
# Idempotent; refuses if the docker-compose infra is running.
Install-OctoKubernetes

# The same with Traefik instead of ingress-nginx, see "Web exposure" below.
Install-OctoKubernetes -IngressController traefik
```

The Communication Operator is deployed by `Install-OctoKubernetes` itself, pulled from the dev
registry (`<registry.url>/meshmakers/octo-communication-operator:main-latest`, the rolling tag
CI publishes on every main build) — the same registry the adapter/app images come from. The
registry host comes from `registry.url` in your octo-tools config (`installations.json`); a
non-empty `image.privateRegistry` in `operator-dev-values.yaml` overrides it for this checkout.
`-SkipOperator` skips it. `Deploy-OctoOperator` is still available to (re)deploy it standalone:
- `-ImageTag <tag>` — operator image tag (default `main-latest`; pulled from the dev registry
  resolved as above).
- `-ControllerHost <ip>` — override the host address the operator/adapters use to reach the
  controller. By default the cmdlet uses the kind node's Docker host-gateway
  (`host.docker.internal`, e.g. `192.168.65.254`) — a **stable** address that does not change with
  your LAN/VPN/Tailscale IP. On Docker CE / Linux (no `host.docker.internal`) it auto-falls back to
  the kind bridge gateway (e.g. `172.18.0.1`), which is equally stable — so you normally don't need
  to override there either. Only pass this if neither is reachable (e.g. an unusual network setup).

**Network binding (LAN exposure).** By default the infra + ingress host ports bind to `127.0.0.1`
(loopback) — reachable from this machine only. To reach them from other machines on the LAN (e.g.
testing from a phone / another laptop), pass `Install-OctoKubernetes -ExposeLan`, which binds them
on `0.0.0.0`. ⚠️ This exposes MongoDB / CrateDB / RabbitMQ — which run with default dev credentials
(CrateDB auth-less) — to your whole network, so only use it on a trusted network. `-ExposeLan` only
takes effect when the cluster is created; recreate it (`Uninstall-OctoKubernetes` →
`Install-OctoKubernetes -ExposeLan`) to change the binding.

## Daily development

```powershell
# Build the backend (host processes), then start them. They connect to the kind infra
# on the same localhost ports as before — no config change needed.
Invoke-BuildAll -configuration DebugL -excludeFrontend $true
Start-Octo -configuration DebugL

# Authenticate the CLI
Register-OctoCliContext -Installation local -TenantId meshtest

# Frontends keep running as host dev servers (hot reload), pointed at the host backends:
#   cd octo-frontend-refinery-studio/src/octo-mesh-refinery-studio ; npm start   (https://localhost:4200)
```

Status at any time:
```powershell
Get-OctoKubernetesStatus
```

## Deploying adapters and applications

This is the capability the local cluster unlocks — the same operator/Helm path used in the cloud.

**Per-tenant adapter (operator-driven):** in Refinery Studio, create a tenant, create a
**Cloud** pool and **Deploy** it. The host controller fans the event to the in-cluster operator,
which creates the `CommunicationPool` CR + broker secret in `ns octo` and runs
`helm upgrade --install {tenantId}-{workload}` for each managed Adapter/Application. Verify:
```bash
kubectl --context kind-kind -n octo get communicationpool
kubectl --context kind-kind -n octo get pods
helm --kube-context kind-kind list -n octo
```

**Arbitrary application (demo-app) directly:**
```bash
helm --kube-context kind-kind upgrade --install demoapp \
  octo-helm-core/src/octo-mesh-demo-app -n octo \
  --values octo-helm-core/src/examples/demo-app-sample.yaml
kubectl --context kind-kind -n octo port-forward deploy/demoapp 8080:80
```

**Pulling from the dev registry:** `Install-OctoKubernetes` configures the kind node's
containerd to `skip_verify` TLS for the dev registry (its cert is typically signed by an
internal CA the node doesn't trust) via `kind-cluster.yaml`'s `containerdConfigPatches` +
`/etc/containerd/certs.d/<registry>/hosts.toml`. The registry is the `-DevRegistry` parameter
(default: the `registry.url` value from your octo-tools config — see `installations.example.json`;
pass `""` to skip). `Deploy-OctoOperator` injects the same value as `operator.imageRegistry`,
so adapters then pull `<your-registry>/meshmakers/octo-mesh-adapter:<tag>`.

**Pre-loaded images (offline deploy):** pass `-SkipRegistryCheck` to `Deploy-OctoOperator`. It skips
the registry-resolves-from-the-node pre-flight and sets pull policy `IfNotPresent`, then loads the
image into the node yourself:
```powershell
Import-OctoImageToKind -Image my-adapter:dev
```
(`Import-OctoImageToKind` uses `kind load`, and automatically falls back to `docker save | ctr import`
on hosts running Docker's containerd image store, where `kind load` produces an incomplete image.)

Kubelet matches a pre-loaded image by its **full reference, registry prefix included** — a mismatch
is `ErrImageNeverPull`, not a fallback — and both shapes occur: an image pulled from the dev registry
and loaded keeps its `<registry>/meshmakers/...` prefix, a locally built one has none. So rather than
assuming either, the cmdlet asks the node which reference it actually holds and sets
`image.privateRegistry` to match, reporting its choice.

## Web exposure (ingress controller + cert-manager)

`Install-OctoKubernetes` installs **ingress-nginx** (class `nginx`, chart 4.15.1, NodePort 30080/30443 mapped
to host 80/443 by `kind-cluster.yaml`) and **cert-manager** (jetstack), then applies a CA
`ClusterIssuer` named **`mm-cloud-issuer`** backed by a local self-signed root CA — the same
name/kind test-2/staging use, so an app's `ingress`/`publicUri` values copy over unchanged.
Pass `-SkipIngress` to skip it.

`-IngressController traefik` installs **Traefik** instead (class `traefik`, chart 43.4.0 = Traefik v3.8.3,
`traefik-values.yaml`: the Kubernetes Ingress and CRD providers, the ingress-nginx provider for the class
`octo-ondemand`, the same NodePorts, HTTP redirected to HTTPS).
The two controllers share the host ports, so the release of the other one is uninstalled first; switching back is
`Install-OctoKubernetes` without the parameter. With Traefik the operator is deployed with
`operator.ingress.className=traefik`: it derives `Ingress.Controller` from the class name and leaves the
`nginx.ingress.kubernetes.io/*` annotations out of the workloads it deploys. The octo-mesh chart renders its
Traefik objects (IngressRoute and Middleware for the `/metrics` guard, the CORS allowlist and the body size) with
`ingress.className: traefik`; they need Traefik v3.6.2 or later. `Deploy-OctoOperator -IngressController traefik`
redeploys only the operator.

**Redeploy the operator-deployed workloads after a switch.** The operator writes the class name and the ingress
annotations into a workload's Helm values only when it deploys that workload. Workloads deployed before the switch
keep their old Ingress (class `nginx`, nginx annotations) until they are redeployed, and the other controller does
not serve it. After switching in either direction, redeploy every adapter, pool and application (Undeploy, then
Deploy, in Refinery Studio or with octo-cli) and check `kubectl get ingress -A` for the new
class. The same holds on a cluster: switching a cluster's controller is followed by a redeploy of its workloads.
The HTTP activator (`services.communication.activatorEnabled`) works with Traefik on the Ingress class
`octo-ondemand` (AB#10485): `traefik-values.yaml` enables Traefik's ingress-nginx provider for exactly that class
(controller `meshmakers.io/octo-ondemand`, matched by name, no Ingress without a class, request buffering on, 600 s
entry point timeouts) and creates the IngressClass `octo-ondemand` (not the default class). With
`operator.ingress.onDemand.activatorService` set in the operator chart, every ingress-enabled workload the operator
deploys gets that class and the four pinned `nginx.ingress.kubernetes.io/*` annotations (default backend to the
activator, read/send timeouts, body size); the chart's ValidatingAdmissionPolicy refuses any other Ingress on the
class and any other annotation on it.

Apps are reached at **`https://<name>.localhost`** — `*.localhost` resolves to `127.0.0.1` in
browsers and the macOS resolver with no external service and no `/etc/hosts` edit. For Linux /
CLI tools that don't special-case `.localhost`, add `127.0.0.1 <name>.localhost` to `/etc/hosts`.

Expose a workload via the chart's ingress path (identical to staging):
```yaml
ingress:
  enabled: true
  className: nginx
  annotations:
    cert-manager.io/cluster-issuer: mm-cloud-issuer
publicUri: "https://<name>.localhost"
```
(`className: traefik` on a cluster installed with `-IngressController traefik`.)

The local root CA (CN **"OctoMesh Local Dev Root CA"**, exported to
`infrastructure/local-root-ca.crt`) is **trusted automatically during setup** so browsers/tools
accept the certs without warnings (prompts for sudo on macOS/Linux; pass `-SkipTrustCa` for
unattended runs). The trust step is **idempotent** — re-running or recreating the cluster
replaces the entry rather than piling up duplicates:
```powershell
Add-OctoLocalCaTrust            # idempotent; Remove-OctoLocalCaTrust removes it
```
macOS adds it to the System keychain as a trusted root; Windows imports into
`Cert:\LocalMachine\Root`; Linux uses `update-ca-certificates`.

## Stop and start (data stays)

`Stop-OctoInfrastructure` / `Start-OctoInfrastructure` only handle the docker-compose infra. To stop the
kind infra without deleting it, stop the node container and start it again; the PVCs, the store objects
and the persistent CrateDB settings (job log filter) survive:

```powershell
docker stop kind-control-plane
docker start kind-control-plane     # then: kubectl --context kind-kind -n octo-infra wait --for=condition=Ready pod --all
```

The S3 store's host relay container (`octo-kind-s3-relay`, clusters created before the host port mapping)
keeps running on its own (`--restart unless-stopped`); its fixed IPv4 and IPv6 addresses keep it from
taking the node's addresses, whichever of the two Docker starts first. `Test-OctoKubernetesS3Store` shows whether
everything is back.

## Moving an existing cluster to the fixed API port

`kind-cluster.yaml` fixes the host port of the API server to `26443`. A cluster created before that has a random port, which
Windows can block after a reboot; Docker then publishes **none** of the node's ports. kind cannot change the ports of an
existing cluster, and a `git pull` changes nothing about it: the cluster keeps running as it is, and
`Get-OctoKubernetesStatus` names this section. Move it when it suits you:

```powershell
Move-OctoKubernetesApiPort             # checks everything and shows the plan, changes nothing
Move-OctoKubernetesApiPort -Execute    # the move
```

**Before the move** stop every stack (octo-devstack stacks, `Stop-Octo`) and close database tools. The cmdlet refuses
otherwise, and names what is still connected. It also refuses when something else holds one of the host ports the node needs (it
names the container or process and never ends it), and when there is not enough disk space for a second copy of the cluster.

**What happens to the local data: it is kept.** The cmdlet

1. scales MongoDB, CrateDB and the S3 store to 0, stops the node and commits it to a local image;
2. copies the volume of the node (all databases, objects, Kubernetes secrets, pulled images) and compares the copy with the
   original: number of files, bytes, and names, owners, modes, times and link targets;
3. starts a new node container from the image on the **copy**, with port 26443 and otherwise the same settings;
4. scales the databases back, changes the server address of the entry `kind-kind` in your kubeconfig (nothing else in it, also not
   the current context) and checks the host ports and the API server.

Nothing has to be installed or deployed again. RabbitMQ queues are not kept, as after every stop of the cluster. The original
volume is not changed and stays as the backup; the cmdlet never deletes it, it prints the commands for it.

**The way back** works after a finished move and after one that was aborted at any point, also when the window was closed or the
machine restarted. The output of the move names the exact command:

```powershell
Move-OctoKubernetesApiPort -Undo             # shows the plan
Move-OctoKubernetesApiPort -Undo -Execute
```

After an aborted move, do this first; a second move is refused until then. After a finished move the old cluster comes back as it
was before the move: what was written since then is not in it, but stays in the copied volume. The cluster then **writes to the
original volume again**, so that one is live and no backup any more; the copy is what is left behind. Every finished
or aborted run ends with the live volume and the other one: read that before you delete a volume. If Windows blocks the old API
port, the old cluster comes back on port 26443, on its original volume.

**Do not run `docker system prune` or `docker container prune`** while a move is unfinished or while you may want to go back: both
delete stopped containers, and with them what the way back needs. `docker image prune` without `-a` is safe; with `-a` it can
delete an image that an unfinished way back or a later move needs.

**What stays behind on purpose**

| | |
|---|---|
| Container `kind-control-plane-before-port-move` | Never started. It keeps the original volume from `docker volume prune` and holds what the way back needs. Do not remove it while you may want to go back. |
| The original volume | The backup, as large as the cluster. Delete both with the command from the output: `docker rm kind-control-plane-before-port-move; docker volume rm <volume>`. |
| Image `localhost/octo-kind-node:kind-<time>` | The new node runs from it. **It contains the keys of the cluster: never push or share it.** |
| Volume `kind-control-plane-var-<time>` | The volume of the moved cluster. `Uninstall-OctoKubernetes` removes it with the cluster; a plain `kind delete cluster` leaves it behind. |

The move is proven on Windows with Docker Desktop. On macOS and Linux it is untested, and the cmdlet says so. Only clusters
with one node can be moved, which is what `Install-OctoKubernetes` creates. `-ClusterName` and `-KubeconfigPath` select another
cluster or kubeconfig.

## Teardown

```powershell
Uninstall-OctoKubernetes      # deletes the kind cluster AND its data (Mongo/Crate/S3 store PVCs)
```

`Uninstall-OctoKubernetes` also removes the local root CA from the OS trust store (so no orphaned
"OctoMesh Local Dev Root CA" is left trusted after the cluster — whose private key it relied on — is
gone); pass `-KeepCaTrust` to leave it in place. The legacy docker-compose infra is deprecated
(removal 2026-12-31) and no longer a way back, see "Migrating from docker-compose".

## Migrating from docker-compose

**kind is the only supported local infrastructure.** The docker-compose setup
(`Install-/Start-/Stop-/Uninstall-OctoInfrastructure`, `Get-OctoInfrastructureStatus`,
`Backup-/Restore-/Get-/Remove-OctoInfrastructure(Backup)`, `infrastructure/docker-compose.yml`) is deprecated and
**will be removed on 2026-12-31**. Until then every one of those cmdlets prints a warning, and
`Start-OctoInfrastructure` / `Install-OctoInfrastructure` never change the CrateDB image of existing volumes: CrateDB
cannot be downgraded and compose would recreate all three nodes at once. They refuse when the data was written by another
CrateDB version than the compose file pins. The version is known from the images of the existing `cratedb*` containers and
from a record in `~/.config/octo-tools/compose-crate-version.txt` (written on start, kept by `Stop-`, cleared by
`Uninstall-`). Volumes of unknown version (no container, no record) need `-AcceptUnknownCrateVolumes` once, and only if
you know they were written by the version in the compose file.

Compose and kind bind the same host ports, so they never run together. Move over like this:

1. **Your local data is disposable** (most developer machines). Optionally keep a safety copy of the volumes first, then
   throw the compose stack away and start kind:
   ```powershell
   Stop-OctoInfrastructure
   Backup-OctoInfrastructure -Name before-kind     # optional, stays under infrastructure/backups/
   Uninstall-OctoInfrastructure                    # deletes the containers AND the volumes
   Install-OctoKubernetes
   ```
   Then create your tenants again (`om-bootstrap-tenant.ps1` in getting-started, or `octo-cli`).
2. **You want to keep tenant data.** Dump each tenant while compose still runs, move over, restore it into kind:
   ```powershell
   # compose still running, services started: dump every tenant you want to keep
   octo-cli -c Dump -tid <tenantId> -f <tenantId>.tar.gz -w
   Stop-Octo; Stop-OctoInfrastructure
   Install-OctoKubernetes            # compose and kind share the ports, so only after the stop
   Start-Octo
   octo-cli -c Restore -tid <tenantId> -db <database> -f <tenantId>.tar.gz -w   # into kind, then check the tenant
   ```
   Keep the dump files until you checked the tenants in kind. The compose volumes stay on disk until you run
   `Uninstall-OctoInfrastructure`, so nothing is lost by moving.
3. You do not need the data at all: skip the backup, run `Uninstall-OctoInfrastructure` and `Install-OctoKubernetes`.

## Backups

The kind infra uses `local-path` PVCs: data survives pod restarts but **not** `kind delete cluster`
(i.e. `Uninstall-OctoKubernetes`). There is no automated backup of the kind infra yet — for
durable data either keep the cluster, or `mongodump` / take a CrateDB snapshot before teardown.
The legacy volume-tar backup cmdlets (`Backup-OctoInfrastructure` / `Restore-OctoInfrastructure`) apply only to the docker-compose infra.

## Troubleshooting

- **`Install-OctoKubernetes` refuses immediately** — the docker-compose infra is running. Run
  `Stop-OctoInfrastructure` (or `docker stop mongo-0.mongo rabbitmq cratedb01 ...`).
- **Windows: the pods run, but nothing answers on `localhost` (27017, 5672, 4301, 443, ...) and `kubectl` times out** — a host
  port of the node lies in a TCP port range Windows excludes, and Docker then publishes none of them.
  `Get-OctoKubernetesStatus` names the ports, the range and the fix; background: "infra_status" in `devstack/README.md`.
- **Operator pod is Ready but pools show "Unregistered" / logs say "Cannot connect to controller"**
  — the host Communication Controller isn't running, or unreachable from the cluster. Start it via
  `Start-Octo`. The operator reaches it via the stable Docker host-gateway (`host.docker.internal`
  → e.g. `192.168.65.254`), which survives LAN/VPN/Tailscale IP changes; if your engine doesn't
  expose it, pass `-ControllerHost <reachable-ip>` to `Deploy-OctoOperator`.
  - **On Docker CE / Linux** the operator uses the kind bridge gateway (e.g. `172.18.0.1`)
    automatically. If it still can't connect after `Start-Octo`, check (a) the controller is
    listening on all interfaces — `ss -tlnp | grep 5015` should show `*:5015`, which `Start-Octo`
    does by default — and (b) a host firewall (ufw/firewalld) isn't dropping traffic from the kind
    bridge subnet to host port 5015 (Docker usually adds the allow rule; a locked-down host may
    need one for the `172.18.0.0/16` kind subnet → `:5015`).
- **Operator logs a TLS error against the controller** (`RemoteCertificateNameMismatch`,
  `RemoteCertificateChainErrors`, or "The SSL connection could not be established") — it validates
  that certificate and has no bypass, so the deploy has to wire trust up. With the dev-cert
  fallback this normally works even when the controller is down at deploy time; if it still
  failed (e.g. no .NET SDK on PATH, or Kestrel serves a non-default certificate), start the
  controller with `Start-Octo` and re-run `Deploy-OctoOperator`. Confirm the result on the pod —
  the spec should carry a `hostAliases` entry and `operator.communicationControllerUri` should use
  the certificate's hostname, not the raw gateway IP:
  `kubectl -n octo-operator-system get pod -o jsonpath='{.items[0].spec.hostAliases}'`.
- **Secured `FromHttpRequest` route answers 401 (`issuer_invalid`) or the adapter logs a TLS
  failure against identity** — the workload was deployed with stale identity values (raw gateway
  IP `authUri`, no `secrets.rootCa`, no `additionalValidIssuers`); typical for workloads deployed
  before the operator got the AB#5232 wiring. Re-run `Deploy-OctoOperator` (correct values +
  operator image), then redeploy the workload so it picks up the new context values. Verify on the
  pod: `OCTO_ADAPTER__AUTHORITYURL`/`ISSUERURI` should carry the certificate hostname
  (e.g. `https://host.docker.internal:5003`) and `OCTO_ADAPTER__ADDITIONALVALIDISSUERS__0` should
  be `https://localhost:5003/`.
- **Archive writes from a deployed adapter fail with `trust authentication failed for user
  "octo-system"`** — the CrateDB application user is missing (cluster created before the seeding
  step existed). Run `Initialize-OctoKindCrateDbUser` (idempotent), or re-run
  `Install-OctoKubernetes`. Host-run services are unaffected — they connect as `crate`.
- **`Test-OctoKubernetesS3Store` fails on `host` although the pod is ready** — nothing listens on
  `localhost:8333`: the relay container is stopped (`docker start octo-kind-s3-relay`, or re-run
  `Install-OctoKubernetesS3Store`), or another process holds the port (`lsof -nP -iTCP:8333`).
- **After a reboot `kind-control-plane` does not start: `failed to set up container networking: Address
  already in use`** — the S3 relay container was created before it had fixed IPv4 and IPv6 addresses
  and took one of the node's addresses. Stop the relay (`docker stop octo-kind-s3-relay`), start the
  node (`docker start kind-control-plane`) and run `Install-OctoKubernetesS3Store`: it recreates the
  relay with its fixed addresses at the end of the `kind` subnets.
- **`jobLogFilter` fails** — `stats.jobs_log_filter` is not the expected filter. Run
  `Set-OctoKubernetesCrateDbJobLogFilter`. Do not run a `COPY` with the S3 key until the check passes:
  the key would be readable in `sys.jobs_log`.
- **The bot does not use the store** — `Start-Octo` printed "Bot artifact store: file system": the Secret
  `octo-infra/seaweedfs-s3` is missing or `localhost:8333` does not answer. Run `Test-OctoKubernetesS3Store`.
- **Adapter deployed but stuck at `Unregistered`, operator itself connected** — the adapter pods
  got a controller address they cannot reach. Check what the deployment was actually given and
  whether it resolves to something reachable:
  `kubectl -n octo get deploy <release> -o jsonpath='{.spec.template.spec.containers[0].env[?(@.name=="OCTO_ADAPTER__COMMUNICATIONCONTROLLERSERVICESURI")].value}'`,
  then from inside the cluster
  `kubectl -n octo run t --rm -i --restart=Never --image=curlimages/curl -- curl -sk -o /dev/null -w '%{http_code}' https://<name>:5015/`
  (a `404` means the controller answered — that is success here). Re-running
  `Deploy-OctoOperator` re-applies the CoreDNS alias.
- **Pod `ErrImagePull` with `no match for platform in manifest`** — the image has no build for the
  node's architecture (several adapter images ship `linux/amd64` only, and an Apple-Silicon kind
  node is `arm64`). Check with
  `docker manifest inspect <image>`. Docker Desktop on Apple Silicon registers **Rosetta** in the
  VM kernel (`/proc/sys/fs/binfmt_misc/rosetta`, flags include `F`), which kind nodes inherit, so
  the amd64 image does run once it is on the node — it just cannot be pulled. Load it by hand:
  ```bash
  docker pull --platform linux/amd64 <image>
  docker save --platform linux/amd64 <image> | \
    docker exec -i kind-control-plane ctr --namespace=k8s.io images import --digests --snapshotter=overlayfs --platform linux/amd64 -
  ```
  Both `--platform` flags matter: without the one on `docker save` the export carries no layers
  (an 856-byte index), and `ctr import` only takes native-platform content by default. `crictl
  images` will **not** list a foreign-arch image even when it is complete — verify with
  `ctr --namespace=k8s.io images check | grep <name>` (expect `complete`), and note the charts
  default to `pullPolicy: IfNotPresent`, so kubelet then uses it instead of pulling.
- **Operator pod `ErrImageNeverPull` after `-SkipRegistryCheck`** — the image on the node is under
  a different reference than the deploy asks for. List what the node actually holds with
  `docker exec kind-control-plane crictl images | grep operator` and load the missing reference
  (`Import-OctoImageToKind`); the prefix must match exactly.
- **Operator/adapter version mismatch** — the operator runs the dev registry's rolling
  `:main-latest` image, which may lag/lead a controller you built from this branch. If pool
  registration misbehaves, re-run `Deploy-OctoOperator` to pull the newest `:main-latest`.
- **Adapter pod `ImagePullBackOff` with `x509: certificate signed by unknown authority`** — the
  node doesn't trust the dev registry's internal CA. `Install-OctoKubernetes` configures
  `skip_verify` for `-DevRegistry` (default: `registry.url` from your octo-tools config); if you
  created the cluster before that change, just re-run `Install-OctoKubernetes` (it adds the
  certs.d config + restarts containerd if needed). Also make sure the registry is actually
  reachable (VPN) from the node.
- **`kind load` "content digest ... not found" / pod won't start with a locally-built image**
  — Docker's containerd image store breaks `kind load docker-image`. `Import-OctoImageToKind`
  already works around this; if you load images by hand, use
  `docker save <img> | docker exec -i kind-control-plane ctr --namespace=k8s.io images import --snapshotter=overlayfs -`.
- **Stale admission webhooks 500 on CR create** (after re-running the operator) — delete leftover
  configs: `kubectl delete validatingwebhookconfiguration communication-operator-validators --ignore-not-found`
  and the matching `mutatingwebhookconfiguration`.
- **CrateDB pod CrashLoops / "max virtual memory areas too low"** — the privileged init step
  sets `vm.max_map_count=262144` on the node; on some Docker backends it may need setting on the
  Docker VM itself.

## Notes on deviations from the original plan (discovered during implementation)

These were found by running every step on a real macOS / Docker 29 / Apple-Silicon machine:
- **Operator image:** pulled from the dev registry at `your-dev-registry.example.com/meshmakers/octo-communication-operator:main-latest` (rolling main-build tag).
- **Webhook certs:** generated with **openssl** inside `Deploy-OctoOperator` (self-contained) rather
  than `octo-cli -c GenerateOperatorCertificates` (octo-cli need not be built).
- **`Get-HostLanIPv4`** falls back to interface enumeration because `GetHostAddresses(GetHostName())`
  throws on a Mac whose hostname isn't resolvable.
- **`Deploy-OctoOperator`** runs `helm dependency build`/`update` so it self-bootstraps on a fresh
  `octo-helm-core` checkout.
- **`Import-OctoImageToKind`** falls back to `docker save | ctr import` under the containerd image store.

### Windows (Docker Desktop) portability fixes

Verified end-to-end on Windows 11 / Docker Desktop 29 / PowerShell 7.4+ (the dev-registry pre-flight uses `Test-Connection -TcpPort`, added in 7.4). The bring-up is identical
(`Install-OctoKubernetes` → `Deploy-OctoOperator` → `Invoke-BuildAll` → `Start-Octo` →
`Register-OctoCliContext -Installation local`); these Windows-specific fixes were needed:
- **kind install:** `winget install Kubernetes.kind` (no Homebrew). winget updates the persisted
  user PATH but not already-running shells — restart the shell (or add
  `%LOCALAPPDATA%\Microsoft\WinGet\Packages\Kubernetes.kind_*\` to PATH) before running the cmdlets.
- **`Deploy-OctoOperator` — `helm --set-file` backslash escaping:** Helm's `--set`/`--set-file`
  parser treats `\` as an escape char, so a Windows temp cert path (`C:\Users\…\octo-operator-certs-…`)
  collapsed to `C:Users…` and the cert file wasn't found. Fixed by normalizing the temp cert dir to
  forward slashes (`$certDir -replace '\\','/'`) — accepted by helm/openssl/Remove-Item on all
  platforms, a no-op on macOS/Linux.
- **`Get-OctoKubernetesStatus` — host-port probe false negative:** Docker Desktop warms its
  published-port proxy lazily, so the first connect to a kind-mapped port can take >1s. The 800 ms
  `Test-HostPortOpen` timeout reported the (actually open) infra ports as "closed". Bumped to 2.5 s
  and added an `EndConnect`/`Connected` check so a refused port still reads correctly.
