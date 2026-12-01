using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;
using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using Microsoft.Extensions.Logging.Abstractions;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     Refinery Studio in a lane stack and the frontend libraries in a lane build.
///     Invariant: a lane's Studio talks only to that lane's stack - its runtime config names only the lane's ports, its OIDC
///     redirect URIs go only into the lane's identity (through the lane's own octo-cli context), and its port is its own.
///     The shared stack's Studio is unchanged. Abuse cases, one test each: the tracked config.json's shared-stack URLs must not
///     reach the lane; the overlay must not name the shared port; no lane's Studio port may meet a port of another stack; a
///     plain lane start must not start Studio; a frontend without a slot variant stays refused in a lane.
/// </summary>
public sealed class StudioLaneTests : IDisposable
{
    private readonly TestCheckout _checkout = new();
    private readonly List<StackSupervisor> _supervisors = [];

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    private static DevStackConfig Default => ConfigStore.Parse(ConfigStore.ReadDefaultYaml());

    private static readonly SlotInfo Lane = new("ab1-lane", 38, 3800, "s38");

    public void Dispose()
    {
        foreach (var run in _supervisors.SelectMany(s => s.Runs))
        {
            foreach (var pid in run.Pids().Where(ProcessTree.IsAlive))
            {
                ProcessTree.TerminateAsync(pid, TimeSpan.FromSeconds(2), CancellationToken.None).GetAwaiter().GetResult();
            }
        }

        _checkout.Dispose();
    }

    // ---------- the shared stack is unchanged ----------

    [Fact]
    public void The_shared_stacks_studio_is_its_dev_server_as_before()
    {
        var studio = SlotDeriver.Apply(Default, SlotInfo.Default, "/state/slots/default").Config.Services["refineryStudio"];

        studio.Command.Should().Be("pwsh");
        studio.Args.Should().Equal("-NoLogo", "-NoProfile", "-File", "octo-start.ps1", "-configuration", "${configuration}");
        studio.Ports.Should().BeEmpty("the dev server's port 4200 stays unchecked in the shared stack, as before");
        studio.Exclusive.Should().BeTrue();
    }

    // ---------- the lane's Studio ----------

    [Fact]
    public void A_lane_serves_the_studio_build_on_its_own_port()
    {
        var studio = SlotDeriver.Apply(Default, Lane, "/state/slots/ab1-lane").Config.Services["refineryStudio"];

        studio.Command.Should().Be("dotnet");
        studio.Ports.Should().Equal(4250 + 3800);
        studio.HealthUrl.Should().Be("https://localhost:8050/");
        studio.Args.Should().Equal("${daemon}", "--serve-app", "--root", "${repoPath}/src/octo-mesh-refinery-studio/dist", "--overlay",
            Path.Combine("/state/slots/ab1-lane", "services", "refineryStudio"), "--url", "https://localhost:8050");
        studio.RequiresRepos.Should().Equal("octo-frontend-libraries");
    }

    [Fact]
    public void The_lanes_identity_seeds_the_studio_client_for_the_lanes_studio_port()
    {
        var derivation = SlotDeriver.Apply(Default, Lane, "/state/slots/ab1-lane");

        derivation.Env["OCTO_IDENTITY__REFINERYSTUDIOURL"].Should().Be("https://localhost:8050");
        derivation.Env["OCTO_BOT__PUBLICREFINERYSTUDIOURL"].Should().Be("https://localhost:8050");
    }

    [Theory]
    [InlineData(1)]
    [InlineData(8)]
    [InlineData(38)]
    [InlineData(60)]
    public void The_served_config_names_only_the_lanes_own_services_never_the_shared_stack_or_another_lane(int index)
    {
        // Abuse case: the tracked config.json names the shared stack (4200, 5025, 5005); none of it may reach the lane.
        var repo = _checkout.Repo("octo-frontend-refinery-studio");
        var tracked = Path.Combine(repo, "src/octo-mesh-refinery-studio/src/assets/config.json");
        Directory.CreateDirectory(Path.GetDirectoryName(tracked)!);
        File.WriteAllText(tracked, """
                                   {
                                     "platformUri": "https://localhost:5025",
                                     "adminUri": "https://localhost:5005",
                                     "clientId": "octo-data-refinery-studio",
                                     "redirectUri": "https://localhost:4200/",
                                     "postLogoutRedirectUri": "https://localhost:4200/",
                                     "assistantMode": "off"
                                   }
                                   """);
        var slot = new SlotInfo($"lane-{index}", index, 100 * index, $"s{index}");
        var shifted = SlotDeriver.Apply(Default, slot, _checkout.StateDirectory).Config;

        var written = ServiceFiles.Write(shifted, slot, _checkout.StateDirectory, "refineryStudio", repo);

        // The lane's config goes into the daemon's state folder, never into the repository.
        written.Should().Equal(Path.Combine(_checkout.StateDirectory, "services", "refineryStudio", "assets", "config.json"));
        var json = JsonNode.Parse(File.ReadAllText(written[0]))!.AsObject();
        var ownPorts = shifted.Services.Values.SelectMany(s => s.Ports).ToHashSet();
        var urls = json.Where(p => p.Value?.GetValueKind() == System.Text.Json.JsonValueKind.String && p.Value.GetValue<string>().StartsWith("http"))
            .Select(p => (p.Key, Url: new Uri(p.Value!.GetValue<string>()))).ToList();
        urls.Select(u => u.Key).Should().BeEquivalentTo("platformUri", "adminUri", "redirectUri", "postLogoutRedirectUri");
        foreach (var (key, url) in urls)
        {
            url.Host.Should().Be("localhost", key);
            ownPorts.Should().Contain(url.Port, $"{key} names a port of this lane's stack");
        }

        json["platformUri"]!.GetValue<string>().Should().Be($"https://localhost:{5025 + 100 * index}");
        json["redirectUri"]!.GetValue<string>().Should().Be($"https://localhost:{4250 + 100 * index}/");
        json["clientId"]!.GetValue<string>().Should().Be("octo-data-refinery-studio", "what the app owns stays");
        File.ReadAllText(tracked).Should().Contain("https://localhost:4200/", "the repository is not touched");
    }

    [Fact]
    public void No_lanes_studio_port_meets_a_port_of_another_stack_or_the_infrastructure()
    {
        // Abuse case: 4200 + offset was the asset repository's http port (5000) of the slot eight indices lower.
        var config = Default;
        var others = new Dictionary<int, string>();
        var studio = new List<int>();
        for (var index = 0; index <= 60; index++)
        {
            var slot = index == 0 ? SlotInfo.Default : new SlotInfo($"s{index}", index, 100 * index, $"s{index}");
            var shifted = SlotDeriver.Apply(config, slot, "/state").Config;
            foreach (var (name, service) in shifted.Services.Where(s => s.Key != "refineryStudio"))
            {
                foreach (var port in service.Ports)
                {
                    others.TryAdd(port, $"{name} in slot {index}");
                }
            }

            if (index > 0)
            {
                studio.Add(shifted.Services["refineryStudio"].Ports.Single());
            }
        }

        // The shared stack's dev server (4200, not configured as a port) included.
        others.TryAdd(4200, "the shared stack's Studio dev server");
        foreach (var port in studio)
        {
            others.Should().NotContainKey(port, $"a lane's Studio on {port} would meet {others.GetValueOrDefault(port)}");
            SlotRules.InfraPorts.Should().NotContain(port);
        }

        studio.Should().OnlyHaveUniqueItems();
    }

    [Fact]
    public void The_lanes_overlay_adds_the_studio_uris_on_the_lanes_port_only_and_goes_through_the_lanes_own_context()
    {
        var shifted = SlotDeriver.Apply(Default, Lane, "/state/slots/ab1-lane").Config;

        var overlay = SlotArtifacts.RenderOverlay(shifted, Lane, "/state/slots/ab1-lane", ["identityServices", "refineryStudio"]);

        overlay.Should().Contain("- clientId: octo-data-refinery-studio").And.Contain("- https://localhost:8050/")
            .And.NotContain("- https://localhost:4200", "the shared stack's Studio port never goes into a lane's identity")
            .And.NotContain("- http://localhost:4200").And.NotContain("localhost:4250/", "the unshifted port neither");
        overlay.Split("clientId: octo-data-refinery-studio").Length.Should().Be(2, "one entry for the Studio client");
        SlotArtifacts.RenderOverlay(shifted, Lane, "/state/slots/ab1-lane", ["identityServices"]).Should()
            .NotContain("octo-data-refinery-studio", "without Studio in the lane its client gets nothing");
        SlotArtifacts.ApplyCommand(Lane, "/o.yaml").Should().Contain("octo-cli --context local-ab1-lane_octosystem @args")
            .And.NotContain("--context local_", "never the shared stack's context");
        SlotRun.HasSystemClient(shifted, "refineryStudio").Should().BeTrue();
        SlotRun.HasSystemClient(shifted, "energyCommunityApp").Should().BeFalse("its client lives in the app-host tenant");
    }

    // ---------- starting it ----------

    [Fact]
    public void A_frontend_with_a_slot_variant_runs_in_a_lane_when_named_one_without_stays_in_the_shared_stack()
    {
        var config = Default;

        SlotRules.RunsWhenNamed(config, "refineryStudio").Should().BeTrue();
        SlotRules.IsSharedStackOnly(config, "refineryStudio").Should().BeFalse();
        SlotRules.IsSharedStackOnly(config, "frontendLibraries").Should().BeTrue();

        var named = () => SlotRules.CheckSpec(config, "ab1-lane", ["refineryStudio"], new StartSpec(), new Dictionary<string, string?>());
        named.Should().NotThrow();
        var devServers = () => SlotRules.CheckSpec(config, "ab1-lane", ["frontendLibraries"], new StartSpec(), new Dictionary<string, string?>());
        devServers.Should().Throw<InvalidOperationException>().WithMessage("frontendLibraries run(s) in the shared stack only*");

        // Abuse case: "every service" of a lane stack never brings Studio.
        var every = ProfileResolver.Resolve(config, null, new StartSpec { Slot = "ab1-lane" });
        every.Services.Should().NotContain("refineryStudio");
        every.Dropped.Should().Contain("refineryStudio").And.Contain("frontendLibraries");
    }

    [Fact]
    public async Task A_plain_lane_start_leaves_studio_out_with_the_call_that_starts_it_and_that_call_starts_it()
    {
        var repo = _checkout.Repo("octo-a");
        File.WriteAllText(Path.Combine(repo, "config.json"), """{ "platformUri": "https://localhost:5025" }""");
        var store = _checkout.WriteConfig("""
                                            backend:
                                              repo: octo-a
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                            studio:
                                              repo: octo-a
                                              exclusive: true
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                              slot:
                                                ports: [4250]
                                                args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 31"]
                                              files:
                                                - path: assets/config.json
                                                  from: config.json
                                                  set:
                                                    platformUri: "https://localhost:{shift:5025}"
                                            devServer:
                                              repo: octo-a
                                              exclusive: true
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                          """);
        var state = new StateStore(new DevStackPaths(_checkout.StateDirectory));
        state.Load();
        var supervisor = new StackSupervisor(store, new LeaseManager(), state, NullLogger<StackSupervisor>.Instance, external: new ExternalDetector(store));
        _supervisors.Add(supervisor);

        var plain = await supervisor.StartStackAsync("b", new StartSpec { Slot = "second" }, null, false, false, TimeSpan.FromSeconds(1), Ct);

        plain.Status.Services.Select(s => s.Name).Should().Equal("backend");
        var studio = plain.LeftOut!.Single(l => l.Service == "studio");
        studio.Include.Should().Contain("service_start(owner, slot=\"second\", services=[\"studio\"])").And.Contain("https://localhost:4350/");
        plain.LeftOut!.Single(l => l.Service == "devServer").Reason.Should().Contain("shared stack only");

        var named = await supervisor.StartServicesAsync("b", ["studio"], null, false, TimeSpan.FromSeconds(1), Ct, "second");

        var running = named.Status.Services.Single(s => s.Name == "studio");
        running.Args.Should().Contain("Start-Sleep 31", "the slot variant runs");
        running.Ports.Should().Equal(4350);
        var generated = Path.Combine(_checkout.StateDirectory, "slots", "second", "services", "studio", "assets", "config.json");
        JsonNode.Parse(File.ReadAllText(generated))!["platformUri"]!.GetValue<string>().Should().Be("https://localhost:5125");
        var refused = () => supervisor.StartServicesAsync("b", ["devServer"], null, false, TimeSpan.FromSeconds(1), Ct, "second");
        await refused.Should().ThrowAsync<InvalidOperationException>().WithMessage("devServer run(s) in the shared stack only*");
        await supervisor.StopServicesAsync("b", null, Ct, "second");
    }

    /// <summary>Records the setup calls of a supervisor instead of running octo-cli.</summary>
    private sealed class RecordingSetup : ISlotSetup
    {
        public List<(string Slot, string? Lane, IReadOnlyList<string> Services)> ClientStarts { get; } = [];
        public List<string> FullSetups { get; } = [];

        public Task<SlotSetupResult> AfterHealthyStartAsync(SlotRun run, string? lane, CancellationToken cancellationToken)
        {
            FullSetups.Add(run.Slot.Name);
            return Task.FromResult(new SlotSetupResult(run.Slot.Name, run.Slot.Index, lane, "after the start", DateTimeOffset.Now, true, [], []));
        }

        public Task<SlotSetupResult> AfterClientServiceStartAsync(SlotRun run, string? lane, IReadOnlyList<string> services, CancellationToken cancellationToken)
        {
            ClientStarts.Add((run.Slot.Name, lane, services));
            return Task.FromResult(new SlotSetupResult(run.Slot.Name, run.Slot.Index, lane, "after the start of x", DateTimeOffset.Now, true, [], []));
        }
    }

    private (StackSupervisor Supervisor, RecordingSetup Setup) ClientSupervisor(string extra = "")
    {
        var store = _checkout.WriteConfig("""
                                            studio:
                                              repo: octo-a
                                              exclusive: true
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                              slot:
                                                args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 31"]
                                              identityClients:
                                                - clientId: studio-client
                                                  redirectUris: ["https://localhost:{shift:4250}/"]
                                            app:
                                              repo: octo-a
                                              workingDirectory: .
                                              command: pwsh
                                              args: ["-NoProfile", "-NonInteractive", "-Command", "Start-Sleep 30"]
                                              identityClients:
                                                - clientId: app-client
                                                  tenant: apphost
                                                  redirectUris: ["https://localhost:{shift:4400}/"]
                                          """, extra);
        _checkout.Repo("octo-a");
        var state = new StateStore(new DevStackPaths(_checkout.StateDirectory));
        state.Load();
        var supervisor = new StackSupervisor(store, new LeaseManager(), state, NullLogger<StackSupervisor>.Instance, external: new ExternalDetector(store));
        var setup = new RecordingSetup();
        supervisor.Setup = setup;
        _supervisors.Add(supervisor);
        return (supervisor, setup);
    }

    [Fact]
    public async Task A_studio_started_next_to_a_running_identity_applies_the_overlay_of_its_own_slot_only()
    {
        var (supervisor, setup) = ClientSupervisor();

        // The shared stack: never.
        await supervisor.StartServicesAsync("a", ["studio"], null, true, TimeSpan.FromSeconds(10), Ct);
        setup.ClientStarts.Should().BeEmpty("the shared stack's identity is never written by a start");

        // A tenant's client (an app): not through the system tenant's overlay.
        await supervisor.StartServicesAsync("b", ["app"], null, true, TimeSpan.FromSeconds(10), Ct, "second");
        setup.ClientStarts.Should().BeEmpty("a client of another tenant is not the system tenant's overlay");

        // The lane's Studio: its own slot, its own services.
        await supervisor.StartServicesAsync("b", ["studio"], null, true, TimeSpan.FromSeconds(10), Ct, "second");
        setup.ClientStarts.Should().ContainSingle().Which.Should().Match<(string Slot, string? Lane, IReadOnlyList<string> Services)>(
            c => c.Slot == "second" && c.Lane == null && c.Services.SequenceEqual(new[] { "studio" }));
        setup.FullSetups.Should().BeEmpty("identity did not start here");
        await supervisor.StopServicesAsync("a", null, Ct);
        await supervisor.StopServicesAsync("b", null, Ct, "second");
    }

    [Fact]
    public async Task Without_auto_setup_the_start_names_the_call_that_applies_the_studio_uris()
    {
        var (supervisor, setup) = ClientSupervisor("slotOptions: { autoSetup: false }");

        var started = await supervisor.StartServicesAsync("b", ["studio"], null, true, TimeSpan.FromSeconds(10), Ct, "second");

        setup.ClientStarts.Should().BeEmpty();
        started.Notes.Should().Contain(n => n.Contains("OIDC redirect URIs of studio were not applied") && n.Contains("slotOptions.autoSetup is off") &&
                                            n.Contains("stack_setup(owner, slot=\"second\", steps=[\"overlay\"])"));
        await supervisor.StopServicesAsync("b", null, Ct, "second");
    }

    [Fact]
    public void Without_a_studio_variant_the_slot_keeps_the_studio_url_on_its_own_port()
    {
        // A refineryStudio of another repository gets no built-in variant and no slot port.
        var config = ConfigStore.Parse(ConfigStore.ReadDefaultYaml().Replace("repo: octo-frontend-refinery-studio", "repo: my-own-studio"));

        var derivation = SlotDeriver.Apply(config, Lane, "/state/slots/ab1-lane");

        derivation.Env["OCTO_IDENTITY__REFINERYSTUDIOURL"].Should().Be("https://localhost:8050", "never the services' default, the shared stack's 4200");
    }

    [Fact]
    public void A_write_of_devstack_yaml_does_not_copy_the_built_in_variant_into_the_file()
    {
        var store = _checkout.WriteConfig("""
                                            refineryStudio:
                                              repo: octo-frontend-refinery-studio
                                              workingDirectory: .
                                              command: pwsh
                                              args: [-File, octo-start.ps1]
                                          """);
        store.Load().Services["refineryStudio"].Slot.Should().NotBeNull("loaded with the built-in variant");

        store.Update(c => c.Services["refineryStudio"].Description = "changed");

        var written = File.ReadAllText(_checkout.ConfigPath);
        written.Should().Contain("changed").And.NotContain("serve-app").And.NotContain("identityClients").And.NotContain("requiresRepos");
        store.Load().Services["refineryStudio"].Slot!.Ports.Should().Equal([4250], "it still comes from the built-in service");

        // An own variant is the file's and stays.
        store.Update(c => c.Services["refineryStudio"].Slot = new ServiceSlotVariant { Ports = [4260] });
        File.ReadAllText(_checkout.ConfigPath).Should().Contain("4260");
        store.Load().Services["refineryStudio"].Slot!.Ports.Should().Equal(4260);
    }

    [Fact]
    public void A_frontend_whose_variant_cannot_render_stays_in_the_shared_stack_instead_of_starting_its_dev_server()
    {
        // Abuse case: a user's variant names a service that is not configured; without it the dev server would start on the
        // shared port with the tracked config.
        var config = ConfigStore.Parse("""
                                       services:
                                         refineryStudio:
                                           repo: octo-frontend-refinery-studio
                                           workingDirectory: .
                                           command: pwsh
                                           args: [-File, octo-start.ps1]
                                           slot:
                                             ports: [4250]
                                             args: ["--url", "https://localhost:{port.removedService.https}"]
                                       """);

        var derived = SlotDeriver.Apply(config, Lane, "/state/slots/ab1-lane").Config;

        derived.Services["refineryStudio"].Command.Should().Be("pwsh", "nothing of the variant applied");
        SlotRules.IsSharedStackOnly(derived, "refineryStudio").Should().BeTrue();
        var named = () => SlotRules.CheckSpec(derived, "ab1-lane", ["refineryStudio"], new StartSpec(), new Dictionary<string, string?>());
        named.Should().Throw<InvalidOperationException>().WithMessage("refineryStudio run(s) in the shared stack only*");
    }

    // ---------- an existing devstack.yaml ----------

    [Fact]
    public void A_devstack_yaml_without_the_variant_gets_the_built_in_one_for_the_same_repository_only()
    {
        var config = ConfigStore.Parse("""
                                       services:
                                         refineryStudio:
                                           repo: octo-frontend-refinery-studio
                                           workingDirectory: .
                                           command: pwsh
                                           args: [-File, octo-start.ps1]
                                         voestApp:
                                           repo: my-own-app
                                           command: pwsh
                                           args: [-File, start.ps1]
                                       """);

        var studio = config.Services["refineryStudio"];
        studio.Slot!.Ports.Should().Equal(4250);
        studio.Files.Should().ContainSingle(f => f.Path == "assets/config.json");
        studio.IdentityClients.Should().ContainSingle(c => c.ClientId == "octo-data-refinery-studio");
        studio.RequiresRepos.Should().Equal("octo-frontend-libraries");
        studio.Args.Should().Equal(["-File", "octo-start.ps1"], "the shared stack's start stays the file's");
        SlotRules.RunsWhenNamed(config, "refineryStudio").Should().BeTrue("exclusive comes from the built-in service, as before");
        config.Services["voestApp"].Slot.Should().BeNull("another repository under the same name is not the built-in app");
    }

    // ---------- the lane's libraries ----------

    [Fact]
    public void A_lane_that_holds_the_libraries_but_not_studio_is_told_that_studio_shows_the_base_lanes_build()
    {
        var config = Default;

        SlotRun.BaseBuildNote(config, "refineryStudio", new Dictionary<string, string> { ["octo-frontend-libraries"] = "/wt/l" })
            .Should().Contain("runs the base lane's build of octo-frontend-refinery-studio")
            .And.Contain("lane_add_repo(owner, lane, repo=\"octo-frontend-refinery-studio\", role=\"consumer\")");
        SlotRun.BaseBuildNote(config, "refineryStudio",
            new Dictionary<string, string> { ["octo-frontend-libraries"] = "/wt/l", ["octo-frontend-refinery-studio"] = "/wt/s" }).Should().BeNull();
        SlotRun.BaseBuildNote(config, "refineryStudio", new Dictionary<string, string> { ["octo-sdk"] = "/wt/x" }).Should().BeNull();
        SlotRun.BaseBuildNote(config, "refineryStudio", null).Should().BeNull("the shared stack has no lane");
    }

    [Fact]
    public void The_libraries_build_with_npm_in_a_lane_but_count_as_not_built_in_invoke_buildall()
    {
        var libraries = _checkout.Repo("octo-frontend-libraries");
        File.Delete(Path.Combine(libraries, "octo-frontend-libraries.sln"));
        BuildPlanner.RepoBuildMode(libraries, "octo-frontend-libraries").Should().Be("none", "no workspace yet");
        var workspace = Path.Combine(libraries, "src", "frontend-libraries");
        Directory.CreateDirectory(workspace);
        File.WriteAllText(Path.Combine(workspace, "angular.json"), "{}");
        File.WriteAllText(Path.Combine(workspace, "package.json"), """{ "scripts": { "build": "ng build" } }""");

        BuildPlanner.RepoBuildMode(libraries, "octo-frontend-libraries").Should().Be("npm");
        BuildPlanner.NpmWorkspace(libraries).Should().Be(workspace);
        BuildPlanner.NonDotnetRepoScript("npm", libraries, "DebugL").Should()
            .StartWith($"$npm = Invoke-OctoNpmWorkspaceBuild -workspace {PwshRunner.Quote(workspace)} -configuration 'DebugL'; ")
            .And.Contain("mode = 'npm'").And.EndWith("exit $code");

        StepSpec Spec(BuildKind kind) => new()
        {
            Kind = kind, Target = "t", Script = "s", HistoryLane = "", Timeout = TimeSpan.FromHours(1),
            Repos = [new PlanRepo("octo-frontend-libraries", "npm", libraries)]
        };
        var lane = new StepEvents();
        lane.Repo("octo-frontend-libraries").State = "done";
        BuildQueue.MarkNothingBuilt(lane, Spec(BuildKind.Env));
        lane.Repo("octo-frontend-libraries").State.Should().Be("done", "a lane build builds the workspace");
        var all = new StepEvents();
        all.Repo("octo-frontend-libraries").State = "done";
        BuildQueue.MarkNothingBuilt(all, Spec(BuildKind.All));
        all.Repo("octo-frontend-libraries").Should().Match<RepoRun>(r => r.State == "skipped" && r.Reason == "nothingToBuild");
    }
}
