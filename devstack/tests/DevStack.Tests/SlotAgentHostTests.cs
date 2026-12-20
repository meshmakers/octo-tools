using System.Text.Json;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Microsoft.Extensions.Logging.Abstractions;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#11415: a lane stack sets up agent hosts and transcripts by itself (built-in slotDerivations rows), the settings survive
///     restarts and a daemon restart, and an adopted service whose earlier overrides the daemon did not keep is not started
///     again without them. Harmless pwsh processes named like the AI and identity services, no OctoMesh service.
/// </summary>
public sealed class SlotAgentHostTests : IDisposable
{
    private readonly TestCheckout _checkout = new();
    private readonly List<StackSupervisor> _supervisors = [];

    public void Dispose()
    {
        foreach (var supervisor in _supervisors)
        {
            foreach (var run in supervisor.Runs)
            {
                foreach (var pid in run.Pids().Where(ProcessTree.IsAlive))
                {
                    ProcessTree.TerminateAsync(pid, TimeSpan.FromSeconds(2), CancellationToken.None).GetAwaiter().GetResult();
                }
            }
        }

        _checkout.Dispose();
    }

    // The AI service prints the settings it got (paths and names, never a secret) and keeps running.
    private const string Services = """
                                      identityServices:
                                        repo: octo-a
                                        workingDirectory: .
                                        command: pwsh
                                        args: ["-NoProfile", "-NonInteractive", "-Command", "Write-Output ('roles=' + $env:OCTO_IDENTITY__CLIENTPROVISIONING__ALLOWEDROLENAMES__1); Start-Sleep 30"]
                                      aiServices:
                                        repo: octo-a
                                        workingDirectory: .
                                        command: pwsh
                                        args: ["-NoProfile", "-NonInteractive", "-Command", "Write-Output ('hosts=' + $env:OCTO_AGENTHOSTS__ALLOWEDHOSTS__0 + ' file=' + $env:OCTO_AGENTHOSTS__PROVISIONERCLIENTSECRETFILE + ' transcripts=' + $env:OCTO_SESSIONTRANSCRIPTS__ENABLED + ' own=' + $env:OCTO_OWN__VALUE); Start-Sleep 30"]
                                    """;

    private (StackSupervisor Supervisor, StateStore State, ConfigStore Store) Create()
    {
        _checkout.Repo("octo-a");
        var store = _checkout.WriteConfig(Services);
        var state = new StateStore(new DevStackPaths(_checkout.StateDirectory));
        state.Load();
        var supervisor = New(store, state);
        return (supervisor, state, store);
    }

    private StackSupervisor New(ConfigStore store, StateStore state)
    {
        var supervisor = new StackSupervisor(store, new LeaseManager(), state, NullLogger<StackSupervisor>.Instance, external: new ExternalDetector(store));
        _supervisors.Add(supervisor);
        return supervisor;
    }

    private static Task<StartResult> Start(StackSupervisor supervisor, string slot) =>
        supervisor.StartStackAsync("a", new StartSpec { Slot = slot }, null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);

    /// <summary>The last output line of a service with the marker, once it is there (the process writes it right after the start).</summary>
    private static async Task<string> LogOf(StackStatus status, string service, string marker)
    {
        var file = status.Services.Single(s => s.Name == service).LogFile;
        for (var i = 0; i < 200; i++)
        {
            // The process's own output, not the header line that names the command; the last line wins (a restart appends).
            var line = (File.Exists(file) ? Common.SharedFile.ReadAllText(file) : "").Split('\n')
                .LastOrDefault(l => !l.StartsWith("# octo-devstack") && l.Contains(marker));
            if (line != null)
            {
                return line;
            }

            await Task.Delay(100);
        }

        throw new TimeoutException($"{service} wrote no '{marker}' into {file}");
    }

    private string SecretFile(string slot) => Path.Combine(_checkout.StateDirectory, "slots", slot, "services", "aiServices", "agenthost-provisioner-secret");

    [Fact]
    public async Task A_lane_stack_start_gives_the_AI_and_identity_services_the_agent_host_settings_and_only_the_secrets_path()
    {
        var (supervisor, _, _) = Create();

        var started = await Start(supervisor, "second");

        var file = SecretFile("second");
        File.Exists(file).Should().BeTrue("the start creates the provisioner secret before the AI service starts");
        var secret = File.ReadAllText(file);
        secret.Should().HaveLength(43, "32 random bytes, base64url");
        if (!OperatingSystem.IsWindows())
        {
            File.GetUnixFileMode(file).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite);
        }

        var slot = supervisor.Slot("second").Slot;
        var log = await LogOf(started.Status, "aiServices", "hosts=");
        log.Should().Contain($"hosts=lanehost/wks-{slot.Prefix}/laneowner").And.Contain($"file={file}").And.Contain("transcripts=true");
        (await LogOf(started.Status, "identityServices", "roles=")).Should().Contain("roles=AgentSessionTranscriptPublisher");

        // Invariant I1: the secret is in no answer, note, warning, status or log.
        var status = await supervisor.StatusAsync(true, "second");
        JsonSerializer.Serialize(started).Should().NotContain(secret);
        JsonSerializer.Serialize(status).Should().NotContain(secret);
        foreach (var service in status.Services)
        {
            Common.SharedFile.ReadAllText(service.LogFile).Should().NotContain(secret, $"the log of {service.Name}");
        }

        Common.SharedFile.ReadAllText(Path.Combine(_checkout.StateDirectory, "state.json")).Should().NotContain(secret);

        await supervisor.StopServicesAsync("a", null, CancellationToken.None, "second");
    }

    [Fact]
    public async Task The_settings_and_the_secret_survive_a_restart_and_a_daemon_restart()
    {
        // AC 4: derived on every start - also the restart of a service adopted after a daemon restart, without overrides.
        var (supervisor, state, store) = Create();
        await Start(supervisor, "second");
        var secret = File.ReadAllText(SecretFile("second"));
        var restarted = await supervisor.RestartServicesAsync("a", ["aiServices"], null, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");
        (await LogOf(restarted.Status, "aiServices", "hosts=")).Should().Contain("transcripts=true");

        var next = New(store, state);
        next.Restore(state.Load());
        (await next.StatusAsync(false, "second")).Services.Should().OnlyContain(s => s.Adopted);
        File.Delete((await next.StatusAsync(false, "second")).Services.Single(s => s.Name == "aiServices").LogFile);

        var again = await next.RestartServicesAsync("a", ["aiServices"], null, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");

        var log = await LogOf(again.Status, "aiServices", "hosts=");
        log.Should().Contain("hosts=lanehost/wks-").And.Contain($"file={SecretFile("second")}").And.Contain("transcripts=true");
        File.ReadAllText(SecretFile("second")).Should().Be(secret, "the lane's provisioner keeps its secret");
        again.Notes.Should().NotContain(n => n.Contains("created the secret file"));

        await next.StopServicesAsync("a", null, CancellationToken.None, "second");
    }

    [Fact]
    public async Task The_shared_stack_gets_none_of_the_agent_host_settings()
    {
        // Invariant I2: the default slot runs as configured.
        var (supervisor, _, _) = Create();

        var started = await supervisor.StartStackAsync("a", new StartSpec(), null, false, false, TimeSpan.FromSeconds(1), CancellationToken.None);

        var log = await LogOf(started.Status, "aiServices", "hosts=");
        log.Should().Contain("hosts= file= transcripts= own=");
        File.Exists(SecretFile("default")).Should().BeFalse("the shared stack creates no provisioner secret");

        await supervisor.StopServicesAsync("a", null, CancellationToken.None);
    }

    [Fact]
    public async Task An_adopted_service_with_overrides_the_daemon_did_not_keep_is_not_restarted_without_them()
    {
        // The original Bug: service_restart after a daemon restart silently dropped the per-service envVars.
        const string value = "own-value-never-in-the-state-file";
        var (supervisor, state, store) = Create();
        await Start(supervisor, "second");
        var own = new Dictionary<string, ServiceOverride> { ["aiServices"] = new() { Env = new Dictionary<string, string?> { ["OCTO_OWN__VALUE"] = value } } };
        await supervisor.RestartServicesAsync("a", ["aiServices"], own, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");

        // Invariant I4: names only in the state file.
        var stateText = Common.SharedFile.ReadAllText(Path.Combine(_checkout.StateDirectory, "state.json"));
        stateText.Should().Contain("envVars:OCTO_OWN__VALUE").And.NotContain(value);

        var next = New(store, state);
        next.Restore(state.Load());
        var pid = (await next.StatusAsync(false, "second")).Services.Single(s => s.Name == "aiServices").Pid;

        var plain = () => next.RestartServicesAsync("a", ["aiServices"], null, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");

        (await plain.Should().ThrowAsync<InvalidOperationException>()).Which.Message.Should().Contain("envVars:OCTO_OWN__VALUE")
            .And.Contain("adopted").And.NotContain(value);
        ProcessTree.IsAlive(pid).Should().BeTrue("refused before anything stops");

        // A second daemon restart still knows what was lost.
        var third = New(store, state);
        third.Restore(state.Load());
        var stillRefused = () => third.RestartServicesAsync("a", ["aiServices"], null, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");
        await stillRefused.Should().ThrowAsync<InvalidOperationException>();

        // The way out: the overrides again, or an empty override to run without them.
        var passed = await third.RestartServicesAsync("a", ["aiServices"], own, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");
        (await LogOf(passed.Status, "aiServices", "own=")).Should().Contain($"own={value}");
        var without = await third.RestartServicesAsync("a", ["aiServices"],
            new Dictionary<string, ServiceOverride> { ["aiServices"] = new() }, false, TimeSpan.FromSeconds(1), CancellationToken.None, "second");
        without.Status.Services.Should().Contain(s => s.Name == "aiServices");

        await third.StopServicesAsync("a", null, CancellationToken.None, "second");
    }

    [Fact]
    public void Only_names_of_an_override_are_kept()
    {
        ServiceInstance.NotKeptParts(null).Should().BeNull();
        ServiceInstance.NotKeptParts(new ServiceOverride { Source = "lane:x" }).Should().BeNull("a source is kept in the state file");
        ServiceInstance.NotKeptParts(new ServiceOverride
            {
                Env = new Dictionary<string, string?> { ["B"] = "secret-b", ["A"] = null },
                Variables = new Dictionary<string, string> { ["tenantId"] = "t" },
                Args = ["x.dll"],
                ExtraArgs = ["--Secret=s"]
            })
            .Should().Equal("envVars:A", "envVars:B", "variables:tenantId", "args", "extraArgs");
    }
}
