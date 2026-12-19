using System.Net;
using FluentAssertions;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     AB#11416: octo-cli creates and changes identity clients through the asset repository's CK methods, so a lane stack started
///     without assetRepoServices failed the login (client creation) and the overlay with octo-cli exit 157. They wait for it now
///     and run once it starts.
/// </summary>
public sealed partial class SlotSetupTests
{
    [Fact]
    public async Task Without_the_asset_repository_the_login_and_the_overlay_wait_for_it_and_run_when_it_starts()
    {
        var port = TestPorts.Free();
        var listener = new HttpListener();
        listener.Prefixes.Add($"http://127.0.0.1:{port}/");
        listener.Start();
        using var stop = new CancellationTokenSource();
        var serve = Task.Run(async () =>
        {
            while (!stop.IsCancellationRequested)
            {
                try
                {
                    var context = await listener.GetContextAsync();
                    context.Response.StatusCode = 200;
                    context.Response.Close();
                }
                catch (Exception e) when (e is HttpListenerException or ObjectDisposedException or InvalidOperationException)
                {
                    return;
                }
            }
        }, Ct);
        try
        {
            var ports = TestPorts.Free();
            var services = IdentityService.Replace("5003", ports.ToString()).Replace("5002", (ports + 1).ToString()) +
                           $"\n    healthUrl: http://127.0.0.1:{port}/identity\n" +
                           "  assetRepoServices:\n    repo: octo-a\n    workingDirectory: .\n    command: pwsh\n" +
                           "    args: [\"-NoProfile\", \"-NonInteractive\", \"-Command\", \"Start-Sleep 30\"]\n" +
                           $"    healthUrl: http://127.0.0.1:{port}/assets\n";
            var setup = Create(services);
            Answer();

            var started = await setup.Supervisor.StartStackAsync("lane:ab1-one", new StartSpec { Slot = Lane, Checkout = "wt-" + Lane, Services = ["identityServices"] },
                null, false, true, TimeSpan.FromSeconds(30), Ct);

            started.Setup!.Steps.Select(s => (s.Step, s.Status)).Should().Equal(("admin", "done"), ("octoCli", "done"), ("login", "skipped"), ("overlay", "skipped"));
            started.Setup.Steps.Single(s => s.Step == "overlay").Summary.Should().Contain("assetRepoServices does not run in lane stack 'ab1-one'")
                .And.Contain("service_start(owner, lane=\"ab1-one\", services=[\"assetRepoServices\"])");
            started.Warnings.Should().Contain(w => w.Contains("Setup step 'login'") && w.Contains("waits for assetRepoServices"))
                .And.NotContain(w => w.Contains("exit 157"));
            Scripts().Should().NotContain(c => c.Contains("LogInClientCredentials") || c.Contains("Invoke-IdentityOverlay"),
                "octo-cli is not called against a missing asset repository");

            // stack_setup by hand says the same, it does not fail.
            var manual = await setup.Ops.SetupAsync("agent-1", Lane, null, ["overlay"], [], false, Ct);
            manual.Steps.Single().Status.Should().Be("skipped");

            // The asset repository comes: the waiting steps run.
            var assets = await setup.Supervisor.StartServicesAsync("lane:ab1-one", ["assetRepoServices"], null, true, TimeSpan.FromSeconds(30), Ct, slot: Lane);

            assets.Setup.Should().NotBeNull("the start of the asset repository runs the steps that waited for it");
            assets.Setup!.Steps.Select(s => (s.Step, s.Status)).Should().Equal(("login", "done"), ("overlay", "done"));
            Scripts().Should().Contain(c => c.Contains("Invoke-IdentityOverlay"));

            // Once the setup succeeded, another start of the asset repository does not repeat it.
            await setup.Supervisor.StopServicesAsync("lane:ab1-one", ["assetRepoServices"], Ct, slot: Lane);
            var again = await setup.Supervisor.StartServicesAsync("lane:ab1-one", ["assetRepoServices"], null, true, TimeSpan.FromSeconds(30), Ct, slot: Lane);
            again.Setup.Should().BeNull();

            await setup.Supervisor.StopServicesAsync("lane:ab1-one", null, Ct, slot: Lane);
        }
        finally
        {
            await stop.CancelAsync();
            listener.Close();
            await serve;
        }
    }
}
