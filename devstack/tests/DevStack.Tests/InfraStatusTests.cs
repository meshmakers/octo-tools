using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Runtime;
using Meshmakers.Octo.DevStack.Tools;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     infra_status fails fast with a reason when Docker is down, when the status cmdlet times out or returns no JSON,
///     and it shows the Docker VM's free disk. docker and pwsh are fakes; nothing touches the real Docker engine.
/// </summary>
public sealed class InfraStatusTests : IDisposable
{
    private readonly TestCheckout _checkout = new();

    public void Dispose() => _checkout.Dispose();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public async Task Docker_down_answers_at_once_with_a_reason_and_never_starts_pwsh()
    {
        var store = _checkout.WriteConfig("""
                                            alpha:
                                              repo: octo-a
                                              command: pwsh
                                          """);
        var pwsh = new FakePwsh();
        // The docker calls of one look at the engine, counted on a VM of its own.
        var oneLook = 0;
        new DockerVm(store, _ =>
        {
            oneLook++;
            return (1, "Cannot connect to the Docker daemon");
        }).Refresh();
        var probes = 0;
        var docker = new DockerVm(store, _ =>
        {
            probes++;
            return (1, "Cannot connect to the Docker daemon");
        });

        var result = await new InfoTools(store, docker, pwsh).Infra(cancellationToken: Ct);

        // At once means: one look at the engine, no retry, and nothing that waits on the Docker that is down; no time is
        // asserted.
        result.Success.Should().BeFalse();
        result.Reason.Should().StartWith("Docker engine not reachable").And.Contain("Start Docker Desktop");
        oneLook.Should().BePositive();
        probes.Should().Be(oneLook, "the engine is looked at once, not again and again");
        pwsh.Calls.Should().BeEmpty("no pwsh and no kubectl wait on a Docker that is down");
    }

    [Theory]
    [InlineData(true, "no answer within 60 s")]
    [InlineData(false, "returned no JSON (exit code 1)")]
    public async Task With_docker_up_the_status_run_gets_the_timeout_and_a_run_without_json_has_a_reason(bool timedOut, string reason)
    {
        var store = _checkout.WriteConfig("""
                                            alpha:
                                              repo: octo-a
                                              command: pwsh
                                          """);
        var pwsh = new FakePwsh
        {
            Build = (_, _, _) => Task.FromResult(timedOut ? new PwshResult(-1, "", TimedOut: true, Canceled: false) : new PwshResult(1, "something broke\n", false, false))
        };
        var docker = new DockerVm(store, args => args.StartsWith("info", StringComparison.Ordinal) ? (0, """{"NCPU":8,"MemTotal":16745033728}""") : (0, ""));

        var result = await new InfoTools(store, docker, pwsh).Infra(cancellationToken: Ct);

        var (body, options) = pwsh.Calls.Should().ContainSingle().Which;
        body.Should().Contain("Get-OctoKubernetesStatus -SkipS3Probe -Json");
        options.Timeout.Should().Be(TimeSpan.FromSeconds(60), "the status run is limited, so a hanging cmdlet cannot hang infra_status");
        result.Success.Should().BeFalse();
        result.Reason.Should().Contain(reason);
    }

    [Fact]
    public void A_timed_out_run_without_json_names_the_timeout()
    {
        var result = InfoTools.Interpret(new PwshResult(-1, "", TimedOut: true, Canceled: false), false, null, 60, TimeSpan.FromSeconds(60));

        result.Success.Should().BeFalse();
        result.Reason.Should().Contain("no answer within 60 s");
        result.OutputTail.Should().BeNull("an empty tail is left out, the reason says what happened");
    }

    [Fact]
    public void A_run_without_json_has_a_reason_and_its_tail()
    {
        var result = InfoTools.Interpret(new PwshResult(1, "something broke\n", false, false), false, null, 60, TimeSpan.FromSeconds(60));

        result.Success.Should().BeFalse();
        result.Reason.Should().Contain("returned no JSON (exit code 1)");
        result.OutputTail.Should().Contain("something broke");
    }

    [Fact]
    public void The_cmdlets_step_reason_and_next_step_reach_the_answer()
    {
        var output = FakePwsh.Ok("Get-OctoKubernetesStatus",
            """{"dockerReachable":true,"clusterExists":true,"apiServerReachable":false,"step":"apiServer","reason":"The API server of the kind cluster 'kind' did not answer within 5 s (Docker runs).","nextStep":"Check the kind node container."}""").Output;

        var result = InfoTools.Interpret(new PwshResult(0, output, false, false), false, null, 60, TimeSpan.FromSeconds(60));

        result.Success.Should().BeFalse();
        result.Reason.Should().Be("The API server of the kind cluster 'kind' did not answer within 5 s (Docker runs). Check the kind node container.");
    }

    [Fact]
    public void Missing_host_ports_fail_the_status_although_the_api_server_answers_and_reach_the_answer()
    {
        var output = FakePwsh.Ok("Get-OctoKubernetesStatus",
            """{"dockerReachable":true,"clusterExists":true,"apiServerReachable":true,"pods":{},"hostPorts":{"missing":[{"name":"mongodb","hostPort":27017}]},"step":"hostPorts","reason":"Docker published only 8 of the 9 host ports of kind-control-plane; missing: 27017 (mongodb).","nextStep":"Restart Docker Desktop."}""").Output;

        var result = InfoTools.Interpret(new PwshResult(0, output, false, false), false, null, 60, TimeSpan.FromSeconds(60));

        result.Success.Should().BeFalse();
        result.Reason.Should().Be("Docker published only 8 of the 9 host ports of kind-control-plane; missing: 27017 (mongodb). Restart Docker Desktop.");
        result.Data!["hostPorts"]!["missing"]![0]!["hostPort"]!.GetValue<int>().Should().Be(27017);
    }

    [Fact]
    public void A_healthy_status_succeeds_and_warns_about_a_full_docker_disk()
    {
        var output = FakePwsh.Ok("Get-OctoKubernetesStatus", """{"dockerReachable":true,"clusterExists":true,"apiServerReachable":true,"pods":{}}""").Output;
        var vm = new DockerVmInfo(true, 16, 8, "Docker Desktop", true, 12, 6, null, DateTimeOffset.Now) { DiskFreeGb = 22.5, DiskTotalGb = 250 };

        var result = InfoTools.Interpret(new PwshResult(0, output, false, false), false, vm, 60, TimeSpan.FromSeconds(60));

        result.Success.Should().BeTrue();
        result.Reason.Should().BeNull();
        result.Docker!.DiskFreeGb.Should().Be(22.5);
        result.DiskWarning.Should().Contain("22.5 GiB disk free (below diskSpace.warnFreeGb 60)");
    }

    [Fact]
    public void The_docker_vm_disk_is_read_from_the_kind_node()
    {
        const string df = "Filesystem     1024-blocks      Used Available Capacity Mounted on\n/dev/vda1        263174212 230000000  20000000      92% /var\n";
        var info = DockerVm.Probe(args => args switch
        {
            _ when args.StartsWith("info", StringComparison.Ordinal) => (0, """{"NCPU":8,"MemTotal":16745033728}"""),
            _ when args.StartsWith("ps", StringComparison.Ordinal) => (0, "kindest/node:v1.33.1\n"),
            _ when args.StartsWith("exec kind-control-plane df", StringComparison.Ordinal) => (0, df),
            _ => (1, "")
        }, 12, 6, DateTimeOffset.Now);

        info.DiskFreeGb.Should().Be(19.1);
        info.DiskTotalGb.Should().Be(251);
        DockerVm.ParseDf("garbage").Should().Be(((double?)null, (double?)null));
    }

    [Fact]
    public void Without_kind_the_docker_disk_is_unknown()
    {
        var info = DockerVm.Probe(args => args.StartsWith("info", StringComparison.Ordinal) ? (0, """{"NCPU":8,"MemTotal":16745033728}""") : (0, "postgres:16\n"),
            12, 6, DateTimeOffset.Now);

        info.DiskFreeGb.Should().BeNull();
    }
}
