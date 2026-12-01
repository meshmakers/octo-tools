using System.Text.Json;
using Meshmakers.Octo.DevStack.Common;
using Meshmakers.Octo.DevStack.Configuration;

namespace Meshmakers.Octo.DevStack.Runtime;

/// <summary>A destructive or slot-reusing step refused because the slot's prefix may hold another daemon's data.</summary>
public sealed class SlotOwnershipException(string message) : InvalidOperationException(message);

/// <summary>A slot another daemon of this machine lists: where it was found and its names.</summary>
public sealed record ForeignSlot(string Name, int Index, int PortOffset, string Prefix, string Where)
{
    public string Describe() => $"slot '{Name}' (index {Index}, ports +{PortOffset}, prefix {Prefix}) {Where}";
}

/// <summary>A machine-wide claim of a slot prefix: the daemon (its state folder) that created the slot.</summary>
public sealed class SlotPrefixClaim
{
    public string StateDirectory { get; set; } = "";
    public string Name { get; set; } = "";
    public int Index { get; set; }
    public int PortOffset { get; set; }
    public string Prefix { get; set; } = "";
    public DateTimeOffset ClaimedAt { get; set; }
}

/// <summary>
///     Which slot prefixes a daemon may treat as its own. Every daemon of a machine shares the kind infrastructure (MongoDB,
///     RabbitMQ, CrateDB), and a slot's data names follow its prefix, so two daemons that hand out the same prefix share data -
///     and a lane_remove of one drops the other's. The invariant: a daemon drops, resets or reuses the data of a prefix only
///     when that prefix provably belongs to it.
///     <list type="number">
///         <item>
///             A machine-wide claim per prefix (one file per prefix in <see cref="ClaimsDirectory"/>) names the state folder of
///             the daemon that created the slot. A prefix another daemon claims is never dropped, started or handed out.
///         </item>
///         <item>
///             A development daemon (<c>--dev</c>, a Debug build, or a daemon neither run by the service manager nor on the shared state
///             folder) derives prefixes d&lt;index&gt;, never starts or drops a slot of another prefix, skips
///             every index, port offset and prefix the shared daemon lists (its state.json, read-only, and its devstack.yaml), and
///             refuses a destructive step on a slot the shared daemon lists or that it holds no claim for.
///         </item>
///         <item>Whatever cannot be read (shared state missing or corrupt, claims folder unreadable) refuses: fail closed.</item>
///     </list>
///     The shared daemon keeps one exception for its slots from before the claims existed: no claim at all counts as its own.
/// </summary>
public sealed class SlotOwnership
{
    /// <summary>The folder of the machine-wide claims, next to the daemons' state folders.</summary>
    public const string ClaimsFolderName = "octo-devstack-slots";

    private readonly Lock _lock = new();
    private readonly string? _sharedStateDirectory;
    private readonly string? _sharedConfigPath;

    /// <param name="stateDirectory">This daemon's state folder: its claims carry it.</param>
    /// <param name="development">A development daemon: d-prefixes, the shared daemon's slots are off-limits.</param>
    /// <param name="claimsDirectory">The machine-wide claims folder (default: <see cref="DefaultClaimsDirectory"/>).</param>
    /// <param name="sharedStateDirectory">Development daemon: the shared daemon's state folder (its state.json is read, never written).</param>
    /// <param name="sharedConfigPath">Development daemon: the shared daemon's devstack.yaml (its configured slots).</param>
    public SlotOwnership(string stateDirectory, bool development, string claimsDirectory, string? sharedStateDirectory = null, string? sharedConfigPath = null)
    {
        StateDirectory = Normalize(stateDirectory);
        Development = development;
        ClaimsDirectory = Path.GetFullPath(claimsDirectory);
        _sharedStateDirectory = sharedStateDirectory == null ? null : Normalize(sharedStateDirectory);
        _sharedConfigPath = sharedConfigPath;
        if (development && _sharedStateDirectory == null)
        {
            throw new ArgumentException("A development daemon needs the shared daemon's state folder to keep away from its slots.", nameof(sharedStateDirectory));
        }

        if (development && SameFolder(StateDirectory, _sharedStateDirectory!))
        {
            throw new SlotOwnershipException(SharedStateProblem(StateDirectory));
        }
    }

    public string StateDirectory { get; }

    public bool Development { get; }

    public string ClaimsDirectory { get; }

    /// <summary>The letter of this daemon's slot prefixes: s (shared) or d (development).</summary>
    public string PrefixLetter => Development ? SlotRules.DevelopmentPrefixLetter : SlotRules.SharedPrefixLetter;

    /// <summary>
    ///     The shared daemon's state folder: ~/.local/state/octo-devstack. Fixed on purpose - OCTO_DEVSTACK_STATE names the folder
    ///     of whichever daemon reads it, so it cannot tell which daemon is the shared one.
    /// </summary>
    public static string CanonicalSharedStateDirectory() =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "state", "octo-devstack");

    /// <summary>
    ///     Whether a daemon is guarded as a development daemon: started as one (--dev, a Debug build), or a second daemon that is
    ///     neither run by the service manager (octo-tools' LaunchAgent or unit) nor on the canonical shared state folder.
    /// </summary>
    public static bool GuardsAsDevelopment(bool development, string? serviceManager, string stateDirectory) =>
        development || (string.IsNullOrEmpty(serviceManager) && !SameFolder(stateDirectory, CanonicalSharedStateDirectory()));

    /// <summary>The claims folder of the machine: ~/.local/state/octo-devstack-slots.</summary>
    public static string DefaultClaimsDirectory() =>
        Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".local", "state", ClaimsFolderName);

    /// <summary>Whether <paramref name="stateDirectory"/> is the shared daemon's state folder <paramref name="sharedStateDirectory"/>.</summary>
    public static bool IsSharedStateFolder(string stateDirectory, string sharedStateDirectory) => SameFolder(stateDirectory, sharedStateDirectory);

    /// <summary>Why a development daemon must not run on the shared daemon's state folder.</summary>
    public static string SharedStateProblem(string stateDirectory) =>
        $"A development daemon must not use the shared daemon's state folder {stateDirectory}: it would take over the shared daemon's slots, " +
        "leases and jobs. Start it with --dev (its own state folder) or --state <another folder>.";

    /// <summary>
    ///     The warning of a development daemon that runs on the shared daemon's rootPath: its lanes are folders the shared
    ///     daemon sees too. Null when the rootPaths differ or one is unknown.
    /// </summary>
    public static string? SharedRootPathWarning(bool development, string? rootPath, string? sharedRootPath) =>
        development && !string.IsNullOrWhiteSpace(rootPath) && !string.IsNullOrWhiteSpace(sharedRootPath) && SameFolder(rootPath, sharedRootPath)
            ? $"This development daemon uses the shared daemon's rootPath {rootPath}: its lanes are folders the shared daemon lists too. Its slots use " +
              "the prefixes d<index> and keep away from every slot the shared daemon lists; data drops, lane removals and stack starts on a slot the " +
              "shared daemon lists are refused. Use a rootPath of its own (devstack.dev.yaml) for anything beyond read-only checks."
            : null;

    // ---------------------------------------------------------------- the shared daemon's slots

    /// <summary>
    ///     The slots the shared daemon lists: created (state.json slotIndices), retired, with a stack or lease, and configured
    ///     in its devstack.yaml. Empty for the shared daemon itself. Throws <see cref="SlotOwnershipException"/> when the shared
    ///     state cannot be read (fail closed); the file is only read, never moved or repaired.
    /// </summary>
    public IReadOnlyList<ForeignSlot> SharedSlots()
    {
        if (!Development)
        {
            return [];
        }

        var stateFile = Path.Combine(_sharedStateDirectory!, "state.json");
        PersistedState state;
        try
        {
            state = JsonSerializer.Deserialize<PersistedState>(SharedFile.ReadAllText(stateFile))
                    ?? throw new JsonException("the file is empty (null)");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException or NotSupportedException)
        {
            throw new SlotOwnershipException(
                $"The shared daemon's state {stateFile} cannot be read ({e.GetType().Name}: {e.Message}), so this development daemon cannot tell which slots " +
                "it holds; every data drop, lane removal, slot creation and stack start of a lane slot is refused until it can be read.");
        }

        var result = new List<ForeignSlot>();
        foreach (var (name, index) in state.SlotIndices ?? [])
        {
            var slot = SlotRules.Created(name, index);
            result.Add(new ForeignSlot(name, index, slot.PortOffset, slot.Prefix, "in the shared daemon's state"));
        }

        foreach (var (index, retired) in state.RetiredSlots ?? [])
        {
            result.Add(new ForeignSlot(retired.Name, index, retired.PortOffset, retired.Prefix, "retired in the shared daemon's state (its data may remain)"));
        }

        var stackNames = state.Stacks?.Keys.AsEnumerable() ?? [];
        var leaseNames = state.Leases?.Keys.AsEnumerable() ?? [];
        foreach (var name in stackNames.Concat(leaseNames).Distinct(StringComparer.Ordinal))
        {
            if (name != SlotInfo.DefaultName && result.All(r => r.Name != name))
            {
                // A stack or lease without an index entry: only its name is known.
                result.Add(new ForeignSlot(name, -1, -1, "", "with a stack or lease in the shared daemon's state"));
            }
        }

        if (_sharedConfigPath == null)
        {
            throw new SlotOwnershipException(
                "The shared daemon's devstack.yaml is unknown (octo-tools did not name its config folder), so its configured slots are unknown; " +
                "every data drop, lane removal, slot creation and stack start of a lane slot is refused until it is known.");
        }

        DevStackConfig config;
        try
        {
            config = ConfigStore.Parse(SharedFile.ReadAllText(_sharedConfigPath), _sharedConfigPath);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or InvalidOperationException)
        {
            throw new SlotOwnershipException(
                $"The shared daemon's configuration {_sharedConfigPath} cannot be read ({e.GetType().Name}: {e.Message}), so its configured slots are " +
                "unknown; every data drop, lane removal, slot creation and stack start of a lane slot is refused until it can be read.");
        }

        foreach (var (name, definition) in config.Slots)
        {
            var slot = SlotRules.Effective(name, definition);
            result.Add(new ForeignSlot(name, slot.Index, slot.PortOffset, slot.Prefix, "configured in the shared daemon's devstack.yaml"));
        }

        return result;
    }

    // ---------------------------------------------------------------- claims

    /// <summary>Every claim of the machine. Throws when the claims folder cannot be read (fail closed); no folder: none.</summary>
    public IReadOnlyList<SlotPrefixClaim> Claims()
    {
        if (!Directory.Exists(ClaimsDirectory))
        {
            return [];
        }

        string[] files;
        try
        {
            files = Directory.GetFiles(ClaimsDirectory, "*.json");
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            throw new SlotOwnershipException($"The slot claims in {ClaimsDirectory} cannot be read ({e.GetType().Name}: {e.Message}); refused until they can.");
        }

        var claims = new List<SlotPrefixClaim>();
        foreach (var file in files)
        {
            try
            {
                claims.Add(ReadClaim(file));
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
            {
                throw new SlotOwnershipException(
                    $"The slot claim {file} cannot be read ({e.GetType().Name}: {e.Message}); slots are neither created nor dropped until it can. " +
                    "If no daemon uses that prefix any more, delete the file.");
            }
        }

        return claims;
    }

    /// <summary>The claim of <paramref name="prefix"/>, or null. Throws when it cannot be read.</summary>
    public SlotPrefixClaim? ClaimOf(string prefix)
    {
        var file = ClaimFile(prefix);
        try
        {
            return File.Exists(file) ? ReadClaim(file) : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or JsonException)
        {
            throw new SlotOwnershipException($"The claim of prefix {prefix} ({file}) cannot be read ({e.GetType().Name}: {e.Message}); refused until it can.");
        }
    }

    /// <summary>Whether <paramref name="claim"/> is this daemon's.</summary>
    public bool IsOwn(SlotPrefixClaim claim) => SameFolder(claim.StateDirectory, StateDirectory);

    /// <summary>
    ///     Claims the prefix of <paramref name="slot"/> for this daemon (created atomically). Refused when another daemon claims
    ///     it; an own claim is kept.
    /// </summary>
    public void Claim(SlotInfo slot)
    {
        if (slot.IsDefault || string.IsNullOrWhiteSpace(slot.Prefix))
        {
            return;
        }

        lock (_lock)
        {
            Directory.CreateDirectory(ClaimsDirectory);
            var file = ClaimFile(slot.Prefix);
            var claim = new SlotPrefixClaim
            {
                StateDirectory = StateDirectory, Name = slot.Name, Index = slot.Index, PortOffset = slot.PortOffset, Prefix = slot.Prefix,
                ClaimedAt = DateTimeOffset.Now
            };
            // Written aside and moved into place without overwrite: a reader never sees a half-written claim, a failed write leaves
            // none, and of two daemons claiming at once exactly one move succeeds.
            var temp = $"{file}.{Environment.ProcessId}.{Guid.NewGuid():N}.tmp";
            try
            {
                File.WriteAllText(temp, JsonSerializer.Serialize(claim, ClaimJson));
                File.Move(temp, file, overwrite: false);
                return;
            }
            catch (IOException) when (File.Exists(file))
            {
                // Taken already: fine when it is ours.
            }
            finally
            {
                File.Delete(temp);
            }

            var existing = ClaimOf(slot.Prefix);
            if (existing != null && !IsOwn(existing))
            {
                throw new SlotOwnershipException(
                    $"Prefix {slot.Prefix} of slot '{slot.Name}' is claimed by the daemon with the state folder {existing.StateDirectory} (its slot " +
                    $"'{existing.Name}', since {existing.ClaimedAt:yyyy-MM-dd HH:mm}): its data is not this daemon's.");
            }
        }
    }

    /// <summary>Removes this daemon's claim of <paramref name="prefix"/> (after its data was dropped). Another daemon's claim stays.</summary>
    public void Release(string prefix)
    {
        lock (_lock)
        {
            if (ClaimOf(prefix) is { } claim && IsOwn(claim))
            {
                File.Delete(ClaimFile(prefix));
            }
        }
    }

    /// <summary>
    ///     At the daemon's start: claims the prefixes of its own slots (created and retired) that nobody claims yet. Returns
    ///     what could not be claimed (another daemon's claim, the shared daemon lists it, or a read error) - those slots are
    ///     refused every destructive step.
    /// </summary>
    public List<string> Backfill(IEnumerable<SlotInfo> own)
    {
        var problems = new List<string>();
        IReadOnlyList<ForeignSlot> shared;
        try
        {
            shared = SharedSlots();
        }
        catch (SlotOwnershipException e)
        {
            return [e.Message];
        }

        foreach (var slot in own.Where(s => !s.IsDefault && !string.IsNullOrWhiteSpace(s.Prefix)))
        {
            if (Development && !slot.Prefix.StartsWith(SlotRules.DevelopmentPrefixLetter, StringComparison.OrdinalIgnoreCase))
            {
                // A slot from before the guard (s-prefix): never claimed, so it can neither be dropped nor started.
                problems.Add($"Slot '{slot.Name}' (prefix {slot.Prefix}) is not claimed: a development daemon claims only d-prefixes.");
                continue;
            }

            if (Overlap(slot, shared, byName: true) is { } foreign)
            {
                problems.Add($"Slot '{slot.Name}' (prefix {slot.Prefix}) is not claimed: the shared daemon lists {foreign.Describe()}.");
                continue;
            }

            try
            {
                Claim(slot);
            }
            catch (Exception e) when (e is SlotOwnershipException or IOException or UnauthorizedAccessException)
            {
                problems.Add(e.Message);
            }
        }

        return problems;
    }

    // ---------------------------------------------------------------- the checks

    /// <summary>
    ///     Whether a new slot may take <paramref name="candidate"/>: no other daemon's claim and (development daemon) no slot of
    ///     the shared daemon has its index, port offset or prefix. The lists are read once per allocation by the caller.
    /// </summary>
    public bool IsFree(SlotInfo candidate, IReadOnlyList<ForeignSlot> shared, IReadOnlyList<SlotPrefixClaim> claims) =>
        Overlap(candidate, shared) == null &&
        !claims.Any(c => !IsOwn(c) && (c.Prefix == candidate.Prefix || c.Index == candidate.Index || c.PortOffset == candidate.PortOffset));

    /// <summary>
    ///     Refuses a destructive step (<paramref name="step"/>: a data drop, a lane removal with its data) on <paramref name="slot"/>
    ///     unless its prefix provably belongs to this daemon - see the class summary. Names the holder.
    /// </summary>
    public void CheckDestructive(SlotInfo slot, string step)
    {
        if (slot.IsDefault || string.IsNullOrWhiteSpace(slot.Prefix))
        {
            throw new SlotOwnershipException($"{step}: slot '{slot.Name}' has no prefix of its own; the shared stack's data is never dropped.");
        }

        var claim = ClaimOf(slot.Prefix);
        if (claim != null && !IsOwn(claim))
        {
            throw new SlotOwnershipException(
                $"{step} refused: prefix {slot.Prefix} is claimed by the daemon with the state folder {claim.StateDirectory} (its slot '{claim.Name}', " +
                $"index {claim.Index}, since {claim.ClaimedAt:yyyy-MM-dd HH:mm}); its data is not this daemon's. Nothing was dropped.");
        }

        if (!Development)
        {
            return;
        }

        if (Overlap(slot, SharedSlots(), byName: true) is { } foreign)
        {
            throw new SlotOwnershipException(
                $"{step} refused: the shared daemon lists {foreign.Describe()}, which has the same {Same(slot, foreign)} as slot '{slot.Name}' " +
                $"(index {slot.Index}, prefix {slot.Prefix}) of this development daemon; its data may be the shared daemon's. Nothing was dropped.");
        }

        RequireDevelopmentPrefix(slot, $"{step} refused", "Nothing was dropped.");

        if (claim == null)
        {
            throw new SlotOwnershipException(
                $"{step} refused: this development daemon holds no claim of prefix {slot.Prefix} (slot '{slot.Name}', index {slot.Index}), so it cannot " +
                $"show that it created that data (claims: {ClaimsDirectory}). Nothing was dropped.");
        }
    }

    /// <summary>
    ///     Development daemon: refuses to remove a lane whose slot or lane name the shared daemon lists - a lane of the shared
    ///     daemon in the same rootPath. Nothing is touched before this check.
    /// </summary>
    public void CheckLaneRemove(string lane, string slotName)
    {
        if (!Development)
        {
            return;
        }

        if (SharedSlots().FirstOrDefault(s => s.Name == slotName || s.Name == lane) is { } foreign)
        {
            throw new SlotOwnershipException(
                $"lane_remove refused: lane '{lane}' is the shared daemon's - it lists {foreign.Describe()}. A development daemon never removes a lane " +
                "of the shared daemon; nothing was removed.");
        }
    }

    /// <summary>
    ///     Before a stack of a lane slot starts: refuses a prefix another daemon claims or (development daemon) the shared daemon
    ///     lists, then claims it for this daemon (a configured slot gets its claim here).
    /// </summary>
    public void CheckStart(SlotInfo slot)
    {
        if (slot.IsDefault)
        {
            return;
        }

        if (Development && Overlap(slot, SharedSlots(), byName: true) is { } foreign)
        {
            throw new SlotOwnershipException(
                $"Slot '{slot.Name}' (index {slot.Index}, prefix {slot.Prefix}) of this development daemon is not started: the shared daemon lists " +
                $"{foreign.Describe()} - the two would share ports or data. Give the slot another index or prefix in devstack.dev.yaml.");
        }

        if (Development)
        {
            RequireDevelopmentPrefix(slot, $"Slot '{slot.Name}' of this development daemon is not started", "Give it a d-prefix in devstack.dev.yaml.");
        }

        Claim(slot);
    }

    /// <summary>
    ///     A development daemon starts and drops only d-prefixes: a slot of another prefix (one from before the guard, or configured
    ///     by hand) may hold another daemon's data, so it is neither claimed nor dropped.
    /// </summary>
    private static void RequireDevelopmentPrefix(SlotInfo slot, string refusal, string outcome)
    {
        if (!slot.Prefix.StartsWith(SlotRules.DevelopmentPrefixLetter, StringComparison.OrdinalIgnoreCase))
        {
            throw new SlotOwnershipException(
                $"{refusal}: prefix {slot.Prefix} (slot '{slot.Name}', index {slot.Index}) is not a development prefix; a development daemon " +
                $"starts and drops only {SlotRules.DevelopmentPrefixLetter}-prefixes. {outcome}");
        }
    }

    /// <summary>
    ///     The shared slot that shares <paramref name="slot"/>'s prefix, index or port offset - or, with <paramref name="byName"/>,
    ///     its name (the octo-cli installation local-&lt;name&gt; and its contexts are machine-wide).
    /// </summary>
    private static ForeignSlot? Overlap(SlotInfo slot, IReadOnlyList<ForeignSlot> shared, bool byName = false) =>
        shared.FirstOrDefault(f => (byName && f.Name == slot.Name) ||
                                   (f.Index != 0 &&
                                    ((f.Prefix.Length > 0 && string.Equals(f.Prefix, slot.Prefix, StringComparison.OrdinalIgnoreCase)) ||
                                     (f.Index > 0 && f.Index == slot.Index) || (f.PortOffset > 0 && f.PortOffset == slot.PortOffset))));

    private static string Same(SlotInfo slot, ForeignSlot foreign) =>
        string.Equals(foreign.Prefix, slot.Prefix, StringComparison.OrdinalIgnoreCase) ? "prefix"
        : foreign.Index == slot.Index ? "index"
        : foreign.PortOffset == slot.PortOffset ? "port offset"
        : "name";

    private string ClaimFile(string prefix) => Path.Combine(ClaimsDirectory, prefix.ToLowerInvariant() + ".json");

    private static SlotPrefixClaim ReadClaim(string file) =>
        JsonSerializer.Deserialize<SlotPrefixClaim>(SharedFile.ReadAllText(file)) ?? throw new JsonException($"{file} is empty");

    private static readonly JsonSerializerOptions ClaimJson = new() { WriteIndented = true };

    private static string Normalize(string path) => Path.TrimEndingDirectorySeparator(Path.GetFullPath(path));

    private static bool SameFolder(string a, string b) =>
        string.Equals(Normalize(a), Normalize(b), OperatingSystem.IsLinux() ? StringComparison.Ordinal : StringComparison.OrdinalIgnoreCase);
}
