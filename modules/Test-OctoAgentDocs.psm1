# No -Force: forcing the import from inside a module removes the shared module from other callers.
Import-Module (Join-Path $PSScriptRoot 'OctoJsonOutput.psm1')
Import-Module (Join-Path $PSScriptRoot 'OctoAgentDocs.Common.psm1')

$script:RuleIds = Get-OctoAgentDocsRuleIdList
$script:Modes = @('logOnly', 'enforce')
# A repository name written in prose, optionally backticked; it never ends in a dot, so the
# full stop of "... octo-x. CLAUDE.md ..." is not part of it.
$script:ProseRepoName = '(?<![\w./-])`?([A-Za-z0-9](?:[\w.-]*[\w-])?)`?'

class AgentDocsRuleSet {
    # The built-in ruleset with the override layers merged on top.
    [hashtable]$Config
    [string[]]$Floor
    hidden [hashtable]$BuiltIn = @{}
    hidden [hashtable]$Rank = @{ off = 0; warn = 1; error = 2 }

    AgentDocsRuleSet() {
        $this.Config = Read-OctoAgentDocsBuiltInRuleset
        $this.Floor = @($this.Config['nonRelaxable'])
        foreach ($id in $script:RuleIds) { $this.BuiltIn[$id] = $this.Config.rules[$id][1] }
    }

    [void] Merge([hashtable]$Layer, [string]$Source, [bool]$Trusted) {
        # The repository's own file is part of the branch under review: it may raise the mode
        # and the non-relaxable rules, never lower them.
        if ($Layer.ContainsKey('mode')) {
            if ($script:Modes -notcontains $Layer.mode) { Write-Warning "Invalid mode '$($Layer.mode)' in $Source - must be logOnly or enforce. Keeping '$($this.Config.mode)'." }
            elseif (-not $Trusted -and $Layer.mode -eq 'logOnly' -and $this.Config.mode -eq 'enforce') { Write-Warning "$Source asks for mode 'logOnly', which is weaker than 'enforce' - a repository may raise the mode but not lower it. Keeping 'enforce'." }
            else { $this.Config.mode = $Layer.mode }
        }
        foreach ($id in @(if ($Layer['rules'] -is [hashtable]) { $Layer['rules'].Keys })) {
            if ($script:RuleIds -notcontains $id) { Write-Warning "Unknown rule '$id' in $Source - ignored"; continue }
            $entry = ConvertTo-OctoAgentDocsRuleEntry $Layer.rules[$id]
            $current = $this.Config.rules[$id]
            if (-not $entry.valid) { Write-Warning "Invalid severity '$($entry.severity)' for rule '$id' in $Source - must be off, warn or error. Keeping '$($current[0])'."; continue }
            if (-not $Trusted -and $this.Floor -contains $id) {
                if ($this.Rank[$entry.severity] -lt $this.Rank[$current[0]]) { Write-Warning "'$id' is non-relaxable: $Source asks for '$($entry.severity)', keeping '$($current[0])'. Change the org ruleset in octo-tools if this rule is wrong."; continue }
                $this.Config.rules[$id] = @($entry.severity, $current[1])
                continue
            }
            $merged = $current[1].Clone()
            foreach ($k in $entry.options.Keys) { $merged[$k] = $entry.options[$k] }
            $this.Config.rules[$id] = @($entry.severity, $merged)
        }
    }

    [string] Mode() { return $this.Config.mode }
    [string] Severity([string]$Id) { return $this.Config.rules[$Id][0] }
    [bool] IsOn([string]$Id) { return $this.Severity($Id) -ne 'off' }
    [int] Tier([string]$Id) { return Get-OctoAgentDocsRuleTier -Config $this.Config -Id $Id }

    [object] Option([string]$Id, [string]$Name) {
        # A layer that sets an option to null falls back to the built-in value.
        $v = $this.Config.rules[$Id][1][$Name]
        if ($null -eq $v) { return $this.BuiltIn[$Id][$Name] }
        return $v
    }
}

class AgentDocsFindings {
    # Findings for a rule that is off are dropped here.
    [System.Collections.Generic.List[object]]$Items = [System.Collections.Generic.List[object]]::new()
    hidden [AgentDocsRuleSet]$Rules

    AgentDocsFindings([AgentDocsRuleSet]$Rules) { $this.Rules = $Rules }

    [void] Add([string]$Rule, [string]$File, [string]$Message) { $this.Add($Rule, $File, $Message, $this.Rules.Severity($Rule)) }

    [void] Add([string]$Rule, [string]$File, [string]$Message, [string]$Severity) {
        if ($Severity -ne 'off') { $this.Items.Add([ordered]@{ severity = $Severity; rule = $Rule; tier = $this.Rules.Tier($Rule); file = $File; message = $Message }) }
    }

    [object[]] WithSeverity([string]$Severity) { return @($this.Items | Where-Object { $_.severity -eq $Severity }) }
}

class AgentDocsRepository {
    # Read once per run; file text is cached.
    [string]$Root
    [string]$Name
    [string[]]$RootNames
    [bool]$HasAgents
    [bool]$HasClaude
    [string]$AgentsPath
    [string]$ClaudePath
    [string]$EntryPath
    [string]$EntryName = ''
    [object[]]$Docs = @()
    [System.Collections.Generic.List[string]]$Written = [System.Collections.Generic.List[string]]::new()
    hidden [hashtable]$TextCache = @{}
    hidden [hashtable]$DirCache = @{}
    # Where sibling repositories are looked up; set by SetSiblingScope.
    [string]$SiblingRoot
    [string]$SiblingPattern
    # -Ci: a missing link into an absent sibling is skipped, not reported.
    [bool]$SkipAbsentSiblingLinks
    hidden [object]$SiblingsPresent = $null

    # Name: the repository's name when the folder is not named after it (a CI checkout is 's').
    AgentDocsRepository([string]$Root, [string]$Name) {
        $this.Root = $Root
        $this.Name = if ($Name) { $Name } else { Split-Path -Leaf $Root }
        # By exact name: a case-insensitive file system would accept agents.md, Linux CI would not.
        $this.RootNames = @(Get-ChildItem -LiteralPath $Root -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $_.Name })
        $this.HasAgents = $this.RootNames -ccontains 'AGENTS.md'
        $this.HasClaude = $this.RootNames -ccontains 'CLAUDE.md'
        $this.AgentsPath = Join-Path $Root 'AGENTS.md'
        $this.ClaudePath = Join-Path $Root 'CLAUDE.md'
        $this.EntryPath = if ($this.HasAgents) { $this.AgentsPath } elseif ($this.HasClaude) { $this.ClaudePath } else { $null }
        if ($this.EntryPath) { $this.EntryName = Split-Path -Leaf $this.EntryPath }
        $docsDir = Join-Path $Root 'docs'
        if (Test-Path -LiteralPath $docsDir) {
            # Ordinal order: the table is committed, so its order must not depend on the machine's culture.
            $list = @(Get-ChildItem -LiteralPath $docsDir -Filter '*.md' -File)
            [array]::Sort($list, [System.Comparison[object]] { param($a, $b) [string]::CompareOrdinal($a.Name, $b.Name) })
            $this.Docs = $list
        }
    }

    [string] ReadText([string]$Path) {
        if (-not $this.TextCache.ContainsKey($Path)) { $this.TextCache[$Path] = Read-OctoAgentDocsText $Path }
        return $this.TextCache[$Path]
    }

    [void] Write([string]$Path, [string]$Content) {
        Write-OctoAgentDocsText -Path $Path -Content $Content
        $this.TextCache[$Path] = $Content.Replace("`r`n", "`n")
        $this.Written.Add((Split-Path -Leaf $Path))
    }

    [string] Relative([string]$Path) { return [System.IO.Path]::GetRelativePath($this.Root, $Path).Replace('\', '/') }

    [bool] ExistsExactCase([string]$Relative) {
        # Test-Path is case-insensitive on macOS and Windows; GitHub and Linux CI are not.
        $current = $this.Root
        foreach ($segment in ($Relative -split '[\\/]+' | Where-Object { $_ -and $_ -ne '.' })) {
            if ($segment -eq '..') { $current = Split-Path -Parent $current; continue }
            if (-not $this.DirCache.ContainsKey($current)) { $this.DirCache[$current] = @([System.IO.Directory]::EnumerateFileSystemEntries($current) | ForEach-Object { [System.IO.Path]::GetFileName($_) }) }
            if ($this.DirCache[$current] -cnotcontains $segment) { return $false }
            $current = Join-Path $current $segment
        }
        return $true
    }

    [void] SetSiblingScope([string]$SiblingRoot, [string]$Pattern) {
        $this.SiblingRoot = $SiblingRoot
        $this.SiblingPattern = $Pattern
    }

    [bool] SiblingsAbsent() {
        # True when sibling rules apply but no sibling is checked out beside this repository,
        # as in a CI checkout. Listed once, on first use.
        if (-not $this.SiblingPattern) { return $false }
        if ($null -eq $this.SiblingsPresent) {
            $own = Split-Path -Leaf $this.Root
            $pattern = $this.SiblingPattern
            $this.SiblingsPresent = [bool](Get-ChildItem -LiteralPath $this.SiblingRoot -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -ne $own -and "$($_.Name)/" -match $pattern } | Select-Object -First 1)
        }
        return -not $this.SiblingsPresent
    }

    [bool] InAbsentSibling([string]$FullPath) {
        # A path outside this repository, in a sibling that cannot be checked because none is
        # checked out.
        $rel = [System.IO.Path]::GetRelativePath($this.Root, $FullPath)
        if ($rel -ne '..' -and -not $rel.StartsWith('..' + [System.IO.Path]::DirectorySeparatorChar)) { return $false }
        return [System.IO.Path]::GetRelativePath($this.SiblingRoot, $FullPath).Replace('\', '/') -match $this.SiblingPattern -and $this.SiblingsAbsent()
    }

    [bool] PointsAtShim([string]$Path) {
        if ((Split-Path -Leaf $Path) -cne 'CLAUDE.md' -or -not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
        return (Test-Path -LiteralPath (Join-Path (Split-Path -Parent $Path) 'AGENTS.md')) -and (Test-OctoAgentDocsShimLike $this.ReadText($Path))
    }
}

function Test-OctoAgentDocs {
    <#
    .SYNOPSIS
    Checks a repository's agent instruction files and regenerates the parts that are derived.

    .DESCRIPTION
    Checks the entry point (AGENTS.md, or CLAUDE.md before a migration), the README and
    docs/*.md: sections, budgets, frontmatter, applies_to globs, links, the CLAUDE.md shim,
    Claude-only @imports, invisible characters and the generated routing table. -Fix
    regenerates only the routing table, the shim and the opening sentence of AGENTS.md, and
    writes the docs' frontmatter values in the canonical quoted form; other hand-written text
    is never changed. 'Test-OctoAgentDocs -Explain -All' lists every rule with its reason.

    Rules are [severity, options] with severity off | warn | error, and cascade, later wins:
    agent-docs.rules.json beside this module, the repository's .agent-docs.json, -ConfigPath,
    -Mode. The repository file may raise the mode and the 'nonRelaxable' rules, never lower
    them. Mode enforce (CI) throws and sets a non-zero exit code on an error-severity finding.

    .PARAMETER Path
    Repository to check: a path, or a repository name under $Global:ROOTPATH. Default: '.'.

    .PARAMETER Fix
    Rewrite the generated regions, the opening sentence and the frontmatter quoting instead of only reporting them. Supports -WhatIf.

    .PARAMETER Force
    With -Fix, let the shim replace a CLAUDE.md that still has real content.

    .PARAMETER Explain
    Add why and how to fix for every rule that fired. With -All or -Rule nothing is scanned:
    the rules are listed as a reference with the severity this repository ends up with.
    -Explain never throws, whatever the mode.

    .PARAMETER Rule
    With -Explain, the rule ids to list. Positional: 'Test-OctoAgentDocs -Explain line-length'.

    .PARAMETER Mode
    Override the configured mode: logOnly or enforce.

    .PARAMETER ConfigPath
    An additional ruleset file, merged after the repository's own.

    .PARAMETER Json
    Emit the standard octo-tools JSON envelope instead of human output.

    .PARAMETER Ci
    Azure DevOps output for a pipeline step: one '##vso[task.logissue]' line per finding
    (with file, line and rule id), why and fix once per rule that fired, then the totals. An
    error-severity finding is type=error in mode enforce; in mode logOnly it is type=warning
    with '(error in enforce)' in its message, so a step that passes shows no errors. Unlike
    -Explain the gate stays: in mode enforce an error-severity finding throws and sets exit
    code 1; warnings never change the exit code. When no sibling repository lies beside the
    checkout, one line says the sibling rules were skipped. Cannot be combined with -Json.

    .PARAMETER RepositoryName
    The repository's name, for a checkout whose folder is not named after it (an Azure
    DevOps checkout is 's'). Used in findings, messages and to recognise the repository's own
    name in prose. Default: the folder name.

    .EXAMPLE
    Test-OctoAgentDocs -Path octo-communication-operator -Fix -WhatIf

    .EXAMPLE
    Test-OctoAgentDocs -Explain doc-size,line-length

    .EXAMPLE
    Test-OctoAgentDocs -Path $(Build.SourcesDirectory) -Ci -Mode enforce -RepositoryName octo-common-services
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low', DefaultParameterSetName = 'Check')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Human report on the host, -Json on the pipeline: the octo-tools convention')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = '$Global:ROOTPATH and $global:LASTEXITCODE are the octo-tools profile contract')]
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSUseSingularNouns', '', Justification = 'AgentDocs is the name of the thing being checked')]
    param(
        [Parameter(Position = 0, ParameterSetName = 'Check')]
        [Parameter(ParameterSetName = 'Reference')]
        [string]$Path = '.',
        [switch]$Fix,
        [switch]$Force,
        [ValidateSet('logOnly', 'enforce')]
        [string]$Mode,
        [string]$ConfigPath,
        [switch]$Json,
        [Parameter(ParameterSetName = 'Check')]
        [switch]$Ci,
        [ValidatePattern('^[A-Za-z0-9][\w.-]*$')]
        [string]$RepositoryName,
        [switch]$Explain,
        [switch]$All,
        [Parameter(Position = 0, ParameterSetName = 'Reference')]
        [string[]]$Rule
    )
    $ErrorActionPreference = 'Stop'

    # 'Test-OctoAgentDocs -Explain line-length' puts the rule id where -Path binds.
    if ($Explain -and -not $Rule -and $Path -ne '.') {
        if ($script:RuleIds -contains $Path) { $Rule = @($Path); $Path = '.' }
        elseif (-not (Test-Path -LiteralPath $Path) -and -not ($Global:ROOTPATH -and (Test-Path -LiteralPath (Join-Path $Global:ROOTPATH $Path)))) {
            throw "'$Path' is neither a repository path nor a rule id. Rules: $($script:RuleIds -join ', ')"
        }
    }
    if ($Ci -and $Json) { throw '-Ci and -Json are two output formats - pick one' }
    if (($Rule -or $All) -and -not $Explain) { Write-Warning '-Rule and -All only shape -Explain output; ignored without -Explain' }
    $reference = $Explain -and ($All -or $Rule)
    if ($reference -and $Fix) { Write-Warning '-Fix is ignored with -Explain -All or -Rule: nothing is scanned' }
    $root = Resolve-OctoAgentDocsRepository -Path $Path
    $repo = [AgentDocsRepository]::new($root, $RepositoryName)
    $repo.SkipAbsentSiblingLinks = $Ci
    $rules = Resolve-RuleSet -Root $root -ConfigPath $ConfigPath -Mode $Mode

    $global:LASTEXITCODE = 0
    if ($reference) {
        $ids = if ($Rule) { @($Rule) } else { @($script:RuleIds) }
        Write-RuleReference -Rules $rules -Id $ids -RepositoryName $repo.Name -Json:$Json
        return
    }

    $findings = [AgentDocsFindings]::new($rules)
    if (-not $repo.EntryPath) { $findings.Add('required-sections', '', 'Neither AGENTS.md nor CLAUDE.md exists') }
    $shim = Test-ClaudeShim -Rules $rules -Repo $repo -Findings $findings -Fix:$Fix -Force:$Force
    $briefName = Get-OctoAgentDocsConstant BriefName
    if (Test-Path -LiteralPath (Join-Path $root $briefName)) {
        $findings.Add('migration-pending', $briefName, 'Migration brief is still present')
    }
    Test-FrontmatterYaml -Rules $rules -Repo $repo -Findings $findings -Fix:$Fix
    $routes = Test-DocsFolder -Rules $rules -Repo $repo -Findings $findings
    Test-GlobMatch -Rules $rules -Repo $repo -Findings $findings
    Test-InvisibleCharacter -Rules $rules -Repo $repo -Findings $findings
    Test-EagerImport -Rules $rules -Repo $repo -Findings $findings
    Test-ReferenceSet -Rules $rules -Repo $repo -Findings $findings
    if ($repo.EntryPath) {
        Test-RequiredSection -Rules $rules -Repo $repo -Findings $findings -Fix:$Fix
        Test-RoutingTable -Rules $rules -Repo $repo -Findings $findings -Route $routes -Fix:$Fix
        Test-EntryBudget -Rules $rules -Repo $repo -Findings $findings
    }

    $errorCount = $findings.WithSeverity('error').Count
    $startHere = Get-StartHere -Repo $repo -Findings $findings -PathArgument (Format-OctoAgentDocsArgument -Value $Path)
    if ($Json) {
        $fired = @($findings.Items.rule | Sort-Object -Unique)
        Write-OctoJson -Command 'Test-OctoAgentDocs' -Data ([ordered]@{
            repository   = $repo.Name
            entryPoint   = $repo.EntryName
            canonical    = if ($repo.HasAgents) { 'AGENTS.md' } else { 'CLAUDE.md' }
            shim         = $shim
            mode         = $rules.Mode()
            filesWritten = @($repo.Written)
            routes       = @($routes)
            findings     = @($findings.Items)
            startHere    = $startHere
            explanations = @(if ($Explain) { @(foreach ($id in $fired) { Get-RuleRow -Rules $rules -Id $id }) | Sort-Object -Stable { $_.tier }, { $_.rule } })
            ruleSet      = $rules.Config.rules
            summary      = [ordered]@{ errors = $errorCount; warnings = $findings.WithSeverity('warn').Count; success = ($errorCount -eq 0) }
        })
    }
    elseif ($Ci) { Write-CiReport -Rules $rules -Repo $repo -Findings $findings }
    else {
        Write-FindingReport -Rules $rules -Repo $repo -Findings $findings -RouteCount @($routes).Count -StartHere $startHere -Explain:$Explain -Fix:$Fix
    }

    # Only error-severity findings fail, never warnings. -Explain alone is a person asking
    # why; -Ci explains too, but is a pipeline, so the gate stays.
    if ($rules.Mode() -eq 'enforce' -and $errorCount -gt 0 -and ($Ci -or -not $Explain)) {
        $global:LASTEXITCODE = 1
        throw "Test-OctoAgentDocs: $errorCount error-severity finding(s) in $($repo.Name)"
    }
}

function Resolve-RuleSet {
    param([string]$Root, [string]$ConfigPath, [string]$Mode)
    if ($ConfigPath -and -not (Test-Path -LiteralPath $ConfigPath)) { throw "-ConfigPath '$ConfigPath' does not exist" }
    $rules = [AgentDocsRuleSet]::new()
    foreach ($layer in @(@{ path = (Join-Path $Root '.agent-docs.json'); trusted = $false }, @{ path = $ConfigPath; trusted = $true })) {
        if (-not $layer.path -or -not (Test-Path -LiteralPath $layer.path)) { continue }
        $content = try { Get-Content -LiteralPath $layer.path -Raw | ConvertFrom-Json -AsHashtable } catch { $null }
        if ($content -isnot [hashtable]) { Write-Warning "Ruleset '$($layer.path)' is not a JSON object - ignored"; continue }
        $rules.Merge($content, $layer.path, $layer.trusted)
    }
    if ($Mode) { $rules.Config.mode = $Mode }
    return $rules
}

function Test-ClaudeShim {
    # The verdict (n/a, absent, ok, differs) is computed whatever the rule's severity:
    # Initialize-OctoAgentDocs reads it.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [switch]$Fix, [switch]$Force)
    if (-not $Repo.HasAgents) { return 'n/a' }
    $shim = @($Rules.Option('shim-valid', 'content')) -join "`n"
    $current = if ($Repo.HasClaude) { $Repo.ReadText($Repo.ClaudePath) } else { $null }
    $verdict = if ($null -eq $current) { 'absent' } elseif ($current.Trim() -ceq $shim) { 'ok' } else { 'differs' }
    if (-not $Rules.IsOn('shim-valid')) { return $verdict }

    # On a case-insensitive file system writing CLAUDE.md would overwrite a 'claude.md'.
    $alias = $Repo.RootNames | Where-Object { $_ -ieq 'CLAUDE.md' -and $_ -cne 'CLAUDE.md' } | Select-Object -First 1
    if ($alias) { $Findings.Add('shim-valid', $alias, "Named '$alias', not CLAUDE.md"); return $verdict }
    if ($verdict -eq 'ok') { return $verdict }
    if ($Repo.HasClaude -and -not $Force -and -not (Test-OctoAgentDocsShimLike $current)) {
        $Findings.Add('shim-valid', 'CLAUDE.md', 'Has real content while AGENTS.md is canonical')
    }
    elseif (-not $Fix) { $Findings.Add('shim-valid', 'CLAUDE.md', "$(if ($Repo.HasClaude) { 'CLAUDE.md must contain exactly the shim and nothing else' } else { 'CLAUDE.md shim is absent' }) (run with -Fix)") }
    elseif (-not (Update-ClaudeShim -Repo $Repo -Content "$shim`n")) { $Findings.Add('shim-valid', 'CLAUDE.md', 'CLAUDE.md shim would be written (run without -WhatIf)') }
    return $verdict
}

function Update-ClaudeShim {
    # False under -WhatIf or when declined.
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    [OutputType([bool])]
    param([AgentDocsRepository]$Repo, [string]$Content)
    if (-not $PSCmdlet.ShouldProcess('CLAUDE.md', 'Write the AGENTS.md shim')) { return $false }
    $Repo.Write($Repo.ClaudePath, $Content)
    return $true
}

function Test-DocsFolder {
    # Returns the routes the table is generated from.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    $routes = [System.Collections.Generic.List[object]]::new()
    $maxDescription = $Rules.Option('frontmatter-present', 'maxDescription')
    $maxCharacters = $Rules.Option('doc-size', 'maxCharacters')
    foreach ($d in $Repo.Docs) {
        $content = $Repo.ReadText($d.FullName)
        $fm = Get-Frontmatter -Content $content
        $rel = "docs/$($d.Name)"
        $description = if ($fm['description'] -is [array]) { $fm['description'] -join ', ' } else { [string]$fm['description'] }
        if (-not $description) { $Findings.Add('frontmatter-present', $rel, "No 'description' in frontmatter") }
        elseif ($description.Length -gt $maxDescription) { $Findings.Add('frontmatter-present', $rel, "description is $($description.Length) characters (limit $maxDescription)") }
        $hasRoutes = [bool]$fm['applies_to']
        if (-not ($hasRoutes -xor ($fm['background'] -match '^(true|yes)$'))) { $Findings.Add('doc-reachable', $rel, "Needs either 'applies_to' globs or 'background: true', not both and not neither") }
        if ($content.Length -gt $maxCharacters) {
            $Findings.Add('doc-size', $rel, "$($content.Length) characters (limit $maxCharacters)")
        }
        if ($hasRoutes) { $routes.Add([ordered]@{ file = $rel; globs = (Split-GlobList -Value $fm['applies_to']); description = $description }) }
    }
    $maxDocs = $Rules.Option('docs-count', 'max')
    if ($routes.Count -gt $maxDocs) { $Findings.Add('docs-count', 'docs/', "$($routes.Count) routed docs (limit $maxDocs)") }
    return , $routes
}

function Test-GlobMatch {
    # Every applies_to glob must match at least one file; a stale glob routes to nothing.
    # Background docs have no globs to check.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    if (-not $Rules.IsOn('globs-match')) { return }
    $files = $null
    foreach ($d in $Repo.Docs) {
        $content = $Repo.ReadText($d.FullName)
        $fm = Get-Frontmatter -Content $content
        if (-not $fm['applies_to'] -or $fm['background'] -match '^(true|yes)$') { continue }
        if ($null -eq $files) { $files = Get-RepositoryFile -Rules $Rules -Repo $Repo }
        $at = "docs/$($d.Name):$(($content -split "`n" | Select-String -Pattern '^applies_to\s*:' | Select-Object -First 1).LineNumber)"
        foreach ($glob in (Split-GlobList -Value $fm['applies_to'])) {
            $pattern = ConvertTo-GlobRegex -Glob $glob
            if (-not $pattern) { $Findings.Add('globs-match', $at, "applies_to glob '$glob' has an unclosed '{'"); continue }
            $regex = [regex]::new($pattern)
            if (-not $files.Where({ $regex.IsMatch($_) }, 'First')) {
                $Findings.Add('globs-match', $at, "applies_to glob '$glob' matches no file")
            }
        }
    }
}

function Get-RepositoryFile {
    # Repository-relative paths: what git knows (tracked, plus untracked files that are not
    # ignored) in a git checkout, otherwise - or without git on PATH - a walk. Folders in
    # scan.ignore are left out of both.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo)
    $paths = $null
    if ((Test-Path -LiteralPath (Join-Path $Repo.Root '.git')) -and (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) {
        $out = & git -C $Repo.Root ls-files -z --cached --others --exclude-standard 2>$null
        if ($LASTEXITCODE -eq 0) {
            # --cached still lists a tracked file that was deleted from the working tree.
            $gone = & git -C $Repo.Root ls-files -z --deleted 2>$null
            if ($LASTEXITCODE -eq 0) {
                $deleted = [System.Collections.Generic.HashSet[string]]::new([string[]]("$($gone -join '')" -split "`0"), [StringComparer]::Ordinal)
                $paths = ("$($out -join '')" -split "`0").Where({ $_ -and -not $deleted.Contains($_) })
            }
        }
    }
    if ($null -eq $paths) {
        $paths = @(Get-ChildItem -LiteralPath $Repo.Root -Recurse -File -Force -ErrorAction SilentlyContinue | ForEach-Object { $Repo.Relative($_.FullName) })
    }
    $ignored = Get-ScanIgnorePattern -Rules $Rules
    return , @(if ($ignored) { $paths.Where({ ($_ -replace '/?[^/]*$', '') -notmatch $ignored }) } else { $paths })
}

function Get-ScanIgnorePattern {
    # Matches a repository-relative folder that is or lies below a folder named in scan.ignore
    # (compared case-insensitively, like -contains); $null when nothing is ignored.
    param([AgentDocsRuleSet]$Rules)
    $names = @($Rules.Config['scan']['ignore'] | Where-Object { $_ } | ForEach-Object { [regex]::Escape($_) })
    if (-not $names) { return $null }
    return "(?:^|/)(?:$($names -join '|'))(?:/|$)"
}

function ConvertTo-GlobRegex {
    # '**' crosses folders, '*' and '?' stay inside one, {a,b} alternates. A glob without a
    # slash matches at any depth, and a trailing slash means everything below it. $null for an
    # unclosed '{'.
    param([string]$Glob)
    $g = $Glob.Trim() -replace '^\./', '' -replace '^/', ''
    if ($g.EndsWith('/')) { $g += '**' }
    $body = [System.Text.StringBuilder]::new()
    $depth = 0
    for ($i = 0; $i -lt $g.Length; $i++) {
        $c = $g[$i]
        if ($c -eq '*' -and $i + 1 -lt $g.Length -and $g[$i + 1] -eq '*') {
            $i++
            if ($i + 1 -lt $g.Length -and $g[$i + 1] -eq '/') { $i++; [void]$body.Append('(?:.*/)?') } else { [void]$body.Append('.*') }
        }
        elseif ($c -eq '*') { [void]$body.Append('[^/]*') }
        elseif ($c -eq '?') { [void]$body.Append('[^/]') }
        elseif ($c -eq '{') { $depth++; [void]$body.Append('(?:') }
        elseif ($c -eq '}' -and $depth -gt 0) { $depth--; [void]$body.Append(')') }
        elseif ($c -eq ',' -and $depth -gt 0) { [void]$body.Append('|') }
        else { [void]$body.Append([regex]::Escape([string]$c)) }
    }
    if ($depth -gt 0) { return $null }
    return "^$(if ($g -notmatch '/') { '(?:.*/)?' })$($body.ToString())$"
}

function Read-FrontmatterBlock {
    # The 'key: value' lines between the two '---' fences in file order (key, raw value,
    # 0-based line index), the indexes of other non-blank, non-comment lines, and the file's
    # lines. $null when there is no block or no closing fence.
    param([string]$Content)
    $lines = @($Content -split "`n")
    if ($lines.Count -lt 2 -or $lines[0].Trim() -ne '---') { return $null }
    $entries = [System.Collections.Generic.List[object]]::new()
    $stray = [System.Collections.Generic.List[int]]::new()
    for ($i = 1; $i -lt $lines.Count -and $lines[$i].Trim() -ne '---'; $i++) {
        if ($lines[$i] -match '^([A-Za-z_][\w-]*)\s*:(\s*)(.*)$') { $entries.Add(@{ key = $Matches[1]; raw = $Matches[3].Trim(); line = $i; tight = (-not $Matches[2] -and $Matches[3]) }) }
        elseif ($lines[$i].Trim() -and $lines[$i] -notmatch '^\s*#') { $stray.Add($i) }
    }
    if ($i -ge $lines.Count) { return $null }
    return @{ entries = $entries; stray = $stray; lines = $lines }
}

function Get-Frontmatter {
    # key -> value: a string, or a string[] for a flow sequence ([a/**, "b/**"]). Quotes are
    # removed; other YAML shapes are not supported and read as missing.
    param([string]$Content)
    $map = @{}
    $block = Read-FrontmatterBlock -Content $Content
    if ($block) { foreach ($e in $block.entries) { $map[$e.key] = ConvertFrom-FrontmatterValue -Raw $e.raw } }
    return $map
}

function ConvertFrom-FrontmatterValue {
    param([string]$Raw)
    if ($Raw -match '^\[(.*)\]$') { return , @((Split-FlowSequence -Inner $Matches[1]) | ForEach-Object { ConvertFrom-YamlScalar -Text $_ }) }
    return ConvertFrom-YamlScalar -Text $Raw
}

function ConvertFrom-YamlScalar {
    # A quoted scalar without its quotes and escapes; anything else as written. A broken
    # quoted value ('"a/**') keeps the reading of earlier versions: outer quotes dropped.
    param([string]$Text)
    if ($Text -match '^"((?:[^"\\]|\\.)*)"$') { return $Matches[1] -replace '\\(.)', '$1' }
    if ($Text -match "^'((?:[^']|'')*)'$") { return $Matches[1] -replace "''", "'" }
    return $Text -replace '^(["''])(.*)\1$', '$2'
}

function Split-FlowSequence {
    # The items of a flow sequence's inside, split at commas outside quotes and outside a
    # {a,b} alternation, still quoted as written. As in YAML, a quote opens a quoted item
    # only at the start of the item: in it's/** it is part of the text.
    param([string]$Inner)
    $items = [System.Collections.Generic.List[string]]::new()
    $sb = [System.Text.StringBuilder]::new()
    $quote = ''
    $depth = 0
    for ($i = 0; $i -lt $Inner.Length; $i++) {
        $c = $Inner[$i]
        if ($quote) {
            if ($c -eq '\' -and $quote -eq '"' -and $i + 1 -lt $Inner.Length) { [void]$sb.Append($c); $i++; $c = $Inner[$i] }
            elseif ($c -eq "'" -and $quote -eq "'" -and $i + 1 -lt $Inner.Length -and $Inner[$i + 1] -eq "'") { [void]$sb.Append($c); $i++; $c = $Inner[$i] }
            elseif ($c -eq $quote) { $quote = '' }
        }
        elseif (($c -eq '"' -or $c -eq "'") -and -not $sb.ToString().Trim()) { $quote = [string]$c }
        elseif ($c -eq '{') { $depth++ }
        elseif ($c -eq '}' -and $depth -gt 0) { $depth-- }
        elseif ($c -eq ',' -and $depth -eq 0) { $items.Add($sb.ToString().Trim()); [void]$sb.Clear(); continue }
        [void]$sb.Append($c)
    }
    $items.Add($sb.ToString().Trim())
    return , @($items | Where-Object { $_ })
}

function Split-GlobList {
    # A list value is one glob per item. A single value is split at commas, except inside a
    # {a,b} alternation: the form before globs were written as a list.
    param([object]$Value)
    if ($Value -is [array]) { return , @($Value | ForEach-Object { "$_".Trim() } | Where-Object { $_ }) }
    return , @([regex]::Split([string]$Value, ',(?![^{]*\})') | ForEach-Object { $_.Trim() -replace '^(["''])(.*)\1$', '$2' } | Where-Object { $_ })
}

function Test-FrontmatterYaml {
    # Frontmatter a standard YAML parser rejects or reads differently from the checker. -Fix
    # writes the canonical form: applies_to as one double-quoted glob or a list of them, any
    # other value double-quoted when its plain form has a problem. A line that is not
    # 'key: value' and a repeated key stay findings.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [switch]$Fix)
    if (-not $Rules.IsOn('frontmatter-yaml')) { return }
    foreach ($d in $Repo.Docs) {
        $block = Read-FrontmatterBlock -Content $Repo.ReadText($d.FullName)
        if (-not $block) { continue }
        $rel = "docs/$($d.Name)"
        # A link is never written through (its target may lie outside the repository).
        $writable = -not $d.LinkType
        $lines = @($block.lines)
        $rewritten = 0
        $seen = @{}
        foreach ($e in $block.entries) {
            $at = "${rel}:$($e.line + 1)"
            if ($seen.ContainsKey($e.key)) { $Findings.Add('frontmatter-yaml', $at, "'$($e.key)' appears twice: a YAML parser rejects a repeated key, the checker reads the last one") }
            $seen[$e.key] = $true
            $canonical = Format-FrontmatterValue -Key $e.key -Raw $e.raw
            $valueProblem = Get-FrontmatterYamlProblem -Key $e.key -Raw $e.raw
            # A value over several lines (a block scalar header, continuation lines) is the author's to join.
            if ($e.raw -match '^[|>]' -or (Test-FrontmatterContinuation -Block $block -Line $e.line)) { $canonical = $null }
            elseif ($null -eq $canonical -and $e.tight -and -not $valueProblem) { $canonical = $e.raw }
            if ($Fix -and $writable -and $null -ne $canonical) { $lines[$e.line] = "$($e.key): $canonical"; $rewritten++; continue }
            $problems = @(if ($e.tight) { "no blank after ':', so a YAML parser reads the whole line as one string" }; if ($valueProblem) { $valueProblem })
            $hint = if ($null -eq $canonical) { '' } elseif ($writable) { ' (run with -Fix)' } else { ' (a link: -Fix leaves it alone)' }
            if ($problems) { $Findings.Add('frontmatter-yaml', $at, "$($e.key): $($problems -join '; ')$hint") }
        }
        foreach ($i in $block.stray) { $Findings.Add('frontmatter-yaml', "${rel}:$($i + 1)", "Not a one-line 'key: value' entry: the checker skips the line, a YAML parser reads it") }
        if ($rewritten -and -not (Update-Frontmatter -Repo $Repo -Path $d.FullName -Content ($lines -join "`n"))) {
            $Findings.Add('frontmatter-yaml', $rel, "$rewritten frontmatter value(s) would be written in the canonical form (run without -WhatIf)")
        }
    }
}

function Test-FrontmatterContinuation {
    # True when the next non-blank, non-comment line after the entry is not a 'key: value'
    # line: YAML reads it as part of the entry's value, also after a blank line.
    param([hashtable]$Block, [int]$Line)
    for ($i = $Line + 1; $i -lt $Block.lines.Count -and $Block.lines[$i].Trim() -ne '---'; $i++) {
        if (-not $Block.lines[$i].Trim() -or $Block.lines[$i] -match '^\s*#') { continue }
        return $Block.stray -contains $i
    }
    return $false
}

function Get-FrontmatterYamlProblem {
    # Why a standard YAML parser rejects a raw value or reads something other than the
    # checker; $null when both read the same.
    param([string]$Key, [string]$Raw)
    if ($Raw -match '^\[(.*)\]$') {
        foreach ($item in (Split-FlowSequence -Inner $Matches[1])) {
            $problem = if ($item -match '^["'']') { Get-YamlQuotedProblem -Text $item }
            elseif ($item -match '[\[\]{},]') { 'contains { } [ ] or , which YAML reads as structure inside a list' }
            elseif (Test-YamlNonString -Text $item) { 'is a null, boolean or number to a YAML parser, not text' }
            else { Get-YamlPlainProblem -Text $item }
            if ($problem) { return "list item $item $problem" }
        }
        return $null
    }
    if ($Raw -match '^["'']') {
        $problem = Get-YamlQuotedProblem -Text $Raw
        if ($problem) { return $problem }
    }
    else {
        $problem = Get-YamlPlainProblem -Text $Raw
        if (-not $problem -and $Key -ne 'background' -and (Test-YamlNonString -Text $Raw)) { $problem = 'is a null, boolean or number to a YAML parser, not text' }
        if ($problem) { return $problem }
    }
    if ($Key -eq 'applies_to') {
        $count = (Split-GlobList -Value (ConvertFrom-YamlScalar -Text $Raw)).Count
        if ($count -gt 1) { return "holds $count globs in one string: a YAML parser reads one string, the checker $count globs" }
    }
    return $null
}

function Get-YamlQuotedProblem {
    param([string]$Text)
    if ($Text -match '^"(?:[^"\\]|\\.)*"$') {
        if ($Text -notmatch '^"(?:[^"\\]|\\["\\])*"$') { return 'uses a backslash escape other than \\ or \" - a YAML parser expands it, the checker does not' }
        return $null
    }
    if ($Text -match "^'(?:[^']|'')*'$") { return $null }
    return 'is not one closed quoted string: a YAML parser rejects it or reads only the quoted part'
}

function Test-YamlNonString {
    # A plain value YAML 1.1 or 1.2 reads as null, boolean or number.
    param([string]$Text)
    return $Text -match '^(?i:~|null|true|false|yes|no|on|off|y|n|[-+]?(\d[\d_]*)?\.?\d+([eE][-+]?\d+)?|0x[0-9a-f]+|0o[0-7]+|[-+]?\.inf|\.nan)$'
}

function Get-YamlPlainProblem {
    # The cases where an unquoted value is not a plain string to a YAML parser.
    param([string]$Text)
    $starts = @{ '*' = 'an alias'; '&' = 'an anchor'; '!' = 'a tag'; '{' = 'a flow mapping'; '[' = 'a flow sequence'; '|' = 'a block scalar'; '>' = 'a block scalar'; '#' = 'a comment'; ',' = 'a flow indicator'; ']' = 'a flow indicator'; '}' = 'a flow indicator'; '%' = 'a reserved indicator'; '@' = 'a reserved indicator'; '`' = 'a reserved indicator' }
    if ($Text -and $starts.ContainsKey([string]$Text[0])) { return "starts with '$($Text[0])', which YAML reads as $($starts[[string]$Text[0]])" }
    if ($Text -match '^[-?:](\s|$)') { return "starts with '$($Text[0]) ', which YAML reads as structure" }
    if ($Text -match ':(\s|$)') { return "contains ': ', which YAML reads as a nested mapping" }
    if ($Text -match '\s#') { return "contains ' #', which YAML reads as the start of a comment" }
    return $null
}

function Format-FrontmatterValue {
    # The canonical value, or $null when the raw value is canonical already or cannot be
    # rewritten without guessing (a broken quoted value).
    param([string]$Key, [string]$Raw)
    $parts = if ($Raw -match '^\[(.*)\]$') { Split-FlowSequence -Inner $Matches[1] } else { @($Raw) }
    if ($parts.Where({ $_ -match '^["'']' -and (Get-YamlQuotedProblem -Text $_) }, 'First')) { return $null }
    if ($Key -eq 'applies_to') {
        $globs = Split-GlobList -Value (ConvertFrom-FrontmatterValue -Raw $Raw)
        if ($globs.Count -eq 0) { return $null }
        $quoted = @($globs | ForEach-Object { ConvertTo-YamlDoubleQuoted -Text $_ })
        $canonical = if ($quoted.Count -eq 1) { $quoted[0] } else { "[$($quoted -join ', ')]" }
    }
    elseif ($Raw -notmatch '^["''\[]' -and ((Get-YamlPlainProblem -Text $Raw) -or ($Key -ne 'background' -and (Test-YamlNonString -Text $Raw)))) { $canonical = ConvertTo-YamlDoubleQuoted -Text $Raw }
    else { return $null }
    if ($canonical -ceq $Raw) { return $null }
    return $canonical
}

function ConvertTo-YamlDoubleQuoted {
    param([string]$Text)
    return '"' + $Text.Replace('\', '\\').Replace('"', '\"') + '"'
}

function Update-Frontmatter {
    # Keeps the file's own line endings. False under -WhatIf or when declined.
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    [OutputType([bool])]
    param([AgentDocsRepository]$Repo, [string]$Path, [string]$Content)
    if (-not $PSCmdlet.ShouldProcess($Repo.Relative($Path), 'Write the frontmatter in the canonical form')) { return $false }
    $eol = if ([System.IO.File]::ReadAllText($Path).Contains("`r`n")) { "`r`n" } else { "`n" }
    $Repo.Write($Path, $Content.Replace("`n", $eol))
    return $true
}

function Test-InvisibleCharacter {
    # Every Markdown file an agent might read, dotfolders included, minus scan.ignore.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    if (-not $Rules.IsOn('no-invisible-characters')) { return }
    # Unicode Tag characters, zero-width and format characters, and bidirectional overrides:
    # visible to a model, not to a reviewer. U+200D is reported only outside an emoji sequence.
    $invisible = [ordered]@{
        'Unicode Tag character'   = '\uDB40[\uDC00-\uDC7F]'
        'invisible character'     = '[\u00AD\u034F\u061C\u180E\u200B\u200C\u200E\u200F\u2060-\u2064\uFEFF]'
        'stray zero-width joiner' = '(?<![\p{So}\uFE0F\uDC00-\uDFFF])\u200D|\u200D(?![\p{So}\uFE0F\uD800-\uDBFF])'
        'bidirectional override'  = '[\u202A-\u202E\u2066-\u2069]'
    }
    $ignored = Get-ScanIgnorePattern -Rules $Rules
    $files = Get-ChildItem -LiteralPath $Repo.Root -Recurse -Force -File -Filter '*.md' -ErrorAction SilentlyContinue |
        Where-Object { -not $ignored -or $Repo.Relative($_.DirectoryName) -notmatch $ignored } | Sort-Object FullName
    foreach ($f in $files) {
        $content = $Repo.ReadText($f.FullName)
        foreach ($kind in $invisible.Keys) {
            $hits = [regex]::Matches($content, $invisible[$kind])
            if ($hits.Count -eq 0) { continue }
            $line = ($content.Substring(0, $hits[0].Index) -split "`n").Count
            $Findings.Add('no-invisible-characters', "$($Repo.Relative($f.FullName)):$line", "$($hits.Count) $kind(s)")
        }
    }
}

function Test-EagerImport {
    # '@path' is Claude Code import syntax: other agents ignore the line, so the imported text is
    # invisible to them. Only the CLAUDE.md shim may import. Checked in the entry point (CLAUDE.md
    # itself before a migration) and every docs/*.md. Claude Code expands '@path' after start of
    # line or whitespace, not inside code spans, fenced blocks or HTML comments; so does this.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    if (-not $Rules.IsOn('no-eager-import')) { return }
    # An explicit path ('./', '../', '~/', '/') is always an import. Otherwise the target needs a
    # file extension - any extension after a slash, a text-file one for a bare name - which keeps
    # '@angular/core', '@Input()' and '@someone' out. A '#fragment' is not part of the path.
    $textFile = '\.(md|mdc|mdx|markdown|txt|rst|json|ya?ml|toml)$'
    $nestedFile = '^[^/\s]+/(?:[^/\s]+/)*[^/\s]*\.[A-Za-z0-9]{1,8}$'
    foreach ($f in @($Repo.EntryPath) + @($Repo.Docs.FullName) | Where-Object { $_ }) {
        $lines = (ConvertTo-OctoAgentDocsProse -Text $Repo.ReadText($f) -KeepLineNumbers -StripComments) -split "`n"
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -notmatch '@') { continue }
            $line = [regex]::Replace($lines[$i], '(?<!`)(`+)(?!`).*?(?<!`)\1(?!`)', '')
            foreach ($m in [regex]::Matches($line, '(?<!\S)@((?:[^\s\\]|\\ )+)')) {
                # '\ ' is an escaped space inside the path, as Claude Code reads it.
                $target = ($m.Groups[1].Value.Replace('\ ', '_') -replace '#.*$', '').TrimEnd('.', ',', ';', ':', '!', '?', ')', ']', '}', '"', "'")
                if ($target -match '^(\.{1,2}/|~/|/)[^/\s]' -or $target -match $textFile -or $target -match $nestedFile) {
                    $Findings.Add('no-eager-import', "$($Repo.Relative($f)):$($i + 1)", "'@$target' is a Claude-only import")
                }
            }
        }
    }
}

function Test-ReferenceSet {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = '$Global:ROOTPATH is the octo-tools profile contract')]
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    if (-not $Rules.IsOn('reference-resolves') -and -not $Rules.IsOn('reference-to-shim')) { return }
    $readme = $Repo.RootNames | Where-Object { $_ -ieq 'README.md' } | Select-Object -First 1
    $files = @($Repo.EntryPath, $(if ($readme) { Join-Path $Repo.Root $readme })) + @($Repo.Docs.FullName) | Where-Object { $_ }
    $siblingPattern = $Rules.Option('reference-resolves', 'siblingRepoPattern')
    $siblingRoot = if ($Global:ROOTPATH) { $Global:ROOTPATH } else { Split-Path -Parent $Repo.Root }
    $Repo.SetSiblingScope($siblingRoot, $siblingPattern)
    $startMarker = Get-OctoAgentDocsConstant RoutingStart
    $endMarker = Get-OctoAgentDocsConstant RoutingEnd
    $anchors = @{}
    foreach ($f in $files) {
        $source = @{ Repo = $Repo; Findings = $Findings; Anchors = $anchors; Rel = $Repo.Relative($f) }
        $prose = ConvertTo-OctoAgentDocsProse $Repo.ReadText($f) -KeepLineNumbers
        if ($siblingPattern) { Test-SiblingClaudeMention -Repo $Repo -Findings $Findings -Rel $source.Rel -Text $prose -SiblingRoot $siblingRoot -Pattern $siblingPattern }
        if ($f -eq $Repo.EntryPath) {
            # The generated table is derived, not written: a stale row naming a doc that is
            # gone is fixed by -Fix, not by a reference finding that would outlive the fix.
            $si = Find-OctoAgentDocsMarker -Text $prose -Marker $startMarker
            $ei = Find-OctoAgentDocsMarker -Text $prose -Marker $endMarker
            if ($si -ge 0 -and $ei -gt $si) { $prose = $prose.Substring(0, $si) + $prose.Substring($ei) }
        }
        # Inline links, with code spans removed first: `[label](path.md)` is quoted syntax.
        foreach ($m in [regex]::Matches(($prose -replace '`[^`\n]*`', ''), '\]\(\s*<?([^)\s>]+)>?')) {
            $target = [System.Uri]::UnescapeDataString($m.Groups[1].Value)
            if ($target -match '^([A-Za-z][A-Za-z0-9+.-]*:|//)') { continue }   # URL
            Test-ReferenceTarget @source -From $f -Target $target -Kind 'Link target'
        }
        # Paths in backticks: `docs/topic.md`. A bare `CLAUDE.md` means this repository's own.
        foreach ($m in [regex]::Matches($prose, '`([^`\s]+\.md)`')) {
            $ref = $m.Groups[1].Value
            $shimPath = $null
            if ($ref -ceq 'CLAUDE.md') {
                # octo-x `CLAUDE.md` is the sibling's, reported by Test-SiblingClaudeMention
                if ($siblingPattern -and $prose.Substring(0, $m.Index) -match "$script:ProseRepoName[ \t]+`$" -and "$($Matches[1])/" -match $siblingPattern) { continue }
                $shimPath = $Repo.ClaudePath
            }
            elseif ($ref -notmatch '/' -or $ref -match '^(\.\.|~|/|[A-Za-z]:)' -or $ref -match '[*?\[{<>]') { continue }   # a phrase, an outside path, or a pattern
            elseif ($siblingPattern -and $ref -match $siblingPattern) {
                if ($ref -match '^[^/]+/CLAUDE\.md$') { continue }   # reported by Test-SiblingClaudeMention
                $shimPath = Join-Path $siblingRoot $ref
            }
            if ($shimPath) {
                if ($Repo.PointsAtShim($shimPath)) { $Findings.Add('reference-to-shim', $source.Rel, "``$ref`` $(Get-ShimAdvice -Reference $ref)") }
                continue
            }
            Test-ReferenceTarget @source -From $Repo.AgentsPath -Target $ref -Kind 'Referenced file'
        }
    }
}

function Test-SiblingClaudeMention {
    # A sibling repository's CLAUDE.md named in prose, with or without backticks and a section
    # after it: `octo-x/CLAUDE.md` -> "A", octo-x CLAUDE.md # A, `octo-x` CLAUDE.md, octo-x `CLAUDE.md`.
    # Migrated sibling: reference-to-shim. Not migrated yet: a warning. Unknown name: a
    # reference-resolves warning, and only in a workspace - a CI checkout has no siblings, and a
    # sibling that is not checked out locally may still exist.
    param([AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [string]$Rel, [string]$Text, [string]$SiblingRoot, [string]$Pattern)
    foreach ($m in [regex]::Matches($Text, "$script:ProseRepoName(?:/|[ \t]+)``?CLAUDE\.md\b")) {
        $name = $m.Groups[1].Value
        if ($name -eq $Repo.Name -or "$name/" -notmatch $Pattern) { continue }
        $at = "${Rel}:$(($Text.Substring(0, $m.Index) -split "`n").Count)"
        $sibling = Join-Path $SiblingRoot $name
        if (Test-Path -LiteralPath (Join-Path $sibling 'AGENTS.md') -PathType Leaf) {
            $Findings.Add('reference-to-shim', $at, "``$name`` CLAUDE.md points at a shim (use '$name/AGENTS.md')")
        }
        elseif (Test-Path -LiteralPath $sibling -PathType Container) {
            if ($Findings.Rules.IsOn('reference-to-shim')) { $Findings.Add('reference-to-shim', $at, "``$name`` CLAUDE.md - $name has not migrated to AGENTS.md yet", 'warn') }
        }
        elseif ($Findings.Rules.IsOn('reference-resolves') -and -not $Repo.SiblingsAbsent()) { $Findings.Add('reference-resolves', $at, "``$name`` CLAUDE.md - no repository '$name' beside this one", 'warn') }
    }
}

function Test-ReferenceTarget {
    # One resolver for links and backtick paths: exists, exact case, shim, anchor.
    # Under -Ci a missing target in a sibling repository is not reported when no sibling is
    # checked out.
    param([AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [hashtable]$Anchors, [string]$Rel, [string]$From, [string]$Target, [string]$Kind)
    $filePart, $anchor = $Target -split '#', 2
    $resolved = if (-not $filePart) { $From } elseif ($filePart.StartsWith('/')) { Join-Path $Repo.Root $filePart.TrimStart('/') } else { Join-Path (Split-Path -Parent $From) $filePart }
    if (-not (Test-Path -LiteralPath $resolved)) {
        if (-not ($Repo.SkipAbsentSiblingLinks -and $Repo.InAbsentSibling([System.IO.Path]::GetFullPath($resolved)))) { $Findings.Add('reference-resolves', $Rel, "$Kind not found: $Target") }
        return
    }
    $relToRepo = [System.IO.Path]::GetRelativePath($Repo.Root, [System.IO.Path]::GetFullPath($resolved))
    if ($filePart -and -not $relToRepo.StartsWith('..') -and -not $Repo.ExistsExactCase($relToRepo)) { $Findings.Add('reference-resolves', $Rel, "$Kind differs in case from the file on disk: $Target"); return }
    if ($filePart -and $Repo.PointsAtShim($resolved)) { $Findings.Add('reference-to-shim', $Rel, "$Kind $(Get-ShimAdvice -Reference $filePart)") }
    if ($anchor -and $resolved -like '*.md') {
        $full = (Resolve-Path -LiteralPath $resolved).Path
        if (-not $Anchors.ContainsKey($full)) { $Anchors[$full] = Get-HeadingAnchor -Prose (ConvertTo-OctoAgentDocsProse $Repo.ReadText($full)) }
        if (-not $Anchors[$full].Contains($anchor)) { $Findings.Add('reference-resolves', $Rel, "Anchor not found: $Target") }
    }
}

function Get-ShimAdvice {
    param([string]$Reference)
    return "points at a shim (use '$($Reference -replace 'CLAUDE\.md$', 'AGENTS.md')')"
}

function Get-HeadingAnchor {
    # GitHub-style heading slugs, repeats suffixed -1, -2. Case-insensitive, like github.com
    # and VS Code resolve a fragment.
    param([string]$Prose)
    $set = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    $seen = @{}
    foreach ($m in [regex]::Matches($Prose, '(?m)^#{1,6}[ \t]+(.*?)[ \t]*$')) {
        $a = [regex]::Replace($m.Groups[1].Value, '\[([^\]]*)\]\([^)]*\)', '$1').ToLowerInvariant() -replace '[^\p{L}\p{N}\p{M} _-]', '' -replace ' ', '-'
        if ($seen.ContainsKey($a)) { $seen[$a]++; [void]$set.Add("$a-$($seen[$a])") } else { $seen[$a] = 0; [void]$set.Add($a) }
    }
    return , $set
}

function Test-RequiredSection {
    # Headings are reported, never written. In AGENTS.md the level-2 headings are a closed,
    # ordered set and the opening sentence is checked too; a CLAUDE.md entry point is only
    # checked for missing sections, the rest is the migration's job.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [switch]$Fix)
    $sections = @($Rules.Option('required-sections', 'sections'))
    $headings = @([regex]::Matches((ConvertTo-OctoAgentDocsProse $Repo.ReadText($Repo.EntryPath)), '(?m)^##[ \t]+(.*?)[ \t]*$') | ForEach-Object { $_.Groups[1].Value })
    # Exact case: the closed set is exact text, and a heading's case is what readers see.
    $missing = @(foreach ($want in $sections) { if ($headings -cnotcontains $want) { "'## $want'" } })
    if ($missing.Count -eq 1) { $Findings.Add('required-sections', $Repo.EntryName, "Missing section $($missing[0])") }
    elseif ($missing.Count -gt 1) { $Findings.Add('required-sections', $Repo.EntryName, "Missing sections $($missing -join ', ')") }
    if ($Repo.EntryPath -ne $Repo.AgentsPath) { return }
    foreach ($h in @($headings | Where-Object { $sections -cnotcontains $_ })) {
        $Findings.Add('required-sections', $Repo.EntryName, "Section '## $h' is not a required section")
    }
    $present = @($headings | Where-Object { $sections -ccontains $_ })
    $expected = @($sections | Where-Object { $present -ccontains $_ })
    if (($present -join "`n") -cne ($expected -join "`n")) {
        $Findings.Add('required-sections', $Repo.EntryName, "Sections out of order or repeated: $(@($present | ForEach-Object { "'## $_'" }) -join ', ') - the order is $(@($sections | ForEach-Object { "'## $_'" }) -join ', ')")
    }
    Test-OpeningSentence -Rules $Rules -Repo $Repo -Findings $Findings -Fix:$Fix
}

function Test-OpeningSentence {
    # The first paragraph below the '# ' title must be the opening sentence; whitespace is
    # collapsed, so a wrapped sentence matches. -Fix inserts it, or replaces a different first
    # paragraph. Anything before the title (frontmatter, comments) is not supported.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [switch]$Fix)
    $sentence = [string]$Rules.Option('required-sections', 'opening')
    if (-not $Rules.IsOn('required-sections') -or -not $sentence) { return }
    $lines = @($Repo.ReadText($Repo.EntryPath) -split "`n")
    $t = 0
    while ($t -lt $lines.Count -and -not $lines[$t].Trim()) { $t++ }
    if ($t -ge $lines.Count -or $lines[$t] -notmatch '^#[ \t]') { $Findings.Add('required-sections', $Repo.EntryName, "Does not start with a '# ' title"); return }
    $p = $t + 1
    while ($p -lt $lines.Count -and -not $lines[$p].Trim()) { $p++ }
    $e = $p
    # The paragraph ends at a blank line or an ATX heading (up to three spaces of indent), so
    # -Fix never takes a heading with it; '#123' inside the paragraph is text.
    while ($e -lt $lines.Count -and $lines[$e].Trim() -and $lines[$e] -notmatch '^ {0,3}#{1,6}([ \t]|$)') { $e++ }
    $paragraph = if ($e -gt $p) { (($lines[$p..($e - 1)] -join ' ') -replace '\s+', ' ').Trim() } else { '' }
    if ($paragraph -ceq $sentence) { return }
    $what = if ($paragraph) { 'First paragraph below the title is not the opening sentence' } else { 'Opening sentence is missing below the title' }
    if (-not $Fix) { $Findings.Add('required-sections', $Repo.EntryName, "$what (run with -Fix)"); return }
    $r = $e
    while ($r -lt $lines.Count -and -not $lines[$r].Trim()) { $r++ }
    $opening = Format-OctoAgentDocsOpening -Sentence $sentence -Width $Rules.Option('line-length', 'max')
    $text = (@($lines[0..$t]) + '' + $opening + '' + @(if ($r -lt $lines.Count) { $lines[$r..($lines.Count - 1)] } else { '' })) -join "`n"
    if (-not (Update-OpeningSentence -Repo $Repo -Content $text)) { $Findings.Add('required-sections', $Repo.EntryName, "$what - the opening sentence would be written (run without -WhatIf)") }
}

function Update-OpeningSentence {
    # Keeps the file's own line endings. False under -WhatIf or when declined.
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    [OutputType([bool])]
    param([AgentDocsRepository]$Repo, [string]$Content)
    if (-not $PSCmdlet.ShouldProcess($Repo.EntryName, 'Write the opening sentence below the title')) { return $false }
    $eol = if ([System.IO.File]::ReadAllText($Repo.EntryPath).Contains("`r`n")) { "`r`n" } else { "`n" }
    $Repo.Write($Repo.EntryPath, $Content.Replace("`n", $eol))
    return $true
}

function Test-RoutingTable {
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [object[]]$Route, [switch]$Fix)
    if (-not $Rules.IsOn('routing-current')) { return }
    $generated = Format-RoutingTable -Route $Route -WithDescription ([bool]$Rules.Option('routing-current', 'includeDescriptions'))
    $startMarker = Get-OctoAgentDocsConstant RoutingStart
    $endMarker = Get-OctoAgentDocsConstant RoutingEnd
    $entry = $Repo.ReadText($Repo.EntryPath)
    $si = Find-OctoAgentDocsMarker -Text $entry -Marker $startMarker
    $ei = Find-OctoAgentDocsMarker -Text $entry -Marker $endMarker
    if ($si -lt 0 -or $ei -lt $si) { $Findings.Add('routing-current', $Repo.EntryName, "Routing markers $startMarker and $endMarker are missing or out of order"); return }
    if ($entry.Substring($si + $startMarker.Length, $ei - $si - $startMarker.Length) -ceq "`n$generated`n") { return }
    if (-not $Fix) { $Findings.Add('routing-current', $Repo.EntryName, 'Generated routing table is out of date (run with -Fix)') }
    elseif (-not (Update-RoutingTable -Repo $Repo -Table $generated)) { $Findings.Add('routing-current', $Repo.EntryName, 'Generated routing table would be rewritten (run without -WhatIf)') }
}

function Format-RoutingTable {
    param([object[]]$Route, [bool]$WithDescription)
    $table = if ($WithDescription) { @('| When you change | Read first | What it covers |', '|---|---|---|') } else { @('| When you change | Read first |', '|---|---|') }
    foreach ($r in $Route) {
        $globs = @($r.globs | ForEach-Object { "``$_``" }) -join ', '
        $table += if ($WithDescription) { "| $globs | ``$($r.file)`` | $($r.description -replace '\|', '\|') |" } else { "| $globs | ``$($r.file)`` |" }
    }
    return $table -join "`n"
}

function Update-RoutingTable {
    # Keeps the file's own line endings. False under -WhatIf or when declined.
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Low')]
    [OutputType([bool])]
    param([AgentDocsRepository]$Repo, [string]$Table)
    if (-not $PSCmdlet.ShouldProcess($Repo.EntryName, 'Regenerate the routing table')) { return $false }
    $startMarker = Get-OctoAgentDocsConstant RoutingStart
    $raw = [System.IO.File]::ReadAllText($Repo.EntryPath)
    $eol = if ($raw.Contains("`r`n")) { "`r`n" } else { "`n" }
    $si = Find-OctoAgentDocsMarker -Text $raw -Marker $startMarker
    $ei = Find-OctoAgentDocsMarker -Text $raw -Marker (Get-OctoAgentDocsConstant RoutingEnd)
    $Repo.Write($Repo.EntryPath, $raw.Substring(0, $si + $startMarker.Length) + $eol + ($Table -replace "`n", $eol) + $eol + $raw.Substring($ei))
    return $true
}

function Test-EntryBudget {
    # Measured on the text -Fix leaves behind, so a -Fix run and the next run agree.
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    $entry = $Repo.ReadText($Repo.EntryPath)
    $name = $Repo.EntryName
    $lineCount = (Get-TextLine -Content $entry).Count
    $maxLines = $Rules.Option('entry-point-lines', 'max')
    if ($lineCount -gt $maxLines) { $Findings.Add('entry-point-lines', $name, "$lineCount lines (limit $maxLines)") }
    $maxCharacters = $Rules.Option('entry-point-characters', 'max')
    $warnAt = $Rules.Option('entry-point-characters', 'warnAt')
    if ($entry.Length -gt $maxCharacters) { $Findings.Add('entry-point-characters', $name, "$($entry.Length) characters (limit $maxCharacters)") }
    elseif ($Rules.IsOn('entry-point-characters') -and $warnAt -gt 0 -and $entry.Length -gt $warnAt) {
        $Findings.Add('entry-point-characters', $name, "$($entry.Length) characters (target $warnAt, limit $maxCharacters)", 'warn')
    }
    if (-not $Rules.IsOn('line-length')) { return }
    $maxLine = $Rules.Option('line-length', 'max')
    $maxTable = $Rules.Option('line-length', 'tables')
    $cap = $Rules.Option('line-length', 'maxReported')
    $lines = Get-TextLine -Content (ConvertTo-OctoAgentDocsProse $entry -KeepLineNumbers)
    $hits = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $isTable = $line.TrimStart().StartsWith('|')
        $limit = if ($isTable) { $maxTable } else { $maxLine }
        # A line without any whitespace (a URL, a hash) cannot be wrapped and is exempt.
        if ($line.Length -le $limit -or $line -match '^\s*(```|~~~)' -or $line.Trim() -notmatch '\s') { continue }
        $hits++
        if ($hits -gt $cap) { continue }
        $what = if ($isTable) { "table row is $($line.Length) characters (limit $limit)" } else { "line is $($line.Length) characters (limit $limit)" }
        $Findings.Add('line-length', "${name}:$($i + 1)", $what)
    }
    if ($hits -gt $cap) { $Findings.Add('line-length', $name, "$($hits - $cap) further over-length lines not listed") }
}

function Get-TextLine {
    # Lines as wc -l counts them: a trailing newline does not add a line.
    param([string]$Content)
    if (-not $Content) { return , @() }
    return , @(($Content.TrimEnd("`n")) -split "`n")
}

function Get-StartHere {
    # The cause behind most of the findings, at most two sentences.
    param([AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [string]$PathArgument)
    $fired = @($Findings.Items.rule | Sort-Object -Unique)
    $causes = @()
    if ($fired -contains 'no-invisible-characters') { $causes += 'a file carries characters a reviewer cannot see. Remove them before anything else.' }
    if ($fired -contains 'migration-pending') { $causes += 'the migration brief is still present - follow its steps and delete it in the migration commit.' }
    elseif (-not $Repo.HasAgents -and $Repo.HasClaude -and ($fired | Where-Object { $_ -in 'required-sections', 'entry-point-characters', 'entry-point-lines' })) { $causes += "this repository has not migrated to AGENTS.md, and the entry-point findings follow from that. Initialize-OctoAgentDocs -Path $PathArgument writes the migration brief." }
    elseif (-not $Repo.EntryPath) { $causes += "this repository has no agent instructions yet. Initialize-OctoAgentDocs -Path $PathArgument writes the entry point and the shim." }
    if (-not $causes -and $Findings.Items.Count -gt 0 -and -not ($Findings.Items | Where-Object { $_.tier -lt 4 })) { $causes += 'only budgets are left. Move content into routed docs rather than trimming it in place.' }
    if ($causes.Count -eq 0) { return $null }
    if ($causes.Count -eq 1) { return $causes[0] }
    return "$($causes[0]) After that: $($causes[1])"
}

function Write-FindingReport {
    # By tier, errors before warnings, then by file; detection order within a file.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Human report on the host, -Json on the pipeline: the octo-tools convention')]
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings, [int]$RouteCount, [string]$StartHere, [switch]$Explain, [switch]$Fix)
    $items = $Findings.Items
    Write-Host "Agent docs check: $($Repo.Name) (entry point: $($Repo.EntryName), mode: $($Rules.Mode()))" -ForegroundColor Yellow
    if ($items.Count -eq 0) { Write-Host "  clean - $RouteCount routed doc$(if ($RouteCount -ne 1) { 's' })" -ForegroundColor Green }
    else {
        $fileCount = @($items | ForEach-Object { ($_.file -split ':')[0] } | Where-Object { $_ } | Sort-Object -Unique).Count
        Write-Host "  $($Findings.WithSeverity('error').Count) error(s), $($Findings.WithSeverity('warn').Count) warning(s) in $fileCount file(s)" -ForegroundColor Gray
        if ($StartHere) { Write-Host "  Start here: $StartHere" -ForegroundColor Cyan }
        foreach ($t in @($items.tier | Sort-Object -Unique)) {
            Write-Host ''
            Write-Host "  $(Get-OctoAgentDocsTierHeading -Config $Rules.Config -Tier $t)" -ForegroundColor White
            $group = @($items | Where-Object { $_.tier -eq $t } | Sort-Object -Stable { $_.severity -ne 'error' }, { ($_.file -split ':')[0] })
            $width = ($group.rule | Measure-Object -Maximum -Property Length).Maximum
            foreach ($x in $group) {
                $colour = if ($x.severity -eq 'error') { 'Red' } else { 'DarkYellow' }
                Write-Host "     [$($x.severity)]".PadRight(13) -ForegroundColor $colour -NoNewline
                Write-Host $x.rule.PadRight($width + 2) -ForegroundColor Cyan -NoNewline
                Write-Host "$(if ($x.file) { "$($x.file): " })$($x.message)" -ForegroundColor $colour
            }
            if ($Explain) { foreach ($id in @($group.rule | Sort-Object -Unique)) { Write-RuleRow -Row (Get-RuleRow -Rules $Rules -Id $id) } }
        }
        Write-Host ''
    }
    if ($Repo.Written.Count -gt 0) { Write-Host "  rewrote $($Repo.Written -join ', ')" -ForegroundColor Cyan }
    elseif ($Fix -and -not $WhatIfPreference) { Write-Host '  nothing to rewrite' -ForegroundColor Cyan }
    if ($items.Count -eq 0) {
        Write-Host '  0 error(s), 0 warning(s)' -ForegroundColor Gray
        if ($Explain) { Write-Host '  nothing to explain - full rule reference: Test-OctoAgentDocs -Explain -All' -ForegroundColor Gray }
    }
    elseif (-not $Explain) { Write-Host '  add -Explain for why and how to fix, or -Explain <rule> for one rule' -ForegroundColor Gray }
}

function Write-CiReport {
    # Azure DevOps logging commands, one issue per finding in report order (absolute sourcepath,
    # as the agent expects it, and the finding's own message), then why and fix once per fired
    # rule as plain text. A warning is only ever type=warning, and nothing here sets a task
    # result (no task.complete): the step fails through the exit code alone, which only the
    # enforce gate sets. In mode logOnly an error is written as type=warning too, marked in its
    # message, so a step that does not fail shows no red error entries. No colours, so every
    # logging command starts its line.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'The agent writes the host output into the pipeline log, where ##vso commands are read')]
    param([AgentDocsRuleSet]$Rules, [AgentDocsRepository]$Repo, [AgentDocsFindings]$Findings)
    Write-Host "Agent docs check: $($Repo.Name) (entry point: $(if ($Repo.EntryName) { $Repo.EntryName } else { 'none' }), mode: $($Rules.Mode()))"
    $enforce = $Rules.Mode() -eq 'enforce'
    $items = @($Findings.Items | Sort-Object -Stable { $_.tier }, { $_.severity -ne 'error' }, { ($_.file -split ':')[0] })
    foreach ($x in $items) {
        $path, $line = if ($x.file -match '^(.*):(\d+)$') { $Matches[1], $Matches[2] } else { $x.file, $null }
        $demoted = $x.severity -eq 'error' -and -not $enforce
        $marker = if ($demoted) { ' (error in enforce)' } else { '' }
        $properties = @("type=$(if ($x.severity -eq 'error' -and -not $demoted) { 'error' } else { 'warning' })"
            if ($path) { "sourcepath=$(ConvertTo-AdoLogValue ([System.IO.Path]::GetFullPath((Join-Path $Repo.Root $path))) -Property)" }
            if ($line) { "linenumber=$line" }
            "code=$($x.rule)")
        Write-Host "##vso[task.logissue $($properties -join ';')]$(ConvertTo-AdoLogValue "$($x.rule): $($x.message)$marker")"
    }
    # Why and how to fix once per fired rule, as plain log text, in the order of the issues.
    $fired = @($items.rule | Select-Object -Unique)
    if ($fired) { Write-Host 'Why and how to fix, per rule:' }
    foreach ($id in $fired) {
        $row = Get-RuleRow -Rules $Rules -Id $id
        # Whitespace collapsed: one line per rule, so no continuation line can start like a
        # logging command.
        Write-Host "  $id - why: $($row.why -replace '\s+', ' ') fix: $($row.fix -replace '\s+', ' ')"
    }
    if ($Repo.SiblingsAbsent()) { Write-Host 'Sibling rules skipped: no sibling repository beside this checkout, so references into other repositories are checked only in a local workspace.' }
    $errorCount = $Findings.WithSeverity('error').Count
    $outcome = if ($errorCount -eq 0) { '' } elseif ($enforce) { ' - mode enforce: the step fails' } else { ' - mode logOnly: the step does not fail' }
    $shown = if ($errorCount -gt 0 -and -not $enforce) { ' (shown as warnings in logOnly)' } else { '' }
    Write-Host "$errorCount error(s)$shown, $($Findings.WithSeverity('warn').Count) warning(s)$outcome"
}

function ConvertTo-AdoLogValue {
    # Escaping of the Azure DevOps agent: '%' first, line breaks always, and ';' and ']' in
    # a property value, where they would end the value or the command.
    param([string]$Value, [switch]$Property)
    $escaped = $Value.Replace('%', '%AZP25').Replace("`r", '%0D').Replace("`n", '%0A')
    if ($Property) { $escaped = $escaped.Replace(';', '%3B').Replace(']', '%5D') }
    return $escaped
}

function Write-RuleReference {
    # -Explain -All / -Rule: nothing is scanned.
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Human report on the host, -Json on the pipeline: the octo-tools convention')]
    param([AgentDocsRuleSet]$Rules, [string[]]$Id, [string]$RepositoryName, [switch]$Json)
    $unknown = @($Id | Where-Object { $script:RuleIds -notcontains $_ })
    if ($unknown) { throw "Unknown rule(s): $($unknown -join ', '). Known: $($script:RuleIds -join ', ')" }
    $rows = @(foreach ($i in $Id) { Get-RuleRow -Rules $Rules -Id $i })
    if ($Json) { Write-OctoJson -Command 'Test-OctoAgentDocs' -Data ([ordered]@{ repository = $RepositoryName; mode = $Rules.Mode(); rules = $rows }); return }
    Write-Host "Agent docs rules for $RepositoryName (mode: $($Rules.Mode())) - effective severity, in the order to fix them" -ForegroundColor Yellow
    foreach ($t in @($rows.tier | Sort-Object -Unique)) {
        Write-Host ''
        Write-Host "  $(Get-OctoAgentDocsTierHeading -Config $Rules.Config -Tier $t)" -ForegroundColor White
        foreach ($r in @($rows | Where-Object { $_.tier -eq $t })) { Write-RuleRow -Row $r }
    }
    Write-Host ''
    Write-Host '  Overrides: .agent-docs.json in the repository, then -ConfigPath, then -Mode. Non-relaxable rules can be raised there, never lowered.' -ForegroundColor Gray
}

function Get-RuleRow {
    param([AgentDocsRuleSet]$Rules, [string]$Id)
    $doc = $Rules.Config['ruleDocs'][$Id]
    if ($doc -isnot [hashtable]) { $doc = @{} }
    return [ordered]@{ rule = $Id; tier = $Rules.Tier($Id); severity = $Rules.Severity($Id); nonRelaxable = ($Rules.Floor -contains $Id); options = $Rules.Config.rules[$Id][1]; why = [string]$doc['why']; fix = [string]$doc['fix'] }
}

function Write-RuleRow {
    [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidUsingWriteHost', '', Justification = 'Human report on the host, -Json on the pipeline: the octo-tools convention')]
    param($Row, [string]$Indent = '     ')
    $colour = switch ($Row.severity) { 'error' { 'Red' } 'warn' { 'DarkYellow' } default { 'DarkGray' } }
    $lock = if ($Row.nonRelaxable) { ' (non-relaxable)' } else { '' }
    # Scalars inline, lists as a count; -Json has the full options.
    $opts = @(foreach ($k in ($Row.options.Keys | Sort-Object)) { $v = $Row.options[$k]; if ($v -is [array]) { "$k=[$($v.Count)]" } else { "$k=$v" } }) -join ', '
    Write-Host ''
    Write-Host "${Indent}rule $($Row.rule)  [$($Row.severity)]$lock" -ForegroundColor $colour -NoNewline
    if ($opts) { Write-Host "  $opts" -ForegroundColor DarkGray } else { Write-Host '' }
    if ($Row.why) { Write-Host "$Indent  why: $($Row.why)" }
    if ($Row.fix) { Write-Host "$Indent  fix: $($Row.fix)" }
}

Export-ModuleMember -Function @('Test-OctoAgentDocs')
