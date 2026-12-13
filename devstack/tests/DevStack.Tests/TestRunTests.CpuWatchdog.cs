using System.Diagnostics;
using FluentAssertions;

namespace Meshmakers.Octo.DevStack.Tests;

/// <summary>
///     The collection of tests whose outcome depends on the processor time real processes get within a short time
///     (AB#10984). xUnit runs a collection with <c>DisableParallelization</c> after all parallel collections, alone, so
///     no other test class starves (or is starved by) the busy processes these tests start.
/// </summary>
[CollectionDefinition(Name, DisableParallelization = true)]
public sealed class CpuSensitiveCollection
{
    public const string Name = "CPU-sensitive (runs alone)";
}

public sealed partial class TestRunTests
{
    /// <summary>
    ///     The idle watchdog against real busy or sleeping processes (AB#9812): whether a silent run counts as alive depends
    ///     on how much processor time its process tree gets within one sample interval. Under the full parallel suite a
    ///     busy child got less than the threshold, or its nested pwsh started only after the idle limit, and a working
    ///     run was ended (AB#10984) - so these tests run alone, with margins that still prove what they claim.
    /// </summary>
    [Collection(CpuSensitiveCollection.Name)]
    public sealed class CpuWatchdog : IDisposable
    {
        private readonly TestRunTests _runs = new();

        public void Dispose() => _runs.Dispose();

        [Fact]
        public async Task A_silent_test_run_whose_process_keeps_working_outlives_the_idle_timeout()
        {
            // Nothing is printed and no test log is written for 12 s; 5 s of quiet are allowed - but the process works all
            // the time. 5 s leave room for the start of the nested pwsh before it burns; 12 s are more than twice the limit.
            var idleTimeout = TimeSpan.FromSeconds(5);
            var launcher = new QuietTestLauncher(_runs._checkout.Lane, 12, writeTestLog: false, busy: true);
            var queue = _runs.Create(launcher: launcher, idleTimeout: idleTimeout, busyCpu: TimeSpan.FromMilliseconds(100),
                cpuSampleInterval: TimeSpan.FromMilliseconds(250));
            var watch = Stopwatch.StartNew();

            var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
            var done = await WaitAsync(queue, job.Id);

            done.State.Should().Be("succeeded", "a silent run whose processes use processor time is alive ({0})", done.Outcome?.Summary);
            watch.Elapsed.Should().BeGreaterThan(idleTimeout + idleTimeout,
                "the run stayed silent for more than twice the idle limit: only its processor time kept it alive");
        }

        [Fact]
        public async Task A_silent_test_run_that_uses_no_processor_time_is_still_terminated_and_names_the_running_project()
        {
            // The same watchdog settings, but the process sleeps: a hang. The outcome names the project that ran.
            var launcher = new QuietTestLauncher(_runs._checkout.Lane, 20, writeTestLog: false, host: "windows");
            var queue = _runs.Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3), busyCpu: TimeSpan.FromMilliseconds(500),
                cpuSampleInterval: TimeSpan.FromMilliseconds(250));

            var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
            var done = await WaitAsync(queue, job.Id);

            done.State.Should().Be("failed", "a sleeping process is no work: the watchdog still ends a hung run");
            done.Outcome!.FailedStep.Should().Be("timeout");
            done.Outcome.Summary.Should().Contain("no processor time of the test processes").And.EndWith("the test run was terminated (A.Tests terminated while it ran)",
                "the outcome names the test project that ran when the watchdog fired");
        }

        [Fact]
        public async Task A_hung_run_whose_cmdlet_pwsh_burns_processor_time_is_still_terminated()
        {
            // The pwsh of Invoke-OctoTestRun runs the docker limiter every second also while the test host hangs: its processor
            // time is no sign of a working test (Kassandra, AB#9812). Here that pwsh burns far more than busyCpu per sample, so
            // the run stays alive if the watchdog counted the first level below the launcher's wrapper (skipLevels < 2).
            var launcher = new QuietTestLauncher(_runs._checkout.Lane, 20, writeTestLog: false, rootBusy: true);
            var queue = _runs.Create(launcher: launcher, idleTimeout: TimeSpan.FromSeconds(3), busyCpu: TimeSpan.FromMilliseconds(100),
                cpuSampleInterval: TimeSpan.FromMilliseconds(250));

            var job = await queue.EnqueueAsync(Tests("octo-a"), Ct);
            var done = await WaitAsync(queue, job.Id);

            done.State.Should().Be("failed", "the cmdlet pwsh's own work does not keep a hung run alive ({0})", done.Outcome?.Summary);
            done.Outcome!.FailedStep.Should().Be("timeout");
        }
    }
}
