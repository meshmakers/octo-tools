using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;
using Meshmakers.Octo.DevStack.Common;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     A framework-dependent pwsh (Homebrew's 7.7.1 runs on .NET 11) started with a DOTNET_ROOT (or DOTNET_ROOT_&lt;ARCH&gt;) of
///     another major - the test host of <c>dotnet test</c> on a .NET 10 SDK hands its root to its children - exited with 150
///     before it ran a line. The daemon now starts pwsh without a root that does not hold pwsh's runtime.
/// </summary>
public sealed class PwshDotnetRootTests : IDisposable
{
    private readonly TestCheckout _checkout = new();

    public void Dispose() => _checkout.Dispose();

    private static CancellationToken Ct => TestContext.Current.CancellationToken;

    [Fact]
    public void A_root_holds_a_runtime_of_the_same_major_at_least_the_asked_version()
    {
        var root = DotnetRootWith("10.0.16", "11.0.1");

        PwshDotnetRoot.Holds(root, new Version(11, 0, 0)).Should().BeTrue();
        PwshDotnetRoot.Holds(root, new Version(10, 0, 2)).Should().BeTrue();
        PwshDotnetRoot.Holds(DotnetRootWith("10.0.16"), new Version(11, 0, 0)).Should().BeFalse("only a .NET 10 runtime is there");
        PwshDotnetRoot.Holds(DotnetRootWith("11.0.0"), new Version(11, 0, 1)).Should().BeFalse("the runtime is older than asked");
        PwshDotnetRoot.Holds(Path.Combine(_checkout.Root, "missing"), new Version(11, 0, 0)).Should().BeFalse();
    }

    [Fact]
    public void The_runtime_comes_from_the_runtimeconfig_next_to_the_apphost()
    {
        PwshDotnetRoot.RequiredRuntime(FakePwsh("""{ "runtimeOptions": { "framework": { "name": "Microsoft.NETCore.App", "version": "11.0.0" } } }"""))
            .Should().Be(new Version(11, 0, 0));
        PwshDotnetRoot.RequiredRuntime(FakePwsh(
                """{ "runtimeOptions": { "frameworks": [ { "name": "Microsoft.AspNetCore.App", "version": "9.0.0" }, { "name": "Microsoft.NETCore.App", "version": "9.0.1" } ] } }"""))
            .Should().Be(new Version(9, 0, 1));
        PwshDotnetRoot.RequiredRuntime(FakePwsh("""{ "runtimeOptions": { "includedFrameworks": [ { "name": "Microsoft.NETCore.App", "version": "10.0.0" } ] } }"""))
            .Should().BeNull("a self-contained pwsh brings its runtime");
        PwshDotnetRoot.RequiredRuntime(FakePwsh(null)).Should().BeNull("a wrapper script has no runtimeconfig");
        var dotted = Path.Combine(_checkout.Root, "dotted");
        Directory.CreateDirectory(dotted);
        File.WriteAllText(Path.Combine(dotted, "Octo.Tool"), "");
        File.WriteAllText(Path.Combine(dotted, "Octo.Tool.runtimeconfig.json"),
            """{ "runtimeOptions": { "framework": { "name": "Microsoft.NETCore.App", "version": "10.0.0" } } }""");
        PwshDotnetRoot.RequiredRuntime(Path.Combine(dotted, "Octo.Tool")).Should().Be(new Version(10, 0, 0), "a dot in an apphost's name is no extension");
        PwshDotnetRoot.RequiredRuntime(Path.Combine(dotted, "Octo.Tool.exe")).Should().Be(new Version(10, 0, 0), "only .exe is dropped");
        PwshDotnetRoot.RequiredRuntime(FakePwsh("not json")).Should().BeNull();
    }

    [Fact]
    public void A_pwsh_on_the_PATH_gets_no_root_without_its_runtime_and_keeps_one_with_it()
    {
        var pwsh = FakePwsh("""{ "runtimeOptions": { "framework": { "name": "Microsoft.NETCore.App", "version": "11.0.0" } } }""");
        var path = Path.GetDirectoryName(pwsh) + Path.PathSeparator + "/usr/bin";
        var wrong = DotnetRootWith("10.0.16");
        var right = DotnetRootWith("10.0.16", "11.0.1");

        var env = new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = wrong, [PwshDotnetRoot.ArchitectureVariable] = wrong, ["HOME"] = "/home/me" };
        PwshDotnetRoot.ApplyTo(env, "pwsh", []);
        env.Should().BeEquivalentTo(new Dictionary<string, string?> { ["PATH"] = path, ["HOME"] = "/home/me" }, "no root can replace it");

        env = new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = right, [PwshDotnetRoot.ArchitectureVariable] = wrong };
        PwshDotnetRoot.ApplyTo(env, "pwsh", []);
        env.Should().BeEquivalentTo(new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = right }, "a root with pwsh's runtime stays");

        env = new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = wrong };
        PwshDotnetRoot.ApplyTo(env, "dotnet");
        env.Should().ContainKey("DOTNET_ROOT", "only pwsh is changed");
    }

    [Fact]
    public void A_dropped_root_is_replaced_by_one_that_also_holds_its_runtimes_so_octo_cli_under_pwsh_keeps_net10()
    {
        // AB#11814: the daemon, started by Homebrew's dotnet@10 wrapper, carries DOTNET_ROOT=<dotnet@10>/libexec (.NET 10 only).
        // pwsh (.NET 11) cannot use it; dropped alone, pwsh found .NET 11 in the machine's install location, but octo-cli (net10),
        // which pwsh starts, then found no .NET 10 there and exited with 150 in lane_remove and stack_setup.
        var pwsh = FakePwsh("""{ "runtimeOptions": { "framework": { "name": "Microsoft.NETCore.App", "version": "11.0.0" } } }""");
        var path = Path.GetDirectoryName(pwsh) + Path.PathSeparator + "/usr/bin";
        var dotnet10 = DotnetRootWith("10.0.16");
        var only11 = DotnetRootWith("8.0.22", "11.0.1");
        var both = DotnetRootWith("10.0.16", "11.0.1");

        var env = new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = dotnet10, [PwshDotnetRoot.ArchitectureVariable] = dotnet10 };
        PwshDotnetRoot.ApplyTo(env, "pwsh", [dotnet10, only11, both]);

        env.Should().BeEquivalentTo(new Dictionary<string, string?>
        {
            ["PATH"] = path, ["DOTNET_ROOT"] = Path.GetFullPath(both), [PwshDotnetRoot.ArchitectureVariable] = Path.GetFullPath(both)
        }, "the first root with pwsh's .NET 11 and the dropped root's .NET 10 replaces it; one with .NET 11 alone would strand octo-cli");
    }

    [Fact]
    public void A_replacement_needs_every_major_of_the_dropped_root_at_least_its_lowest_version()
    {
        var runtime = new Version(11, 0, 0);
        var dropped = DotnetRootWith("9.0.4", "10.0.16");

        PwshDotnetRoot.Replacement(dropped, runtime, [DotnetRootWith("10.0.16", "11.0.1")]).Should().BeNull(".NET 9 would be lost");
        PwshDotnetRoot.Replacement(dropped, runtime, [DotnetRootWith("9.0.4", "10.0.3", "11.0.1")]).Should().BeNull("10.0.3 is older than the dropped 10.0.16");
        var all = DotnetRootWith("9.0.8", "10.0.20", "11.0.1");
        PwshDotnetRoot.Replacement(dropped, runtime, [Path.Combine(_checkout.Root, "missing"), "", all]).Should().Be(Path.GetFullPath(all));
        PwshDotnetRoot.Replacement(DotnetRootWith("10.0.16"), runtime, [DotnetRootWith("10.0.16")]).Should().BeNull("the candidate lacks pwsh's runtime");
    }

    [Fact]
    public void A_dropped_root_without_runtimes_is_removed_not_replaced()
    {
        // An empty or missing root gave its children nothing: pwsh keeps finding its runtime where it is installed.
        var pwsh = FakePwsh("""{ "runtimeOptions": { "framework": { "name": "Microsoft.NETCore.App", "version": "11.0.0" } } }""");
        var path = Path.GetDirectoryName(pwsh) + Path.PathSeparator + "/usr/bin";
        var env = new Dictionary<string, string?> { ["PATH"] = path, ["DOTNET_ROOT"] = EmptyRoot() };

        PwshDotnetRoot.ApplyTo(env, "pwsh", [DotnetRootWith("10.0.16", "11.0.1")]);

        env.Should().NotContainKey("DOTNET_ROOT");
    }

    [Fact]
    public void The_usual_install_locations_start_with_Homebrews_default_dotnet()
    {
        var roots = PwshDotnetRoot.DefaultCandidateRoots();

        roots.Should().NotBeEmpty();
        if (!OperatingSystem.IsWindows())
        {
            roots[0].Should().Be("/opt/homebrew/opt/dotnet/libexec", "its opt link holds every runtime brew's dotnet brings (10 and 11 on a workstation)");
            roots.Should().Contain("/usr/local/share/dotnet");
        }
    }

    [Fact]
    public async Task An_older_major_apphost_that_pwsh_starts_finds_its_runtime_when_the_daemon_carries_a_root_without_pwshs()
    {
        // End to end on this machine's real roots, the case of AB#11814: DOTNET_ROOT names a root with the child's runtime but not
        // pwsh's (Homebrew's dotnet@10); pwsh starts a framework-dependent apphost of the older major (here this test assembly's
        // own apphost, net10 like octo-cli). Before the fix the root was dropped and the child exited with 150.
        var pwsh = FrameworkDependentPwsh();
        var pwshRuntime = PwshDotnetRoot.RequiredRuntime(pwsh)!;
        var child = Path.Combine(AppContext.BaseDirectory, OperatingSystem.IsWindows() ? "DevStack.Tests.exe" : "DevStack.Tests");
        if (!File.Exists(child) || PwshDotnetRoot.RequiredRuntime(child) is not { } childRuntime || childRuntime.Major == pwshRuntime.Major)
        {
            Assert.Skip("no apphost of another major than pwsh's next to the test assembly: nothing pwsh could strand");
            return;
        }

        var known = PwshDotnetRoot.DefaultCandidateRoots().Concat(["/opt/homebrew/opt/dotnet@10/libexec", "/usr/local/opt/dotnet@10/libexec"]);
        var dropped = known.FirstOrDefault(r => PwshDotnetRoot.Holds(r, childRuntime) && !PwshDotnetRoot.Holds(r, pwshRuntime));
        if (dropped == null || PwshDotnetRoot.Replacement(dropped, pwshRuntime, PwshDotnetRoot.DefaultCandidateRoots()) == null)
        {
            Assert.Skip($"this machine has no root with .NET {childRuntime.Major} but not .NET {pwshRuntime.Major}, or none with both");
            return;
        }

        var psi = TestProcess.Script($"$o = & {TestProcess.PwshLiteral(child)} -? 2>&1 | Out-String; Write-Output ('child-exit: ' + $LASTEXITCODE); Write-Output $o");
        psi.FileName = pwsh;
        psi.WorkingDirectory = _checkout.Root;
        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(1),
            Environment = new Dictionary<string, string?> { ["DOTNET_ROOT"] = dropped, [PwshDotnetRoot.ArchitectureVariable] = null }
        }, Ct);

        result.ExitCode.Should().Be(0, $"pwsh must start; its output: {result.Output}");
        result.Output.Should().NotContain("child-exit: 150", "the child must find a .NET {0} runtime", childRuntime.Major);
        result.Output.Should().NotContain("You must install or update .NET to run this application.");
        result.Output.Should().Contain("child-exit: ");
    }

    [Theory]
    [InlineData("pwsh", true)]
    [InlineData("pwsh.exe", true)]
    [InlineData("/opt/homebrew/bin/pwsh", true)]
    [InlineData("dotnet", false)]
    [InlineData("/bin/sh", false)]
    [InlineData("powershell", false)]
    [InlineData("", false)]
    [InlineData(null, false)]
    public void Only_pwsh_counts_as_pwsh(string? program, bool expected) => PwshDotnetRoot.IsPwsh(program).Should().Be(expected);

    [Fact]
    public async Task A_pwsh_run_does_not_inherit_a_DOTNET_ROOT_without_its_runtime()
    {
        // The case of the bug: the framework-dependent pwsh itself (not a wrapper), DOTNET_ROOT and DOTNET_ROOT_<ARCH> on a
        // root without pwsh's runtime (an empty folder). Before the fix it exited with 150 (or 131) before it ran a line.
        var apphost = FrameworkDependentPwsh();
        var psi = TestProcess.Script(ProbeScript);
        psi.FileName = apphost;
        psi.WorkingDirectory = _checkout.Root;
        var empty = EmptyRoot();

        var result = await PwshRunner.RunProcessAsync(psi, new PwshRunOptions
        {
            Timeout = TimeSpan.FromMinutes(1),
            Environment = new Dictionary<string, string?> { ["DOTNET_ROOT"] = empty, [PwshDotnetRoot.ArchitectureVariable] = empty }
        }, Ct);

        result.ExitCode.Should().Be(0, $"pwsh must start; its output: {result.Output}");
        result.Output.Should().Contain("dotnet-root: <none>");
    }

    [Fact]
    public async Task A_build_step_does_not_inherit_a_DOTNET_ROOT_without_its_runtime()
    {
        var apphost = FrameworkDependentPwsh();
        var tools = Path.Combine(_checkout.Root, "octo-tools");
        Directory.CreateDirectory(tools);
        var log = Path.Combine(_checkout.Root, "builds", "b7.log");
        var exit = Path.Combine(_checkout.Root, "builds", "b7.1.exit");
        var empty = EmptyRoot();
        var launcher = new DetachedBuildLauncher(_ => (apphost, ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", ProbeScript]));

        var launched = launcher.Start(new BuildLaunch(tools, ProbeScript, log, exit,
            new Dictionary<string, string?> { ["DOTNET_ROOT"] = empty, [PwshDotnetRoot.ArchitectureVariable] = empty }));
        await launched.Process!.WaitForExitAsync(Ct);
        await Task.Delay(300, Ct); // the wrapper moves the marker into place after the step

        BuildStepFiles.ReadExit(exit).Should().Be(0, $"pwsh must start; its log: {TestProcess.ReadLog(log)}");
        TestProcess.ReadLog(log).Should().Contain("dotnet-root: <none>");
    }

    private const string ProbeScript = "Write-Output ('dotnet-root: ' + $(if ($env:DOTNET_ROOT) { 'set' } else { '<none>' }))";

    /// <summary>
    ///     The framework-dependent pwsh apphost of this machine (first on the PATH with a runtimeconfig next to it, also behind
    ///     a symbolic link); the test is skipped on a machine whose pwsh brings its own runtime.
    /// </summary>
    private static string FrameworkDependentPwsh()
    {
        var found = (Environment.GetEnvironmentVariable("PATH") ?? "")
            .Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries)
            .Select(dir => PwshDotnetRoot.Resolve(Path.Combine(dir, OperatingSystem.IsWindows() ? "pwsh.exe" : "pwsh"), null))
            .FirstOrDefault(p => p != null && PwshDotnetRoot.RequiredRuntime(p) != null);
        if (found == null)
        {
            Assert.Skip("no framework-dependent pwsh on this machine: its pwsh does not read DOTNET_ROOT");
        }

        return found;
    }

    private string EmptyRoot()
    {
        var empty = Path.Combine(_checkout.Root, "empty-dotnet-root");
        Directory.CreateDirectory(empty);
        return empty;
    }

    private string DotnetRootWith(params string[] runtimes)
    {
        var root = Path.Combine(_checkout.Root, "dotnet-" + string.Join("-", runtimes));
        foreach (var runtime in runtimes)
        {
            Directory.CreateDirectory(Path.Combine(root, "shared", "Microsoft.NETCore.App", runtime));
        }

        return root;
    }

    private string FakePwsh(string? runtimeConfig)
    {
        var folder = Path.Combine(_checkout.Root, "pwsh-" + Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(folder);
        var apphost = Path.Combine(folder, "pwsh");
        File.WriteAllText(apphost, "");
        if (runtimeConfig != null)
        {
            File.WriteAllText(Path.Combine(folder, "pwsh.runtimeconfig.json"), runtimeConfig);
        }

        return apphost;
    }
}
