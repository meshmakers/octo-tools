using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>AB#11814 - the global.json rules lane_create and lane_build match a lane's repos against a dotnet root with.</summary>
public sealed class LaneSdkTests : IDisposable
{
    private readonly string _root = Directory.CreateTempSubdirectory("lane-sdk-").FullName;

    public void Dispose() => Directory.Delete(_root, recursive: true);

    private string Root(string name, params string[] sdks)
    {
        var root = Path.Combine(_root, name);
        foreach (var sdk in sdks)
        {
            Directory.CreateDirectory(Path.Combine(root, "sdk", sdk));
        }

        Directory.CreateDirectory(root);
        File.WriteAllText(Path.Combine(root, OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet"), "");
        return root;
    }

    private static SdkPin Pin(string version, string rollForward = "latestPatch", bool allowPrerelease = true) => new("octo-a", version, rollForward, allowPrerelease);

    [Theory]
    [InlineData("11.0.100", "latestFeature", "11.0.101", true)]
    [InlineData("11.0.100", "latestFeature", "11.0.200", true)]
    [InlineData("11.0.100", "latestFeature", "10.0.405", false)]
    [InlineData("11.0.100", "latestFeature", "11.1.100", false)]
    [InlineData("11.0.100", "latestPatch", "11.0.105", true)]
    [InlineData("11.0.100", "latestPatch", "11.0.200", false)]
    [InlineData("11.0.100", "patch", "11.0.100", true)]
    [InlineData("10.0.100", "latestMinor", "10.2.100", true)]
    [InlineData("10.0.100", "latestMinor", "11.0.100", false)]
    [InlineData("10.0.100", "latestMajor", "11.0.101", true)]
    [InlineData("10.0.100", "major", "9.0.100", false)]
    [InlineData("11.0.100", "disable", "11.0.101", false)]
    [InlineData("11.0.100", "disable", "11.0.100", true)]
    [InlineData("11.0.100", "latestFeature", "11.0.100-rc.2.25502.107", false)]
    [InlineData("11.0.100-preview.1", "latestFeature", "11.0.100-rc.2", true)]
    public void Satisfies_follows_the_rollForward_rules(string version, string rollForward, string installed, bool expected) =>
        LaneSdk.Satisfies(Pin(version, rollForward), installed).Should().Be(expected);

    [Fact]
    public void A_prerelease_sdk_does_not_satisfy_a_pin_that_forbids_prereleases()
    {
        LaneSdk.Satisfies(Pin("11.0.100-preview.1", "latestFeature", allowPrerelease: false), "11.0.100-rc.2").Should().BeFalse();
        LaneSdk.Satisfies(Pin("11.0.100-preview.1", "latestFeature", allowPrerelease: false), "11.0.101").Should().BeTrue();
    }

    [Fact]
    public void ReadPin_reads_version_and_rollForward_and_ignores_what_is_no_pin()
    {
        var repo = Path.Combine(_root, "octo-a");
        Directory.CreateDirectory(repo);
        LaneSdk.ReadPin("octo-a", repo).Should().BeNull("no global.json");

        File.WriteAllText(Path.Combine(repo, "global.json"), """{ /* comment */ "sdk": { "version": "11.0.100", "rollForward": "latestFeature", }, }""");
        LaneSdk.ReadPin("octo-a", repo).Should().Be(new SdkPin("octo-a", "11.0.100", "latestFeature", true));

        File.WriteAllText(Path.Combine(repo, "global.json"), """{ "sdk": { "version": "11.0.100", "rollForward": "sideways", "allowPrerelease": false } }""");
        LaneSdk.ReadPin("octo-a", repo).Should().Be(new SdkPin("octo-a", "11.0.100", "latestPatch", false), "an unknown rollForward is the muxer's default");

        File.WriteAllText(Path.Combine(repo, "global.json"), """{ "msbuild-sdks": { "Microsoft.Build.Traversal": "4.1.0" } }""");
        LaneSdk.ReadPin("octo-a", repo).Should().BeNull("no sdk section");
        File.WriteAllText(Path.Combine(repo, "global.json"), """{ "sdk": { "version": "latest" } }""");
        LaneSdk.ReadPin("octo-a", repo).Should().BeNull("no version number");
        File.WriteAllText(Path.Combine(repo, "global.json"), "{ not json");
        LaneSdk.ReadPin("octo-a", repo).Should().BeNull("a broken file is the build's to report");
    }

    [Fact]
    public void DaemonRoot_is_the_folder_of_the_first_dotnet_on_path_or_its_libexec()
    {
        var empty = Path.Combine(_root, "empty");
        Directory.CreateDirectory(empty);
        var plain = Root("plain", "10.0.405");
        LaneSdk.DaemonRoot(string.Join(Path.PathSeparator, empty, plain)).Should().Be(plain);
        LaneSdk.DaemonRoot(empty).Should().BeNull();
        LaneSdk.DaemonRoot(null).Should().BeNull();

        // Homebrew: bin/dotnet is a wrapper script next to libexec/ with the SDKs.
        var keg = Path.Combine(_root, "Cellar", "dotnet@10", "10.0.405");
        var libexec = Root(Path.Combine("Cellar", "dotnet@10", "10.0.405", "libexec"), "10.0.405");
        Directory.CreateDirectory(Path.Combine(keg, "bin"));
        File.WriteAllText(Path.Combine(keg, "bin", OperatingSystem.IsWindows() ? "dotnet.exe" : "dotnet"), "#!/bin/bash");
        LaneSdk.DaemonRoot(Path.Combine(keg, "bin")).Should().Be(libexec);

        if (!OperatingSystem.IsWindows())
        {
            var bin = Path.Combine(_root, "bin");
            Directory.CreateDirectory(bin);
            File.CreateSymbolicLink(Path.Combine(bin, "dotnet"), Path.Combine(plain, "dotnet"));
            LaneSdk.DaemonRoot(bin).Should().Be(plain, "a link on PATH is followed to the root");
        }
    }

    [Fact]
    public void Decide_keeps_the_daemons_sdk_when_it_satisfies_every_pin_and_picks_the_first_candidate_otherwise()
    {
        var sdk10 = Root("ten", "10.0.405");
        var sdk11 = Root("eleven", "11.0.101");
        var alsoEleven = Root("eleven-b", "11.0.102");
        var host = new LaneSdkHost(sdk10, [Path.Combine(_root, "missing"), sdk11, alsoEleven]);

        LaneSdk.Decide("ab1", [], host, "net10.0").Should().Be(new LaneSdkDecision(null, null, false));
        LaneSdk.Decide("ab1", [Pin("10.0.400")], host, "net10.0").Should().Be(new LaneSdkDecision(null, null, false));

        var picked = LaneSdk.Decide("ab1", [Pin("11.0.100", "latestFeature")], host, "net10.0");
        picked.Setting.Should().Be(new LaneDotnet(sdk11, "net11.0"));
        picked.Unmet.Should().BeFalse();

        LaneSdk.Decide("ab1", [Pin("11.0.100", "latestFeature")], host, "net11.0").Setting.Should().Be(new LaneDotnet(sdk11, null),
            "no target framework when the daemon's already is that major");
        LaneSdk.Decide("ab1", [Pin("11.0.100", "latestFeature"), Pin("10.0.400")], host, "net10.0").Unmet.Should().BeTrue("no root satisfies both pins");
        LaneSdk.Decide("ab1", [Pin("11.0.100", "latestFeature")], new LaneSdkHost(null, [sdk11]), "net10.0").Setting!.DotnetRoot.Should().Be(sdk11,
            "an unknown daemon dotnet satisfies nothing");
    }

    [Fact]
    public void BuildRefusal_judges_the_lanes_root_first_then_the_daemons_and_names_lane_dotnet()
    {
        var sdk10 = Root("ten", "10.0.405");
        var sdk11 = Root("eleven", "11.0.101");
        SdkPin[] pins = [Pin("11.0.100", "latestFeature")];

        LaneSdk.BuildRefusal("ab1", pins, null, sdk10).Should().StartWith("lane_build refused: global.json asks for octo-a: SDK 11.0.100")
            .And.Contain("the daemon's dotnet").And.Contain("lane_dotnet(owner, lane=\"ab1\"");
        LaneSdk.BuildRefusal("ab1", pins, new LaneDotnet(sdk11, null), sdk10).Should().BeNull();
        LaneSdk.BuildRefusal("ab1", pins, new LaneDotnet(sdk10, null), sdk11).Should().Contain("the lane's dotnet", "the lane's root is what its build uses");
        LaneSdk.BuildRefusal("ab1", pins, new LaneDotnet(null, "net11.0"), sdk11).Should().BeNull("a target framework alone keeps the daemon's root");
        LaneSdk.BuildRefusal("ab1", [], null, sdk10).Should().BeNull();
        LaneSdk.BuildRefusal("ab1", pins, null, null).Should().BeNull("an unknown daemon dotnet is not judged");
    }
}
