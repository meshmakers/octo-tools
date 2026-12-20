using System.Text.Json.Nodes;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Builds;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     lane_publish (AB#11439): a self-contained single-file publish of one project of a lane repository as a job of the build
///     queue. <see cref="FakePwsh"/> stands in for Invoke-Publish; no dotnet publish runs.
/// </summary>
public sealed partial class TestRunTests
{
    private const string PublishParams = ""","Invoke-Publish":["repositoryPath","configuration","publishParameters","laneIsolation","project","outputPath","logFile","DryRun","Json"]}""";

    private const string Sha = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    private static BuildRequest Publish(string repo = "octo-a", string project = "src/Tool/Tool.csproj", string rid = "linux-x64", string? configuration = null,
        string env = "ab1-one") =>
        new() { Owner = "s1", Kind = BuildKind.Publish, Environment = env, Repo = repo, PublishProject = project, Runtime = rid, Configuration = configuration };

    /// <summary>A lane ab1-one with octo-a and its project src/Tool/Tool.csproj; returns the lane folder.</summary>
    private string PublishLane()
    {
        Env("ab1-one", "octo-a");
        var lane = Path.Combine(_checkout.Root, "wt-ab1-one");
        Directory.CreateDirectory(Path.Combine(lane, "octo-a", "src", "Tool"));
        File.WriteAllText(Path.Combine(lane, "octo-a", "src", "Tool", "Tool.csproj"), "<Project />");
        _fake.Capabilities = FakePwsh.TestParams[..^1] + PublishParams;
        return lane;
    }

    [Fact]
    public async Task A_lane_publish_runs_Invoke_Publish_with_the_release_switches_into_the_lanes_owner_only_folder_and_names_the_binary()
    {
        var lane = PublishLane();
        var output = Path.Combine(lane, "publish", "octo-a", "Tool", "linux-x64");
        _fake.Build = (_, _, _) => Task.FromResult(FakePwsh.Ok("Invoke-Publish",
            $$"""{"success":true,"exitCode":0,"configuration":"DebugL","outputPath":"{{output.Replace("\\", "\\\\")}}","files":[{"name":"octo-cli.pdb.txt","size":10,"sha256":"{{Sha}}"},{"name":"octo-cli","size":70000000,"sha256":"{{Sha}}"}]}"""));
        var queue = Create();

        var done = await WaitAsync(queue, (await queue.EnqueueAsync(Publish(), Ct)).Id);

        var call = _fake.BuildCalls.Single();
        call.Should().Contain($"Remove-Item -LiteralPath '{output}' -Recurse -Force");
        call.Should().Contain($"Invoke-Publish -repositoryPath '{Path.Combine(lane, "octo-a")}' -project 'src/Tool/Tool.csproj' -configuration 'DebugL' -laneIsolation On");
        call.Should().Contain("-publishParameters @('-r', 'linux-x64', '--self-contained', 'true', '-p:PublishSingleFile=true', '-p:DebugType=None', " +
                              "'-p:DebugSymbols=false', '-p:PublishReferencesDocumentationFiles=false', '-p:Optimize=true')");
        call.Should().Contain($"-outputPath '{output}' -logFile '{output}.log' -Json");
        done.State.Should().Be("succeeded");
        done.Kind.Should().Be("publish");
        done.Outcome!.Summary.Should().StartWith("published octo-cli (70000000 bytes, sha256 0123456789ab").And.EndWith($"into {output}");
        done.StoppedServices.Should().BeEmpty("a publish writes no binary a running service loads");
        done.Publish.Should().BeEquivalentTo(new
        {
            OutputPath = output, Log = output + ".log", Binary = Path.Combine(output, "octo-cli"),
            Files = new[] { new BuildPublishFile("octo-cli", 70000000, Sha), new BuildPublishFile("octo-cli.pdb.txt", 10, Sha) }
        }, o => o.WithStrictOrdering());
        done.Evidence!.Repos.Single().Repo.Should().Be("octo-a");
        if (!OperatingSystem.IsWindows())
        {
            File.GetUnixFileMode(Path.Combine(lane, "publish")).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
        }
    }

    [Fact]
    public async Task A_lane_publish_tightens_an_existing_publish_folder_and_refuses_a_symbolic_link_there()
    {
        var lane = PublishLane();
        var folder = Path.Combine(lane, "publish");
        var queue = Create();
        if (!OperatingSystem.IsWindows())
        {
            Directory.CreateDirectory(folder);
            File.SetUnixFileMode(folder, (UnixFileMode)Convert.ToInt32("777", 8));
            await WaitAsync(queue, (await queue.EnqueueAsync(Publish(), Ct)).Id);
            File.GetUnixFileMode(folder).Should().Be(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute);
            Directory.Delete(folder, true);
        }

        var elsewhere = Directory.CreateDirectory(Path.Combine(_checkout.Root, "shared-elsewhere")).FullName;
        Directory.CreateSymbolicLink(folder, elsewhere);
        var calls = _fake.BuildCalls.Count;

        var act = () => queue.EnqueueAsync(Publish(), Ct);

        (await act.Should().ThrowAsync<InvalidOperationException>()).WithMessage("*symbolic link*");
        _fake.BuildCalls.Count.Should().Be(calls, "nothing ran");
    }

    [Theory]
    [InlineData("src/Tool/Tool.csproj", "linux-x64", "Release", "*Release is refused*")]
    [InlineData("src/Tool/Tool.csproj", "freebsd-x64", null, "*rid 'freebsd-x64' is not supported*")]
    [InlineData("../octo-b/x.csproj", "linux-x64", null, "*relative path inside the repository*")]
    [InlineData("/etc/x.csproj", "linux-x64", null, "*relative path inside the repository*")]
    [InlineData("src/./Tool/Tool.csproj", "linux-x64", null, "*relative path inside the repository*")]
    [InlineData("README.md", "linux-x64", null, "*no project file*")]
    [InlineData("src/Missing/Missing.csproj", "linux-x64", null, "*does not exist*")]
    public async Task A_lane_publish_refuses_a_request_outside_its_rules_before_anything_runs(string project, string rid, string? configuration, string message)
    {
        var lane = PublishLane();
        var queue = Create();

        var act = () => queue.EnqueueAsync(Publish(project: project, rid: rid, configuration: configuration), Ct);

        (await act.Should().ThrowAsync<ArgumentException>()).WithMessage(message);
        _fake.BuildCalls.Should().BeEmpty();
        Directory.Exists(Path.Combine(lane, "publish", "octo-b")).Should().BeFalse();
    }

    [Fact]
    public async Task A_lane_publish_needs_a_lane_a_lane_repository_and_an_octo_tools_with_Invoke_Publish_project()
    {
        PublishLane();
        var queue = Create();

        (await ((Func<Task>)(() => queue.EnqueueAsync(Publish(repo: "octo-b"), Ct))).Should().ThrowAsync<ArgumentException>()).WithMessage("*no repository of lane ab1-one*");
        (await ((Func<Task>)(() => queue.EnqueueAsync(Publish() with { Environment = null }, Ct))).Should().ThrowAsync<ArgumentException>()).WithMessage("*runs in a lane only*");

        _fake.Capabilities = FakePwsh.TestParams;
        var old = Create();
        (await ((Func<Task>)(() => old.EnqueueAsync(Publish(), Ct))).Should().ThrowAsync<InvalidOperationException>()).WithMessage("*AB#11439*");
        _fake.BuildCalls.Should().BeEmpty();
    }

    [Fact]
    public void The_publish_result_lists_files_only_of_a_successful_publish_and_drops_names_that_leave_the_output_folder()
    {
        var planned = new PlannedBuild
        {
            Request = Publish(), Target = "t", Configuration = "DebugL", Steps = [], Warnings = [], Capabilities = BuildCapabilities.None, PublishOutput = "/lane/publish/octo-a/Tool/linux-x64"
        };
        var good = new JsonObject { ["name"] = "octo-cli", ["size"] = 5, ["sha256"] = Sha };

        BuildQueue.PublishOf(planned, [Doc(true, good.DeepClone(), new JsonObject { ["name"] = "../../escape", ["size"] = 1, ["sha256"] = Sha },
                new JsonObject { ["name"] = "short", ["size"] = 1, ["sha256"] = "abc" })])!
            .Files.Should().ContainSingle().Which.Name.Should().Be("octo-cli");
        var failed = BuildQueue.PublishOf(planned, [Doc(false, good.DeepClone())])!;
        failed.Files.Should().BeNull();
        failed.Binary.Should().BeNull();
        BuildQueue.PublishOf(new PlannedBuild { Request = Tests("octo-a"), Target = "t", Configuration = "DebugL", Steps = [], Warnings = [], Capabilities = BuildCapabilities.None }, [])
            .Should().BeNull();
        return;

        static JsonObject Doc(bool success, params JsonNode[] files) =>
            new() { ["command"] = "Invoke-Publish", ["data"] = new JsonObject { ["success"] = success, ["files"] = new JsonArray(files) } };
    }
}
