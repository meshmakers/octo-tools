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
In both modes a job counts as ended when its state is no longer Running or when its host process (the pwsh
that runs the job, which reports its process id and start time when the job starts) no longer runs; the
job is then reported by name and the remaining services are stopped. The stop calls no stop on a job whose host
process ended and limits every other stop to 30 s: a job that does not stop in time is reported, its host
process is ended and the stop goes on. On Windows the processes a host that ended without its job had started
are ended, so none of them keeps a port; on Linux and macOS a warning names the job whose services may still be
running. Start-Octo then waits at most 30 s for the stopped jobs and returns.

.PARAMETER mcpService
If set to $true, the MCP Service will be started if the octo-mcp-service directory exists locally. If set to $false, it will not be started. Defaults to $true.

.PARAMETER aiService
If set to $true, the AI Service will be started if the octo-ai-services directory exists locally. If set to $false, it will not be started. Defaults to $true.

.PARAMETER s3Store
If set to $true (default) and the local S3 store of the kind cluster is installed and answers on its host port, the Bot Service starts with the S3 artifact store settings (provider, host endpoint, bucket, credential read from the cluster Secret, and the second endpoint under which CrateDB reaches the store). Without the store, or with $false, the bot keeps its file system artifact store. Nothing is printed of the credential. See kubernetes/README.md, "Local S3 store".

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
    $publishVersion = "net10.0"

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
        Wait-OctoServicePort -Port 5002 -Name 'IdentityServices' -IsRunning { $identityJob.State -eq 'Running' }.GetNewClosure() | Out-Null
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
            Wait-OctoServicePort -Port 5000 -Name 'AssetRepositoryServices' -IsRunning { $assetRepoJob.State -eq 'Running' }.GetNewClosure() | Out-Null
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
    Stop-OctoServiceJob -Jobs $jobs
    Write-Host "Jobs stopped"

    Get-ServiceStatus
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
# public member with the host's process id, so every service job reports its own host first (Start-OctoServiceJob)
# and the poll and the stop below judge the host by that report.

# Tag of the information record each service job writes first: its host's process id and start time.
$script:OctoJobHostReportTag = 'OctoJobHost'
# Time limit of one job's StopJob() call; a healthy job stops in well under a second.
$script:OctoJobStopTimeoutSeconds = 30
# Time limit for the jobs that were stopped normally to reach their final state.
$script:OctoJobWaitTimeoutSeconds = 30
# A process counts as the job's host only when its start time equals the reported one within this tolerance. Both
# sides read the same clock value of the same process, so they match exactly in practice; one second still keeps a
# process apart that reused the id later, as a new process cannot get the id before the host has ended.
$script:OctoJobHostStartToleranceMilliseconds = 1000

# The first statements of every service job: report the host's process id and start time on the job's information
# stream. The record stays in $job.ChildJobs[0].Information (Receive-Job does not remove it there), so no file is
# left behind and nothing from an earlier run can be mistaken for this run. Receive-Job passes the record on to the
# information stream, which the console does not show by default; the message is plain text so that it reads well
# where it is shown.
$script:OctoJobHostReportScript = @'
$octoJobHostProcess = [System.Diagnostics.Process]::GetCurrentProcess()
Write-Information -MessageData "Job host process $PID, start time (UTC ticks) $($octoJobHostProcess.StartTime.ToUniversalTime().Ticks)" -Tags 'OctoJobHost'
$octoJobHostProcess.Dispose()
Remove-Variable -Name octoJobHostProcess
'@
$script:OctoJobHostReportPattern = '^Job host process (\d+), start time \(UTC ticks\) (\d+)$'

<#
.SYNOPSIS
Starts a service job of Start-Octo whose script block first reports its host process (AB#9925).

.DESCRIPTION
Inserts the host report into the text of -ScriptBlock right after its param block (at the start when it has none),
so the report is the job's first action, and starts the result with Start-Job. The report is a record on the job's information stream: process id and start time (UTC ticks) of the job's
host process, read by Get-OctoJobHost. -InputObject is passed on only when given (Start-Service reads it as $input).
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
    if ($ast.BeginBlock -or $ast.ProcessBlock -or $ast.DynamicParamBlock -or $ast.EndBlock.Unnamed -eq $false) {
        throw "Start-OctoServiceJob takes a script block without begin, process, dynamicparam or named end blocks."
    }
    # The script block's own text without its braces; the report goes in right after the param block (at the start
    # without one), so the param block stays first and exists once, and the body keeps its statements and comments.
    $text = $ast.Extent.Text
    $textStart = $ast.Extent.StartOffset
    if ($text.StartsWith('{') -and $text.EndsWith('}')) {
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
Returns the host process a service job reported (process id, start time in UTC), or $null before or without a report.
#>
function Get-OctoJobHost {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    if ($Job.ChildJobs.Count -eq 0) { return $null }
    $records = $Job.ChildJobs[0].Information
    # Read by index: enumerating does not consume the records, but the job may add records meanwhile.
    for ($i = 0; $i -lt $records.Count; $i++) {
        $record = $records[$i]
        if ($record.Tags -contains $script:OctoJobHostReportTag -and "$($record.MessageData)" -match $script:OctoJobHostReportPattern) {
            return [pscustomobject]@{
                ProcessId    = [int]$Matches[1]
                StartTimeUtc = [datetime]::new([long]$Matches[2], [System.DateTimeKind]::Utc)
            }
        }
    }
    return $null
}

<#
.SYNOPSIS
Whether the reported host process still runs: a process with its id exists and started at the reported time.
#>
function Test-OctoJobHostAlive {
    param([Parameter(Mandatory)] [psobject]$JobHost)
    $process = Get-Process -Id $JobHost.ProcessId -ErrorAction SilentlyContinue
    if (-not $process) { return $false }
    try {
        $startTimeUtc = $process.StartTime.ToUniversalTime()
    }
    catch {
        # The start time of a process of another user cannot be read; the host was a process of this user.
        return $false
    }
    finally { $process.Dispose() }
    return [math]::Abs(($startTimeUtc - $JobHost.StartTimeUtc).TotalMilliseconds) -le $script:OctoJobHostStartToleranceMilliseconds
}

<#
.SYNOPSIS
Whether a job's host process reported and no longer runs. $false for a job whose host did not report.
#>
function Test-OctoJobHostGone {
    param([Parameter(Mandatory)] [System.Management.Automation.Job]$Job)
    $jobHost = Get-OctoJobHost -Job $Job
    return ($null -ne $jobHost) -and -not (Test-OctoJobHostAlive -JobHost $jobHost)
}

<#
.SYNOPSIS
Returns the first service job that ended - its state is not Running or its host process no longer runs - or $null.
#>
function Get-OctoEndedServiceJob {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs)
    foreach ($job in $Jobs) {
        if ($job.State -ne 'Running' -or (Test-OctoJobHostGone -Job $job)) {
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
    Receive-Job $Job | Write-Output
    Write-Host "========================================" -ForegroundColor Red
    Write-Host ""
}

<#
.SYNOPSIS
Prints the state of every service job; a Running job whose host process ended says so.
#>
function Write-OctoServiceJobStatus {
    param([Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs)
    foreach ($job in $Jobs) {
        if ($job.State -eq 'Running' -and (Test-OctoJobHostGone -Job $job)) {
            Write-Host "Status job $( $job.Name ): host process ended (the job still reads Running)"
        }
        else {
            Write-Host "Status job $( $job.Name ): $( $job.State )"
        }
    }
}

<#
.SYNOPSIS
Calls StopJob() of a job with a time limit; $true when it returned in time.

.DESCRIPTION
The call runs in a runspace of its own, so the caller is free after -TimeoutSeconds. A call that did not return is
left running there: it returns by itself once the job reaches a final state and holds up neither Start-Octo nor the
exit of the process.
#>
function Invoke-OctoJobStop {
    param(
        [Parameter(Mandatory)] [System.Management.Automation.Job]$Job,
        [Parameter(Mandatory)] [int]$TimeoutSeconds
    )
    $powershell = [powershell]::Create()
    $null = $powershell.AddScript('param($job) $job.StopJob()').AddArgument($Job)
    $call = $powershell.BeginInvoke()
    if (-not $call.AsyncWaitHandle.WaitOne([TimeSpan]::FromSeconds($TimeoutSeconds))) {
        return $false
    }
    try { $powershell.EndInvoke($call) | Out-Null }
    catch { Write-Warning "Stopping job $( $Job.Name ) failed: $( $_.Exception.Message )" }
    finally { $powershell.Dispose() }
    return $true
}

<#
.SYNOPSIS
Ends the processes a host process started that ended without its job (Windows), so none of them keeps a port.

.DESCRIPTION
Walks Win32_Process by ParentProcessId from the host's process id downwards and ends every process that is not older
than its parent (the host for the first level): Windows keeps the parent id of a process whose parent died, so a
process that only got a reused id is older than the dead parent and is skipped. Reads only ProcessId,
ParentProcessId, Name and CreationDate. Does nothing when a process runs under the host's id by then: the id was
reused, and processes below it are not the host's.
#>
function Stop-OctoOrphanedServiceProcess {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [string]$JobName,
        [Parameter(Mandatory)] [psobject]$JobHost
    )
    if (Get-Process -Id $JobHost.ProcessId -ErrorAction SilentlyContinue) {
        Write-Warning "Another process runs under the id $( $JobHost.ProcessId ) of the host of job $JobName by now; not looking for processes the host started."
        return
    }
    $processes = @(Get-CimInstance -ClassName Win32_Process -Property ProcessId, ParentProcessId, Name, CreationDate -ErrorAction SilentlyContinue |
        Select-Object ProcessId, ParentProcessId, Name, CreationDate)
    $tolerance = [TimeSpan]::FromMilliseconds($script:OctoJobHostStartToleranceMilliseconds)
    $found = [System.Collections.Generic.List[object]]::new()
    $visited = [System.Collections.Generic.HashSet[int]]::new()
    $queue = [System.Collections.Generic.Queue[object]]::new()
    $queue.Enqueue([pscustomobject]@{ ProcessId = $JobHost.ProcessId; CreationUtc = $JobHost.StartTimeUtc })
    $null = $visited.Add($JobHost.ProcessId)
    while ($queue.Count -gt 0) {
        $parent = $queue.Dequeue()
        foreach ($process in $processes) {
            if ($process.ParentProcessId -ne $parent.ProcessId -or $null -eq $process.CreationDate) { continue }
            $creationUtc = $process.CreationDate.ToUniversalTime()
            if ($creationUtc -lt $parent.CreationUtc - $tolerance) { continue }
            if (-not $visited.Add([int]$process.ProcessId)) { continue }
            $child = [pscustomobject]@{ ProcessId = [int]$process.ProcessId; CreationUtc = $creationUtc; Name = $process.Name }
            $found.Add($child)
            $queue.Enqueue($child)
        }
    }
    foreach ($process in $found) {
        Stop-Process -Id $process.ProcessId -Force -ErrorAction SilentlyContinue
        Write-Host "Ended $( $process.Name ) (id $( $process.ProcessId )), started by the host of job $JobName" -ForegroundColor Yellow
    }
}

<#
.SYNOPSIS
Stops the service jobs of Start-Octo, each within a time limit, and returns.

.DESCRIPTION
In the order of -Jobs: a job whose host process no longer runs gets no stop call (it would block). Every other job
gets StopJob() within -StopTimeoutSeconds; a stop that does not return in time is reported by name, the job's host
process is ended (only while the reported one still runs) and the job counts as one with a gone host. Then, for
every gone host whose job did not end by itself (state not Completed or Stopped): on Windows the processes it
started are ended (Stop-OctoOrphanedServiceProcess); on Linux and macOS, where such a process loses the link to its
dead parent, a warning names the job. Finally waits at most -WaitTimeoutSeconds for the jobs that were stopped
normally; it never waits for a job with a gone host.
#>
function Stop-OctoServiceJob {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseShouldProcessForStateChangingFunctions', '', Justification = 'Internal helper of Start-Octo, which has no -WhatIf either')]
    param(
        [Parameter(Mandatory)] [AllowEmptyCollection()] [object[]]$Jobs,
        [int]$StopTimeoutSeconds = $script:OctoJobStopTimeoutSeconds,
        [int]$WaitTimeoutSeconds = $script:OctoJobWaitTimeoutSeconds
    )
    $stopped = [System.Collections.Generic.List[object]]::new()
    $goneHosts = [System.Collections.Generic.List[object]]::new()
    foreach ($job in $Jobs) {
        $jobHost = Get-OctoJobHost -Job $job
        if ($jobHost -and -not (Test-OctoJobHostAlive -JobHost $jobHost)) {
            Write-Host "Not stopping job $( $job.Name ): its host process (id $( $jobHost.ProcessId )) ended"
            $goneHosts.Add([pscustomobject]@{ Job = $job; JobHost = $jobHost; TimedOut = $false })
            continue
        }
        Write-Host "Stopping job $( $job.Name )"
        if (Invoke-OctoJobStop -Job $job -TimeoutSeconds $StopTimeoutSeconds) {
            $stopped.Add($job)
            continue
        }
        if (-not $jobHost) {
            Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s and did not report its host process; its services may still be running."
            continue
        }
        Write-Warning "Job $( $job.Name ) did not stop within $StopTimeoutSeconds s; ending its host process (id $( $jobHost.ProcessId ))."
        if (Test-OctoJobHostAlive -JobHost $jobHost) {
            Stop-Process -Id $jobHost.ProcessId -Force -ErrorAction SilentlyContinue
            Wait-Process -Id $jobHost.ProcessId -Timeout 10 -ErrorAction SilentlyContinue
        }
        $goneHosts.Add([pscustomobject]@{ Job = $job; JobHost = $jobHost; TimedOut = $true })
    }
    foreach ($gone in $goneHosts) {
        if (-not $gone.TimedOut -and $gone.Job.State -in 'Completed', 'Stopped') { continue }
        if ($IsWindows) {
            Stop-OctoOrphanedServiceProcess -JobName $gone.Job.Name -JobHost $gone.JobHost
        }
        else {
            Write-Warning "The host process of job $( $gone.Job.Name ) ended without its job; services it started may still be running (they cannot be found from the ended host on this OS)."
        }
    }
    if ($stopped.Count -gt 0) {
        Wait-Job -Job $stopped -Timeout $WaitTimeoutSeconds | Out-Null
    }
}

Export-ModuleMember -Function @('Start-Octo')