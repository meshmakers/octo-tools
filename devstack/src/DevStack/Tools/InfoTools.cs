using System.ComponentModel;
using System.Text.Json.Nodes;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Discovery;
using Meshmakers.Octo.DevStack.Runtime;
using ModelContextProtocol.Server;

namespace Meshmakers.Octo.DevStack.Tools;

public sealed record InfraStatusResult(bool Success, int ExitCode, JsonNode? Data, string? OutputTail)
{
    /// <summary>Why the status could not be read (which step failed or timed out) and what to do next; null on success.</summary>
    [System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
    public string? Reason { get; init; }

    /// <summary>The Docker VM: memory, CPUs, kind, and its free disk (diskFreeGb) when the kind node answers.</summary>
    [System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
    public DockerVmInfo? Docker { get; init; }

    /// <summary>The Docker VM's disk is below diskSpace.warnFreeGb (CrateDB and MongoDB data live there).</summary>
    [System.Text.Json.Serialization.JsonIgnore(Condition = System.Text.Json.Serialization.JsonIgnoreCondition.WhenWritingNull)]
    public string? DiskWarning { get; init; }
}

/// <summary>The workspace (base lanes, lanes, worktrees) and the kind infrastructure.</summary>
[McpServerToolType]
public sealed class InfoTools(ConfigStore store, DockerVm? docker = null, IPwshRunner? pwsh = null)
{
    /// <summary>The whole Get-OctoKubernetesStatus run (pwsh, profile, its probes with 5 s each); beyond it the answer says so.</summary>
    internal static TimeSpan StatusTimeout { get; set; } = TimeSpan.FromSeconds(60);

    [McpServerTool(Name = "workspace_list", ReadOnly = true)]
    [Description("Lists the workspace below rootPath: the base lane (isBaseLane; the checkout every lane starts from), other base lane folders " +
                 "(folders with Octo.User.props) and the lanes (lane = its name, base = its base lane), each with the git worktrees in it (wt-* " +
                 "folders, .claude/worktrees): repo, branch, which configured services run from that repo, and for which configurations it " +
                 "has a bin folder. A lane's worktree runs in the shared stack with overrides.<service>.source = 'lane:<name>'; another " +
                 "worktree with its relativeToBaseLane as source. Read-only.")]
    public List<CheckoutInfo> Workspace() => ToolGuard.Run(() => CheckoutDiscovery.Discover(store.Load()));

    [McpServerTool(Name = "infra_status", ReadOnly = true)]
    [Description("Shows the status of the local kind infrastructure every stack shares (MongoDB, CrateDB, RabbitMQ pods, Helm releases, host " +
                 "ports) via Get-OctoKubernetesStatus -SkipS3Probe -Json, and the Docker VM (docker: memory, CPUs, diskFreeGb of its disk, which " +
                 "holds the CrateDB and MongoDB data; diskWarning below diskSpace.warnFreeGb). Fails fast with a reason: Docker not running " +
                 "answers within about 10 s (step docker), a kind that does not answer or is missing gives step kind, an API server that does not answer within about 15 s (step apiServer, every kubectl " +
                 "call has a request timeout); success=false always carries 'reason' with the next step. The infrastructure itself is not " +
                 "managed by this server. hostPorts compares the host ports of the kind node with the ones Docker published: a missing port, or on " +
                 "Windows one in an excluded port range, is named with the fix (step hostPorts); hostPorts.note names a cluster that still has a " +
                 "random API port. Read-only.")]
    public Task<InfraStatusResult> Infra(
        [Description("Return the full pod objects instead of name/phase/ready/restarts/images (large).")] bool full = false,
        CancellationToken cancellationToken = default) =>
        ToolGuard.Run(async () =>
        {
            var config = store.Load();
            // a Docker engine that does not run answers here within docker's own 5 s, before pwsh and kubectl wait on it.
            var vm = docker?.Refresh();
            if (vm is { Available: false })
            {
                return new InfraStatusResult(false, -1, null, null)
                {
                    Reason = "Docker engine not reachable (docker info did not answer). Start Docker Desktop (or the Docker engine), wait until it runs, then call infra_status again.",
                    Docker = vm
                };
            }

            var result = await (pwsh ?? new PwshProcessRunner()).RunAsync(ServicePlanner.OctoToolsPath(config), "Get-OctoKubernetesStatus -SkipS3Probe -Json",
                new PwshRunOptions { Timeout = StatusTimeout }, cancellationToken);
            return Interpret(result, full, vm, config.DiskSpace.WarnFreeGb, StatusTimeout);
        });

    /// <summary>The answer of a Get-OctoKubernetesStatus run (pure): never success=false without a reason, never an empty answer.</summary>
    internal static InfraStatusResult Interpret(PwshResult result, bool full, DockerVmInfo? vm, double warnFreeGb, TimeSpan timeout)
    {
        var json = PwshRunner.ExtractOctoJson(result.Output);
        var data = json?["data"]?.DeepClone();
        if (data is JsonObject obj && !full)
        {
            SummarizePods(obj);
        }

        string? reason = null;
        if (data?["reason"]?.GetValue<string>() is { } stepReason)
        {
            // The cmdlet stopped at a step that did not answer (docker, kind, apiServer) and said why.
            reason = data["nextStep"]?.GetValue<string>() is { } next ? $"{stepReason} {next}" : stepReason;
        }
        else if (result.TimedOut || result.IdleTimedOut)
        {
            reason = $"Get-OctoKubernetesStatus gave no answer within {timeout.TotalSeconds:0} s (a docker, kind, kubectl or helm call hung). " +
                     "Check that Docker Desktop runs and answers (docker info), then call infra_status again.";
        }
        else if (json == null)
        {
            reason = $"Get-OctoKubernetesStatus returned no JSON (exit code {result.ExitCode}); outputTail shows its last lines. " +
                     "Check the octo-tools checkout of the daemon (setup_check) and that Docker runs.";
        }
        else if (data?["clusterExists"]?.GetValue<bool>() == false)
        {
            reason = "The kind cluster does not exist: Install-OctoKubernetes creates it.";
        }

        var tail = json == null ? PwshRunner.Tail(result.Output, 40) : null;
        return new InfraStatusResult(result.ExitCode == 0 && json != null && reason == null, result.ExitCode, data,
            string.IsNullOrWhiteSpace(tail) ? null : tail)
        {
            Reason = reason ?? (result.ExitCode != 0 ? $"Get-OctoKubernetesStatus ended with exit code {result.ExitCode}." : null),
            Docker = vm,
            DiskWarning = vm?.DiskFreeGb is { } free && free < warnFreeGb
                ? string.Create(System.Globalization.CultureInfo.InvariantCulture,
                    $"The Docker VM has {free:0.#} GiB disk free (below diskSpace.warnFreeGb {warnFreeGb:0.#}); CrateDB and MongoDB lose their data when it runs full. Free space: docker image prune -a (not docker system prune: it also deletes stopped containers, such as the backup of a moved cluster), or enlarge the disk (Docker Desktop: Settings > Resources).")
                : null
        };
    }

    /// <summary>Replaces the full pod objects (~80 KB) by name, phase, ready, restarts and image per pod.</summary>
    internal static void SummarizePods(JsonObject data)
    {
        if (data["pods"] is not JsonObject pods)
        {
            return;
        }

        var summary = new JsonObject();
        foreach (var (ns, list) in pods)
        {
            var rows = new JsonArray();
            foreach (var pod in list as JsonArray ?? [])
            {
                var statuses = pod?["status"]?["containerStatuses"] as JsonArray ?? [];
                rows.Add(new JsonObject
                {
                    ["name"] = pod?["metadata"]?["name"]?.GetValue<string>(),
                    ["phase"] = pod?["status"]?["phase"]?.GetValue<string>(),
                    ["ready"] = statuses.Count > 0 && statuses.All(c => c?["ready"]?.GetValue<bool>() == true),
                    ["restarts"] = statuses.Sum(c => c?["restartCount"]?.GetValue<int>() ?? 0),
                    ["images"] = new JsonArray(statuses.Select(c => (JsonNode?)JsonValue.Create(c?["image"]?.GetValue<string>())).ToArray())
                });
            }

            summary[ns] = rows;
        }

        data["pods"] = summary;
    }
}
