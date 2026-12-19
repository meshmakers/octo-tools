using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Tests;

public sealed class SlotDeriverTests
{
    private static readonly SlotInfo Second = new("second", 1, 100, "s1");
    private const string SlotDir = "/state/slots/second";

    private static DevStackConfig DefaultConfig() => ConfigStore.Parse(ConfigStore.ReadDefaultYaml());

    private static StackContext Context(DevStackConfig config) => ProfileResolver.DryRunContext(config, "branches/main", "DebugL");

    [Fact]
    public void Ports_health_urls_urls_arguments_and_announced_urls_are_shifted()
    {
        var config = ConfigStore.Parse("""
                                       services:
                                         web:
                                           repo: r
                                           args: [Web.dll, "--urls=https://0.0.0.0:5003;http://0.0.0.0:5002", "--Other=5003"]
                                           ports: [5003, 5002]
                                           healthUrl: https://localhost:5003/health
                                           announceEnv: { OCTO_X__URL: "https://localhost:5003", OCTO_Y__URL: "https://example.com:443" }
                                         split:
                                           repo: r
                                           args: [Split.dll, --urls, "http://0.0.0.0:6000"]
                                           ports: [6000]
                                       """);

        var derived = SlotDeriver.Apply(config, Second, SlotDir).Config;

        var web = derived.Services["web"];
        web.Ports.Should().Equal(5103, 5102);
        web.HealthUrl.Should().Be("https://localhost:5103/health");
        web.Args.Should().Equal("Web.dll", "--urls=https://0.0.0.0:5103;http://0.0.0.0:5102", "--Other=5003");
        web.AnnounceEnv.Should().Contain("OCTO_X__URL", "https://localhost:5103").And.Contain("OCTO_Y__URL", "https://example.com:443");
        derived.Services["split"].Args.Should().Equal("Split.dll", "--urls", "http://0.0.0.0:6100");
        config.Services["web"].Ports.Should().Equal([5003, 5002], "the input configuration is not changed");
    }

    [Fact]
    public void Instances_get_their_own_shifted_ports_and_urls()
    {
        var config = DefaultConfig();
        var resolved = ProfileResolver.Resolve(config, "second-adapter", new StartSpec { Slot = "second" });

        var derived = SlotDeriver.Apply(resolved.Config, Second, SlotDir, resolved.Instances, resolved.Environment);

        var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "meshAdapterB", resolved.Overrides.GetValueOrDefault("meshAdapterB"),
            new Dictionary<string, string?>());
        plan.Ports.Should().Equal(5130, 5131);
        plan.Args[^1].Should().Be("--urls=https://0.0.0.0:5130;http://0.0.0.0:5131");
        plan.Env.Should().Contain("OCTO_EDGEDATABUFFER__STORAGEPATH", $"{SlotDir}/edge-buffer/meshAdapterB", "a scoped row reaches the instances of its service");
    }

    [Fact]
    public void Every_shipped_row_renders_for_the_default_services()
    {
        var config = DefaultConfig();
        var derived = SlotDeriver.Apply(config, Second, SlotDir);

        derived.Skipped.Should().BeEmpty();
        derived.Rows.Select(r => r.Id).Should().BeEquivalentTo(config.EffectiveSlotDerivations.Rows.Select(r => r.Id));
        derived.Env.Should().Contain("OCTO_SYSTEM__SYSTEMDATABASENAME", "OctoSystem_s1")
            .And.Contain("OCTO_BOT__INSTANCEPREFIX", "s1")
            .And.Contain("OCTO_ADAPTER__INSTANCEPREFIX", "s1")
            .And.Contain("OCTO_STREAMDATA__SCHEMAINSTANCEPREFIX", "s1")
            .And.Contain("OCTO_SYSTEM__TENANTDATABASEPREFIX", "s1_")
            .And.Contain("OCTO_ARTIFACTSTORAGE__INSTANCEPREFIX", "local-s1")
            .And.Contain("OCTO_BOT__SECRETSWEEP__BACKUPSTORAGEPATH", $"{SlotDir}/bot/secret-backups")
            .And.Contain("OCTO_AIWORKSPACE__BASEPATH", $"{SlotDir}/ai/workspaces")
            .And.Contain("OCTO_IDENTITY__AUTHORITYURL", "https://localhost:5103")
            .And.Contain("OCTO_ASSETREPOSITORY__AUTHORITY", "https://localhost:5103")
            .And.Contain("OCTO_IDENTITY__REFINERYSTUDIOURL", "https://localhost:4350", "where the slot's Studio serves (4250 + offset)")
            .And.Contain("OCTO_ASSETREPOSITORY__PUBLICURL", "https://localhost:5101")
            .And.Contain("OCTO_COMMUNICATIONCONTROLLER__SERVICEURLS__BOT", "https://localhost:5109")
            .And.Contain("OCTO_ADAPTER__COMMUNICATIONCONTROLLERSERVICESURI", "https://localhost:5115")
            .And.Contain("OCTO_PLATFORMSERVICES__MESHADAPTERURL", "https://localhost:5120")
            .And.Contain("OCTO_ADAPTER__REPORTINGSERVICEURL", "https://localhost:5107")
            .And.Contain("OCTO_AI__APIURL", "https://localhost:5119")
            .And.Contain("OCTO_AIWORKSPACE__MCPSERVERURL", "http://localhost:5116/mcp");
        derived.Config.Services["meshAdapter"].Env.Should().Contain("OCTO_EDGEDATABUFFER__STORAGEPATH", $"{SlotDir}/edge-buffer/meshAdapter");
        derived.Config.Services["identityServices"].Env.Should().NotContainKey("OCTO_EDGEDATABUFFER__STORAGEPATH");
        derived.Config.Services["platformServices"].Ports.Should().Equal(5125, 5124);
        derived.Config.Services["mcpServices"].AnnounceEnv.Should().Contain("OCTO_PLATFORMSERVICES__MCPSERVICEURL", "https://localhost:5117");
        derived.IsolateKeys.Should().ContainKey("OCTO_EDGEDATABUFFER__STORAGEPATH").WhoseValue.Should().Equal("meshAdapter");
    }

    [Fact]
    public void The_communication_controller_keeps_its_CK_method_validation_in_every_slot()
    {
        // With ValidateRegistrations=false no registration gets its definition, and the controller refuses
        // every CK method call (METHOD_FORBIDDEN, UnknownMethod). No slot may switch the validation off.
        var config = DefaultConfig();

        foreach (var slot in new[] { Second, new SlotInfo("third", 2, 200, "s2"), new SlotInfo("lane", 24, 2400, "s24") })
        {
            var derived = SlotDeriver.Apply(config, slot, SlotDir);
            derived.Env.Should().NotContainKey("OCTO_METHODS__VALIDATEREGISTRATIONS");
            derived.Config.Services.Should().OnlyContain(s => !s.Value.Env.ContainsKey("OCTO_METHODS__VALIDATEREGISTRATIONS"),
                $"slot {slot.Name} must not switch the controller's validation off");
            var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "communicationControllerServices", null,
                ServicePlanner.StackEnv(derived.Config, ["communicationControllerServices"], new Dictionary<string, string?>(), derived.Env,
                    new Dictionary<string, string?>()));
            plan.Env.Should().NotContainKey("OCTO_METHODS__VALIDATEREGISTRATIONS");
        }
    }

    [Fact]
    public void The_identity_service_offers_its_password_methods_in_every_non_default_slot_only()
    {
        // The login step of a slot's setup creates its client with System.Identity/Client.CreateClient-1,
        // which identity offers only with Methods:Identity:EnablePasswordMethods=true.
        var config = DefaultConfig();

        var derived = SlotDeriver.Apply(config, Second, SlotDir);
        var main = SlotDeriver.Apply(config, SlotInfo.Default, SlotDir);

        derived.Config.Services["identityServices"].Env.Should().Contain("OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS", "true");
        derived.Config.Services.Where(s => s.Key != "identityServices")
            .Should().OnlyContain(s => !s.Value.Env.ContainsKey("OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS"), "only identity reads it");
        main.Config.Services["identityServices"].Env.Should().NotContainKey("OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS",
            "the default slot derives nothing");
        var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "identityServices", null,
            ServicePlanner.StackEnv(derived.Config, ["identityServices"], new Dictionary<string, string?>(), derived.Env, new Dictionary<string, string?>()));
        plan.Env.Should().Contain("OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS", "true");
    }

    [Fact]
    public void The_default_slot_offers_the_identity_password_methods_also_with_an_existing_devstack_yaml()
    {
        // AB#10253: the shared stack (default slot) derives nothing, and an existing devstack.yaml never receives new
        // entries of the default yaml's environment block. The value therefore comes from a built-in default, so a user
        // file without the key still starts identity with the password methods (same value as Start-Octo).
        var config = ConfigStore.Parse("""
                                       services:
                                         identityServices:
                                           repo: octo-identity-services
                                           args: [x]
                                       environment:
                                         OCTO_OTHER: "x"
                                       """);
        var main = SlotDeriver.Apply(config, SlotInfo.Default, SlotDir);

        ServicePlanner.Plan(main.Config, Context(main.Config), "identityServices", null,
                ServicePlanner.StackEnv(main.Config, ["identityServices"], new Dictionary<string, string?>(), main.Env, new Dictionary<string, string?>()))
            .Env.Should().Contain("OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS", "true");
    }

    [Theory]
    [InlineData("environment")]
    [InlineData("request")]
    [InlineData("service")]
    public void A_value_you_set_beats_the_built_in_password_methods_default(string layer)
    {
        const string key = "OCTO_METHODS__IDENTITY__ENABLEPASSWORDMETHODS";
        var serviceEnv = layer == "service" ? "    env: { " + key + ": \"false\" }\n" : "";
        var environment = layer == "environment" ? key + ": \"false\"" : "OCTO_OTHER: \"x\"";
        var config = ConfigStore.Parse(
            "services:\n  identityServices:\n    repo: octo-identity-services\n    args: [x]\n" + serviceEnv +
            "environment:\n  " + environment + "\n");
        var request = layer == "request"
            ? new Dictionary<string, string?> { [key] = "false" }
            : new Dictionary<string, string?>();
        var main = SlotDeriver.Apply(config, SlotInfo.Default, SlotDir);

        ServicePlanner.Plan(main.Config, Context(main.Config), "identityServices", null,
                ServicePlanner.StackEnv(main.Config, ["identityServices"], new Dictionary<string, string?>(), main.Env, request))
            .Env.Should().Contain(key, "false");
    }

    [Fact]
    public void Explicit_settings_and_env_beat_derived_values()
    {
        var config = DefaultConfig();
        var resolved = ProfileResolver.Resolve(config, null, new StartSpec
        {
            Slot = "second",
            Services = ["identityServices", "meshAdapter"],
            Settings = new ProfileSettings { SystemDatabase = "OctoSystem_mine" },
            Environment = new Dictionary<string, string?> { ["OCTO_BOT__INSTANCEPREFIX"] = "mine", ["OCTO_EDGEDATABUFFER__STORAGEPATH"] = "/explicit" }
        });
        var derived = SlotDeriver.Apply(resolved.Config, Second, SlotDir, resolved.Instances, resolved.Environment);
        var providers = new Dictionary<string, string?> { ["OCTO_ARTIFACTSTORAGE__INSTANCEPREFIX"] = "local" };
        var stackEnv = ServicePlanner.StackEnv(derived.Config, resolved.Services, providers, derived.Env, resolved.Environment);

        var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "meshAdapter", null, stackEnv);

        plan.Env["OCTO_SYSTEM__SYSTEMDATABASENAME"].Should().Be("OctoSystem_mine", "settings beat the slot");
        plan.Env["OCTO_BOT__INSTANCEPREFIX"].Should().Be("mine", "stack_start env beats the slot");
        plan.Env["OCTO_EDGEDATABUFFER__STORAGEPATH"].Should().Be("/explicit", "explicit env beats a scoped row");
        plan.Env["OCTO_ARTIFACTSTORAGE__INSTANCEPREFIX"].Should().Be("local-s1", "the slot beats the provider output");
        plan.Env["OCTO_ADAPTER__INSTANCEPREFIX"].Should().Be("s1");
    }

    [Fact]
    public void The_default_slot_plans_exactly_what_a_start_without_slots_plans()
    {
        var config = DefaultConfig();
        var context = Context(config);
        var derived = SlotDeriver.Apply(config, SlotInfo.Default, SlotDir);
        derived.Env.Should().BeEmpty();
        derived.Rows.Should().BeEmpty();

        foreach (var name in config.Services.Keys)
        {
            var expected = ServicePlanner.Plan(config, context, name, null, ServicePlanner.StackEnv(config, config.Services.Keys, new Dictionary<string, string?>(),
                new Dictionary<string, string>(), new Dictionary<string, string?>()));
            var actual = ServicePlanner.Plan(derived.Config, context, name, null, ServicePlanner.StackEnv(derived.Config, config.Services.Keys,
                new Dictionary<string, string?>(), derived.Env, new Dictionary<string, string?>()));

            actual.Args.Should().Equal(expected.Args, name);
            actual.Ports.Should().Equal(expected.Ports, name);
            actual.HealthUrl.Should().Be(expected.HealthUrl, name);
            actual.LogFile.Should().Be(expected.LogFile, name);
            actual.WorkingDirectory.Should().Be(expected.WorkingDirectory, name);
            actual.Env.Should().BeEquivalentTo(expected.Env, name);
        }
    }

    [Fact]
    public void Conditions_and_user_rows_change_the_table()
    {
        var config = ConfigStore.Parse("""
                                       services:
                                         web: { repo: r, args: [Web.dll], ports: [5003] }
                                       slotDerivations:
                                         rows:
                                           - id: systemDatabase
                                             keys: [OCTO_SYSTEM__SYSTEMDATABASENAME]
                                             value: "Sys_{slot.name}"
                                             isolate: true
                                           - id: artifactStorage
                                             disabled: true
                                           - id: onlyLater
                                             keys: [OCTO_LATER]
                                             value: "{slot.index}"
                                             when: "slot.index > 1"
                                       """);

        var second = SlotDeriver.Apply(config, Second, SlotDir);
        second.Env.Should().Contain("OCTO_SYSTEM__SYSTEMDATABASENAME", "Sys_second").And.NotContainKey("OCTO_ARTIFACTSTORAGE__INSTANCEPREFIX")
            .And.NotContainKey("OCTO_LATER");
        second.Skipped.Should().Contain(s => s.StartsWith("meshAdapterUrl"), "rows naming services this file does not have are skipped");
        SlotDeriver.Apply(config, new SlotInfo("third", 2, 200, "s2"), SlotDir).Env.Should().Contain("OCTO_LATER", "2");

        var act = () => ConfigStore.Parse("""
                                          services: {}
                                          slotDerivations:
                                            rows:
                                              - id: bad
                                                keys: [X]
                                                value: "{nope}"
                                          """);
        act.Should().Throw<InvalidOperationException>().WithMessage("*row 'bad'*Unknown placeholder '{nope}'*");
    }

    [Fact]
    public void Slots_in_the_file_are_validated()
    {
        var bad = new[]
        {
            ("default: { index: 1 }", "*not 'default'*"),
            ("Second: { index: 1 }", "*lowercase*"),
            ("a: { index: 0 }", "*index must be 1 or more*"),
            ("a: { index: 1 }\n  b: { index: 1 }", "*share an index*"),
            ("a: { index: 1, portOffset: 1 }", "*port 5004*"),
            ("a: { index: 1, prefix: '1x' }", "*must start with a letter*")
        };
        foreach (var (slots, message) in bad)
        {
            var act = () => ConfigStore.Parse("services:\n  web: { repo: r, args: [Web.dll], ports: [5003, 5004] }\nslots:\n  " + slots + "\n");
            act.Should().Throw<InvalidOperationException>(slots).WithMessage(message);
        }
    }

    [Fact]
    public void A_start_in_another_slot_leaves_the_frontends_out_or_refuses_them()
    {
        var config = DefaultConfig();
        var resolved = ProfileResolver.Resolve(config, "full-main", new StartSpec { Slot = "second" });
        resolved.Services.Should().NotContain(["refineryStudio", "frontendLibraries"]);
        resolved.Dropped.Should().BeEquivalentTo("refineryStudio", "frontendLibraries");

        var explicitFrontend = () => ProfileResolver.Resolve(config, null, new StartSpec { Slot = "second", Services = ["identityServices", "frontendLibraries"] });
        explicitFrontend.Should().Throw<InvalidOperationException>().WithMessage("*frontendLibraries*shared stack only*");
        // Studio has a slot variant: named, it runs (its build output on the slot's own port).
        ProfileResolver.Resolve(config, null, new StartSpec { Slot = "second", Services = ["identityServices", "refineryStudio"] }).Services
            .Should().Contain("refineryStudio");

        var activator = () => ProfileResolver.Resolve(config, null, new StartSpec
        {
            Slot = "second", Services = ["communicationControllerServices"], Settings = new ProfileSettings { HttpActivator = new HttpActivatorSettings { Enabled = true } }
        });
        activator.Should().Throw<InvalidOperationException>().WithMessage("*httpActivator*");

        var badName = () => ProfileResolver.Resolve(config, null, new StartSpec { Slot = "Second" });
        badName.Should().Throw<InvalidOperationException>().WithMessage("*Invalid slot name*");
    }

    [Fact]
    public void A_file_written_before_slots_keeps_the_frontends_exclusive()
    {
        var config = ConfigStore.Parse("""
                                       services:
                                         refineryStudio: { repo: octo-frontend-refinery-studio, command: pwsh }
                                         other: { repo: r, command: x }
                                       """);
        SlotRules.IsExclusive(config, "refineryStudio").Should().BeTrue("the built-in service of that name is exclusive");
        SlotRules.IsExclusive(config, "other").Should().BeFalse();
    }

    [Fact]
    public void A_new_devstack_yaml_leaves_the_built_in_table_out()
    {
        var yaml = ConfigStore.UserDefaultYaml();
        yaml.Should().NotContain("- id: systemDatabase").And.Contain("slotDerivations: built in");
        var config = ConfigStore.Parse(yaml);
        config.SlotDerivations.Should().BeNull();
        config.EffectiveSlotDerivations.Rows.Should().Contain(r => r.Id == "systemDatabase");
        ConfigStore.Serialize(config).Should().NotContain("OctoSystem_{slot.prefix}", "the effective table is never written into the file");
    }

    [Fact]
    public void The_AI_service_of_a_slot_talks_to_the_slots_MCP_service_with_its_own_client_secret_file()
    {
        // AB#11159: the AI service of a lane stack used the shared stack's (or a user-secret ngrok) MCP URL and had no
        // AiMcpAuth client, so knowledge pages and agent conversations failed there.
        var config = DefaultConfig();

        var derived = SlotDeriver.Apply(config, Second, SlotDir);
        var secretFile = $"{SlotDir}/services/aiServices/aimcpauth-client-secret";
        var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "aiServices", null,
            ServicePlanner.StackEnv(derived.Config, ["aiServices", "mcpServices"], new Dictionary<string, string?>(), derived.Env,
                new Dictionary<string, string?>()));

        plan.Env.Should().Contain("OCTO_KNOWLEDGEPLATFORMUPDATES__MCPSERVERURL", "https://localhost:5117", "the slot's MCP service (5017 + 100)")
            .And.Contain("OCTO_AGENTRUNNER__MCPBASEURL", "https://localhost:5117")
            .And.Contain("OCTO_AI__OCTOMESHMCPSERVICEURL", "https://localhost:5117")
            .And.Contain("OCTO_AIMCPAUTH__CLIENTID", "octo-ai-adapter")
            .And.Contain("OCTO_AIMCPAUTH__CLIENTSECRETFILE", secretFile)
            .And.NotContainKey("OCTO_AIMCPAUTH__CLIENTSECRET", "only the path of the secret reaches the service");
        derived.Rows.Should().ContainSingle(r => r.Id == "aiMcpClientSecretFile").Which.Should().Match<SlotDerivedRow>(r =>
            r.SecretFile && r.Value == secretFile && r.Isolate && r.Services!.SequenceEqual(new[] { "aiServices" }));
        foreach (var other in derived.Config.Services.Where(s => s.Key != "aiServices"))
        {
            other.Value.Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_AIMCPAUTH__") || k == "OCTO_AGENTRUNNER__MCPBASEURL" ||
                                                          k == "OCTO_KNOWLEDGEPLATFORMUPDATES__MCPSERVERURL", $"{other.Key} does not read them");
        }

        var main = SlotDeriver.Apply(config, SlotInfo.Default, SlotDir);
        main.Config.Services["aiServices"].Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_AIMCPAUTH__"), "the shared stack derives nothing");
    }

    [Fact]
    public void A_lane_stack_opens_the_agent_host_channel_and_takes_transcripts_without_overrides()
    {
        // AB#11415: every lane needed per-service envVars on identityServices and aiServices for agent hosts, and a daemon
        // restart lost them. Now the slot derives them on every start.
        var config = DefaultConfig();
        var derived = SlotDeriver.Apply(config, Second, SlotDir);
        var secretFile = $"{SlotDir}/services/aiServices/agenthost-provisioner-secret";
        var stackEnv = ServicePlanner.StackEnv(derived.Config, ["identityServices", "aiServices"], new Dictionary<string, string?>(), derived.Env,
            new Dictionary<string, string?>());

        var ai = ServicePlanner.Plan(derived.Config, Context(derived.Config), "aiServices", null, stackEnv);
        ai.Env.Should().Contain("OCTO_AGENTHOSTS__PROVISIONERCLIENTSECRETFILE", secretFile)
            .And.Contain("OCTO_AGENTHOSTS__ALLOWEDHOSTS__0", "lanehost/wks-s1/laneowner", "the lane's test host: tenant, wks-<slot prefix>, owner")
            .And.Contain("OCTO_SESSIONTRANSCRIPTS__ENABLED", "true")
            .And.NotContainKey("OCTO_AGENTHOSTS__PROVISIONERCLIENTSECRET", "only the path of the secret reaches the service");
        derived.Rows.Should().ContainSingle(r => r.Id == "agentHostProvisionerSecretFile").Which.Should().Match<SlotDerivedRow>(r =>
            r.SecretFile && r.Isolate && r.Value == secretFile && r.Services!.SequenceEqual(new[] { "aiServices" }));

        var identity = ServicePlanner.Plan(derived.Config, Context(derived.Config), "identityServices", null, stackEnv);
        identity.Env.Should().Contain("OCTO_IDENTITY__CLIENTPROVISIONING__ALLOWEDCLIENTIDPREFIXES__0", "agent-host-")
            .And.Contain("OCTO_IDENTITY__CLIENTPROVISIONING__ALLOWEDROLENAMES__0", "AgentSessionReporter")
            .And.Contain("OCTO_IDENTITY__CLIENTPROVISIONING__ALLOWEDROLENAMES__1", "AgentSessionTranscriptPublisher");

        foreach (var other in derived.Config.Services.Where(s => s.Key != "aiServices"))
        {
            other.Value.Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_AGENTHOSTS__") || k.StartsWith("OCTO_SESSIONTRANSCRIPTS__"),
                $"{other.Key} does not read them");
        }

        foreach (var other in derived.Config.Services.Where(s => s.Key != "identityServices"))
        {
            other.Value.Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_IDENTITY__CLIENTPROVISIONING__"), $"{other.Key} does not read them");
        }

        derived.Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_AGENTHOSTS__") || k.StartsWith("OCTO_IDENTITY__CLIENTPROVISIONING__") ||
                                                  k.StartsWith("OCTO_SESSIONTRANSCRIPTS__"), "service rows, not stack-wide ones");
    }

    [Fact]
    public void The_shared_stack_gets_no_agent_host_settings()
    {
        // AB#11415 invariant I2: the default slot (shared stack) stays as configured.
        var main = SlotDeriver.Apply(DefaultConfig(), SlotInfo.Default, SlotDir);

        foreach (var service in main.Config.Services)
        {
            service.Value.Env.Keys.Should().NotContain(k => k.StartsWith("OCTO_AGENTHOSTS__") || k.StartsWith("OCTO_SESSIONTRANSCRIPTS__") ||
                                                            k.StartsWith("OCTO_IDENTITY__CLIENTPROVISIONING__"), $"{service.Key} in the shared stack");
        }

        main.Env.Should().BeEmpty();
    }

    [Fact]
    public void An_explicit_override_beats_the_derived_agent_host_rows()
    {
        // AB#11415 invariant I3: a developer's envVars still win (another test host, another secret file).
        var config = DefaultConfig();
        var derived = SlotDeriver.Apply(config, Second, SlotDir);
        var stackEnv = ServicePlanner.StackEnv(derived.Config, ["aiServices"], new Dictionary<string, string?>(), derived.Env,
            new Dictionary<string, string?>());
        var own = new ServiceOverride
        {
            Env = new Dictionary<string, string?>
            {
                ["OCTO_AGENTHOSTS__ALLOWEDHOSTS__0"] = "mytenant/wks-9/me",
                ["OCTO_SESSIONTRANSCRIPTS__ENABLED"] = "false"
            }
        };

        var plan = ServicePlanner.Plan(derived.Config, Context(derived.Config), "aiServices", own, stackEnv);

        plan.Env.Should().Contain("OCTO_AGENTHOSTS__ALLOWEDHOSTS__0", "mytenant/wks-9/me").And.Contain("OCTO_SESSIONTRANSCRIPTS__ENABLED", "false");
    }

    [Fact]
    public void Platform_services_announce_the_slots_AI_and_MCP_URLs_only_when_those_services_run()
    {
        // AB#11159 AC 3: Studio reads aiServices and mcpServices from platform services' _configuration.
        var config = DefaultConfig();
        var derived = SlotDeriver.Apply(config, Second, SlotDir);

        var withAi = ServicePlanner.StackEnv(derived.Config, ["platformServices", "aiServices", "mcpServices"], new Dictionary<string, string?>(),
            derived.Env, new Dictionary<string, string?>());
        var withoutAi = ServicePlanner.StackEnv(derived.Config, ["platformServices"], new Dictionary<string, string?>(), derived.Env,
            new Dictionary<string, string?>());

        withAi.Should().Contain("OCTO_PLATFORMSERVICES__AISERVICESURL", "https://localhost:5119").And.Contain("OCTO_PLATFORMSERVICES__MCPSERVICEURL",
            "https://localhost:5117");
        withoutAi.Should().NotContainKey("OCTO_PLATFORMSERVICES__AISERVICESURL").And.NotContainKey("OCTO_PLATFORMSERVICES__MCPSERVICEURL");
    }

    [Theory]
    [InlineData("/etc/secret")]
    [InlineData("{slotDir}/../outside")]
    [InlineData("relative/secret")]
    public void A_secret_file_row_must_name_a_file_inside_the_slots_folder(string value)
    {
        var yaml = $$"""
                     services:
                       web:
                         repo: r
                     slotDerivations:
                       rows:
                         - id: webSecret
                           keys: [OCTO_WEB__SECRETFILE]
                           value: "{{value}}"
                           services: [web]
                           secretFile: true
                     """;

        var parse = () => ConfigStore.Parse(yaml);

        parse.Should().Throw<InvalidOperationException>().WithMessage("*slotDerivations row 'webSecret'*inside the slot's folder*");
        ConfigStore.Parse(yaml.Replace(value, "{filesDir}/web-secret")).EffectiveSlotDerivations.Rows
            .Should().Contain(r => r.Id == "webSecret" && r.SecretFile);
    }
}
