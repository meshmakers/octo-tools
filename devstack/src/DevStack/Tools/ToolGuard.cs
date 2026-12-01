using Meshmakers.Octo.DevStack.Leasing;
using Meshmakers.Octo.DevStack.Runtime;
using ModelContextProtocol;

namespace Meshmakers.Octo.DevStack.Tools;

/// <summary>Turns expected failures into tool errors whose message reaches the agent.</summary>
internal static class ToolGuard
{
    public static async Task<T> Run<T>(Func<Task<T>> action)
    {
        try
        {
            return await action();
        }
        catch (Exception e) when (e is InvalidOperationException or ArgumentException or LeaseHeldException or IOException
                                      or UnauthorizedAccessException)
        {
            throw new McpException(e.Message, e);
        }
    }

    public static T Run<T>(Func<T> action)
    {
        try
        {
            return action();
        }
        catch (Exception e) when (e is InvalidOperationException or ArgumentException or LeaseHeldException or IOException
                                      or UnauthorizedAccessException)
        {
            throw new McpException(e.Message, e);
        }
    }

    /// <summary>The sentence every tool run through <see cref="Long{T}" /> adds to its description.</summary>
    public const string LongCallNote =
        " It runs as an operation of the daemon that does not depend on this call (Claude Code ends a tool call after about 60 s): when it " +
        "takes longer than about 40 s the answer is the running operation instead (id 'op<n>-<time>', kind, target, state running) - " +
        "job_status(id, waitSeconds=50) gives its result or error later. Asking for the same call again (same owner and arguments) while it " +
        "runs starts nothing and returns that operation. A running operation cannot be cancelled (job_cancel takes jobs only); it ends by itself.";

    /// <summary>
    ///     A tool call that can take longer than the MCP client waits (about 60 s): run as a tracked operation on the daemon's
    ///     lifetime token (<see cref="LongOperations" />), answered with its result or, after <see cref="LongOperations.AnswerWithin" />,
    ///     with the running operation. Without <paramref name="operations" /> (tests that build a tool by hand) it runs within the call.
    /// </summary>
    public static Task<object> Long<T>(LongOperations? operations, string kind, string target, string? owner, Func<CancellationToken, Task<T>> work,
        CancellationToken caller, object? arguments = null) where T : notnull =>
        operations == null
            ? Run(async () => (object)await work(caller))
            : Run(() => operations.RunAsync(kind, target, owner, work, caller, arguments));

    /// <summary>The target of a stack operation: the lane, the slot or the shared stack, with the services it names.</summary>
    public static string StackTarget(string? lane, string? slot, IEnumerable<string>? services = null)
    {
        var stack = !string.IsNullOrWhiteSpace(lane) ? $"lane {lane.Trim()}" : !string.IsNullOrWhiteSpace(slot) ? $"slot {slot.Trim()}" : "the shared stack";
        var names = services?.Select(s => s.Trim()).Order(StringComparer.OrdinalIgnoreCase).ToList();
        return names is { Count: > 0 } ? $"{stack} ({string.Join(", ", names)})" : stack;
    }

    public static TimeSpan Timeout(int seconds) => TimeSpan.FromSeconds(Math.Clamp(seconds, 1, 900));
}
