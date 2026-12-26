function Start-Octo() {
    <#
.SYNOPSIS
Starts all OctoMesh services. 

.DESCRIPTION
The Start-Octo function starts all OctoMesh services, but gives the user control to exclude certain services from being started by setting their corresponding parameter to $false. 

.PARAMETER SystemDatabase
The name of the system database to use. Defaults to "OctoSystem".

.PARAMETER TenantDatabasePrefix
Optional MongoDB tenant-database prefix of this instance (AB#8797, OCTO_SYSTEM__TENANTDATABASEPREFIX). Use it
together with a SystemDatabase of its own when a second local instance shares the MongoDB: tenants created
without an explicit database name then get the database <prefix><tenantId>, and explicit names without the
prefix are refused. Empty (default) sets nothing, so the services keep the unprefixed names (or a value the
caller already put into the environment).

.PARAMETER botService
If set to $true, the Bot Service will be started. If set to $false, it will not be started.

.PARAMETER identityService
If set to $true, the Identity Service will be started. If set to $false, it will not be started.

.PARAMETER assetRepoService
If set to $true, the Asset Repo Service will be started. If set to $false, it will not be started.

.PARAMETER meshAdapter
If set to $true, the mesh adapter will be started. If set to $false, it will not be started.

.PARAMETER communicationControllerService
If set to $true, the Communication Controller Service will be started. If set to $false, it will not be started.

.PARAMETER platformServices
If set to $true, the Platform Services (tenant-scoped `_configuration` discovery endpoint that replaced the legacy admin-panel host) will be started. If set to $false, it will not be started.

.PARAMETER dataRefineryStudio
If set to $true, the Data Refinery Studio will be started. If set to $false, it will not be started.

.PARAMETER frontendLibraries
If set to $true, the Frontend Libraries dev servers will be started. If set to $false, they will not be started.

.PARAMETER identityOnly
If set to $true, only the Identity Service will be started. All other parameters will be ignored.

.PARAMETER reportingService
If set to $true, the Reporting Service will be started. If set to $false, it will not be started.

.PARAMETER simulationAdapter
If set to $true, the Simulation Adapter will be started. If set to $false, it will not be started. Defaults to $false.

.PARAMETER meshAdapterTenantId
The tenant ID to use for the Mesh Adapter. Defaults to "meshtest".

.PARAMETER meshAdapterId
The adapter runtime ID to use for the Mesh Adapter. Defaults to "66004fda527ac79a03ecedd7".

.PARAMETER simulationAdapterTenantId
The tenant ID to use for the Simulation Adapter. Defaults to "meshtest".

.PARAMETER simulationAdapterId
The adapter runtime ID to use for the Simulation Adapter. Defaults to "65d5c447b420da3fb12381bc".

.PARAMETER httpActivator
Enables the Communication Controller's HTTP activator (AB#4923), which wakes a hibernated
on-demand workload when a request arrives for it. Off by default, matching the chart default.
Only useful together with a kind cluster whose workload ingresses carry the
`nginx.ingress.kubernetes.io/default-backend` annotation pointing at a Service that resolves to
this host-run controller - the annotation is what routes a request to the activator; the flag
alone does nothing.

.PARAMETER httpActivatorWorkloadAddressTemplate
Where the activator forwards a request once the workload is awake. The in-cluster default
`http://{release}` is unreachable for a controller running as a host process (ClusterIPs are not
routable from the host), so this defaults to `https://{release}.localhost`, which goes back in
through the ingress. HTTPS, not HTTP, for two independent reasons found the hard way: the
Docker Desktop host-port-80 forward resets connections outright (443 works), and even where it
worked, ingress-nginx answers plain HTTP with a 308 ssl-redirect it issues before reading the
body - either way every forward failed while direct HTTPS calls succeeded. The local dev root CA
must be trusted in the system keychain (Add-OctoLocalCaTrust) or the controller cannot validate
the ingress certificate. Consequence, and it is not cosmetic: while the workload's endpoint is not
ready yet, that path lands on the activator again, the loop guard fires and the caller gets an
immediate 503 instead of the request being held. The first request after hibernation therefore
wakes the workload but fails; a retry a few seconds later succeeds. Holding the request needs the
controller inside the cluster so it can forward straight to the workload Service.

.PARAMETER nonInteractive
If set to $true, the function will not wait for a keypress to exit. Instead it blocks until a service job ends
or a stop signal file is created. Use Stop-Octo to gracefully stop services in non-interactive mode.
This is useful for running services from background agents or CI/CD pipelines.
In both modes, and while the start waits for the port of the identity and asset repository services, a job
counts as ended when its state is no longer Running or when its host process no longer runs. The host is the
pwsh that runs the job: the job reports its process id when it starts, and Start-Octo takes that process for
the host when it first sees the report, only while it runs as a child of Start-Octo, with the start time
Start-Octo reads for it; a process that only reuses the id has another start time. Start-Octo looks at the reports
of every job started so far on each check of the two start waits (about once a second while a wait runs; none when
the port answers at once), in the status after all starts and on each tick of the poll that follows (every 2 s; for
a job whose report is not there yet at that status, a tick of the poll is the first look).
Only the job of the awaited service decides whether a
start wait goes on: when the host of another job dies during a start wait, that wait still runs until its own port
opens, its own job ends or its limit of 180 s passes, and the poll reports the dead host after the starts. A
reported process that runs but is not known to be a child of Start-Octo (another parent, or a parent that cannot be
read) is not judged, and neither is a host whose start time cannot be read: the job is judged by its state, and the
next check tries again. At the first sighting only a reported id under which no process runs makes a host count as
gone; a host that was remembered also counts as gone when a process with another start time runs under its id. An
ended job is
reported by name and the remaining services are stopped. The stop calls no stop on a job that still reads Running
while its host process ended and limits every other stop to 30 s: a stop call that fails is reported and that job
counts as not stopped, and a job that does not stop in time is reported, its host process is ended (on Linux and
macOS together with the processes below it, listed while it still runs; the listing holds only processes whose start
time could be read, because the parent of a process is not known otherwise, and only those whose parent has the id
and the start time of the host or of a listed process, and a host that ended during the listing is not ended; once
the listed processes ended, or when nothing was listed, a warning names the job and says that a
process that was not in the listing is not known to Start-Octo and may still be running, and that job counts as not
stopped, whatever the listing missed) and the stop goes on; a host that cannot be ended, or whose start time cannot
be read (it is not ended, and when that shows after the listing, nothing of the listing is ended), is reported. A
job whose host is not known at the limit (no report, or a reported process that is not known to be a child of
Start-Octo) is reported and nothing is ended for it. A Failed job
that did not fail by an error of its script is reported and counts as not stopped unless its host is known to be
gone (then it gets the clean-up): that holds while its host is not known, while its host process still runs, and
while a process runs under the host's id with a start time that cannot be read. On Windows Start-Octo keeps a handle
to each host it saw running until the stop, so the id of a dead host is not handed to another process before the
processes that host had started are ended. A run that is interrupted before the stop (Ctrl+C, a terminating error)
leaves the jobs running and keeps the remembered host identities, on Windows with their handles, until the module
is unloaded or the PowerShell process ends. A host that dies before Start-Octo first looked at it (within about the
first second while a start wait runs, otherwise before the status after all starts or the first tick of the poll
that sees its report) is reported, but the processes
it started are not looked for and may still be running. Only processes still
linked to the host through running parents (its children, and below them through parents that still run) are found
and ended, so none of those keeps a port; a process whose own parent below the host has already ended is not found
(the same holds for the Linux and macOS listing). A process is ended only while its start time still matches; each
one that could not be ended, each one that runs but whose start time cannot be read (before the end it is not
ended, after it not reported as ended; it may still be running) and a process list that could not be read is
reported. On Windows the process list is read once more after the found processes were dealt with: a process that appeared
below one of them meanwhile is reported by name and not ended (one whose start time cannot be read by then as not
checked; not the children of another process that took the id of an ended one by then), and the clean-up of that
job counts as incomplete,
as it does when the list cannot be read again. In the Windows walk a process whose parent is the host or a process
found below it but whose start time cannot be read is
reported by job name as not checked; it is not ended, and the clean-up of that job counts as incomplete. On Linux and macOS a warning names the job whose services may still be running. A Failed job whose host is
gone gets that clean-up unless it failed by an error of its script. Start-Octo then waits at most 30 s for the
stopped jobs; a job that is not in a final state by then is reported. It prints "Jobs stopped" only when every job was
stopped or the leftover processes the clean-up found were ended and none was left unchecked or appeared meanwhile (on
Linux and macOS never for a job whose host ended or was ended at the limit); otherwise it warns that not every job was stopped.
The closing status after the stop takes no host identity and no handle again, and Start-Octo returns.

.PARAMETER mcpService
If set to $true, the MCP Service will be started if the octo-mcp-service directory exists locally. If set to $false, it will not be started. Defaults to $true.

.PARAMETER aiService
If set to $true, the AI Service will be started if the octo-ai-services directory exists locally. If set to $false, it will not be started. Defaults to $true.

.PARAMETER s3Store
If set to $true (default) and the local S3 store of the kind cluster is installed and answers on its host port, the Bot Service starts with the S3 artifact store settings (provider, host endpoint, bucket, credential read from the cluster Secret, and the second endpoint under which CrateDB reaches the store). Without the store, or with $false, the bot keeps its file system artifact store. Nothing is printed of the credential. See kubernetes/README.md, "Local S3 store".

.PARAMETER publishVersion
Target framework folder of the services under bin/<configuration>/ (AB#9580). Defaults to net10.0; pass net11.0 once the services build for .NET 11.

.PARAMETER aiWorker
If set to $true, the standalone AI Worker (Remote agent-worker host, see #4130 Phase B) will be started if the octo-ai-services directory exists locally. Defaults to $false because the AI Service's default Subprocess mode (AiWorker:Mode=Subprocess) spawns the agent CLI directly without this host — only flip this on when you want to exercise the Remote agent-worker path locally.

.EXAMPLE
Start-Octo -botService $false -identityService $true

This example starts all services except for the Bot Service.

.EXAMPLE
Start-Octo -SystemDatabase "MyCustomSystem"

This example starts all services using "MyCustomSystem" as the system database name.

.EXAMPLE
Start-Octo -SystemDatabase "OctoSystem_s2" -TenantDatabasePrefix "s2_"

This example starts an instance that shares the MongoDB with another one: its own system database, and its
tenants get databases named s2_<tenantId>. The service ports are fixed, so it cannot run next to another
Start-Octo stack on the same host (Identity and Asset Repo use 5000-5003): start it on another machine, or stop
the other stack first.

.EXAMPLE
Start-Octo -nonInteractive $true -configuration DebugL -identityAssetRepoOnly $true

This example starts only Identity and Asset Repo services in non-interactive mode with DebugL configuration.
Use Stop-Octo to stop the services.

.NOTES
Use this function to selectively start OctoMesh services based on your requirements.
#>

    param(
        [string]$branch = "",
        [Parameter()] [string]$configuration = "Release",
        [Parameter()] [string]$publishVersion = "net10.0",
        [Parameter()] [string]$SystemDatabase = "OctoSystem",
        [Parameter()] [Boolean]$botService = $true,
        [Parameter()] [Boolean]$identityService = $true,
        [Parameter()] [Boolean]$assetRepoService = $true,
        [Parameter()] [Boolean]$meshAdapter = $true,
        [Parameter()] [Boolean]$communicationControllerService = $true,
        [Parameter()] [Boolean]$platformServices = $true,
        [Parameter()] [Boolean]$dataRefineryStudio = $true,
        [Parameter()] [Boolean]$frontendLibraries = $true,
        [Parameter()] [Boolean]$identityOnly = $false,
        [Parameter()] [Boolean]$identityAssetRepoOnly = $false,
        [Parameter()] [Boolean]$reportingService = $false,
        [Parameter()] [string]$meshAdapterTenantId = "meshtest",
        [Parameter()] [string]$meshAdapterId = "670000000000000000000002",
        [Parameter()] [Boolean]$simulationAdapter = $false,
        [Parameter()] [string]$simulationAdapterTenantId = "meshtest",
        [Parameter()] [string]$simulationAdapterId = "65d5c447b420da3fb12381bc",
        [Parameter()] [Boolean]$nonInteractive = $false,
        [Parameter()] [Boolean]$mcpService = $true,
        [Parameter()] [Boolean]$aiService = $true,
        [Parameter()] [Boolean]$aiWorker = $false,
        [Parameter()] [Boolean]$s3Store = $true,
        [Parameter()] [Boolean]$httpActivator = $false,
        [Parameter()] [string]$httpActivatorWorkloadAddressTemplate = "https://{release}.localhost",
        # Last on purpose: a parameter in the middle would shift the positional binding of the ones after it.
        [Parameter()] [string]$TenantDatabasePrefix = ""
    )
    if (-not (Get-Command docker -ErrorAction SilentlyContinue)) {
        Write-Error "docker is not on PATH. Install Docker before running Start-Octo."
        return
    }
    & docker info 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Error "Docker daemon is not running. Start Docker (e.g. Docker Desktop) before running Start-Octo."
        return
    }

    if ($identityOnly) {
        $botService = $false;
        $assetRepoService = $false;
        $meshAdapter = $false;
        $communicationControllerService = $false;
        $platformServices = $false;
        $dataRefineryStudio = $false;
        $frontendLibraries = $false;
        $mcpService = $false;
        $aiService = $false;
        $aiWorker = $false;
    }
    if ($identityAssetRepoOnly) {
        $botService = $false;
        $meshAdapter = $false;
        $communicationControllerService = $false;
        $platformServices = $false;
        $dataRefineryStudio = $false;
        $frontendLibraries = $false;
        $mcpService = $false;
        $aiService = $false;
        $aiWorker = $false;
    }
    
    $logDir = "logFiles"
    $jobs = New-Object System.Collections.ArrayList

    if (!(Test-Path $rootPath)) {
        Write-Error "Root path $rootPath does not exist"
        return;
    }

    function Start-Service($workingDirectory, [string]$branch, $cmd, $logname, $cmdArguments, $jobName, $aspnetEnvironment = "Development") {

        # Check if branch is empty, if not use the branch name in log
        $branchString = $branch
        if ([string]::IsNullOrEmpty($branch)) {
            $branchString = "default"
        }
        Write-Host "Starting $( $jobName ) (branch $branchString) -> $cmdArguments" -ForegroundColor Green
        $branchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
        $arguments = @([System.IO.Path]::Combine($branchRootPath, $workingDirectory), [System.IO.Path]::Combine($branchRootPath, $logDir, $logname), $aspnetEnvironment)
        $arguments += $cmdArguments
        $job = Start-OctoServiceJob -ScriptBlock { Set-Location $args[0]; $env:ASPNETCORE_ENVIRONMENT = $args[2]; $localArgs = $args | Select-Object -Skip 3; & "$input" $localArgs 2>&1 >> $args[1] } -InputObject $cmd -ArgumentList $arguments -Name $jobName
        $jobs.Add($job) | OUT-NULL;
    }

    function Get-ServiceStatus() {
        Write-OctoServiceJobStatus -Jobs $jobs
    }

    function Delete-LogFile([string]$branch, [string]$file) {
        $branchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
        $file = [System.IO.Path]::Combine($branchRootPath, $logDir, $file)
        if (Test-Path $file) {
            Remove-Item -Force $file
        }
    }

    function Create-LogDirectory([string]$branch) {
        $branchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
        $path = [System.IO.Path]::Combine($branchRootPath, $logDir);
        If (!(test-path $path)) {
            New-Item -ItemType Directory -Force -Path $path | Out-Null
        }
    }

    $env:OCTO_SYSTEM__SYSTEMDATABASENAME = $SystemDatabase
    Set-OctoTenantDatabasePrefixEnvironment -TenantDatabasePrefix $TenantDatabasePrefix
    $env:OCTO_SYSTEM__ADMINUSERPASSWORD = "OctoAdmin1"
    $env:OCTO_SYSTEM__DATABASEUSERPASSWORD = "OctoUser1"
    $env:OCTO_SYSTEM__USEDIRECTCONNECTION = "true"

    # Point the local file-system catalogs at the selected branch checkout's .octo directory
    # instead of the central ~/.octo defaults. Derived from $branchRootPath (= $rootPath/$branch)
    # so the path tracks -branch (e.g. main -> meshmakers/main/.octo/...). The Start-Job service
    # processes below inherit these; asset-repo binds OCTO_<section>__RootPath and resolves the
    # catalogs per-checkout (RootPath drives content and, via ApplyRootPath, the co-located cache).
    $branchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
    $env:OCTO_LocalFileSystemCatalog__RootPath          = [System.IO.Path]::Combine($branchRootPath, ".octo/local-catalog")
    $env:OCTO_LocalFileSystemBlueprintCatalog__RootPath = [System.IO.Path]::Combine($branchRootPath, ".octo/local-blueprint-catalog")

    # Concept §5: instance-level gate for stream data. With this set to true the asset-repo
    # accepts EnableStreamDataAsync calls per tenant; without it the controller throws
    # StreamDataNotEnabledException. Local dev defaults to enabled.
    $env:OCTO_STREAMDATA__ENABLED = "true"

    # AB#10253: identity offers its password methods (System.Identity/Client.CreateClient-1, User.Create-1, ...) only
    # with Methods:Identity:EnablePasswordMethods=true (default false); octo-cli creates its client with them. All
    # clusters set it to true, so local stacks do too (a value you set yourself before Start-Octo wins).
    if ([string]::IsNullOrEmpty($env:OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS)) { $env:OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS = "true" }

    # At-rest secret encryption — shared dev key across services so cross-replica
    # round-trips work (M1 operational unification, see octo-ai-services
    # docs/concepts/implementation-m1.md §3.5). The same byte value feeds both
    # OCTO_AIENCRYPTION__INSTANCESECRETKEY (binds to AiEncryptionOptions, consumed
    # by the AI Adapter's InstanceSecretEncryptionService) and
    # OCTO_COMMUNICATIONCONTROLLER__INSTANCESECRETKEY (binds to
    # CommunicationControllerOptions, consumed by WorkloadEncryptionService). Both
    # services delegate the actual crypto to Meshmakers.Octo.Sdk.Common.Encryption.
    # InstanceSecretCrypto. Production sets the same byte value via the Helm
    # global.instanceSecretKey materialised into both env vars.
    $devInstanceSecretKey = Get-OctoDevInstanceSecretKey
    $env:OCTO_AIENCRYPTION__INSTANCESECRETKEY = $devInstanceSecretKey
    $env:OCTO_COMMUNICATIONCONTROLLER__INSTANCESECRETKEY = $devInstanceSecretKey

    # SECRET attribute key ring (AB#5536, concept AB#5528 §3.5 / decision 3): the instance
    # key above IS key k1, the active key and the legacy enc:v1 key. Root "SecretEncryption"
    # section (no service prefix), bound by every engine host via AddRuntimeEngine(). The key
    # id keeps its case in the variable name — it is the id written into enc:v2:<kid>:.
    # Clear any other key id left over from an earlier session first, so the ring is exactly k1.
    Get-ChildItem env: | Where-Object { $_.Name -like 'OCTO_SECRETENCRYPTION__KEYS__*' } |
        ForEach-Object { Remove-Item -Path "env:$($_.Name)" -ErrorAction SilentlyContinue }
    $env:OCTO_SECRETENCRYPTION__KEYS__k1 = $devInstanceSecretKey
    $env:OCTO_SECRETENCRYPTION__ACTIVEKEYID = "k1"
    $env:OCTO_SECRETENCRYPTION__LEGACYV1KEY = $devInstanceSecretKey

    # HTTP activator (AB#4923). Set explicitly in both directions: the service processes are
    # started as child processes and inherit this session's environment, so a value left over
    # from an earlier Start-Octo in the same shell would otherwise keep the activator on after
    # it was turned off.
    $env:OCTO_COMMUNICATIONCONTROLLER__ACTIVATORENABLED = $httpActivator.ToString().ToLower()
    if ($httpActivator) {
        $env:OCTO_COMMUNICATIONCONTROLLER__ACTIVATORWORKLOADADDRESSTEMPLATE = $httpActivatorWorkloadAddressTemplate
        # The 30 s default forward budget is measured against test-2, where the endpoint gap after a
        # wake is ~12 s. Locally the gap is 25-30 s (readiness initialDelay alone is 15 s, plus the
        # kind pod boot), so the held request ran out of budget moments before the endpoint came up
        # and the caller got a 503 for a workload that was already running. 90 s stays well under
        # the 180 s proxy-read-timeout projected onto the workload ingresses.
        $env:OCTO_COMMUNICATIONCONTROLLER__ACTIVATORFORWARDRETRYSECONDS = "90"
    }

    # AB#4884: platform-services' _configuration document only advertises optional services whose
    # URL is announced here — its Reporting/AI/MCP defaults are empty ("not part of this
    # installation"). Announce in both directions: the service processes inherit this session's
    # environment, so a value left over from an earlier Start-Octo would otherwise advertise a
    # service that is no longer running. The off-branch unsets the variable so platform-services
    # falls back to its built-in empty default — PowerShell cannot represent an empty-string env
    # var anyway (assigning "" deletes it), Remove-Item is just the explicit spelling. The
    # will-actually-start decision (switch AND built bin directory) is computed here, before
    # PlatformServices starts, and reused by the start blocks below.
    $reportingServicePath = [System.IO.Path]::Combine($rootPath, $branch, "octo-report-services/bin/$configuration/$publishVersion/")
    $reportingServiceAvailable = $reportingService -and (Test-Path $reportingServicePath)
    $mcpServicePath = [System.IO.Path]::Combine($rootPath, $branch, "octo-mcp-service/bin/$configuration/$publishVersion/")
    $mcpServiceAvailable = $mcpService -and (Test-Path $mcpServicePath)
    $aiServicePath = [System.IO.Path]::Combine($rootPath, $branch, "octo-ai-services/bin/$configuration/$publishVersion/")
    $aiServiceAvailable = $aiService -and (Test-Path $aiServicePath)
    if ($reportingServiceAvailable) {
        $env:OCTO_PLATFORMSERVICES__REPORTINGSERVICEURL = "https://localhost:5007"
    } else {
        Remove-Item Env:OCTO_PLATFORMSERVICES__REPORTINGSERVICEURL -ErrorAction SilentlyContinue
    }
    if ($aiServiceAvailable) {
        $env:OCTO_PLATFORMSERVICES__AISERVICESURL = "https://localhost:5019"
    } else {
        Remove-Item Env:OCTO_PLATFORMSERVICES__AISERVICESURL -ErrorAction SilentlyContinue
    }
    if ($mcpServiceAvailable) {
        $env:OCTO_PLATFORMSERVICES__MCPSERVICEURL = "https://localhost:5017"
    } else {
        Remove-Item Env:OCTO_PLATFORMSERVICES__MCPSERVICEURL -ErrorAction SilentlyContinue
    }

    # AB#5967 / AB#6967: the bot's artifact store is the local S3 store of the kind cluster when it is
    # installed and answers (same code path as test-2 / prod-1); the second endpoint tells the staging
    # location how CrateDB reaches it. Both directions, like the settings above: without the store a
    # value left over from an earlier Start-Octo of this shell is removed and the bot keeps its file
    # system store. The credential comes from the cluster Secret and is never printed.
    if ($botService -and $s3Store) {
        if (Set-OctoLocalS3StoreEnvironment) {
            Write-Host "Bot artifact store: local S3 store ($((Get-OctoKubernetesS3StoreInfo).HostEndpoint), bucket $((Get-OctoKubernetesS3StoreInfo).Bucket))" -ForegroundColor Green
        }
        else {
            Write-Host "Bot artifact store: file system (local S3 store not installed or not reachable)" -ForegroundColor DarkGray
        }
    }
    else {
        Set-OctoLocalS3StoreEnvironment -Disable | Out-Null
    }

    # Set environment to development, because so we get more information in the logs
    $env:ASPNETCORE_ENVIRONMENT = "Development"

    Create-LogDirectory -branch $branch
    Delete-LogFile -branch $branch -file "IdentityServices.log"
    Delete-LogFile -branch $branch -file "PolicyServices.log"
    Delete-LogFile -branch $branch -file "AssetRepositoryServices.log"
    Delete-LogFile -branch $branch -file "MeshAdapter.log"
    Delete-LogFile -branch $branch -file "CommunicationControllerServices.log"
    Delete-LogFile -branch $branch -file "BotServices.log"
    Delete-LogFile -branch $branch -file "PlatformServices.log"
    Delete-LogFile -branch $branch -file "ReportingServices.log"
    Delete-LogFile -branch $branch -file "SimulationAdapter.log"
    Delete-LogFile -branch $branch -file "McpServices.log"
    Delete-LogFile -branch $branch -file "AiServices.log"
    Delete-LogFile -branch $branch -file "AiWorker.log"

    # A stop signal left by an earlier run goes before the first service starts: one created during the start waits
    # below is a stop request of this run and must reach the poll of the non-interactive mode.
    $stopFile = Join-Path -Path (Join-Path -Path $rootPath -ChildPath $branch) -ChildPath ".octo-stop"
    if ($nonInteractive -and (Test-Path $stopFile)) {
        Remove-Item -Force $stopFile
    }

    # Start order as octo-devstack's startAfter (keep both in step): identity first - in a fresh setup it creates the
    # system database the other backends need -, the communication controller after the asset repository, whose
    # system tenant holds the CK methods the controller checks its handlers against at its start.
    if ($identityService) {
        Start-Service -branch $branch -workingDirectory "octo-identity-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "IdentityServices.log" -cmdArguments @("Meshmakers.Octo.Backend.IdentityServices.dll", "--urls=https://0.0.0.0:5003;http://0.0.0.0:5002") -jobName "IdentityServices"
        $identityJob = $jobs[$jobs.Count - 1]
        Wait-OctoServicePort -Port 5002 -Name 'IdentityServices' -IsRunning (Get-OctoServiceJobRunningCheck -Job $identityJob -AllJobs $jobs) | Out-Null
    }
    $assetRepoJob = $null
    if ($assetRepoService) {
        Start-Service -branch $branch -workingDirectory "octo-asset-repo-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "AssetRepositoryServices.log" -cmdArguments @("Meshmakers.Octo.Backend.AssetRepositoryServices.dll", "--urls=http://0.0.0.0:5000;https://0.0.0.0:5001") -jobName "AssetRepositoryServices"
        $assetRepoJob = $jobs[$jobs.Count - 1]
    }
    if ($meshAdapter) {
        Start-Service -branch $branch -workingDirectory "octo-mesh-adapter/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "MeshAdapter.log" -cmdArguments @("Meshmakers.Octo.MeshAdapter.dll", "--urls=https://0.0.0.0:5020;http://0.0.0.0:5021", "--Adapter:TenantId=$meshAdapterTenantId", "--Adapter:AdapterRtId=$meshAdapterId", "--Adapter:AdapterCkTypeId=System.Communication/Adapter") -jobName "MeshAdapter"
    }
    if ($botService) {
        Start-Service -branch $branch -workingDirectory "octo-bot-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "BotServices.log" -cmdArguments @("Meshmakers.Octo.Backend.BotServices.dll", "--urls=https://0.0.0.0:5009;http://0.0.0.0:5008") -jobName "BotServices"
    }
    if ($platformServices) {
        Start-Service -branch $branch -workingDirectory "octo-platform-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "PlatformServices.log" -cmdArguments @("Meshmakers.Octo.Backend.PlatformServices.dll", "--urls=https://0.0.0.0:5025;http://0.0.0.0:5024") -jobName "PlatformServices"
    }
    if ($reportingService) {
        if ($reportingServiceAvailable) {
            Start-Service -branch $branch -workingDirectory "octo-report-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "ReportingServices.log" -cmdArguments @("Meshmakers.Octo.Backend.ReportingServices.dll", "--urls=https://0.0.0.0:5007;http://0.0.0.0:5006") -jobName "ReportingServices"
        } else {
            Write-Host "Skipping ReportingServices (directory not found: $reportingServicePath)" -ForegroundColor Yellow
        }
    }
    if ($simulationAdapter) {
        Write-Host "Starting SimulationAdapter (branch $( if ([string]::IsNullOrEmpty($branch)) { 'default' } else { $branch } )) -> TenantId=$simulationAdapterTenantId, AdapterId=$simulationAdapterId" -ForegroundColor Green
        $simBranchRootPath = [System.IO.Path]::Combine($rootPath, $branch)
        $simWorkingDirectory = [System.IO.Path]::Combine($simBranchRootPath, "octo-communication-sdk/src/Sdk.Plug.Simulation/bin/$configuration/$publishVersion/")
        $simLogFile = [System.IO.Path]::Combine($simBranchRootPath, $logDir, "SimulationAdapter.log")
        $job = Start-OctoServiceJob -ScriptBlock {
            param($workDir, $logPath, $tenantId, $adapterId)
            Set-Location $workDir
            $env:ASPNETCORE_ENVIRONMENT = "Development"
            & dotnet "Sdk.Plug.Simulation.dll" "--Adapter:TenantId=$tenantId" "--Adapter:AdapterRtId=$adapterId" 2>&1 >> $logPath
        } -ArgumentList $simWorkingDirectory, $simLogFile, $simulationAdapterTenantId, $simulationAdapterId -Name "SimulationAdapter"
        $jobs.Add($job) | Out-Null
    }

    if ($mcpService) {
        if ($mcpServiceAvailable) {
            Start-Service -branch $branch -workingDirectory "octo-mcp-service/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "McpServices.log" -cmdArguments @("Meshmakers.Octo.Backend.McpServices.dll", "--urls=https://0.0.0.0:5017;http://0.0.0.0:5016") -jobName "McpServices"
        } else {
            Write-Host "Skipping McpServices (directory not found: $mcpServicePath)" -ForegroundColor Yellow
        }
    }

    if ($aiService) {
        if ($aiServiceAvailable) {
            # Main AI Adapter API + SignalR hub. Phase-1 default has the orchestrator spawn the
            # agent CLI as a subprocess (AiWorker:Mode=Subprocess), so the standalone AiWorker
            # below is not required for local end-to-end testing.
            Start-Service -branch $branch -workingDirectory "octo-ai-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "AiServices.log" -cmdArguments @("Meshmakers.Octo.Backend.AiServices.dll", "--urls=https://0.0.0.0:5019;http://0.0.0.0:5018") -jobName "AiServices"
        } else {
            Write-Host "Skipping AiServices (directory not found: $aiServicePath)" -ForegroundColor Yellow
        }
    }

    if ($aiWorker) {
        $aiWorkerPath = [System.IO.Path]::Combine($rootPath, $branch, "octo-ai-services/bin/$configuration/$publishVersion/")
        if (Test-Path $aiWorkerPath) {
            # Standalone worker host targeted by RemoteAgentWorkerClient (#4130 Phase B). Only
            # started when explicitly enabled — Subprocess mode in the AI service spawns the
            # agent CLI in-process and doesn't need this host. To exercise it locally also flip
            # the AI service to Remote mode:
            #   $env:OCTO_AIWORKER__MODE = "Remote"
            #   $env:OCTO_AIWORKER__REMOTEWORKERURL = "http://localhost:5022/internal/worker/run"
            Start-Service -branch $branch -workingDirectory "octo-ai-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "AiWorker.log" -cmdArguments @("Meshmakers.Octo.Backend.AiWorker.dll", "--urls=https://0.0.0.0:5023;http://0.0.0.0:5022") -jobName "AiWorker"
        } else {
            Write-Host "Skipping AiWorker (directory not found: $aiWorkerPath)" -ForegroundColor Yellow
        }
    }

    if ($communicationControllerService) {
        # Last of the backends: it validates its CK method handlers against the asset repository's system tenant.
        if ($assetRepoJob) {
            Wait-OctoServicePort -Port 5000 -Name 'AssetRepositoryServices' -IsRunning (Get-OctoServiceJobRunningCheck -Job $assetRepoJob -AllJobs $jobs) | Out-Null
        }
        Start-Service -branch $branch -workingDirectory "octo-communication-controller-services/bin/$configuration/$publishVersion/" -cmd "dotnet" -logname "CommunicationControllerServices.log" -cmdArguments @("Meshmakers.Octo.Backend.CommunicationControllerServices.dll", "--urls=https://0.0.0.0:5015;http://0.0.0.0:5014") -jobName "CommunicationControllerServices"
    }

    # Start custom octo-start.ps1 scripts from repositories
    $branchRootPath = Join-Path -Path $rootPath -ChildPath $branch
    $octoDirectories = Get-ChildItem -Directory -Path $branchRootPath -Filter "octo-*"
    foreach ($directory in $octoDirectories) {
        $startScript = Join-Path -Path $directory.FullName -ChildPath "octo-start.ps1"
        if (Test-Path $startScript) {
            $repoName = $directory.Name

            # Skip Data Refinery Studio if disabled
            if ($repoName -eq "octo-frontend-refinery-studio" -and -not $dataRefineryStudio) {
                Write-Host "Skipping $repoName (disabled)" -ForegroundColor Yellow
                continue
            }

            # Skip Frontend Libraries if disabled
            if ($repoName -eq "octo-frontend-libraries" -and -not $frontendLibraries) {
                Write-Host "Skipping $repoName (disabled)" -ForegroundColor Yellow
                continue
            }

            Write-Host "Found custom start script in $repoName" -ForegroundColor Cyan
            Delete-LogFile -branch $branch -file "$repoName.log"

            $logFile = [System.IO.Path]::Combine($branchRootPath, $logDir, "$repoName.log")
            $job = Start-OctoServiceJob -ScriptBlock {
                param($scriptPath, $config, $logPath)
                & $scriptPath -configuration $config 2>&1 >> $logPath
            } -ArgumentList $startScript, $configuration, $logFile -Name $repoName
            $jobs.Add($job) | Out-Null
        }
    }

    Get-ServiceStatus

    if ($nonInteractive) {
        $branchRootPath = Join-Path -Path $rootPath -ChildPath $branch
        $stopFile = Join-Path -Path $branchRootPath -ChildPath ".octo-stop"   # a leftover one was removed before the first start

        Write-Host "Started in non-interactive mode. Create '$stopFile' or send SIGTERM to stop."

        $wait = $true
        do {
            # Check for stop signal file
            if (Test-Path $stopFile) {
                Write-Host "Stop signal received."
                Remove-Item -Force $stopFile
                break
            }

            $endedJob = Get-OctoEndedServiceJob -Jobs $jobs
            if ($endedJob) {
                Write-OctoEndedServiceJob -Job $endedJob
                $wait = $false
            }

            Start-Sleep -Seconds 2
        } while ($wait)
    }
    else {
        Write-Host "Started. Press key to exit"

        $wait = $true;
        do {
            # wait for a key to be available:
            if ([Console]::KeyAvailable) {
                # read the key, and consume it so it won't
                # be echoed to the console:
                [Console]::ReadKey($true) | Out-Null
                # exit loop
                break
            }

            $endedJob = Get-OctoEndedServiceJob -Jobs $jobs
            if ($endedJob) {
                Write-OctoEndedServiceJob -Job $endedJob
                $wait = $false
            }

            Start-Sleep -Seconds 2

        } while ($wait)
    }

    Write-Host "Exiting jobs"
    if (Stop-OctoServiceJob -Jobs $jobs) {
        Write-Host "Jobs stopped"
    }
    else {
        Write-Warning "Not every job was stopped; the lines above say which services may still be running."
    }

    # The stop released the host identities and their handles; the closing status takes none again.
    Write-OctoServiceJobStatus -Jobs $jobs -NoStore
}

# AB#8797: whether OCTO_SYSTEM__TENANTDATABASEPREFIX holds a value an earlier Start-Octo of this session set.
$script:StartOctoSetTenantDatabasePrefix = $false

<#
.SYNOPSIS
Sets OCTO_SYSTEM__TENANTDATABASEPREFIX for the services Start-Octo starts (AB#8797).

.DESCRIPTION
A given prefix is set. Without one, a value from the caller's environment (for example an octo-devstack slot)
is kept, but a value an earlier Start-Octo of this session set is removed: otherwise a later start of another
instance in the same shell would inherit that instance's prefix. The services inherit the environment when they
start, so the value stays set after Start-Octo returns.
#>
function Set-OctoTenantDatabasePrefixEnvironment([string]$TenantDatabasePrefix) {
    if (-not [string]::IsNullOrWhiteSpace($TenantDatabasePrefix)) {
        $env:OCTO_SYSTEM__TENANTDATABASEPREFIX = $TenantDatabasePrefix
        $script:StartOctoSetTenantDatabasePrefix = $true
    }
    elseif ($script:StartOctoSetTenantDatabasePrefix) {
        Remove-Item Env:OCTO_SYSTEM__TENANTDATABASEPREFIX -ErrorAction SilentlyContinue
        $script:StartOctoSetTenantDatabasePrefix = $false
    }
}

<#
.SYNOPSIS
Waits until a service Start-Octo started accepts connections on a port (the order octo-devstack's startAfter keeps).

.DESCRIPTION
Returns $true once 127.0.0.1:<Port> accepts a connection, $false when -IsRunning says the service's job ended or
-TimeoutSeconds passed - with a warning; Start-Octo then starts the next services anyway. Pass the plain http port of
a service: a bare connect to its https port makes Kestrel log a failed TLS handshake.
#>
function Wait-OctoServicePort {
    param(
        [Parameter(Mandatory)] [int]$Port,
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [scriptblock]$IsRunning,
        [int]$TimeoutSeconds = 180,
        [int]$IntervalMilliseconds = 1000
    )
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    Write-Host "Waiting for $Name (port $Port) before the services that need it..." -ForegroundColor DarkGray
    while ($true) {
        $client = [System.Net.Sockets.TcpClient]::new()
        try {
            if ($client.ConnectAsync('127.0.0.1', $Port).Wait(500) -and $client.Connected) {
                Write-Host "$Name is up after $([int]$watch.Elapsed.TotalSeconds) s" -ForegroundColor DarkGray
                return $true
            }
        }
        catch { }   # refused: not up yet
        finally { $client.Dispose() }
        if (-not (& $IsRunning)) {
            Write-Warning "$Name ended before it opened port $Port (see its log); starting the next services anyway."
            return $false
        }
        if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
            Write-Warning "$Name did not open port $Port within $TimeoutSeconds s; starting the next services anyway."
            return $false
        }
        Start-Sleep -Milliseconds $IntervalMilliseconds
    }
}

# AB#9925: the host process of a Start-Job job (pwsh -s) can die without its job. Its job then reads Running for
# about 60 s (Windows, Linux), and on Windows without limit while a process the host started still holds the
# host's inherited handles; StopJob(), Stop-Job and Remove-Job -Force block for as long. The job object has no
# public member with the host's process id, so every service job reports its host's process id first
# (Start-OctoServiceJob). Start-Octo takes that process for the host when it first sees the report, only while it
# runs as a child of this process, and remembers the start time it reads itself (Get-OctoJobHost); the start waits,
# the poll and the stop below judge the host by that identity. While the reported process runs but is not known to be
# a child of this process, nothing is remembered and the job is judged by its state only. Each check of a start wait
# looks at every job started so far (Get-OctoServiceJobRunningCheck). On Windows the identity keeps an open handle to
# the host until the stop released it, so the id of a dead host cannot go to another process before the clean-up.

# Tag of the information record each service job writes first: its host's process id.
$script:OctoJobHostReportTag = 'OctoJobHost'
# Time limit of one job's StopJob() call; a healthy job stops in well under a second.
$script:OctoJobStopTimeoutSeconds = 30
# Time limit for the jobs that were stopped normally to reach their final state.
$script:OctoJobWaitTimeoutSeconds = 30
# Identity of each job's host, keyed by the job's InstanceId, kept for the life of the module (one Start-Octo run
# after the other in a session; an InstanceId is never reused).
$script:OctoJobHosts = @{}

# The first statement of every service job: report the host's process id on the job's information stream. The record
# stays in $job.ChildJobs[0].Information (Receive-Job does not remove it there), so no file is left behind and nothing
# from an earlier run can be mistaken for this run. Receive-Job passes the record on to the information stream, which
# the console does not show by default; the message is plain text so that it reads well where it is shown. The start
# time is not reported: on Linux .NET derives a process's start time from a boot time each process caches at its first
# use, so two processes can disagree after a step of the wall clock; Start-Octo reads the start time itself.
$script:OctoJobHostReportScript = @'
Write-Information -MessageData "Job host process $PID" -Tags 'OctoJobHost'
'@
$script:OctoJobHostReportPattern = '^Job host process (\d+)$'

<#
.SYNOPSIS
Starts a service job of Start-Octo whose script block first reports its host process (AB#9925).

.DESCRIPTION
Inserts the host report into the text of -ScriptBlock right after its param block (at the start when it has none),
so the report is the job's first action, and starts the result with Start-Job. The report is a record on the job's
information stream with the process id of the job's host process, read by Get-OctoJobHost. -InputObject is passed on
only when given (Start-Service reads it as $input). Refuses the script block of a function (it holds the definition
of the function, so the job would only define it) and script blocks with begin, process, dynamicparam or named end
blocks and with using statements.
#>
function Start-OctoServiceJob {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [string]$Name,
        [Parameter(Mandatory)] [scriptblock]$ScriptBlock,
        [object[]]$ArgumentList = @(),
        [object]$InputObject
    )
    $ast = $ScriptBlock.Ast
    if ($ast -isnot [System.Management.Automation.Language.ScriptBlockAst]) {
        # The script block of a function carries the definition of that function: as a job it would only define it.
        throw "Start-OctoServiceJob takes a script block, not the body of a function."
    }
    if ($ast.BeginBlock -or $ast.ProcessBlock -or $ast.DynamicParamBlock -or $ast.EndBlock.Unnamed -eq $false) {
        throw "Start-OctoServiceJob takes a script block without begin, process, dynamicparam or named end blocks."
    }
    if ($ast.UsingStatements.Count -gt 0) {
        # A using statement must stay first in a script; the report in front of it would break the job.
        throw "Start-OctoServiceJob takes a script block without using statements."
    }
    # The script block's own text, without the braces of a script block literal; the report goes in right after the
    # param block (at the start without one), so the param block stays first and exists once, and the body keeps its
    # statements and comments. A script block created from text has no braces of its own, even when its text starts
    # with '{' and ends with '}'.
    $text = $ast.Extent.Text
    $textStart = $ast.Extent.StartOffset
    if ($ast.Parent -is [System.Management.Automation.Language.ScriptBlockExpressionAst] -and $text.StartsWith('{') -and $text.EndsWith('}')) {
        $text = $text.Substring(1, $text.Length - 2)
        $textStart++
    }
    $insertAt = if ($ast.ParamBlock) { $ast.ParamBlock.Extent.EndOffset - $textStart } else { 0 }
    $jobScript = [scriptblock]::Create($text.Insert($insertAt, "`n$($script:OctoJobHostReportScript)`n"))
    if ($PSBoundParameters.ContainsKey('InputObject')) {
        return Start-Job -ScriptBlock $jobScript -InputObject $InputObject -ArgumentList $ArgumentList -Name $Name
    }
    return Start-Job -ScriptBlock $jobScript -ArgumentList $ArgumentList -Name $Name
}

<#
.SYNOPSIS
Reads the start time of a running process in UTC, or $null when no process runs under the id or its start time
cannot be read (a process of another user).
#>
function Get-OctoProcessStartTimeUtc {
    param([Parameter(Mandatory)] [int]$ProcessId)
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return $null }
    try { return $process.StartTime.ToUniversalTime() }
    catch { return $null }
    finally { if ($process -is [System.IDisposable]) { $process.Dispose() } }
}

<#
.SYNOPSIS
The identity of a reported host at its first sighting, or $null when it cannot be told yet.

.DESCRIPTION
A Start-Job host is a direct child of the pwsh that started the job. Three outcomes:
- the process runs and its parent is this process: the host, with the start time read here;
- no process runs under the id (the host died before its report was read): a host that counts as gone, StartTimeUtc
  $null; this is the only outcome that takes a host for gone;
- the process runs but is not known to be a child of this process (its parent is another process, is $null, for
  example when its parent ended, or cannot be read; the parent link was measured on Windows and Linux, not on macOS):
  $null, so the job is judged by its state and the next check tries again. Neither a failure to read nor another
  parent is taken for a gone host; the cost: a host that died before the first sighting and whose id went to an
  unrelated process is judged by its job's state only.
Reads only the process id, the parent link and the start time. On Windows the identity of a host keeps its Process
object with an open handle (Process): while a handle is open, Windows does not hand the id to another process, so the
clean-up after the host died finds only processes the host started (measured: a held id was not reused while freed
ids were). Stop-OctoServiceJob releases it (Remove-OctoJobHostIdentity). On Linux and macOS none is kept: this
was measured on Windows only, and the clean-up there does not walk by parent id after the host died.
#>
function Resolve-OctoJobHostIdentity {
    param([Parameter(Mandatory)] [int]$ProcessId)
    $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return [pscustomobject]@{ ProcessId = $ProcessId; StartTimeUtc = $null; Process = $null } }
    $keep = $false
    try {
        $parent = $process.Parent
        if ($null -eq $parent) { return $null }
        if ($parent.Id -ne $PID) { return $null }
        $startTimeUtc = $process.StartTime.ToUniversalTime()
        $held = $null
        if ($IsWindows -and $process -is [System.Diagnostics.Process]) {
            $null = $process.SafeHandle   # opens the handle that keeps the id
            $held = $process
            $keep = $true
        }
        return [pscustomobject]@{ ProcessId = $ProcessId; StartTimeUtc = $startTimeUtc; Process = $held }
    }
    catch { return $null }
    finally { if (-not $keep -and $process -is [System.IDisposable]) { $process.Dispose() } }
}

<#
.SYNOPSIS
Forgets the remembered host identity of a job and releases the process handle it kept.
#>
function Remove-OctoJobHostIdentity {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    $known = $script:OctoJobHosts[$Job.InstanceId]
    if ($known -and $known.Process -is [System.IDisposable]) { $known.Process.Dispose() }
    $script:OctoJobHosts.Remove($Job.InstanceId)
}

<#
.SYNOPSIS
Returns the identity of the host a service job reported (process id, start time in UTC read by this process, $null
for a host that counts as gone since the first sighting), or $null before a report, without one, or while the
reported process is not known to be a child of this process (the job is then judged by its state).

.DESCRIPTION
-NoStore reads a host that is not remembered yet without remembering it and releases the handle the read took, so a
read after the stop leaves no identity and no handle behind.
#>
function Get-OctoJobHost {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [switch]$NoStore
    )
    $known = $script:OctoJobHosts[$Job.InstanceId]
    if ($known) { return $known }
    if ($Job.ChildJobs.Count -eq 0) { return $null }
    $records = $Job.ChildJobs[0].Information
    # Read by index: enumerating does not consume the records, but the job may add records meanwhile.
    for ($i = 0; $i -lt $records.Count; $i++) {
        $record = $records[$i]
        if ($record.Tags -contains $script:OctoJobHostReportTag -and "$($record.MessageData)" -match $script:OctoJobHostReportPattern) {
            $identity = Resolve-OctoJobHostIdentity -ProcessId ([int]$Matches[1])
            if ($null -eq $identity) { return $null }   # not told yet: remember nothing, so the next check tries again
            if ($NoStore) {
                if ($identity.Process -is [System.IDisposable]) { $identity.Process.Dispose() }
                return [pscustomobject]@{ ProcessId = $identity.ProcessId; StartTimeUtc = $identity.StartTimeUtc; Process = $null }
            }
            $script:OctoJobHosts[$Job.InstanceId] = $identity
            return $identity
        }
    }
    return $null
}

<#
.SYNOPSIS
The state of a job's host: 'Alive' when a process with its id runs with the start time remembered at the first
sighting, 'Gone' when no process or one with another start time runs under the id, or no start time was remembered,
'Unreadable' when a process runs under the id but its start time cannot be read.

.DESCRIPTION
Both start times are read by this process, from the same cached boot time on Linux; a process that only reused the id
has another start time (Get-OctoListedProcessState).
#>
function Get-OctoJobHostState {
    param([Parameter(Mandatory)] [psobject]$JobHost)
    if ($null -eq $JobHost.StartTimeUtc) { return 'Gone' }
    switch (Get-OctoListedProcessState -ProcessId $JobHost.ProcessId -StartTimeUtc $JobHost.StartTimeUtc) {
        'Same' { return 'Alive' }
        'Unreadable' { return 'Unreadable' }
        default { return 'Gone' }
    }
}

<#
.SYNOPSIS
Whether the job's host may still run: $true unless it is known to be gone (Get-OctoJobHostState). A host whose process
runs but whose start time cannot be read is not taken for gone; its job is judged by its state.
#>
function Test-OctoJobHostAlive {
    param([Parameter(Mandatory)] [psobject]$JobHost)
    return (Get-OctoJobHostState -JobHost $JobHost) -ne 'Gone'
}

<#
.SYNOPSIS
Whether a job's host process reported and no longer runs. $false for a job whose host did not report. -NoStore as in
Get-OctoJobHost.
#>
function Test-OctoJobHostGone {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [switch]$NoStore
    )
    $jobHost = Get-OctoJobHost -Job $Job -NoStore:$NoStore
    return ($null -ne $jobHost) -and -not (Test-OctoJobHostAlive -JobHost $jobHost)
}

<#
.SYNOPSIS
Whether a service job still runs: its state is Running and its host process did not end.
#>
function Test-OctoServiceJobRunning {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    return $Job.State -eq 'Running' -and -not (Test-OctoJobHostGone -Job $Job)
}

<#
.SYNOPSIS
Returns a script block for Wait-OctoServicePort -IsRunning that first looks at the host of every job in -AllJobs and
then tells whether the awaited service job still runs (Test-OctoServiceJobRunningAfterLook).

.DESCRIPTION
-AllJobs is the job list of the run itself, not a copy: a job added to it after the check was created is looked at
on the next tick, so the first sighting of every host (on Windows with its handle) happens about a second after its
start while a start wait runs. The closure runs outside this module's scope, so it holds the check itself instead of
calling it by name.
#>
function Get-OctoServiceJobRunningCheck {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'Job', Justification = 'Captured by GetNewClosure in the returned script block')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'AllJobs', Justification = 'Captured by GetNewClosure in the returned script block')]
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IList]$AllJobs
    )
    $check = ${function:Test-OctoServiceJobRunningAfterLook}
    return { & $check -Job $Job -AllJobs $AllJobs }.GetNewClosure()
}

<#
.SYNOPSIS
Looks at the host of every job in -AllJobs (Get-OctoJobHost, which remembers it at the first sighting), then returns
whether -Job still runs (Test-OctoServiceJobRunning).
#>
function Test-OctoServiceJobRunningAfterLook {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [System.Collections.IList]$AllJobs
    )
    # By index over a snapshot of the count: the list is only added to, and only by the same thread.
    $count = $AllJobs.Count
    for ($i = 0; $i -lt $count; $i++) { $null = Get-OctoJobHost -Job $AllJobs[$i] }
    return Test-OctoServiceJobRunning -Job $Job
}

<#
.SYNOPSIS
Returns the first service job that ended - its state is not Running or its host process no longer runs - or $null.
#>
function Get-OctoEndedServiceJob {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs)
    foreach ($job in $Jobs) {
        if (-not (Test-OctoServiceJobRunning -Job $job)) {
            return $job
        }
    }
    return $null
}

<#
.SYNOPSIS
Reports an ended service job by name with its last output, as the wait loops of Start-Octo did.
#>
function Write-OctoEndedServiceJob {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    Write-Host ""
    Write-Host "========================================" -ForegroundColor Red
    if ($Job.State -eq 'Running') {
        # Only a gone host makes a Running job count as ended; its state only changes later or, on Windows while a
        # process the host started still runs, never.
        $jobHost = Get-OctoJobHost -Job $Job
        Write-Warning "Service $( $Job.Name ): its host process (id $( $jobHost.ProcessId )) ended; the job itself still reads Running"
    }
    else {
        Write-Warning "Service $( $Job.Name ) is in status $( $Job.State )"
    }
    Write-Host "--- Last output from $( $Job.Name ): ---" -ForegroundColor Yellow
    # The error of a failed job comes out as an error record; under a global ErrorActionPreference of Stop it would end
    # Start-Octo before the stop.
    Receive-Job $Job -ErrorAction Continue | Write-Output
    Write-Host "========================================" -ForegroundColor Red
    Write-Host ""
}

<#
.SYNOPSIS
Prints the state of every service job; a Running job whose host process ended says so. With -NoStore (the closing
status after the stop) it remembers no host identity and keeps no handle (Get-OctoJobHost).
#>
function Write-OctoServiceJobStatus {
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs,
        [switch]$NoStore
    )
    foreach ($job in $Jobs) {
        if ($job.State -eq 'Running' -and (Test-OctoJobHostGone -Job $job -NoStore:$NoStore)) {
            Write-Host "Status job $( $job.Name ): host process ended (the job still reads Running)"
        }
        else {
            Write-Host "Status job $( $job.Name ): $( $job.State )"
        }
    }
}

<#
.SYNOPSIS
Calls StopJob() of a job with a time limit: 'Stopped' when it returned in time, 'TimedOut' when not, 'Failed' when
it failed.

.DESCRIPTION
The call runs as a .NET delegate on a thread of its own, so the caller is free after -TimeoutSeconds. A call that did
not return is left there: it returns by itself once the job reaches a final state, and its thread ends then. Whatever
a call does after its limit, a failure included, is not reported any more: the run has gone on without it. A call
that never returns keeps that background thread until the process ends, which holds up neither Start-Octo nor the
exit of the process. A failure to start the call, and a StopJob() that throws within the limit, is reported with the
job's name and gives 'Failed'.
#>
function Invoke-OctoJobStop {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    try {
        # StopJob() itself as a .NET delegate, on a thread of its own (LongRunning: not a thread of the pool, so
        # calls that do not return cannot use it up): no script runs there, and there is no PowerShell instance or
        # runspace that would have to be ended or disposed, within the limit or after it. The delegate is built with
        # .NET because PowerShell's own conversion of a method to a delegate depends on how the variable is typed
        # (measured: it fails for a job held in an untyped variable).
        $stopCall = [Delegate]::CreateDelegate([Action], $Job, 'StopJob')
        $task = [System.Threading.Tasks.Task]::Factory.StartNew($stopCall, [System.Threading.Tasks.TaskCreationOptions]::LongRunning)
        if (-not $task.Wait([TimeSpan]::FromSeconds($TimeoutSeconds))) { return 'TimedOut' }
    }
    catch {
        Write-Warning "Stopping job $( $Job.Name ) failed: $( $_.Exception.GetBaseException().Message )"
        return 'Failed'
    }
    return 'Stopped'
}

<#
.SYNOPSIS
Whether a job may have failed because its host process was lost: state Failed, and no reason is the error of its own
script.

.DESCRIPTION
Fails safe: any other reason, and no reason at all, counts, so the clean-up and the warnings of Stop-OctoServiceJob
are not dropped for a reason not seen yet. Measured: a killed host gives PSRemotingTransportException (Windows and
Linux); an error of the job's script gives RemoteException.
#>
function Test-OctoJobFailedWithoutScriptError {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    if ($Job.State -ne 'Failed') { return $false }
    $scriptError = @(Get-OctoJobFailureReason -Job $Job | Where-Object { $_ -is [System.Management.Automation.RemoteException] })
    return $scriptError.Count -eq 0
}

<#
.SYNOPSIS
The reasons a job and its child jobs give for their state (exceptions; none for a job that did not fail).
#>
function Get-OctoJobFailureReason {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    @($Job.JobStateInfo.Reason) + @($Job.ChildJobs | ForEach-Object { $_.JobStateInfo.Reason }) | Where-Object { $null -ne $_ }
}

<#
.SYNOPSIS
Lists the processes below a running process (children, their children, ...), each not older than its parent; reads
only the process id, the parent link, the name and the start time (no command lines).

.DESCRIPTION
Reaches only processes still linked to the given process through running parents: a process whose own parent below
it has already ended has been handed to another parent by the OS and is not listed. Returns an object with
Processes, the listed processes. The processes are not read at one moment, so a row is listed only when the parent
it was read with has the id and the start time of the walked process (the given process, or a listed one): a process
below another process that took the id of the walked one meanwhile is not listed. The parent of a process is only
known while the start time of that process can be read (the Parent property compares the start times of the two). A
process whose start time cannot be read is left out without a note, like every process whose parent cannot be read
(every system has such processes: the first process, system processes, processes of other users), also when it runs
below the given process: the listing cannot see it, and the caller (Stop-OctoServiceJob) counts the job as not
stopped whatever the listing held.
#>
function Get-OctoProcessTree {
    param(
        [Parameter(Mandatory)] [int]$ProcessId,
        [Parameter(Mandatory)] [datetime]$StartTimeUtc
    )
    $all = foreach ($process in Get-Process -ErrorAction SilentlyContinue) {
        # The Parent property compares the start times of the two processes and gives nothing when the process's own
        # start time cannot be read, so a row has both or is left out: such a process is not known to be below anything,
        # and the listing cannot see it. The row keeps the start time of the parent it was read with.
        try {
            $parent = $process.Parent
            if (-not $parent) { continue }
            [pscustomobject]@{ ProcessId = $process.Id; ParentProcessId = $parent.Id; ParentStartTimeUtc = $parent.StartTime.ToUniversalTime(); Name = $process.ProcessName; StartTimeUtc = $process.StartTime.ToUniversalTime() }
        }
        catch { continue }
    }
    $found = [System.Collections.Generic.List[object]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ ProcessId = $ProcessId; StartTimeUtc = $StartTimeUtc })
    $visited = [System.Collections.Generic.HashSet[int]]::new()
    $null = $visited.Add($ProcessId)
    while ($queue.Count -gt 0) {
        $parent = $queue.Dequeue()
        foreach ($process in $all) {
            if ($process.ParentProcessId -ne $parent.ProcessId) { continue }
            # The parent this row was read with is the walked process itself, not a process that took its id since.
            if ([math]::Abs(($process.ParentStartTimeUtc - $parent.StartTimeUtc).TotalMilliseconds) -gt 1) { continue }
            if ($process.StartTimeUtc -lt $parent.StartTimeUtc) { continue }
            if (-not $visited.Add($process.ProcessId)) { continue }
            $found.Add($process)
            $queue.Enqueue($process)
        }
    }
    return [pscustomobject]@{ Processes = $found }
}

<#
.SYNOPSIS
Warns by job name about a process found below a host whose start time cannot be read: it could not be checked, is not
ended and may still be running. The row comes from a process list taken earlier, so the line says "was found", not
that the process runs.
#>
function Write-OctoUncheckedProcess {
    param(
        [Parameter(Mandatory)] [string]$JobName,
        [Parameter(Mandatory)] [int]$ProcessId,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name
    )
    Write-Warning "$Name (id $ProcessId) was found below the host of job $JobName, but its start time cannot be read; it could not be checked, was not ended and may still be running."
}

<#
.SYNOPSIS
Ends processes listed by Get-OctoProcessTree that still run with the listed start time, and reports each
(Stop-OctoListedProcessOnce). $true when none of the listed processes is known to be left running; the caller
(Stop-OctoServiceJob) does not call it for an empty listing.
#>
function Stop-OctoListedProcess {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [string]$JobName,
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Processes
    )
    $allEnded = $true
    foreach ($process in $Processes) {
        if (-not (Stop-OctoListedProcessOnce -JobName $JobName -ProcessId $process.ProcessId -StartTimeUtc $process.StartTimeUtc -Name $process.Name)) {
            $allEnded = $false
        }
    }
    return $allEnded
}

<#
.SYNOPSIS
Whether a listed process still runs under its id: 'Same' when a process runs there with the listed start time (UTC)
within 1 ms, 'Other' when no process runs there or one with another start time, 'Unreadable' when a process runs
there but its start time cannot be read.

.DESCRIPTION
Win32_Process gives CreationDate to the microsecond, .NET the start time in 100 ns ticks of the same kernel value
(measured 3 ticks apart for one process); 1 ms covers that and is far below the time an id needs to change hands.
Get-OctoProcessStartTimeUtc gives $null both for no process and for an unreadable start time, so Get-Process tells
the two apart afterwards. A process that is unreadable may be the listed one: the callers neither end it nor report it
as ended.
#>
function Get-OctoListedProcessState {
    param(
        [Parameter(Mandatory)] [int]$ProcessId,
        [Parameter(Mandatory)] [datetime]$StartTimeUtc
    )
    $current = Get-OctoProcessStartTimeUtc -ProcessId $ProcessId
    if ($null -eq $current) {
        $process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if (-not $process) { return 'Other' }
        if ($process -is [System.IDisposable]) { $process.Dispose() }
        return 'Unreadable'
    }
    if ([math]::Abs(($current - $StartTimeUtc).TotalMilliseconds) -le 1) { return 'Same' }
    return 'Other'
}

<#
.SYNOPSIS
Ends one listed process that still runs under its id with its listed start time and reports the outcome; $true when it
is not left running.

.DESCRIPTION
Before the end and in the check after it the start time is compared (Get-OctoListedProcessState): an id that changed
hands is not touched, and the line says that the listed process had already ended. A process whose start time cannot
be read is warned about by name, is not ended (before) or not reported as ended (after), and gives $false.
#>
function Stop-OctoListedProcessOnce {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [string]$JobName,
        [Parameter(Mandatory)] [int]$ProcessId,
        [Parameter(Mandatory)] [datetime]$StartTimeUtc,
        [Parameter(Mandatory)] [AllowEmptyString()] [string]$Name
    )
    $before = Get-OctoListedProcessState -ProcessId $ProcessId -StartTimeUtc $StartTimeUtc
    if ($before -eq 'Other') {
        Write-Host "$Name (id $ProcessId), started by the host of job $JobName, had already ended"
        return $true
    }
    if ($before -eq 'Unreadable') {
        Write-Warning "A process runs under the id $ProcessId of $Name, started by the host of job $JobName, but its start time cannot be read; it was not ended and may still be running."
        return $false
    }
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    Wait-Process -Id $ProcessId -Timeout 5 -ErrorAction SilentlyContinue
    $after = Get-OctoListedProcessState -ProcessId $ProcessId -StartTimeUtc $StartTimeUtc
    if ($after -eq 'Same') {
        Write-Warning "Could not end $Name (id $ProcessId), started by the host of job $JobName."
        return $false
    }
    if ($after -eq 'Unreadable') {
        Write-Warning "A process still runs under the id $ProcessId of $Name, started by the host of job $JobName, but its start time cannot be read; it may not have ended."
        return $false
    }
    Write-Host "Ended $Name (id $ProcessId), started by the host of job $JobName" -ForegroundColor Yellow
    return $true
}

<#
.SYNOPSIS
The rows of Win32_Process with ProcessId, ParentProcessId, Name and CreationDate (no command lines); nothing when the
list cannot be read.
#>
function Get-OctoWindowsProcessRow {
    try {
        return @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, CreationDate -ErrorAction Stop |
            Select-Object ProcessId, ParentProcessId, Name, CreationDate)
    }
    catch { return @() }
}

<#
.SYNOPSIS
Ends the processes a host process started that ended without its job (Windows) and that are still linked to it
through running parents, so none of those keeps a port.

.DESCRIPTION
Walks Win32_Process by ParentProcessId from the host's process id downwards and ends every process that is not older
than its parent (the host for the first level): Windows keeps the parent id of a process whose parent died, so a
process that only got a reused id is older than the dead parent and is skipped. The walk reaches only processes linked
to the host through running parents (and the host itself): a process whose own parent below the host has already
ended carries a parent id that is no longer in the list and is not found. Reads only ProcessId, ParentProcessId, Name
and CreationDate (local time, compared in UTC). Does nothing when a process runs under the host's id by then: the id
was reused, and processes below it are not the host's (a second guard: while Start-Octo holds the host's handle, the
id is not reused). Right before it ends a listed process, and in the check after it, it compares the start time of
the process running under that id with the listed CreationDate (Stop-OctoListedProcessOnce): an id that changed hands
is not touched, and the line says that the listed process had already ended; a process whose start time cannot be
read is warned about, not ended and not reported as ended. A row whose parent id is the host or a process the walk
found but whose CreationDate cannot be read is warned about by job name (Write-OctoUncheckedProcess), not ended and
not walked further. Warns when the host's start time is unknown (it was not found at the first sighting) or the
process list cannot be read; says so when no linked process is left below the host (the list is then read once);
reports each process it ended, or could not end. A found process can have started another one between the list and
its own end, so after the found processes were dealt with the list is read once more, only to look: a row whose
parent id is a found process and that the first list did not have under that id with the same CreationDate is
warned about by name and job name and is not ended, because the id of a found process that just ended may belong to
an unrelated process by now; such a row whose CreationDate cannot be read cannot be compared with the first list and
is warned about as not checked (Write-OctoUncheckedProcess), once: not again when the walk already reported that id;
when the second list shows another process under the id of a found one (another creation time: it took the id after
the found process ended), a row that is not older than that process is its child and is not reported;
a second list that cannot be read is warned about. The second look names only rows
directly below a found process: a process below one that appeared is covered by the warning about that one, and a
process whose own parent appeared and ended before the look is not seen, the limit the walk already has. Returns
$true when no process the walk found is known to be left running, no row below the host was left unchecked, the list
could be read again and nothing appeared below a found process.
#>
function Stop-OctoOrphanedServiceProcess {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [string]$JobName,
        [Parameter(Mandatory)] [psobject]$JobHost
    )
    if (Get-Process -Id $JobHost.ProcessId -ErrorAction SilentlyContinue) {
        Write-Warning "Another process runs under the id $( $JobHost.ProcessId ) of the host of job $JobName by now; not looking for processes the host started."
        return $false
    }
    if ($null -eq $JobHost.StartTimeUtc) {
        Write-Warning "The host of job $JobName (id $( $JobHost.ProcessId )) ended before Start-Octo saw it running; the processes it started were not looked for and may still be running."
        return $false
    }
    $processes = @(Get-OctoWindowsProcessRow)
    if ($processes.Count -eq 0) {
        Write-Warning "The process list could not be read; the processes the host of job $JobName started were not looked for and may still be running."
        return $false
    }
    # Breadth first from the host's id. Only processes linked to the host through running parents are reached: the
    # parent id of a process whose own parent below the host has already ended is no longer in the list.
    $found = [System.Collections.Generic.List[object]]::new()
    $unchecked = [System.Collections.Generic.List[object]]::new()
    $visited = [System.Collections.Generic.HashSet[int]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ ProcessId = $JobHost.ProcessId; CreationUtc = $JobHost.StartTimeUtc })
    $null = $visited.Add($JobHost.ProcessId)
    while ($queue.Count -gt 0) {
        $parent = $queue.Dequeue()
        foreach ($process in $processes) {
            if ($process.ParentProcessId -ne $parent.ProcessId) { continue }
            if ($null -eq $process.CreationDate) {
                # Linked to the walked tree, but its age cannot be checked against its parent: reported, not ended.
                if ($visited.Add([int]$process.ProcessId)) { $unchecked.Add($process) }
                continue
            }
            $creationUtc = $process.CreationDate.ToUniversalTime()
            # CreationDate is the kernel's creation time to the microsecond, the host's start time the same value read
            # through .NET; a child starts well after its parent, so no tolerance is needed.
            if ($creationUtc -lt $parent.CreationUtc) { continue }
            if (-not $visited.Add([int]$process.ProcessId)) { continue }
            $child = [pscustomobject]@{ ProcessId = [int]$process.ProcessId; CreationUtc = $creationUtc; Name = $process.Name }
            $found.Add($child)
            $queue.Enqueue($child)
        }
    }
    $allEnded = $true
    foreach ($process in $unchecked) {
        Write-OctoUncheckedProcess -JobName $JobName -ProcessId $process.ProcessId -Name $process.Name
        $allEnded = $false
    }
    if ($found.Count -eq 0) {
        if ($unchecked.Count -eq 0) { Write-Host "No process linked to the host of job $JobName through running parents is left" }
        return $allEnded
    }
    foreach ($process in $found) {
        # Ending one process can make a later one exit, and its id can then go to an unrelated process.
        if (-not (Stop-OctoListedProcessOnce -JobName $JobName -ProcessId $process.ProcessId -StartTimeUtc $process.CreationUtc -Name $process.Name)) {
            $allEnded = $false
        }
    }
    # A found process can have started another one between the list and its own end; the ones that ended cannot start
    # one any more. So the list is taken once more, only to look: a process below a found one that the first list did
    # not have is reported and not ended (the id of a process that just ended may belong to an unrelated process by
    # now, so a row below it is not known to be the host's), and the clean-up counts as incomplete. Nothing can appear
    # below the host itself: it has ended and its id is held by the handle Start-Octo keeps, so only the found
    # processes count as parents.
    $later = @(Get-OctoWindowsProcessRow)
    if ($later.Count -eq 0) {
        Write-Warning "The process list could not be read again; a process started below the host of job $JobName while its processes were ended is not known and may still be running."
        return $false
    }
    $listedBefore = @{}
    foreach ($process in $processes) { $listedBefore[[int]$process.ProcessId] = $process.CreationDate }
    $foundCreation = @{}
    foreach ($process in $found) { $foundCreation[$process.ProcessId] = $process.CreationUtc }
    $laterById = @{}
    foreach ($process in $later) { $laterById[[int]$process.ProcessId] = $process }
    $reportedUnchecked = [System.Collections.Generic.HashSet[int]]::new()
    foreach ($process in $unchecked) { $null = $reportedUnchecked.Add([int]$process.ProcessId) }
    foreach ($process in $later) {
        $parentId = [int]$process.ParentProcessId
        if (-not $foundCreation.ContainsKey($parentId)) { continue }
        $id = [int]$process.ProcessId
        if ($null -eq $process.CreationDate) {
            # It cannot be compared with the first list, so it is not known to be a process that list had: reported
            # as not checked, once.
            if ($reportedUnchecked.Add($id)) {
                Write-OctoUncheckedProcess -JobName $JobName -ProcessId $id -Name $process.Name
                $allEnded = $false
            }
            continue
        }
        # The second list shows who runs under the parent id now. A process there with another creation time than
        # the found one took the id after the found process ended: a row that is not older than that process is its
        # child, not the found process's. Without such a holder, or for a row older than it, the row is judged below.
        $holder = $laterById[$parentId]
        if ($holder -and $null -ne $holder.CreationDate) {
            $holderUtc = $holder.CreationDate.ToUniversalTime()
            if ($holderUtc -ne $foundCreation[$parentId] -and $process.CreationDate.ToUniversalTime() -ge $holderUtc) { continue }
        }
        # The first list had this process (the same id with the same creation time): it was judged there.
        if ($listedBefore.ContainsKey($id) -and $listedBefore[$id] -eq $process.CreationDate) { continue }
        Write-Warning "$( $process.Name ) (id $id) was not in the process list when it was taken and may have been started by a process the host of job $JobName had started; it was not ended and may still be running."
        $allEnded = $false
    }
    return $allEnded
}

<#
.SYNOPSIS
Stops the service jobs of Start-Octo, each within a time limit, and returns.

.DESCRIPTION
In the order of -Jobs: a job that still reads Running while its host process no longer runs gets no stop call (it
would block). Every other job gets StopJob() within -StopTimeoutSeconds (Invoke-OctoJobStop). A stop call that fails
is reported by name, its host is left alone and the job counts as not stopped. A stop that does not return in time
is reported by name, the host is read again (it may be known by now) and the job's host process is ended (a job
whose host is not known by then, without a report or with a reported process that is not known to be a child of
Start-Octo, is reported and nothing is ended for it); on Linux
and macOS the processes below the host are listed first, while it still runs, and the host's state is read again
after the listing: a host that ended during the listing is not ended (its id may belong to another process by then),
and what was listed while it ran is still ended by the clean-up, each process with its own check. Between a
start-time check and the end that follows it the id is not held (only a host on Windows is held, by its handle), so a
change of hands in that short time is not excluded; that holds for the host ended at the limit on Linux and macOS and
for every listed process. A
host whose process runs but whose start time cannot be read, before or after the listing, is reported and not ended,
and nothing of the listing is ended. A host that still runs after the end is reported and left
alone. A job that failed without an error of its script (Test-OctoJobFailedWithoutScriptError) is reported by name
and counts as not stopped unless its host is known to be gone: while its host is not known, while its host process
still runs (the host is not ended), and while a process runs under the host's id with a start time that cannot be
read. Then the clean-up runs for the jobs skipped above, the jobs whose host the stop ended or
found ended, and the jobs that failed without an error of their script while their host is gone: on Windows the
processes the host started that are still linked to it through running parents are ended and the process list is
looked at once more (Stop-OctoOrphanedServiceProcess); on Linux and macOS the listed processes are ended (a process
of the listing whose start time cannot be read by then is reported and not ended) and, once all of them ended or
when nothing was listed, a
warning by job name says that a process that was not in the listing is not known and may still be running, and the
job counts as not dealt with: the listing holds only processes whose start time could be read while the host ran
(the parent of a process is not known otherwise) and nothing links a later process to the host, so it cannot confirm
that nothing is left; for the other jobs, whose processes lost the
link to their dead parent, a warning names the job. A job that failed by its script, completed or stopped gets no
clean-up. Waits at most -WaitTimeoutSeconds for the jobs whose
stop call returned; it never waits for a job with a gone host. A job whose stop call returned but that is not in a
final state (Completed, Failed, Stopped) after the wait is reported by name and counts as not stopped. Finally
releases the host identities of all -Jobs (Remove-OctoJobHostIdentity).
Returns $true when every job was dealt with: stopped, or its host gone and the processes the clean-up found ended,
with none below the host left unchecked and none that appeared since (on Linux and macOS never a job whose host the
stop ended at the limit or found ended); $false when any job's services may still be running (the
warnings above say which).
#>
function Stop-OctoServiceJob {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs,
        [int]$StopTimeoutSeconds = $script:OctoJobStopTimeoutSeconds,
        [int]$WaitTimeoutSeconds = $script:OctoJobWaitTimeoutSeconds
    )
    $stopped = [System.Collections.Generic.List[object]]::new()
    $cleanUp = [System.Collections.Generic.List[object]]::new()
    $allDealtWith = $true
    foreach ($job in $Jobs) {
        $jobHost = Get-OctoJobHost -Job $job
        if ($job.State -eq 'Running' -and $jobHost -and -not (Test-OctoJobHostAlive -JobHost $jobHost)) {
            Write-Host "Not stopping job $( $job.Name ): its host process (id $( $jobHost.ProcessId )) ended"
            $cleanUp.Add([pscustomobject]@{ Job = $job; JobHost = $jobHost; Listed = $null })
            continue
        }
        Write-Host "Stopping job $( $job.Name )"
        $outcome = Invoke-OctoJobStop -Job $job -TimeoutSeconds $StopTimeoutSeconds
        if ($outcome -eq 'Stopped') {
            $stopped.Add($job)
            if (Test-OctoJobFailedWithoutScriptError -Job $job) {
                # Read again: a host that was not known before the call may be known by now.
                $lostHost = Get-OctoJobHost -Job $job
                if (-not $lostHost) {
                    Write-Warning "Job $( $job.Name ) failed without an error of its script, and its host process is not known; its services may still be running."
                    $allDealtWith = $false
                }
                else {
                    $lostHostState = Get-OctoJobHostState -JobHost $lostHost
                    if ($lostHostState -eq 'Gone') {
                        $cleanUp.Add([pscustomobject]@{ Job = $job; JobHost = $lostHost; Listed = $null })
                    }
                    elseif ($lostHostState -eq 'Unreadable') {
                        Write-Warning "Job $( $job.Name ) failed without an error of its script; a process runs under the id $( $lostHost.ProcessId ) of its host, but its start time cannot be read, so the host could not be checked; its services may still be running."
                        $allDealtWith = $false
                    }
                    else {
                        Write-Warning "Job $( $job.Name ) failed without an error of its script while its host process (id $( $lostHost.ProcessId )) still runs; its services may still be running."
                        $allDealtWith = $false
                    }
                }
            }
            continue
        }
        if ($outcome -eq 'Failed') {
            Write-Warning "The stop of job $( $job.Name ) failed; its services may still be running."
            $allDealtWith = $false
            continue
        }
        # Read again: a host that was not known before the call may be known by now.
        $jobHost = Get-OctoJobHost -Job $job
        if (-not $jobHost) {
            Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s and its host process is not known; its services may still be running."
            $allDealtWith = $false
            continue
        }
        $listed = $null
        $hostState = Get-OctoJobHostState -JobHost $jobHost
        if ($hostState -eq 'Alive' -and -not $IsWindows) {
            # The processes below the host lose their link to it once it ended: list them while it runs. The listing
            # takes time and nothing holds the host's id here (on Windows the kept handle does), so the host may have
            # ended meanwhile and its id may belong to another process: its state is read again right before the end.
            $listed = Get-OctoProcessTree -ProcessId $jobHost.ProcessId -StartTimeUtc $jobHost.StartTimeUtc
            $hostState = Get-OctoJobHostState -JobHost $jobHost
        }
        if ($hostState -eq 'Unreadable') {
            Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s; a process runs under the id $( $jobHost.ProcessId ) of its host, but its start time cannot be read, so it is not ended; its services may still be running."
            $allDealtWith = $false
            continue
        }
        if ($hostState -eq 'Alive') {
            Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s; ending its host process (id $( $jobHost.ProcessId ))."
            Stop-Process -Id $jobHost.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $jobHost.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
            if (Test-OctoJobHostAlive -JobHost $jobHost) {
                Write-Warning "The host process of job $( $job.Name ) (id $( $jobHost.ProcessId )) could not be ended; its services may still be running."
                $allDealtWith = $false
                continue
            }
        }
        else {
            Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s; its host process (id $( $jobHost.ProcessId )) had already ended."
        }
        $cleanUp.Add([pscustomobject]@{ Job = $job; JobHost = $jobHost; Listed = $listed })
    }
    foreach ($gone in $cleanUp) {
        if ($IsWindows) {
            $ended = Stop-OctoOrphanedServiceProcess -JobName $gone.Job.Name -JobHost $gone.JobHost
        }
        elseif ($null -ne $gone.Listed) {
            if ($gone.Listed.Processes.Count -eq 0) {
                # Nothing was listed while the host ran. That is no proof that nothing runs, and the warning says so.
                Write-Warning "No process was listed below the host of job $( $gone.Job.Name ) while it ran; a process that was not in the listing is not known to Start-Octo and may still be running."
                $ended = $false
            }
            else {
                $ended = Stop-OctoListedProcess -JobName $gone.Job.Name -Processes $gone.Listed.Processes
                if ($ended) {
                    # The listing is a snapshot taken while the host ran: nothing links a later process to the host,
                    # and a process whose start time could not be read was not listed. So the job is not known to be
                    # dealt with, whatever the listing held.
                    Write-Warning "The processes listed below the host of job $( $gone.Job.Name ) while it ran were ended; a process that was not in the listing is not known to Start-Octo and may still be running."
                    $ended = $false
                }
            }
        }
        else {
            Write-Warning "The host process of job $( $gone.Job.Name ) ended without its job; services it started may still be running (they cannot be found from the ended host on this OS)."
            $ended = $false
        }
        if (-not $ended) { $allDealtWith = $false }
    }
    if ($stopped.Count -gt 0) {
        Wait-Job -Job $stopped -Timeout $WaitTimeoutSeconds | Out-Null
        foreach ($job in $stopped) {
            # Its stop call returned, but a job that is not in a final state by now is not known to be stopped.
            if ($job.State -notin 'Completed', 'Failed', 'Stopped') {
                Write-Warning "Job $( $job.Name ) did not reach a final state within $WaitTimeoutSeconds s after its stop call returned (state $( $job.State )); its services may still be running."
                $allDealtWith = $false
            }
        }
    }
    foreach ($job in $Jobs) { Remove-OctoJobHostIdentity -Job $job }
    return $allDealtWith
}

Export-ModuleMember -Function @('Start-Octo')