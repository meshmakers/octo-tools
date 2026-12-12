using System.Text.Json;
using Meshmakers.Octo.DevStack.Discovery;
using Microsoft.Extensions.Logging;

namespace Meshmakers.Octo.DevStack.Leasing;

/// <summary>A lane's recorded owner (its branch) and session (its ListAgents name), and the takeovers it went through.</summary>
public sealed record LaneOwnerRecord(string Lane, string Owner, string? Session, DateTimeOffset Since)
{
    /// <summary>Every lane_takeover of the lane, oldest first.</summary>
    public IReadOnlyList<LaneTakeover> Takeovers { get; init; } = [];
}

/// <summary>One lane_takeover: who had the lane, who took it, why and when.</summary>
public sealed record LaneTakeover(string FromOwner, string? FromSession, string ToOwner, string? ToSession, string Reason, DateTimeOffset At);

/// <summary>lane_takeover's answer: the lane, its record before (null: none) and after.</summary>
public sealed record LaneTakeoverResult(string Lane, LaneOwnerRecord? Before, LaneOwnerRecord After);

/// <summary>Thrown when a changing call names a lane that belongs to another owner.</summary>
public sealed class LaneOwnedException(string message) : InvalidOperationException(message);

/// <summary>
///     Who may change a lane (AB#10934). A lane's lease is held by the lane itself, so without this every session that knows a
///     lane's name could start, stop, build, test or sync it. A changing call on a lane passes only when its <c>owner</c> (the
///     branch) is the lane's recorded one; the <c>session</c> (a ListAgents name - often a role name such as 'Daidalos', not unique
///     across sessions) is recorded for audit and messages and grants nothing. Anyone else is refused with the recorded
///     owner and the way to take the lane over (<see cref="TakeOver"/>, logged), which replaces an unreachable agent
///     (agent-operating-rules §4a.3). Read-only calls never ask. The record is the daemon's (<c>lane-owners.json</c> in its state
///     folder), written by lane_create and lane_takeover; a lane without one falls back to the owner its manifest names
///     (New-OctoEnvironment -owner). <see cref="Enforce"/> is off by default (tests that exercise other behaviour act for lanes
///     under any owner); the daemon turns it on.
/// </summary>
public sealed class LaneOwners(Func<string?> stateDirectory, ILogger? logger = null)
{
    public const string FileName = "lane-owners.json";
    private static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web) { WriteIndented = true };
    private readonly Lock _lock = new();

    /// <summary>Refuse changing calls of foreign owners. The daemon sets it; off in tests that do not test it.</summary>
    public bool Enforce { get; set; }

    private string? FilePath => stateDirectory() is { Length: > 0 } dir ? Path.Combine(dir, FileName) : null;

    /// <summary>The recorded owner of <paramref name="lane"/>: the daemon's record, else the manifest's owner, else null.</summary>
    public LaneOwnerRecord? Of(EnvironmentInfo lane)
    {
        lock (_lock)
        {
            return RecordOfLocked(lane);
        }
    }

    /// <summary>Records the creator of a new lane (lane_create): a record left over from an earlier lane of that name is replaced.</summary>
    public void Record(EnvironmentInfo lane, string owner, string? session)
    {
        lock (_lock)
        {
            var all = ReadLocked();
            all[lane.Name] = new LaneOwnerRecord(lane.Name, owner.Trim(), Clean(session), DateTimeOffset.Now);
            WriteLocked(all);
        }
    }

    /// <summary>Forgets a removed lane.</summary>
    public void Forget(string lane)
    {
        lock (_lock)
        {
            var all = ReadLocked();
            if (all.Remove(lane.Trim()))
            {
                WriteLocked(all);
            }
        }
    }

    /// <summary>The check of <see cref="Require(EnvironmentInfo, string, string?, string)"/> for a lane given by name; the lane is looked up only when enforced.</summary>
    public void Require(Configuration.DevStackConfig config, string lane, string owner, string? session, string action)
    {
        if (Enforce)
        {
            Require(EnvironmentDiscovery.Find(config, lane), owner, session, action);
        }
    }

    /// <summary>
    ///     Throws <see cref="LaneOwnedException"/> unless <paramref name="owner"/> is the lane's recorded owner (with <see cref="Enforce"/>
    ///     off nothing is checked). The session grants nothing (role names repeat across sessions); the first one the recorded owner
    ///     names is kept for audit and messages.
    /// </summary>
    /// <param name="action">The tool, for the message, e.g. "stack_start".</param>
    public void Require(EnvironmentInfo lane, string owner, string? session, string action)
    {
        if (!Enforce)
        {
            return;
        }

        owner = owner.Trim();
        session = Clean(session);
        lock (_lock)
        {
            var record = RecordOfLocked(lane);
            if (record == null)
            {
                throw new LaneOwnedException(
                    $"{action} refused: lane '{lane.Name}' records no owner (its manifest names none and lane_create did not record one), so the daemon " +
                    $"cannot tell whether it is yours. If it is, take it once with lane_takeover(owner, session, lane=\"{lane.Name}\", reason) - the takeover is logged.");
            }

            var ownerMatches = Same(record.Owner, owner);
            if (ownerMatches)
            {
                if (ownerMatches && record.Session == null && session != null)
                {
                    var all = ReadLocked();
                    all[lane.Name] = record with { Session = session };
                    WriteLocked(all);
                }

                return;
            }

            logger?.LogWarning("{Action} of {Owner} (session {Session}) on lane {Lane} refused: the lane belongs to {LaneOwner} (session {LaneSession})", action, owner,
                session ?? "none", lane.Name, record.Owner, record.Session ?? "none");
            throw new LaneOwnedException(
                $"{action} refused: lane '{lane.Name}' belongs to owner '{record.Owner}'{(record.Session != null ? $" (session {record.Session})" : "")}, " +
                $"not to owner '{owner}'{(session != null ? $" (session {session})" : "")}. Work in your own lane, or pass the lane's branch as owner when you " +
                $"work for it (the session alone does not count). Only when that session is gone and your lead hands the lane to you (agent-operating-rules §4a.3): " +
                $"lane_takeover(owner, session, lane=\"{lane.Name}\", reason) - it is logged and makes you the lane's owner.");
        }
    }

    /// <summary>
    ///     Makes <paramref name="owner"/> and <paramref name="session"/> the lane's owner, with the reason; logged as a warning and
    ///     kept in the record's takeovers. Returns the record before and after.
    /// </summary>
    public (LaneOwnerRecord? Before, LaneOwnerRecord After) TakeOver(EnvironmentInfo lane, string owner, string? session, string reason)
    {
        if (string.IsNullOrWhiteSpace(owner))
        {
            throw new ArgumentException("owner is required.");
        }

        if (string.IsNullOrWhiteSpace(reason))
        {
            throw new ArgumentException("reason is required: say whose lane you take over and why (e.g. the lead's hand-over of an unreachable agent).");
        }

        owner = owner.Trim();
        session = Clean(session);
        lock (_lock)
        {
            var before = RecordOfLocked(lane);
            var takeover = new LaneTakeover(before?.Owner ?? "(none)", before?.Session, owner, session, reason.Trim(), DateTimeOffset.Now);
            var after = new LaneOwnerRecord(lane.Name, owner, session, takeover.At) { Takeovers = [..before?.Takeovers ?? [], takeover] };
            var all = ReadLocked();
            all[lane.Name] = after;
            WriteLocked(all);
            logger?.LogWarning("lane_takeover: {Owner} (session {Session}) took lane {Lane} over from {FromOwner} (session {FromSession}): {Reason}", owner,
                session ?? "none", lane.Name, takeover.FromOwner, takeover.FromSession ?? "none", takeover.Reason);
            return (before, after);
        }
    }

    private LaneOwnerRecord? RecordOfLocked(EnvironmentInfo lane) =>
        ReadLocked().GetValueOrDefault(lane.Name)
        ?? (lane.Manifest?.Owner is { Length: > 0 } manifestOwner && !string.IsNullOrWhiteSpace(manifestOwner)
            ? new LaneOwnerRecord(lane.Name, manifestOwner.Trim(), null, lane.Manifest.Created ?? DateTimeOffset.MinValue)
            : null);

    private Dictionary<string, LaneOwnerRecord> ReadLocked()
    {
        var path = FilePath;
        if (path == null || !File.Exists(path))
        {
            return new Dictionary<string, LaneOwnerRecord>(StringComparer.OrdinalIgnoreCase);
        }

        // An unreadable record refuses (fail closed): every caller then needs the manifest owner or a takeover.
        var read = JsonSerializer.Deserialize<Dictionary<string, LaneOwnerRecord>>(File.ReadAllText(path), Json)
                   ?? throw new InvalidOperationException($"{path} is empty or not a lane owner record; every lane call is refused until it is fixed: " +
                                                          "the developer moves the file away (lanes then fall back to their manifest owner).");
        return new Dictionary<string, LaneOwnerRecord>(read, StringComparer.OrdinalIgnoreCase);
    }

    private void WriteLocked(Dictionary<string, LaneOwnerRecord> all)
    {
        var path = FilePath ?? throw new InvalidOperationException("The daemon has no state folder to record lane owners in.");
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var temp = path + ".tmp";
        File.WriteAllText(temp, JsonSerializer.Serialize(all, Json));
        File.Move(temp, path, overwrite: true);
    }

    private static string? Clean(string? session) => string.IsNullOrWhiteSpace(session) ? null : session.Trim();

    private static bool Same(string? a, string? b) => a != null && b != null && string.Equals(a.Trim(), b.Trim(), StringComparison.OrdinalIgnoreCase);
}
