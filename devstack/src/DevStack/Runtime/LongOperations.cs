using System.Runtime.ExceptionServices;
using System.Text.Json.Serialization;
using Meshmakers.Octo.DevStack.Leasing;
using Microsoft.Extensions.Logging;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>
///     What a tracked operation is doing or did: running, succeeded, failed or canceled; its result once it succeeded, the
///     error once it failed. job_status(id) shows it.
/// </summary>
public sealed record OperationStatus(
    string Id,
    string Kind,
    string Target,
    string State,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Owner,
    DateTimeOffset StartedAt,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    DateTimeOffset? EndedAt,
    double ElapsedSeconds,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    object? Result,
    [property: JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    string? Error,
    IReadOnlyList<string> Notes)
{
    public const string Running = "running";
    public const string Succeeded = "succeeded";
    public const string Failed = "failed";
    public const string Canceled = "canceled";

    /// <summary>Set by job_status(waitSeconds): true when the wait ended before the operation did.</summary>
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public bool? TimedOut { get; init; }

    public bool IsFinal => State != Running;
}

/// <summary>
///     Long-running tool calls (stack start and setup, lane changes, job planning) that must not depend on the caller's MCP
///     call: Claude Code cancels a tool call after about 60 s, and an operation run on the request's token was killed halfway
///     (a lane setup's login, a lane removal). Here the work runs on the daemon's lifetime token; the call waits for it up to
///     <see cref="AnswerWithin" /> and then answers with the running operation (id, kind, target), whose result job_status(id)
///     gives later. The same call asked again by the same owner while its operation runs (same kind, target and arguments) starts nothing and returns that
///     operation. A daemon shutdown cancels the work and the operation says so (state canceled).
/// </summary>
public sealed class LongOperations
{
    /// <summary>Ids start with this prefix ('op12-093015'), so job_status tells them from build and test jobs ('b351-081503').</summary>
    public const string IdPrefix = "op";

    /// <summary>The default wait within a call: below the MCP client's limit of about 60 s, with room for the answer.</summary>
    public static readonly TimeSpan DefaultAnswerWithin = TimeSpan.FromSeconds(40);

    private const int KeepFinished = 100;
    private static readonly TimeSpan KeepFor = TimeSpan.FromHours(24);

    private readonly CancellationToken _lifetime;
    private readonly ILogger? _logger;
    private readonly object _lock = new();
    private readonly Dictionary<string, Operation> _byId = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, Operation> _runningByKey = new(StringComparer.OrdinalIgnoreCase);
    private int _sequence;

    public LongOperations(CancellationToken lifetime, ILogger? logger = null, TimeSpan? answerWithin = null)
    {
        _lifetime = lifetime;
        _logger = logger;
        AnswerWithin = answerWithin ?? DefaultAnswerWithin;
    }

    /// <summary>How long a call waits for its operation before it answers with the running operation.</summary>
    public TimeSpan AnswerWithin { get; }

    /// <summary>Whether <paramref name="id" /> names an operation (and not a build or test job).</summary>
    public static bool IsOperationId(string? id) =>
        id != null && id.Length > IdPrefix.Length && id.StartsWith(IdPrefix, StringComparison.OrdinalIgnoreCase) && char.IsDigit(id[IdPrefix.Length]);

    /// <summary>
    ///     Runs <paramref name="work" /> on the daemon's lifetime token as the operation <paramref name="kind" /> of
    ///     <paramref name="target" />, or joins the one of the same kind, target, owner and arguments that runs (another call gets its own operation, which
    ///     meets the leases and gates as before). Ends within
    ///     <see cref="AnswerWithin" />: the work's own result (or its exception) when it finished in time and this call
    ///     started it; otherwise the <see cref="OperationStatus" /> - running, or, for a call that joined, finished with its
    ///     result. A cancelled caller only ends the wait, never the work.
    /// </summary>
    /// <param name="arguments">
    ///     The call's other arguments (serialized into the join key): only the identical call joins; one with other arguments
    ///     runs as its own operation and meets the gates as before.
    /// </param>
    public async Task<object> RunAsync<T>(string kind, string target, string? owner, Func<CancellationToken, Task<T>> work, CancellationToken caller,
        object? arguments = null)
        where T : notnull
    {
        Operation operation;
        bool joined;
        lock (_lock)
        {
            var key = $"{kind}:{target}:{owner}:{(arguments == null ? "" : System.Text.Json.JsonSerializer.Serialize(arguments))}";
            if (_runningByKey.TryGetValue(key, out var running))
            {
                operation = running;
                joined = true;
            }
            else
            {
                Trim();
                var id = $"{IdPrefix}{++_sequence}-{DateTimeOffset.Now:HHmmss}";
                operation = new Operation(id, key, kind, target, owner, DateTimeOffset.Now);
                _byId[id] = operation;
                _runningByKey[key] = operation;
                joined = false;
                // Task.Run: the work never runs synchronously under the lock, and the caller's ExecutionContext (its lease session) flows.
                operation.Work = Task.Run(() => ExecuteAsync(operation, async token => (object)await work(token)), CancellationToken.None);
            }
        }

        var finished = await WaitAsync(operation, AnswerWithin, caller);
        if (finished && !joined)
        {
            if (operation.Exception != null)
            {
                ExceptionDispatchInfo.Capture(operation.Exception).Throw();
            }

            if (operation.State == OperationStatus.Succeeded)
            {
                return operation.Result!;
            }
        }

        var status = Describe(operation);
        var notes = new List<string>(status.Notes);
        if (joined)
        {
            notes.Insert(0, $"A {kind} of {target} was already {(status.IsFinal ? "started" : "running")} as {operation.Id} (since {operation.StartedAt:HH:mm:ss}" +
                            $"{(operation.Owner != null ? $", by {operation.Owner}" : "")}); this call started nothing and joined it.");
        }

        return status with { Notes = notes };
    }

    /// <summary>The operation <paramref name="id" /> (full 'op12-093015' or short 'op12'), or null when unknown or forgotten.</summary>
    public OperationStatus? Get(string id) => Find(id) is { } operation ? Describe(operation) : null;

    /// <summary>
    ///     Waits until the operation ended or <paramref name="wait" /> passed, then describes it (TimedOut says which).
    ///     Null when the id is unknown.
    /// </summary>
    public async Task<OperationStatus?> WaitAsync(string id, TimeSpan wait, CancellationToken cancellationToken)
    {
        if (Find(id) is not { } operation)
        {
            return null;
        }

        if (wait <= TimeSpan.Zero)
        {
            return Describe(operation);
        }

        var finished = await WaitAsync(operation, wait, cancellationToken);
        return Describe(operation) with { TimedOut = !finished };
    }

    /// <summary>The operations that run now, oldest first (daemon_status: a restart would cancel them halfway).</summary>
    public IReadOnlyList<OperationStatus> Running()
    {
        lock (_lock)
        {
            return _runningByKey.Values.OrderBy(o => o.StartedAt).Select(Describe).ToList();
        }
    }

    /// <summary>The operations of <paramref name="kind" /> whose target is <paramref name="target" />, newest first.</summary>
    public IReadOnlyList<OperationStatus> Of(string kind, string target)
    {
        lock (_lock)
        {
            return _byId.Values.Where(o => string.Equals(o.Kind, kind, StringComparison.OrdinalIgnoreCase) && string.Equals(o.Target, target, StringComparison.OrdinalIgnoreCase))
                .OrderByDescending(o => o.StartedAt).Select(Describe).ToList();
        }
    }

    private Operation? Find(string id)
    {
        lock (_lock)
        {
            if (_byId.TryGetValue(id.Trim(), out var exact))
            {
                return exact;
            }

            var shortId = id.Trim();
            return shortId.Contains('-') ? null : _byId.Values.FirstOrDefault(o => o.Id.StartsWith(shortId + "-", StringComparison.OrdinalIgnoreCase));
        }
    }

    private static async Task<bool> WaitAsync(Operation operation, TimeSpan wait, CancellationToken cancellationToken)
    {
        if (operation.Work is not { } work)
        {
            return false;
        }

        try
        {
            await work.WaitAsync(wait, cancellationToken);
            return true;
        }
        catch (TimeoutException)
        {
            return false;
        }
        catch (OperationCanceledException) when (cancellationToken.IsCancellationRequested)
        {
            // The caller is gone; the work goes on.
            return work.IsCompleted;
        }
    }

    private async Task ExecuteAsync(Operation operation, Func<CancellationToken, Task<object>> work)
    {
        try
        {
            var result = await work(_lifetime);
            operation.Finish(OperationStatus.Succeeded, result, null);
        }
        catch (OperationCanceledException e) when (_lifetime.IsCancellationRequested)
        {
            operation.Finish(OperationStatus.Canceled, null, e, "The daemon stopped while the operation ran; it was cancelled and did not finish. Look at the state " +
                                                                  "it left (stack_status, lane_list) and call again.");
        }
        catch (Exception e)
        {
            operation.Finish(OperationStatus.Failed, null, e);
        }
        finally
        {
            lock (_lock)
            {
                if (_runningByKey.TryGetValue(operation.Key, out var running) && ReferenceEquals(running, operation))
                {
                    _runningByKey.Remove(operation.Key);
                }
            }

            _logger?.LogInformation("Operation {Id} ({Kind} {Target}) {State} after {Seconds:0.0} s", operation.Id, operation.Kind, operation.Target,
                operation.State, (operation.EndedAt!.Value - operation.StartedAt).TotalSeconds);
        }
    }

    private static OperationStatus Describe(Operation operation)
    {
        lock (operation)
        {
            var end = operation.EndedAt ?? DateTimeOffset.Now;
            var notes = new List<string>();
            if (operation.State == OperationStatus.Running)
            {
                notes.Add($"{operation.Kind} of {operation.Target} runs in the daemon and goes on when this call ends (it does not depend on the caller's call). " +
                          $"job_status(\"{operation.Id}\", waitSeconds=50) gives its result; asking for the same {operation.Kind} again while it runs starts nothing.");
            }
            else if (operation.Note != null)
            {
                notes.Add(operation.Note);
            }

            return new OperationStatus(operation.Id, operation.Kind, operation.Target, operation.State, operation.Owner, operation.StartedAt, operation.EndedAt,
                Math.Round((end - operation.StartedAt).TotalSeconds, 1), operation.Result, operation.Exception == null ? null : ErrorOf(operation.Exception), notes);
        }
    }

    private static string ErrorOf(Exception e) =>
        e is InvalidOperationException or ArgumentException or IOException or UnauthorizedAccessException or OperationCanceledException or LeaseHeldException
            ? e.Message
            : $"{e.GetType().Name}: {e.Message}";

    /// <summary>Forgets finished operations older than a day and keeps at most <see cref="KeepFinished" /> of them (under the lock).</summary>
    private void Trim()
    {
        var finished = _byId.Values.Where(o => o.EndedAt != null).OrderByDescending(o => o.EndedAt).ToList();
        foreach (var old in finished.Skip(KeepFinished).Concat(finished.Where(o => DateTimeOffset.Now - o.EndedAt > KeepFor)))
        {
            _byId.Remove(old.Id);
        }
    }

    private sealed class Operation(string id, string key, string kind, string target, string? owner, DateTimeOffset startedAt)
    {
        public string Id { get; } = id;
        public string Key { get; } = key;
        public string Kind { get; } = kind;
        public string Target { get; } = target;
        public string? Owner { get; } = owner;
        public DateTimeOffset StartedAt { get; } = startedAt;
        public Task? Work { get; set; }
        public string State { get; private set; } = OperationStatus.Running;
        public object? Result { get; private set; }
        public Exception? Exception { get; private set; }
        public string? Note { get; private set; }
        public DateTimeOffset? EndedAt { get; private set; }

        public void Finish(string state, object? result, Exception? exception, string? note = null)
        {
            lock (this)
            {
                State = state;
                Result = result;
                Exception = exception;
                Note = note;
                EndedAt = DateTimeOffset.Now;
            }
        }
    }
}
