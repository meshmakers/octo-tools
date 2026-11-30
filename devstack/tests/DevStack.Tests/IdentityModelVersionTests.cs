using FluentAssertions;
using Meshmakers.Octo.DevStack.Runtime;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>The System.Identity version of the repository an identity service runs from, and the login step's blocker.</summary>
public sealed class IdentityModelVersionTests : IDisposable
{
    private readonly string _repo = Path.Combine(Path.GetTempPath(), "devstack-identity-" + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        if (Directory.Exists(_repo))
        {
            Directory.Delete(_repo, true);
        }
    }

    private void Model(string modelId)
    {
        var file = Path.Combine(_repo, IdentityModelVersion.ModelFile);
        Directory.CreateDirectory(Path.GetDirectoryName(file)!);
        File.WriteAllText(file, $"\"$schema\": \"https://schemas.meshmakers.cloud/construction-kit-meta.schema.json\"\n# 3.9.0 lets a client ...\nmodelId: {modelId}\ntypes: []\n");
    }

    [Fact]
    public void The_version_comes_from_the_modelId_line_of_the_repositorys_ckModel()
    {
        Model("System.Identity-3.9.0");

        IdentityModelVersion.Read(_repo).Should().Be(new Version(3, 9, 0));
    }

    [Fact]
    public void A_missing_file_or_another_model_reads_as_unknown_and_never_blocks()
    {
        IdentityModelVersion.Read(_repo).Should().BeNull();
        IdentityModelVersion.LoginBlocker(_repo, "ab1").Should().BeNull("without a version the step runs and octo-cli decides");
        IdentityModelVersion.LoginBlocker(null, "ab1").Should().BeNull("the identity service does not run");

        Model("System.Communication-4.20.0");
        IdentityModelVersion.Read(_repo).Should().BeNull();
    }

    [Theory]
    [InlineData("System.Identity-3.8.0")]
    [InlineData("System.Identity-3.10.1")]
    [InlineData("System.Identity-4.0.0")]
    public void A_version_from_3_8_0_on_does_not_block_the_login(string modelId)
    {
        Model(modelId);

        IdentityModelVersion.LoginBlocker(_repo, "ab1").Should().BeNull();
    }

    [Fact]
    public void An_older_version_blocks_the_login_and_names_the_way_out_for_a_lane()
    {
        Model("System.Identity-3.6.0");

        var blocker = IdentityModelVersion.LoginBlocker(_repo, "ab1");

        blocker.Should().Contain("System.Identity 3.6.0").And.Contain("3.8.0").And.Contain(_repo)
            .And.Contain("lane_add_repo(owner, lane=\"ab1\", repo=\"octo-identity-services\", role=\"consumer\")")
            .And.Contain("stack_setup(owner, lane=\"ab1\", steps=[\"login\"])");
        IdentityModelVersion.LoginBlocker(_repo, null).Should().Contain("update that checkout to origin/main", "a named slot has no lane to add the repo to");
    }
}
