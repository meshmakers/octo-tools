#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.0' }
# Behaviour of Test-OctoAgentDocs, grouped by feature. Fixtures are built under TestDrive
# by the helpers and removed in AfterAll.
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSAvoidGlobalVars', '', Justification = '$Global:ROOTPATH is the profile contract under test')]
param()

BeforeAll { . (Join-Path $PSScriptRoot 'AgentDocs.TestHelpers.ps1') }
AfterAll { Remove-Fixture }

Describe 'clean repository' {
    It 'is clean once the routing table is generated, and -Fix is idempotent' {
        $r = New-Fixture
        $res = Get-Result $r
        $res.data.findings.Count | Should -Be 0
        $res.data.summary.success | Should -BeTrue
        @($res.data.routes).Count | Should -Be 1
        (Get-Result $r @{ Fix = $true }).data.filesWritten.Count | Should -Be 0
    }
    It 'writes the routing table from the frontmatter, in ordinal order, with backticked globs' {
        $r = New-Fixture -NoFix
        Write-File (Join-Path $r 'docs/Zeta.md') "---`ndescription: Z.`napplies_to: z/**`n---`n"
        Write-File (Join-Path $r 'docs/alpha.md') "---`ndescription: A.`napplies_to: a/**/*.{cs,csproj}, tests/**`n---`n"
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        $text = Get-Content -LiteralPath (Join-Path $r 'AGENTS.md') -Raw
        $text | Should -Match ([regex]::Escape("| When you change | Read first |`n|---|---|`n| ``z/**`` | ``docs/Zeta.md`` |`n| ``a/**/*.{cs,csproj}``, ``tests/**`` | ``docs/alpha.md`` |`n| ``src/**`` | ``docs/one.md`` |"))
    }
    It 'returns the JSON envelope with the documented keys' {
        $res = Get-Result (New-Fixture)
        @($res.PSObject.Properties.Name) | Should -Be @('schemaVersion', 'command', 'timestamp', 'data')
        @($res.data.PSObject.Properties.Name) | Should -Be @('repository', 'entryPoint', 'canonical', 'shim', 'mode', 'filesWritten', 'routes', 'findings', 'startHere', 'explanations', 'ruleSet', 'summary')
    }
    It 'resets LASTEXITCODE to 0 on a clean enforce run and on the rule reference' {
        $r = New-Fixture
        $global:LASTEXITCODE = 7
        Test-OctoAgentDocs -Path $r -Mode enforce 6>$null | Out-Null
        $global:LASTEXITCODE | Should -Be 0
        $global:LASTEXITCODE = 7
        Test-OctoAgentDocs -Explain -All 6>$null | Out-Null
        $global:LASTEXITCODE | Should -Be 0
        (Get-Output { Test-OctoAgentDocs -Path $r })[1] | Should -Match '^\s+clean - 1 routed doc$'
    }
}

Describe 'path resolution' {
    It 'resolves a bare repository name under $Global:ROOTPATH' {
        $r = New-Fixture
        $saved = $Global:ROOTPATH
        try {
            $Global:ROOTPATH = Split-Path -Parent $r
            (Get-Result (Split-Path -Leaf $r)).data.repository | Should -Be (Split-Path -Leaf $r)
        }
        finally { $Global:ROOTPATH = $saved }
    }
    It 'rejects <kind>' -ForEach @(
        @{ kind = 'a missing path, naming what it tried'; leaf = 'nowhere'; message = "does not exist (resolved to '*nowhere')" }
        @{ kind = 'a file instead of the repository folder'; leaf = 'AGENTS.md'; message = 'is a file, not a repository folder' }
        @{ kind = 'an empty path'; leaf = $null; message = 'Path is empty' }
    ) {
        $r = New-Fixture
        $target = if ($leaf) { Join-Path $r $leaf } else { '' }
        { Test-OctoAgentDocs -Path $target 6>$null } | Should -Throw -ExpectedMessage "*$message*" -Because 'the message must say what was tried'
    }
    It 'refuses a -ConfigPath that does not exist' {
        $r = New-Fixture
        { Test-OctoAgentDocs -Path $r -ConfigPath (Join-Path $r 'no.json') 6>$null } | Should -Throw '*-ConfigPath*does not exist*'
    }
}

Describe 'configuration cascade' {
    It 'reads .agent-docs.json and merges options per key' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["error",{"max":3}]}}'
        $res = Get-Result $r
        $f = Get-RuleFinding $res 'entry-point-lines'
        $f.Count | Should -Be 1
        $f[0].severity | Should -Be 'error'
        $f[0].message | Should -Match '\(limit 3\)'
        # Other rules keep every built-in option.
        $res.data.ruleSet.'line-length'[1].max | Should -Be 120
    }
    It 'falls back to the built-in value when a repository sets an option to null' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":null}]}}'
        (Get-RuleFinding (Get-Result $r) 'entry-point-lines').Count | Should -Be 0
    }
    It 'accepts the bare-string rule form' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":"off"}}'
        (Get-Result $r).data.ruleSet.'entry-point-lines'[0] | Should -Be 'off'
    }
    It 'warns and carries on for <kind>' -ForEach @(
        @{ kind = 'an unknown rule id'; json = '{"schemaVersion":1,"rules":{"no-such-rule":["warn"]}}'; warning = "Unknown rule 'no-such-rule'" }
        @{ kind = 'an invalid severity'; json = '{"schemaVersion":1,"rules":{"entry-point-lines":["loud",{"max":1}]}}'; warning = "Invalid severity 'loud'" }
        @{ kind = 'an invalid mode'; json = '{"schemaVersion":1,"mode":"strict"}'; warning = "Invalid mode 'strict'" }
        @{ kind = 'a file that is not JSON'; json = 'not json'; warning = 'is not a JSON object' }
        @{ kind = 'valid JSON that is not an object'; json = '[1,2]'; warning = 'is not a JSON object' }
    ) {
        $r = New-Fixture
        Set-Override $r $json
        $text = (Get-Output { Test-OctoAgentDocs -Path $r }) -join "`n"
        $text | Should -Match "WARNING: .*$([regex]::Escape($warning))"
        $text | Should -Match 'Agent docs check:'
    }
    It 'keeps the built-in severity when the repository severity is invalid' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["loud",{"max":1}]}}'
        (Get-Result $r).data.ruleSet.'entry-point-lines'[0] | Should -Be 'warn'
    }
    It 'lets -Mode and -ConfigPath override the repository file' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"mode":"enforce","rules":{"entry-point-lines":["error",{"max":3}]}}'
        $cfg = Join-Path $r 'ci.json'
        Write-File $cfg '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":3}]}}'
        $res = Get-Result $r @{ Mode = 'logOnly'; ConfigPath = $cfg }
        $res.data.mode | Should -Be 'logOnly'
        (Get-RuleFinding $res 'entry-point-lines')[0].severity | Should -Be 'warn'
    }
}

Describe 'non-relaxable floor' {
    It 'ignores a repository opt-out for a floor rule and says so' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"no-invisible-characters":["off"]}}'
        Add-Line $r 'AGENTS.md' "hidden$([char]0x200B)text"
        $out = Get-Output { Test-OctoAgentDocs -Path $r }
        ($out -join "`n") | Should -Match "'no-invisible-characters' is non-relaxable"
        (Get-RuleFinding (Get-Result $r) 'no-invisible-characters').Count | Should -Be 1
    }
    It 'does not let a repository lower the mode, but lets it raise it' {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' '[x](docs/missing.md)'
        Set-Override $r '{"schemaVersion":1,"mode":"enforce"}'
        { Test-OctoAgentDocs -Path $r 6>$null } | Should -Throw '*error-severity finding*'
        $cfg = Join-Path $r 'org.json'
        Write-File $cfg '{"schemaVersion":1,"mode":"enforce"}'
        Set-Override $r '{"schemaVersion":1,"mode":"logOnly"}'
        # The repository file is read before -ConfigPath, so its logOnly cannot undo the trusted enforce.
        { Test-OctoAgentDocs -Path $r -ConfigPath $cfg 6>$null 3>$null } | Should -Throw '*error-severity finding*'
        { Test-OctoAgentDocs -Path $r -ConfigPath $cfg -Mode logOnly 6>$null 3>$null } | Should -Not -Throw
    }
    It 'does not let a repository change the scan surface' {
        $r = New-Fixture
        Write-File (Join-Path $r 'notes/hidden.md') "a$([char]0x200B)b"
        Set-Override $r '{"schemaVersion":1,"scan":{"ignore":["notes"]}}'
        (Get-RuleFinding (Get-Result $r) 'no-invisible-characters').Count | Should -Be 1
    }
}

Describe 'entry point' {
    It 'names the file by exact case: agents.md is not AGENTS.md' {
        $r = New-Fixture -Legacy
        Write-File (Join-Path $r 'agents.md') $script:Entry
        $res = Get-Result $r
        $res.data.entryPoint | Should -Be 'CLAUDE.md'
        $res.data.canonical | Should -Be 'CLAUDE.md'
    }
    It 'reports a repository without any entry point and points at Initialize' {
        $r = New-Fixture -Empty
        $res = Get-Result $r
        (Get-RuleFinding $res 'required-sections')[0].message | Should -Match 'Neither AGENTS.md nor CLAUDE.md'
        $res.data.startHere | Should -Match 'Initialize-OctoAgentDocs'
    }
    It 'reports missing sections <case>' -ForEach @(
        @{ case = 'as one finding naming all of them'; remove = @('## Build & test', '## Rules'); expect = "Missing sections '## Build & test', '## Rules'" }
        @{ case = 'in the singular for one'; remove = @('## Rules'); expect = "Missing section '## Rules'" }
    ) {
        $r = New-Fixture
        $p = Join-Path $r 'AGENTS.md'
        $text = Get-Content -LiteralPath $p -Raw
        foreach ($h in $remove) { $text = $text.Replace($h, "### $($h.TrimStart('# '))") }   # a level-3 heading does not count
        Write-File $p $text
        $f = Get-RuleFinding (Get-Result $r) 'required-sections'
        $f.Count | Should -Be 1
        $f[0].message | Should -BeLike "$expect*"
    }
    It 'does not count a heading inside a fenced block as a section' {
        $r = New-Fixture
        $p = Join-Path $r 'AGENTS.md'
        Write-File $p ((Get-Content -LiteralPath $p -Raw).Replace("## Rules`n", "``````markdown`n## Rules`n```````n"))
        (Get-RuleFinding (Get-Result $r) 'required-sections')[0].message | Should -Match "'## Rules'"
    }
    It 'applies the line and character budgets' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":5}],"entry-point-characters":["error",{"max":100000,"warnAt":50}]}}'
        $res = Get-Result $r
        (Get-RuleFinding $res 'entry-point-lines')[0].message | Should -Match '^\d+ lines \(limit 5\)$'
        $c = Get-RuleFinding $res 'entry-point-characters'
        $c[0].severity | Should -Be 'warn'
        $c[0].message | Should -Match '^\d+ characters \(target 50, limit 100000\)$'
    }
    It 'counts lines as wc -l does: an empty file is zero lines, a trailing newline adds none' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":0}],"required-sections":["off"],"routing-current":["off"]}}'
        Write-File (Join-Path $r 'AGENTS.md') ''
        (Get-RuleFinding (Get-Result $r) 'entry-point-lines').Count | Should -Be 0
        Write-File (Join-Path $r 'AGENTS.md') "one`ntwo`n"
        (Get-RuleFinding (Get-Result $r) 'entry-point-lines')[0].message | Should -Match '^2 lines'
    }
    It 'limits line length with the table allowance, exempts code and unbreakable lines, and caps the list' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"line-length":["warn",{"max":40,"tables":60,"maxReported":2}],"required-sections":["off"]}}'
        Write-File (Join-Path $r 'AGENTS.md') $script:Entry.Replace($script:Opening, 'Opening.')
        Add-Line $r 'AGENTS.md' @(
            ('word ' * 12), ('| ' + ('cell ' * 14) + '|'), ('x' * 80), '```', ('code ' * 20), '```', ('more words ' * 6), ('and more ' * 8)
        )
        $f = Get-RuleFinding (Get-Result $r) 'line-length'
        $f.Count | Should -Be 3
        $f[0].message | Should -Be 'line is 60 characters (limit 40)'
        $f[1].message | Should -Match '^table row is \d+ characters \(limit 60\)$'
        $f[2].message | Should -Match '2 further over-length lines not listed'
    }
}

Describe 'docs and frontmatter' {
    It 'reports <case>' -ForEach @(
        @{ case = 'a missing description'; doc = "---`napplies_to: src/**`n---`n"; rule = 'frontmatter-present'; expect = "No 'description'" }
        @{ case = 'a description over the limit'; doc = "---`ndescription: $('d' * 200)`napplies_to: src/**`n---`n"; rule = 'frontmatter-present'; expect = '^description is 200 characters \(limit 160\)$' }
        @{ case = 'a doc that is both routed and background'; doc = "---`ndescription: D.`napplies_to: src/**`nbackground: true`n---`n"; rule = 'doc-reachable'; expect = 'not both and not neither' }
        @{ case = 'a doc that is neither'; doc = "---`ndescription: D.`n---`n"; rule = 'doc-reachable'; expect = 'not both and not neither' }
        @{ case = 'a body without a closing fence as having no frontmatter'; doc = "---`ndescription: D.`napplies_to: src/**`n# Body"; rule = 'frontmatter-present'; expect = "No 'description'" }
        @{ case = 'a doc over its character budget'; doc = "---`ndescription: D.`napplies_to: src/**`n---`n$('y' * 30000)"; rule = 'doc-size'; expect = '300\d\d characters \(limit 25000\)' }
    ) {
        $r = New-Fixture
        Write-File (Join-Path $r 'docs/two.md') $doc
        $f = @(Get-RuleFinding (Get-Result $r) $rule | Where-Object { $_.file -eq 'docs/two.md' })
        $f.Count | Should -Be 1
        $f[0].message | Should -Match $expect
    }
    It 'reads <shape> in applies_to' -ForEach @(
        @{ shape = 'a quoted value'; value = "'*.cs, tests/**'"; globs = @('*.cs', 'tests/**') }
        @{ shape = 'a flow sequence'; value = '[src/**, "tests/**"]'; globs = @('src/**', 'tests/**') }
        @{ shape = 'a brace expansion without splitting it'; value = 'src/**/*.{cs,csproj}, tests/**'; globs = @('src/**/*.{cs,csproj}', 'tests/**') }
    ) {
        $r = New-Fixture -NoFix
        Write-File (Join-Path $r 'docs/one.md') "---`ndescription: D.`napplies_to: $value`n---`n"
        @((Get-Result $r).data.routes[0].globs) | Should -Be $globs
    }
    It 'flags too many routed docs' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"docs-count":["warn",{"max":1}]}}'
        Write-File (Join-Path $r 'docs/two.md') "---`ndescription: D.`napplies_to: src/**`n---`n"
        (Get-RuleFinding (Get-Result $r) 'docs-count')[0].message | Should -Match '2 routed docs \(limit 1\)'
    }
    It 'does not demand frontmatter from a docs subfolder, but still scans it for integrity' {
        $r = New-Fixture
        Write-File (Join-Path $r 'docs/adr/0001.md') "# ADR a$([char]0x200B)b"
        $res = Get-Result $r
        (Get-RuleFinding $res 'frontmatter-present').Count | Should -Be 0
        (Get-RuleFinding $res 'no-invisible-characters')[0].file | Should -Be 'docs/adr/0001.md:1'
    }
    It 'adds a description column and escapes a pipe when includeDescriptions is on' {
        $r = New-Fixture -NoFix
        Set-Override $r '{"schemaVersion":1,"rules":{"routing-current":["error",{"includeDescriptions":true}]}}'
        Write-File (Join-Path $r 'docs/one.md') "---`ndescription: A | B.`napplies_to: src/**`n---`n"
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        Get-Content -LiteralPath (Join-Path $r 'AGENTS.md') -Raw | Should -Match ([regex]::Escape('| `src/**` | `docs/one.md` | A \| B. |'))
    }
}

Describe 'frontmatter as YAML' {
    BeforeAll {
        function Get-YamlFixture {
            # A fixture whose src/ and tests/ hold files, so every glob below matches one.
            param([string]$Frontmatter, [switch]$Crlf)
            $r = New-Fixture
            Write-File (Join-Path $r 'tests/app.Tests.cs') "class T { }`n"
            Write-File (Join-Path $r 'docs/one.md') "---`n$Frontmatter`n---`n# One`n" -Crlf:$Crlf
            # Regenerate the routing table from this frontmatter without rewriting it.
            $off = Join-Path $r '../yaml-off.json'
            Write-File $off '{"schemaVersion":1,"rules":{"frontmatter-yaml":"off"}}'
            Test-OctoAgentDocs -Path $r -Fix -ConfigPath $off 6>$null 3>$null | Out-Null
            return $r
        }
    }
    It 'routes the canonical form exactly like the form before it: <case>' -ForEach @(
        @{ case = 'one glob'; old = 'applies_to: src/**'; canonical = 'applies_to: "src/**"' }
        @{ case = 'several globs'; old = 'applies_to: src/**, tests/**'; canonical = 'applies_to: ["src/**", "tests/**"]' }
        @{ case = 'a brace alternation'; old = 'applies_to: src/{app,lib}.cs, tests/**'; canonical = 'applies_to: ["src/{app,lib}.cs", "tests/**"]' }
        @{ case = 'a leading **'; old = 'applies_to: **/app.cs'; canonical = 'applies_to: "**/app.cs"' }
    ) {
        $old = Get-Result (Get-YamlFixture "description: D.`n$old")
        $new = Get-Result (Get-YamlFixture "description: D.`n$canonical")
        @($new.data.routes[0].globs) | Should -Be @($old.data.routes[0].globs)
        $new.data.findings.Count | Should -Be 0
        @($old.data.findings | Where-Object { $_.severity -eq 'error' }).Count | Should -Be 0
    }
    It 'opens a quote only at the start of a list item: <case>' -ForEach @(
        @{ case = 'an apostrophe inside the first item'; fm = "applies_to: [it's/**, tests/**]"; globs = @("it's/**", 'tests/**') }
        @{ case = 'a double quote inside the first item'; fm = 'applies_to: [src/a"b/**, tests/**]'; globs = @('src/a"b/**', 'tests/**') }
        @{ case = 'an apostrophe after a quoted item'; fm = "applies_to: [""src/**"", it's/**]"; globs = @('src/**', "it's/**") }
        @{ case = 'quoted items after blanks, as before'; fm = "applies_to: [ ""src/**"",  'tests/**' ]"; globs = @('src/**', 'tests/**') }
        @{ case = 'a doubled apostrophe and a comma in a single-quoted item'; fm = "applies_to: ['it''s,docs/**', tests/**]"; globs = @("it's,docs/**", 'tests/**') }
    ) {
        @((Get-Result (Get-YamlFixture "description: D.`n$fm")).data.routes[0].globs) | Should -Be $globs
    }
    It '-Fix output parses with a standard YAML parser and routes the same: <case>' -Skip:(-not (Get-Module -ListAvailable -Name 'powershell-yaml')) -ForEach @(
        @{ case = 'plain globs and a description with a colon'; fm = "description: Build: how it works.`napplies_to: **/app.cs, tests/**" }
        @{ case = 'an apostrophe in a list item and a boolean word'; fm = "description: yes`napplies_to: [it's/**, tests/**]" }
        @{ case = 'quotes in the description and a brace alternation'; fm = "description: Say ""hi"": now.`napplies_to: src/{app,lib}.cs, tests/**" }
        @{ case = 'keys without a blank after the colon'; fm = "description:D.`napplies_to:src/**" }
        @{ case = 'a doubled apostrophe in a single-quoted list item'; fm = "description: D.`napplies_to: ['it''s,docs/**', tests/**]" }
        @{ case = 'a value with a continuation line after a blank line'; fm = "description: D.`napplies_to: ""src/**""`nowner: yes`n`n  more" }
    ) {
        Import-Module powershell-yaml -ErrorAction Stop
        $r = Get-YamlFixture $fm
        $before = (Get-Result $r).data.routes[0]
        $after = (Get-Result $r @{ Fix = $true }).data.routes[0]
        @($after.globs) | Should -Be @($before.globs)
        $after.description | Should -BeExactly $before.description
        $text = [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md'))
        $yaml = ConvertFrom-Yaml ($text -replace '(?s)^---\n(.*?)\n---\n.*$', '$1')
        @($yaml['applies_to']) | Should -Be @($after.globs)
        $yaml['description'] | Should -BeExactly $after.description
    }
    It 'reads a single-quoted glob and a quoted list item with a comma in it' {
        $res = Get-Result (Get-YamlFixture "description: D.`napplies_to: ['src/**', ""src/{app,x}.cs""]")
        @($res.data.routes[0].globs) | Should -Be @('src/**', 'src/{app,x}.cs')
        $res.data.findings.Count | Should -Be 0
    }
    It 'warns about <case>' -ForEach @(
        @{ case = 'an unquoted glob that starts with *'; fm = 'applies_to: **/app.cs'; line = 3; expect = "starts with '\*', which YAML reads as an alias \(run with -Fix\)$" }
        @{ case = 'an unquoted glob that starts with {'; fm = 'applies_to: {src,tests}/**'; line = 3; expect = "starts with '\{', which YAML reads as a flow mapping" }
        @{ case = 'several globs in one plain string'; fm = 'applies_to: src/**, tests/**'; line = 3; expect = 'holds 2 globs in one string: a YAML parser reads one string, the checker 2 globs' }
        @{ case = 'several globs in one quoted string'; fm = "applies_to: 'src/**, tests/**'"; line = 3; expect = 'holds 2 globs in one string' }
        @{ case = 'an unquoted list item with a brace alternation'; fm = 'applies_to: [src/{app,x}.cs]'; line = 3; expect = 'list item src/\{app,x\}\.cs contains \{ \} \[ \] or ,' }
        @{ case = "an unquoted ': ' in the description"; fm = "description: Build: how it works.`napplies_to: ""src/**"""; line = 2; expect = "^description: contains ': ', which YAML reads as a nested mapping \(run with -Fix\)$" }
        @{ case = 'an unclosed quote, without offering -Fix'; fm = "description: D.`napplies_to: ""src/**"; line = 3; expect = 'is not one closed quoted string: a YAML parser rejects it or reads only the quoted part$' }
        @{ case = 'a key without a blank after the colon'; fm = "description:D.`napplies_to: ""src/**"""; line = 2; expect = "^description: no blank after ':', so a YAML parser reads the whole line as one string \(run with -Fix\)$" }
        @{ case = 'a backslash escape the checker does not expand'; fm = "description: ""Tab\there.""`napplies_to: ""src/**"""; line = 2; expect = 'uses a backslash escape other than' }
        @{ case = 'a description YAML reads as a boolean'; fm = "description: yes`napplies_to: ""src/**"""; line = 2; expect = '^description: is a null, boolean or number to a YAML parser, not text \(run with -Fix\)$' }
    ) {
        $f = @(Get-RuleFinding (Get-Result (Get-YamlFixture $(if ($fm -match '^description') { $fm } else { "description: D.`n$fm" }))) 'frontmatter-yaml')
        $f.Count | Should -Be 1
        $f[0].severity | Should -Be 'warn'
        $f[0].file | Should -Be "docs/one.md:$line"
        $f[0].message | Should -Match $expect
    }
    It 'warns about a value spread over two lines and a repeated key' {
        $f = @(Get-RuleFinding (Get-Result (Get-YamlFixture "description: D.`n  more text`napplies_to: ""src/**""`napplies_to: ""tests/**""")) 'frontmatter-yaml')
        @($f.file) | Should -Be @('docs/one.md:5', 'docs/one.md:3')
        $f[0].message | Should -Match "^'applies_to' appears twice"
        $f[1].message | Should -Match "^Not a one-line 'key: value' entry"
    }
    It 'does not take background: true for a misread boolean' {
        (Get-RuleFinding (Get-Result (Get-YamlFixture "description: D.`nbackground: true")) 'frontmatter-yaml').Count | Should -Be 0
    }
    It 'reads a description written as a list as before, joined with commas' {
        $r = Get-YamlFixture "description: [A, B]`napplies_to: ""src/**"""
        (Get-Result $r).data.routes[0].description | Should -BeExactly 'A, B'
    }
    It '-Fix writes a key without a blank after the colon with the blank' {
        $r = Get-YamlFixture "description:D.`napplies_to:src/**"
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -BeExactly "---`ndescription: D.`napplies_to: ""src/**""`n---`n# One`n"
    }
    It '-Fix reports a linked doc instead of writing through the link, and still writes the rest' {
        $r = Get-YamlFixture "description: D.`napplies_to: ""src/**"""
        $target = Join-Path (New-TempDir) 'linked.md'
        Write-File $target "---`ndescription: L.`napplies_to: **/app.cs`n---`n# L`n"
        # Windows without the symlink privilege: a hard link is a link to the checker as well.
        $link = New-Item -ItemType SymbolicLink -Path (Join-Path $r 'docs/two.md') -Target $target -ErrorAction SilentlyContinue
        if (-not $link) { New-Item -ItemType HardLink -Path (Join-Path $r 'docs/two.md') -Target $target | Out-Null }
        $res = Get-Result $r @{ Fix = $true }
        (Get-RuleFinding $res 'frontmatter-yaml')[0].message | Should -Match '\(a link: -Fix leaves it alone\)$'
        [System.IO.File]::ReadAllText($target) | Should -Match 'applies_to: \*\*/app\.cs'
        @($res.data.filesWritten) | Should -Contain 'AGENTS.md'
    }
    It 'stays a warning in mode enforce, so the old form does not fail a pipeline before the sweep' {
        $r = Get-YamlFixture "description: D.`napplies_to: **/app.cs"
        { Test-OctoAgentDocs -Path $r -Mode enforce 6>$null } | Should -Not -Throw
    }
    It '-Fix writes the canonical form, keeps everything else, and a second run writes nothing' {
        $r = Get-YamlFixture "description: Build: how it works.`napplies_to: **/app.cs, tests/**`n# a comment`nowner: team"
        $p = Join-Path $r 'docs/one.md'
        $res = Get-Result $r @{ Fix = $true }
        @($res.data.filesWritten) | Should -Contain 'one.md'
        [System.IO.File]::ReadAllText($p) | Should -BeExactly "---`ndescription: ""Build: how it works.""`napplies_to: [""**/app.cs"", ""tests/**""]`n# a comment`nowner: team`n---`n# One`n"
        @($res.data.routes[0].globs) | Should -Be @('**/app.cs', 'tests/**')
        $res.data.routes[0].description | Should -BeExactly 'Build: how it works.'
        $res.data.findings.Count | Should -Be 0
        @((Get-Result $r @{ Fix = $true }).data.filesWritten) | Should -Not -Contain 'one.md'
    }
    It '-Fix keeps CRLF line endings and escapes quotes and backslashes' {
        $r = Get-YamlFixture "description: Say ""hi"": now.`napplies_to: src/**" -Crlf
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -BeExactly "---`r`ndescription: ""Say \""hi\"": now.""`r`napplies_to: ""src/**""`r`n---`r`n# One`r`n"
        (Get-Result $r).data.routes[0].description | Should -BeExactly 'Say "hi": now.'
    }
    It '-Fix -WhatIf names the rewrite and writes nothing' {
        $r = Get-YamlFixture "description: D.`napplies_to: **/app.cs"
        $p = Join-Path $r 'docs/one.md'
        $before = [System.IO.File]::ReadAllText($p)
        $f = @(Get-RuleFinding (Get-Result $r @{ Fix = $true; WhatIf = $true }) 'frontmatter-yaml')
        $f[0].message | Should -Match '^1 frontmatter value\(s\) would be written in the canonical form \(run without -WhatIf\)$'
        [System.IO.File]::ReadAllText($p) | Should -BeExactly $before
    }
    It '-Fix leaves an unclosed quote and a value spread over two lines to the author' {
        $text = "description: D.`n  more text`napplies_to: ""src/**"
        $r = Get-YamlFixture $text
        $res = Get-Result $r @{ Fix = $true }
        @($res.data.filesWritten) | Should -Not -Contain 'one.md'
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -BeExactly "---`n$text`n---`n# One`n"
        (Get-RuleFinding $res 'frontmatter-yaml').Count | Should -Be 2
    }
    It '-Fix leaves a block scalar and a value with continuation lines alone: <case>' -ForEach @(
        @{ case = 'a folded block scalar'; text = "description: >-`n  Long text.`napplies_to: ""src/**""" }
        @{ case = 'a literal block scalar without continuation'; text = "description: |`napplies_to: ""src/**""" }
        @{ case = 'an anchor with a continuation line'; text = "description: &d Text`n  more.`napplies_to: ""src/**""" }
        @{ case = 'a continuation line after a blank line'; text = "description: Build: how it works.`n`n  more text`napplies_to: ""src/**""" }
        @{ case = 'a continuation line after a blank and a comment line'; text = "description: Build: how it works.`n`n# note`n  more text`napplies_to: ""src/**""" }
    ) {
        $r = Get-YamlFixture $text
        $res = Get-Result $r @{ Fix = $true }
        @($res.data.filesWritten) | Should -Not -Contain 'one.md'
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -BeExactly "---`n$text`n---`n# One`n"
        (Get-RuleFinding $res 'frontmatter-yaml' | Where-Object { $_.file -eq 'docs/one.md:2' }).message | Should -Not -Match 'run with -Fix'
    }
    It 'reports both problems of a key without a blank and an unclosed quote, and -Fix leaves the line alone' {
        $text = "description:""abc`napplies_to: ""src/**"""
        $r = Get-YamlFixture $text
        $res = Get-Result $r @{ Fix = $true }
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -BeExactly "---`n$text`n---`n# One`n"
        $f = @(Get-RuleFinding $res 'frontmatter-yaml')
        $f.Count | Should -Be 1
        $f[0].message | Should -BeExactly "description: no blank after ':', so a YAML parser reads the whole line as one string; is not one closed quoted string: a YAML parser rejects it or reads only the quoted part"
    }
    It 'flags an unquoted list item YAML reads as a boolean or number, and -Fix quotes it' {
        $r = Get-YamlFixture "description: D.`napplies_to: [src/**, 2024]"
        (Get-RuleFinding (Get-Result $r) 'frontmatter-yaml')[0].message | Should -Match '^applies_to: list item 2024 is a null, boolean or number to a YAML parser, not text \(run with -Fix\)$'
        Test-OctoAgentDocs -Path $r -Fix 6>$null 3>$null | Out-Null
        [System.IO.File]::ReadAllText((Join-Path $r 'docs/one.md')) | Should -Match 'applies_to: \["src/\*\*", "2024"\]'
    }
    It 'is silent and -Fix writes nothing when the rule is off' {
        $r = Get-YamlFixture "description: D.`napplies_to: **/app.cs"
        Set-Override $r '{"schemaVersion":1,"rules":{"frontmatter-yaml":"off"}}'
        $res = Get-Result $r @{ Fix = $true }
        (Get-RuleFinding $res 'frontmatter-yaml').Count | Should -Be 0
        @($res.data.filesWritten) | Should -Not -Contain 'one.md'
    }
    It 'explains the rule like every other rule' {
        $out = Get-Output { Test-OctoAgentDocs -Explain frontmatter-yaml }
        ($out | Where-Object { $_ -match '^\s+rule frontmatter-yaml\s+\[warn\]' }).Count | Should -Be 1
        ($out | Where-Object { $_ -match '^\s+why: Editors, doc generators and other agents' }).Count | Should -Be 1
        ($out | Where-Object { $_ -match '^\s+fix: Run Test-OctoAgentDocs -Fix' }).Count | Should -Be 1
        $r = Get-YamlFixture "description: D.`napplies_to: **/app.cs"
        @((Get-Result $r @{ Explain = $true }).data.explanations.rule) | Should -Be @('frontmatter-yaml')
    }
}

Describe 'routing table and -Fix' {
    It 'reports a stale table, and -Fix -WhatIf names the rewrite without writing' {
        $r = New-Fixture -NoFix
        (Get-RuleFinding (Get-Result $r) 'routing-current')[0].message | Should -Match 'out of date \(run with -Fix\)'
        $before = Get-Content -LiteralPath (Join-Path $r 'AGENTS.md') -Raw
        $res = Get-Result $r @{ Fix = $true; WhatIf = $true }
        (Get-RuleFinding $res 'routing-current')[0].message | Should -Match 'would be rewritten'
        $res.data.filesWritten.Count | Should -Be 0
        Get-Content -LiteralPath (Join-Path $r 'AGENTS.md') -Raw | Should -Be $before
    }
    It 'reports missing markers instead of guessing where the table goes' {
        $r = New-Fixture -NoFix
        Write-File (Join-Path $r 'AGENTS.md') ($script:Entry -replace '<!--.*-->\n', '')
        (Get-RuleFinding (Get-Result $r) 'routing-current')[0].message | Should -Match '^Routing markers <!-- >>> generated: routing --> and <!-- <<< end generated: routing --> are missing'
    }
    It 'ignores a marker pair quoted in a fenced example' {
        $r = New-Fixture -NoFix
        $p = Join-Path $r 'AGENTS.md'
        Write-File $p ((Get-Content -LiteralPath $p -Raw).Replace("## What this repo is`n", "## What this repo is`n`n``````markdown`n<!-- >>> generated: routing -->`n<!-- <<< end generated: routing -->`n```````n"))
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        $text = Get-Content -LiteralPath $p -Raw
        $text | Should -Match "``````markdown`n<!-- >>> generated: routing -->`n<!-- <<< end generated: routing -->`n``````"
        (Get-Result $r).data.findings.Count | Should -Be 0
    }
    It 'keeps CRLF line endings when it rewrites a CRLF entry point, and accepts a CRLF shim' {
        $r = New-Fixture -NoFix -Crlf
        Test-OctoAgentDocs -Path $r -Fix 6>$null | Out-Null
        $raw = [System.IO.File]::ReadAllText((Join-Path $r 'AGENTS.md'))
        $raw | Should -Not -Match "(?<!`r)`n"
        $raw | Should -Match "\| ``src/\*\*`` \| ``docs/one.md`` \|`r`n"
        (Get-Result $r).data.findings.Count | Should -Be 0
    }
    It 'does not report a stale row of the generated table as a broken reference' {
        $r = New-Fixture
        Rename-Item -LiteralPath (Join-Path $r 'docs/one.md') -NewName 'two.md'
        (Get-RuleFinding (Get-Result $r) 'reference-resolves').Count | Should -Be 0
        { Test-OctoAgentDocs -Path $r -Fix -Mode enforce 6>$null } | Should -Not -Throw
        (Get-Result $r).data.findings.Count | Should -Be 0
    }
    It 'measures the budgets of the file -Fix leaves behind, so the next run agrees' {
        $r = New-Fixture -NoFix
        Set-Override $r '{"schemaVersion":1,"mode":"enforce","rules":{"entry-point-characters":["error",{"max":220,"warnAt":0}]}}'
        { Test-OctoAgentDocs -Path $r -Fix 6>$null } | Should -Throw '*error-severity*'
        (Get-RuleFinding (Get-Result $r @{ Mode = 'logOnly' }) 'entry-point-characters').Count | Should -Be 1
    }
    It 'reports a table that differs only in case as stale' {
        $r = New-Fixture
        $p = Join-Path $r 'AGENTS.md'
        Write-File $p ((Get-Content -LiteralPath $p -Raw).Replace('`docs/one.md`', '`docs/One.md`'))
        (Get-RuleFinding (Get-Result $r) 'routing-current').Count | Should -Be 1
    }
}

Describe 'CLAUDE.md shim' {
    It 'has the verdict <verdict> in JSON when CLAUDE.md is <case>' -ForEach @(
        @{ case = 'the shim'; verdict = 'ok'; setup = { } }
        @{ case = 'absent'; verdict = 'absent'; setup = { Remove-Item -LiteralPath (Join-Path $r 'CLAUDE.md') } }
        @{ case = 'something else'; verdict = 'differs'; setup = { Write-File (Join-Path $r 'CLAUDE.md') '# real' } }
        @{ case = 'an import that differs in case'; verdict = 'differs'; setup = { Write-File (Join-Path $r 'CLAUDE.md') ($script:Shim -replace '@AGENTS.md', '@agents.md') } }
    ) {
        $r = New-Fixture
        & $setup
        Set-Override $r '{"schemaVersion":1,"rules":{"shim-valid":["off"]}}'   # the verdict does not depend on the rule
        (Get-Result $r).data.shim | Should -Be $verdict
    }
    It 'is n/a while CLAUDE.md is the entry point' { (Get-Result (New-Fixture -Legacy)).data.shim | Should -Be 'n/a' }
    It 'writes the shim when CLAUDE.md is <case>' -ForEach @(
        @{ case = 'absent'; text = $null; message = 'shim is absent \(run with -Fix\)' }
        @{ case = 'only a comment and an import'; text = "<!-- note -->`n@docs/other.md`n"; message = 'must contain exactly the shim' }
    ) {
        $r = New-Fixture
        $p = Join-Path $r 'CLAUDE.md'
        if ($null -eq $text) { Remove-Item -LiteralPath $p } else { Write-File $p $text }
        (Get-RuleFinding (Get-Result $r) 'shim-valid')[0].message | Should -Match $message
        (Get-Result $r @{ Fix = $true }).data.filesWritten | Should -Contain 'CLAUDE.md'
        Get-Content -LiteralPath $p -Raw | Should -Be $script:Shim
    }
    It 'refuses to replace real content without -Force, and reports the same finding with and without -Fix' {
        $r = New-Fixture
        $p = Join-Path $r 'CLAUDE.md'
        Write-File $p "# Real`n"
        $plain = (Get-RuleFinding (Get-Result $r) 'shim-valid')[0].message
        $fix = (Get-RuleFinding (Get-Result $r @{ Fix = $true }) 'shim-valid')[0].message
        $plain | Should -Be 'Has real content while AGENTS.md is canonical'
        $fix | Should -Be $plain
        Get-Content -LiteralPath $p -Raw | Should -Be "# Real`n"
        Test-OctoAgentDocs -Path $r -Fix -Force 6>$null | Out-Null
        Get-Content -LiteralPath $p -Raw | Should -Be $script:Shim
    }
    It 'never writes over a claude.md whose name differs only in case' {
        $r = New-Fixture
        Remove-Item -LiteralPath (Join-Path $r 'CLAUDE.md')
        Write-File (Join-Path $r 'claude.md') "# Real`n"
        $f = Get-RuleFinding (Get-Result $r @{ Fix = $true }) 'shim-valid'
        $f[0].file | Should -Be 'claude.md'
        $f[0].message | Should -Be "Named 'claude.md', not CLAUDE.md"
        @(Get-ChildItem -LiteralPath $r -File).Name | Should -Contain 'claude.md'
        Get-Content -LiteralPath (Join-Path $r 'claude.md') -Raw | Should -Be "# Real`n"
    }
    It 'never writes through a link to a file outside the repository' {
        $r = New-Fixture
        $outside = New-TempDir
        Write-File (Join-Path $outside 'CLAUDE.md') "<!-- shared -->`n@../x/AGENTS.md`n"
        Remove-Item -LiteralPath (Join-Path $r 'CLAUDE.md')
        $link = New-Item -ItemType SymbolicLink -Path (Join-Path $r 'CLAUDE.md') -Target (Join-Path $outside 'CLAUDE.md') -ErrorAction SilentlyContinue
        # Windows creates no symbolic link without the privilege (or Developer Mode); a hard link needs none and writes
        # through to the same outside file, so the guard must refuse it the same way.
        if (-not $link) { $link = New-Item -ItemType HardLink -Path (Join-Path $r 'CLAUDE.md') -Target (Join-Path $outside 'CLAUDE.md') }
        { Test-OctoAgentDocs -Path $r -Fix 6>$null } | Should -Throw "*is a link ($($link.LinkType))*left alone*"
        Get-Content -LiteralPath (Join-Path $outside 'CLAUDE.md') -Raw | Should -Be "<!-- shared -->`n@../x/AGENTS.md`n"
    }
}

Describe 'references' {
    It 'reports <case>' -ForEach @(
        @{ case = 'a link to a missing file'; text = '[x](docs/missing.md)'; expect = 'Link target not found: docs/missing.md' }
        @{ case = 'a link to a missing anchor'; text = '[x](docs/one.md#nowhere)'; expect = 'Anchor not found: docs/one.md#nowhere' }
        @{ case = 'a link whose case differs from the file on disk'; text = '[x](docs/One.md)'; expect = 'differs in case from the file on disk: docs/One.md'; caseSensitive = 'Link target not found: docs/One.md' }
        @{ case = 'a backticked path to a missing file'; text = 'See `docs/nope.md`.'; expect = 'Referenced file not found: docs/nope.md' }
        @{ case = 'a backticked path whose case differs'; text = 'See `docs/One.md`.'; expect = 'differs in case from the file on disk: docs/One.md'; caseSensitive = 'Referenced file not found: docs/One.md' }
    ) {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' $text
        # On a case-sensitive file system (Linux) the other case is simply a missing file.
        if ($caseSensitive -and -not (Test-Path -LiteralPath (Join-Path $r 'docs/One.md'))) { $expect = $caseSensitive }
        $f = Get-RuleFinding (Get-Result $r) 'reference-resolves'
        $f.Count | Should -Be 1
        $f[0].message | Should -Match ([regex]::Escape($expect))
    }
    It 'accepts <case>' -ForEach @(
        @{ case = 'a URL'; text = '[x](https://example.invalid/a.md) and <https://example.invalid/b.md>' }
        @{ case = 'a protocol-relative URL'; text = '[x](//example.invalid/a.md)' }
        @{ case = 'a root-relative link'; text = '[x](/docs/one.md)' }
        @{ case = 'a link with a title'; text = '[x](docs/one.md "The doc")' }
        @{ case = 'a percent-encoded path'; text = '[x](docs/my%20file.md)'; file = 'docs/my file.md' }
        @{ case = 'an anchor with an umlaut, in any case'; text = "[x](docs/one.md#Gr$([char]0xFC)$([char]0xDF)E)"; heading = "## Gr$([char]0xFC)$([char]0xDF)e" }
        @{ case = 'the second of two identical headings'; text = '[x](docs/one.md#same-1)'; heading = "## Same`n## Same" }
        @{ case = 'a heading that contains a link'; text = '[x](docs/one.md#see-docs)'; heading = '## See [docs](one.md)' }
        @{ case = 'a link quoted in an inline code span'; text = 'Use `[label](path.md)` syntax.' }
        @{ case = 'a link inside a fenced block'; text = "``````markdown`n[x](docs/nope.md)`n``````" }
        @{ case = 'a backticked phrase without a slash'; text = 'Read `README.md` and `the-guide.md`.' }
        @{ case = 'a backticked pattern or placeholder'; text = 'Add `docs/*.md` or `docs/<topic>.md`.' }
        @{ case = 'a backticked path outside the repository'; text = 'Edit `~/.claude/CLAUDE.md` or `../other/x.md`.' }
        @{ case = 'a sibling repository that is not checked out'; text = 'See `octo-nowhere/docs/x.md`.' }
    ) {
        $r = New-Fixture
        # $_ = this case: a case without 'file' or 'heading' must not read a variable of that name from a caller's scope.
        if ($_.file) { Write-File (Join-Path $r $_.file) '# F' }
        if ($_.heading) { Add-Line $r 'docs/one.md' $_.heading }
        Add-Line $r 'AGENTS.md' $text
        (Get-RuleFinding (Get-Result $r) 'reference-resolves').Count | Should -Be 0
    }
    It 'checks the README under its real name and the docs too' {
        $r = New-Fixture
        Write-File (Join-Path $r 'readme.md') '[x](docs/nope.md)'
        Add-Line $r 'docs/one.md' '[y](#nowhere)'
        $f = Get-RuleFinding (Get-Result $r) 'reference-resolves'
        ($f | Where-Object { $_.file -eq 'readme.md' }).message | Should -Match 'docs/nope.md'
        ($f | Where-Object { $_.file -eq 'docs/one.md' }).message | Should -Match '#nowhere'
    }
}

Describe 'reference-to-shim' {
    It 'warns on a reference to a CLAUDE.md that has become a shim, without failing enforce' {
        $r = New-Fixture
        Write-File (Join-Path $r 'sub/AGENTS.md') '# Sub'
        Write-File (Join-Path $r 'sub/CLAUDE.md') $script:Shim
        Add-Line $r 'docs/one.md' 'See [sub](../sub/CLAUDE.md) and `CLAUDE.md`.'
        $res = Get-Result $r
        $f = Get-RuleFinding $res 'reference-to-shim'
        $f.Count | Should -Be 2
        $f.severity | Should -Be @('warn', 'warn')
        $f[0].message | Should -Match "points at a shim \(use '\.\./sub/AGENTS\.md'\)$"
        { Test-OctoAgentDocs -Path $r -Mode enforce 6>$null } | Should -Not -Throw
    }
    It 'stays quiet while CLAUDE.md is still the real entry point' {
        $r = New-Fixture -Legacy
        Add-Line $r 'docs/one.md' 'See `CLAUDE.md`.'
        (Get-RuleFinding (Get-Result $r) 'reference-to-shim').Count | Should -Be 0
    }
    It 'warns on a sibling repository that has migrated' {
        $root = New-TempDir
        $sibling = Join-Path $root 'octo-sibling'
        Write-File (Join-Path $sibling 'AGENTS.md') '# S'
        Write-File (Join-Path $sibling 'CLAUDE.md') $script:Shim
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' 'See `octo-sibling/CLAUDE.md`.'
        $saved = $Global:ROOTPATH
        try { $Global:ROOTPATH = $root; (Get-RuleFinding (Get-Result $r) 'reference-to-shim')[0].message | Should -Match "'octo-sibling/AGENTS.md'" }
        finally { $Global:ROOTPATH = $saved }
    }
}

Describe 'sibling CLAUDE.md mentions in prose' {
    BeforeAll {
        # A workspace: octo-self under test, octo-done migrated, octo-legacy not yet.
        function Initialize-Workspace {
            $root = New-TempDir
            Write-File (Join-Path $root 'octo-done/AGENTS.md') '# D'
            Write-File (Join-Path $root 'octo-done/CLAUDE.md') $script:Shim
            Write-File (Join-Path $root 'octo-legacy/CLAUDE.md') '# L'
            $self = Join-Path $root 'octo-self'
            Move-Item -LiteralPath (New-Fixture) -Destination $self
            return $self
        }
        function Get-WorkspaceResult {
            param([string]$Self)
            $saved = $Global:ROOTPATH
            try { $Global:ROOTPATH = Split-Path -Parent $Self; return Get-Result $Self }
            finally { $Global:ROOTPATH = $saved }
        }
    }
    It 'reports a migrated sibling written as <case>' -ForEach @(
        @{ case = 'a backticked path'; text = 'See `octo-done/CLAUDE.md`.' }
        @{ case = 'a backticked path and a section'; text = "See ``octo-done/CLAUDE.md`` $([char]0x2192) 'Runtime-State'." }
        @{ case = 'plain prose and a section'; text = "Full rationale in octo-done CLAUDE.md $([char]0xA7) 'Tenant Authorization'." }
        @{ case = 'a backticked name'; text = "It exists (``octo-done`` CLAUDE.md $([char]0x2192) 'Race-safe')." }
        @{ case = 'a backticked file name'; text = 'the checklist (octo-done `CLAUDE.md`, Touch points)' }
        @{ case = 'a path with an anchor'; text = 'See octo-done/CLAUDE.md#rules.' }
    ) {
        $self = Initialize-Workspace
        Add-Line $self 'docs/one.md' $text
        $res = Get-WorkspaceResult $self
        $f = Get-RuleFinding $res 'reference-to-shim'
        $f.Count | Should -Be 1
        $f[0].file | Should -Be 'docs/one.md:8'
        $f[0].severity | Should -Be 'warn'
        $f[0].message | Should -Match "points at a shim \(use 'octo-done/AGENTS\.md'\)$"
        (Get-RuleFinding $res 'reference-resolves').Count | Should -Be 0
    }
    It 'warns on a sibling that has not migrated, also when reference-to-shim is raised to error' {
        $self = Initialize-Workspace
        Set-Override $self '{ "rules": { "reference-to-shim": "error" } }'
        Add-Line $self 'AGENTS.md' "See octo-legacy CLAUDE.md $([char]0xA7) 'Pool member'."
        $f = Get-RuleFinding (Get-WorkspaceResult $self) 'reference-to-shim'
        $f.Count | Should -Be 1
        $f[0].severity | Should -Be 'warn'
        $f[0].message | Should -Match 'octo-legacy has not migrated to AGENTS\.md yet$'
    }
    It 'reports a sibling name that is not a repository in the workspace' {
        $self = Initialize-Workspace
        Add-Line $self 'AGENTS.md' 'LCARS rules: `octo-mesh-refinery-studio/CLAUDE.md`.'
        $f = Get-RuleFinding (Get-WorkspaceResult $self) 'reference-resolves'
        $f.Count | Should -Be 1
        $f[0].severity | Should -Be 'warn'
        $f[0].message | Should -Match "no repository 'octo-mesh-refinery-studio'"
    }
    It 'stays quiet about an unknown sibling outside a workspace, as in a CI checkout' {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' 'See octo-nowhere CLAUDE.md.'
        $saved = $Global:ROOTPATH
        try { $Global:ROOTPATH = New-TempDir; $res = Get-Result $r }
        finally { $Global:ROOTPATH = $saved }
        @($res.data.findings | Where-Object { $_.rule -like 'reference-*' }).Count | Should -Be 0
    }
    It 'ignores <case>' -ForEach @(
        @{ case = "the repository's own shim by name"; text = 'This is `octo-self/CLAUDE.md`, see octo-self CLAUDE.md.' }
        @{ case = 'a name inside a longer word'; text = 'M2-octo-done CLAUDE.md mentions it.' }
        @{ case = 'a nested path'; text = 'See projects/octo-done/CLAUDE.md.' }
        @{ case = 'a name that ends a sentence'; text = 'Built by octo-done. CLAUDE.md files are shims.' }
        @{ case = 'a CLAUDE.md that is not a sibling'; text = 'Update its CLAUDE.md and the CLAUDE.md files.' }
        @{ case = 'a mention inside a fenced block'; text = "``````text`nocto-done CLAUDE.md`n``````" }
    ) {
        $self = Initialize-Workspace
        Add-Line $self 'docs/one.md' $text
        @((Get-WorkspaceResult $self).data.findings | Where-Object { $_.rule -like 'reference-*' }).Count | Should -Be 0
    }
    It 'counts lines in the file, fenced blocks included' {
        $self = Initialize-Workspace
        Add-Line $self 'docs/one.md' @('```', 'x', '```', 'See octo-done CLAUDE.md.')
        (Get-RuleFinding (Get-WorkspaceResult $self) 'reference-to-shim')[0].file | Should -Be 'docs/one.md:11'
    }
}

Describe 'invisible characters' {
    It 'catches <kind>' -ForEach @(
        @{ kind = 'a Unicode Tag character'; text = "a$([char]0xDB40)$([char]0xDC41)b"; expect = 'Unicode Tag character' }
        @{ kind = 'a zero-width space'; text = "a$([char]0x200B)b"; expect = 'invisible character' }
        @{ kind = 'a soft hyphen or word joiner'; text = "a$([char]0x00AD)b$([char]0x2060)c"; expect = '2 invisible character' }
        @{ kind = 'a bidirectional override'; text = "a$([char]0x202E)b"; expect = 'bidirectional override' }
        @{ kind = 'a zero-width joiner in prose'; text = "a$([char]0x200D)b"; expect = 'stray zero-width joiner' }
    ) {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' $text
        $f = Get-RuleFinding (Get-Result $r) 'no-invisible-characters'
        $f.Count | Should -Be 1
        $f[0].message | Should -Match $expect
        $f[0].file | Should -Match '^AGENTS\.md:\d+$'
    }
    It 'does not fire on <kind>' -ForEach @(
        @{ kind = 'ordinary German text'; text = "Gr$([char]0xFC)$([char]0xDF)e aus M$([char]0xFC)nchen $([char]0x2013) sch$([char]0xF6)n!" }
        @{ kind = 'an emoji joined with a zero-width joiner'; text = "## Team $([char]::ConvertFromUtf32(0x1F469))$([char]0x200D)$([char]::ConvertFromUtf32(0x1F4BB))" }
    ) {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' $text
        (Get-RuleFinding (Get-Result $r) 'no-invisible-characters').Count | Should -Be 0
    }
    It 'scans every Markdown file, dotfolders included, except build and vendor output' {
        $r = New-Fixture
        foreach ($f in 'src/AGENTS.md', '.claude/rules.md', 'node_modules/pkg/readme.md', 'src/bin/out.md') { Write-File (Join-Path $r $f) "a$([char]0x200B)b" }
        @((Get-RuleFinding (Get-Result $r) 'no-invisible-characters').file | Sort-Object) | Should -Be @('.claude/rules.md:1', 'src/AGENTS.md:1')
    }
}

Describe 'report, tiers and start here' {
    It 'groups findings by tier, errors first, and leads each line with severity and rule name' {
        $r = New-Fixture -NoFix
        Add-Line $r 'AGENTS.md' @("hidden$([char]0x200B)", ('word ' * 30))
        $out = Get-Output { Test-OctoAgentDocs -Path $r }
        $out[1] | Should -Match '^\s+2 error\(s\), 1 warning\(s\) in 1 file\(s\)$'
        $out[2] | Should -Match '^\s+Start here: a file carries characters a reviewer cannot see'
        $tiers = @($out | Where-Object { $_ -match '^\s+\d\. ' })
        $tiers[0] | Should -Match '^\s+1\. Integrity'
        $tiers[1] | Should -Match '^\s+2\. Entry point'
        $tiers[2] | Should -Match '^\s+4\. Budgets'
        ($out | Where-Object { $_ -match 'no-invisible' }) | Should -Match '^\s+\[error\]\s+no-invisible-characters\s+AGENTS\.md:\d+: '
        ($out | Where-Object { $_ -match 'line-length' }) | Should -Match '^\s+\[warn\]\s+line-length\s+AGENTS\.md:\d+: '
        $out[-2] | Should -Match 'add -Explain for why and how to fix'
    }
    It 'says where to start: <case>' -ForEach @(
        @{ case = 'an unmigrated repository is pointed at Initialize'; fixture = { New-Fixture -Legacy -NoFix }; setup = { Write-File (Join-Path $r 'CLAUDE.md') "# Legacy`n" }; expect = 'has not migrated to AGENTS.md.*Initialize-OctoAgentDocs -Path' }
        @{ case = 'a present brief beats Initialize'; fixture = { New-Fixture -Legacy -NoFix }; setup = { Write-File (Join-Path $r 'CLAUDE.md') "# Legacy`n"; Write-File (Join-Path $r 'AGENTS-MIGRATION.md') '# brief' }; expect = '^the migration brief is still present' }
        @{ case = 'only budgets left'; fixture = { New-Fixture }; setup = { Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":1}]}}' }; expect = '^only budgets are left' }
        @{ case = 'nothing on a clean repository'; fixture = { New-Fixture }; setup = { }; expect = $null }
    ) {
        $r = & $fixture
        & $setup
        $res = Get-Result $r
        if ($null -eq $expect) { $res.data.startHere | Should -BeNullOrEmpty } else { $res.data.startHere | Should -Match $expect }
    }
    It 'names the second cause after the first when both apply' {
        $r = New-Fixture -Legacy -NoFix
        Write-File (Join-Path $r 'CLAUDE.md') "# Legacy a$([char]0x200B)b`n"
        (Get-Result $r).data.startHere | Should -Match 'cannot see.*After that: this repository has not migrated'
    }
    It 'tags every finding with its tier and lists the ruleset in JSON' {
        $r = New-Fixture -NoFix
        $res = Get-Result $r
        (Get-RuleFinding $res 'routing-current')[0].tier | Should -Be 2
        $res.data.ruleSet.'routing-current'[0] | Should -Be 'error'
    }
    It 'quotes a repository path with spaces in the command it prints' {
        $root = New-TempDir
        $r = Join-Path $root 'my repo'
        New-Item -ItemType Directory -Path $r | Out-Null
        (Get-Result $r).data.startHere | Should -Match "Initialize-OctoAgentDocs -Path '.*my repo'"
    }
}

Describe 'explain' {
    It 'explains only the rules that fired, with their options, under their tier' {
        $r = New-Fixture -NoFix
        $out = Get-Output { Test-OctoAgentDocs -Path $r -Explain }
        $rows = @($out | Where-Object { $_ -match '^\s+rule ' })
        $rows.Count | Should -Be 1
        $rows[0] | Should -Match '^\s+rule routing-current  \[error\]  includeDescriptions=False$'
        ($out | Where-Object { $_ -match '^\s+why: ' }).Count | Should -Be 1
        ($out | Where-Object { $_ -match '^\s+fix: Run Test-OctoAgentDocs -Fix' }).Count | Should -Be 1
        $json = Get-Result $r @{ Explain = $true }
        @($json.data.explanations.rule) | Should -Be @('routing-current')
    }
    It 'orders JSON explanations by tier, then rule' {
        $r = New-Fixture -NoFix
        Set-Override $r '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":1}]}}'
        Add-Line $r 'AGENTS.md' "a$([char]0x200B)b"
        @((Get-Result $r @{ Explain = $true }).data.explanations.rule) | Should -Be @('no-invisible-characters', 'routing-current', 'entry-point-lines')
    }
    It 'points a clean repository at the full reference' {
        (Get-Output { Test-OctoAgentDocs -Path (New-Fixture) -Explain })[-2] | Should -Match 'nothing to explain - full rule reference: Test-OctoAgentDocs -Explain -All'
    }
    It 'lists every rule with its effective severity under -All, scanning nothing' {
        $r = New-Fixture -NoFix
        Set-Override $r '{"schemaVersion":1,"rules":{"doc-size":["error"]}}'
        $json = Get-Result $r @{ Explain = $true; All = $true }
        @($json.data.rules).Count | Should -Be (Get-OctoAgentDocsRuleIdList).Count
        ($json.data.rules | Where-Object rule -eq 'doc-size').severity | Should -Be 'error'
        ($json.data.rules | Where-Object rule -eq 'no-invisible-characters').nonRelaxable | Should -BeTrue
        $json.data.PSObject.Properties.Name | Should -Not -Contain 'findings'
        $out = Get-Output { Test-OctoAgentDocs -Path $r -Explain -All }
        $out[0] | Should -Match '^Agent docs rules for .* - effective severity, in the order to fix them'
        ($out | Where-Object { $_ -match '\(non-relaxable\)' }).Count | Should -Be 2
    }
    It 'takes rule ids <how>' -ForEach @(
        @{ how = 'positionally after -Explain'; params = @{ Explain = $true }; positional = 'line-length' }
        @{ how = 'as a list through -Rule'; params = @{ Explain = $true; Rule = @('doc-size', 'line-length') }; positional = $null }
    ) {
        $json = if ($positional) { (Test-OctoAgentDocs -Explain $positional -Json 6>$null) | ConvertFrom-Json } else { (Test-OctoAgentDocs -Json @params 6>$null) | ConvertFrom-Json }
        @($json.data.rules.rule) | Should -Contain 'line-length'
    }
    It 'still treats a real path after -Explain as the path' {
        $r = New-Fixture -NoFix
        (Get-Output { Test-OctoAgentDocs -Explain $r })[0] | Should -Match '^Agent docs check:'
    }
    It 'rejects <what>' -ForEach @(
        @{ what = 'an unknown rule id'; command = { Test-OctoAgentDocs -Explain -Rule no-such-rule 6>$null }; message = '*Unknown rule(s): no-such-rule*' }
        @{ what = 'a word that is neither a path nor a rule'; command = { Test-OctoAgentDocs -Explain no-such-thing 6>$null }; message = '*neither a repository path nor a rule id*' }
    ) {
        $command | Should -Throw $message
    }
    It 'warns about <what>' -ForEach @(
        @{ what = '-Rule or -All without -Explain'; call = { param($r) Test-OctoAgentDocs -Path $r -All }; warning = 'ignored without -Explain' }
        @{ what = '-Fix in reference mode'; call = { param($r) Test-OctoAgentDocs -Path $r -Explain -All -Fix }; warning = '-Fix is ignored with -Explain -All' }
    ) {
        $r = New-Fixture
        (Get-Output { & $call $r }) -join "`n" | Should -Match "WARNING: .*$([regex]::Escape($warning))"
    }
    It 'never throws, even in enforce mode' {
        $r = New-Fixture -NoFix
        { Test-OctoAgentDocs -Path $r -Mode enforce -Explain 6>$null } | Should -Not -Throw
    }
}

Describe 'enforce mode' {
    It 'throws and sets the exit code on an error-severity finding, but not on warnings' {
        $r = New-Fixture -NoFix
        { Test-OctoAgentDocs -Path $r -Mode enforce 6>$null } | Should -Throw '*1 error-severity finding(s)*'
        $global:LASTEXITCODE | Should -Be 1
        $w = New-Fixture
        Set-Override $w '{"schemaVersion":1,"rules":{"entry-point-lines":["warn",{"max":1}]}}'
        { Test-OctoAgentDocs -Path $w -Mode enforce 6>$null } | Should -Not -Throw
    }
    It 'warns while the migration brief is present' {
        $r = New-Fixture
        Write-File (Join-Path $r 'AGENTS-MIGRATION.md') '# brief'
        $f = Get-RuleFinding (Get-Result $r) 'migration-pending'
        $f[0].severity | Should -Be 'warn'
        $f[0].file | Should -Be 'AGENTS-MIGRATION.md'
    }
}

Describe 'no-eager-import' {
    It 'reports <what> with file and line' -ForEach @(
        @{ what = '@AGENTS.md'; text = 'See @AGENTS.md for details.' }
        @{ what = '@docs/x.md'; text = '@docs/x.md' }
        @{ what = '@./a/b.md'; text = 'Read @./a/b.md first' }
        @{ what = '@../up/b.md'; text = 'Read @../up/b.md first' }
        @{ what = '@~/x.md'; text = 'Mine: @~/x.md.' }
        @{ what = '@/abs/x.md'; text = '- @/abs/x.md' }
        @{ what = 'an import without extension behind an explicit path'; text = 'Load @./notes' }
        @{ what = 'an import after a blockquote marker'; text = '> @docs/x.md' }
        @{ what = 'an import with a heading fragment'; text = 'See @docs/x.md#setup' }
        @{ what = 'a source file in a folder'; text = 'Read @src/Foo.cs' }
        @{ what = 'a path with an escaped space'; text = 'See @Design\ Docs/api-conventions.md now' }
        @{ what = 'a bare name with an escaped space'; text = 'See @My\ Notes.md now' }
    ) {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' $text
        $f = Get-RuleFinding (Get-Result $r) 'no-eager-import'
        $f.Count | Should -Be 1
        $f[0].severity | Should -Be 'error'
        $f[0].tier | Should -Be 2
        $f[0].file | Should -Be (Get-LastLine $r 'AGENTS.md')
    }
    It 'reports an import in a routed doc, with the line inside that doc' {
        $r = New-Fixture
        Add-Line $r 'docs/one.md' @('', 'Also @docs/two.md here')
        $f = Get-RuleFinding (Get-Result $r) 'no-eager-import'
        $f.Count | Should -Be 1
        $f[0].file | Should -Be 'docs/one.md:9'
    }
    It 'reports every import on a line' {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' '@a.md and @b.md'
        (Get-RuleFinding (Get-Result $r) 'no-eager-import').Count | Should -Be 2
    }
    It 'does not report <what>' -ForEach @(
        @{ what = 'an e-mail address'; text = 'Mail dev@example.com or me@docs.md' }
        @{ what = 'an npm scope'; text = 'Install @angular/core and @types/node' }
        @{ what = 'a decorator'; text = 'Use @Input() and @Component({ selector: "x" })' }
        @{ what = 'an attribute'; text = '[Fact] with @Override' }
        @{ what = 'a mention'; text = 'Ask @someone, or @john.doe.' }
        @{ what = 'a lone at sign'; text = 'a @ b, @/ and @./' }
        @{ what = 'a scoped package with a dot-less name'; text = 'Import @scope/pkg and @scope/pkg/sub' }
        @{ what = 'an inline code span'; text = 'Write `@AGENTS.md` in the shim' }
        @{ what = 'a double-backtick span'; text = 'Write ``@docs/x.md`` here' }
        @{ what = 'a link target'; text = 'See [x](docs/x.md) and (@docs/x.md)' }
        @{ what = 'an HTML comment'; text = '<!-- @docs/x.md -->' }
        @{ what = 'a fenced block'; text = @('```markdown', '@AGENTS.md', '```') }
        @{ what = 'a tilde fence'; text = @('~~~', '@./a/b.md', '~~~') }
    ) {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' $text
        (Get-RuleFinding (Get-Result $r) 'no-eager-import').Count | Should -Be 0
    }
    It 'reports an import right after a fenced block closes, on the right line' {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' @('```', '@AGENTS.md', '```', '@AGENTS.md')
        $f = Get-RuleFinding (Get-Result $r) 'no-eager-import'
        $f.Count | Should -Be 1
        $f[0].file | Should -Be (Get-LastLine $r 'AGENTS.md')
    }
    It 'keeps line numbers across a multi-line HTML comment, a BOM and CRLF' {
        $r = New-Fixture
        Add-Line $r 'AGENTS.md' @('<!--', '@docs/x.md', '-->', '@docs/y.md')
        $f = Get-RuleFinding (Get-Result $r) 'no-eager-import'
        $f.Count | Should -Be 1
        $f[0].file | Should -Be (Get-LastLine $r 'AGENTS.md')
        $c = New-Fixture -Crlf
        Add-Line $c 'AGENTS.md' '@docs/one.md'
        (Get-RuleFinding (Get-Result $c) 'no-eager-import').Count | Should -Be 1
        $b = New-Fixture
        Write-File (Join-Path $b 'docs/one.md') "$([char]0xFEFF)@docs/two.md`n"
        (Get-RuleFinding (Get-Result $b) 'no-eager-import').file | Should -Be 'docs/one.md:1'
    }
    It 'does not report the valid shim, and the shim is not scanned' {
        $r = New-Fixture
        Get-Content -LiteralPath (Join-Path $r 'CLAUDE.md') -Raw | Should -Match '^<!--.*-->\s+@AGENTS\.md\s*$'
        (Get-RuleFinding (Get-Result $r) 'no-eager-import').Count | Should -Be 0
    }
    It 'checks a CLAUDE.md that is still the entry point like AGENTS.md' {
        $r = New-Fixture -Legacy
        Add-Line $r 'CLAUDE.md' '@docs/one.md'
        $f = Get-RuleFinding (Get-Result $r) 'no-eager-import'
        $f.Count | Should -Be 1
        $f[0].file | Should -Match '^CLAUDE\.md:\d+$'
    }
    It 'is not relaxed by a repository .agent-docs.json, and says so' {
        $r = New-Fixture
        Set-Override $r '{"schemaVersion":1,"rules":{"no-eager-import":["off"]}}'
        Add-Line $r 'AGENTS.md' '@docs/one.md'
        ($(Get-Output { Test-OctoAgentDocs -Path $r }) -join "`n") | Should -Match "'no-eager-import' is non-relaxable"
        (Get-RuleFinding (Get-Result $r) 'no-eager-import').Count | Should -Be 1
    }
    It 'is listed as non-relaxable' {
        ((Test-OctoAgentDocs -Explain no-eager-import -Json 6>$null) | ConvertFrom-Json).data.rules[0].nonRelaxable | Should -BeTrue
    }
    It 'is part of the migration brief' {
        $r = New-Fixture -Empty
        Write-File (Join-Path $r 'CLAUDE.md') "# Old`n"
        Initialize-OctoAgentDocs -Path $r 6>$null 3>$null | Out-Null
        Get-Content -LiteralPath (Join-Path $r 'AGENTS-MIGRATION.md') -Raw | Should -Match '`no-eager-import` \[error\]'
    }
}

Describe 'globs-match' {
    BeforeAll {
        function Write-TestDoc { param([string]$Root, [string]$Applies, [string]$Extra = '') Write-File -Path (Join-Path $Root 'docs/one.md') -Text "---`ndescription: One.`napplies_to: $Applies`n$Extra---`n# One`n" }
    }
    It 'is silent when every glob matches a file' {
        (Get-RuleFinding (Get-Result (New-Fixture)) 'globs-match').Count | Should -Be 0
    }
    It 'reports a glob that matches nothing with doc, glob and line' {
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'moved/**'
        $f = Get-RuleFinding (Get-Result $r) 'globs-match'
        $f.Count | Should -Be 1
        $f[0].file | Should -Be 'docs/one.md:3'
        $f[0].message | Should -Match "'moved/\*\*'"
        $f[0].severity | Should -Be 'error'
        $f[0].tier | Should -Be 3
    }
    It 'reports only the globs that do not match' {
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'src/**, gone/**, {src,lib}/*.cs, old/{a,b}.cs'
        @((Get-RuleFinding (Get-Result $r) 'globs-match').message) | Should -Be @(
            "applies_to glob 'gone/**' matches no file"
            "applies_to glob 'old/{a,b}.cs' matches no file")
    }
    It 'reads <glob> as <expect>' -ForEach @(
        @{ glob = 'src/*.cs'; expect = 'matching src/app.cs'; hit = $true }
        @{ glob = 'src/**/*.cs'; expect = 'matching a file straight under src (zero folders)'; hit = $true }
        @{ glob = '**/deep/*.cs'; expect = 'matching at any depth'; hit = $true }
        @{ glob = './src/**'; expect = 'matching with a leading ./'; hit = $true }
        @{ glob = 'src/'; expect = 'everything below a folder'; hit = $true }
        @{ glob = '*.cs'; expect = 'matching a bare pattern at any depth'; hit = $true }
        @{ glob = 'src/app.c?'; expect = 'matching one character'; hit = $true }
        @{ glob = 'src/*.md'; expect = 'a different extension'; hit = $false }
        @{ glob = 'src/deep/*'; expect = '* not crossing into the next folder'; hit = $false }
        @{ glob = 'SRC/**'; expect = 'case-sensitive'; hit = $false }
    ) {
        $r = New-Fixture
        Write-File (Join-Path $r 'src/deep/x/y.cs') 'x'
        Write-File (Join-Path $r 'lib/deep/z.cs') 'x'
        Write-TestDoc -Root $r -Applies $glob
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be $(if ($hit) { 0 } else { 1 })
    }
    It 'does not count files under scan.ignore folders' {
        $r = New-Fixture
        foreach ($f in 'out/bin/a.cs', 'web/node_modules/pkg/index.js') { Write-File (Join-Path $r $f) 'x' }
        Write-TestDoc -Root $r -Applies 'out/**, web/**, **/*.js'
        @((Get-RuleFinding (Get-Result $r) 'globs-match').message).Count | Should -Be 3
    }
    It 'does not check a background doc, with or without leftover globs' {
        $r = New-Fixture
        Write-File (Join-Path $r 'docs/one.md') "---`ndescription: One.`nbackground: true`n---`n"
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be 0
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'moved/**' -Extra "background: true`n"
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be 0
    }
    It 'asks git in a checkout: ignored files do not count, untracked ones do' {
        if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'git is not on PATH'; return }
        $r = New-Fixture
        Write-File (Join-Path $r '.gitignore') "gen/`n"
        Write-File (Join-Path $r 'gen/out.cs') 'x'
        Write-File (Join-Path $r 'fresh/new.cs') 'x'
        git -C $r init -q 2>$null
        Write-TestDoc -Root $r -Applies 'gen/**, fresh/**'
        $f = Get-RuleFinding (Get-Result $r) 'globs-match'
        $f.Count | Should -Be 1
        $f[0].message | Should -Match "'gen/\*\*'"
    }
    It 'reads quoted globs in a flow list' {
        $r = New-Fixture
        Write-File (Join-Path $r 'tests/t.cs') 'x'
        Write-TestDoc -Root $r -Applies '[src/**, "tests/**", ''src/*.cs'']'
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be 0
    }
    It 'does not count a tracked file that was deleted from the working tree' {
        if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { Set-ItResult -Skipped -Because 'git is not on PATH'; return }
        $r = New-Fixture
        Write-File (Join-Path $r 'old/gone.cs') 'x'
        git -C $r init -q 2>$null
        git -C $r add -A 2>$null
        Remove-Item -LiteralPath (Join-Path $r 'old/gone.cs')
        Write-TestDoc -Root $r -Applies 'old/**'
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be 1
    }
    It 'walks the folder in a checkout when git is not on PATH' {
        $r = New-Fixture
        New-Item -ItemType Directory -Path (Join-Path $r '.git') -Force | Out-Null
        Write-File (Join-Path $r 'src/a.cs') 'x'
        Write-TestDoc -Root $r -Applies 'src/**, moved/**'
        $path = $env:PATH
        try { $env:PATH = '' ; $f = Get-RuleFinding (Get-Result $r) 'globs-match' } finally { $env:PATH = $path }
        $f.Count | Should -Be 1
        $f[0].message | Should -Match "'moved/\*\*'"
    }
    It 'reports an unclosed brace instead of failing the run' {
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'src/{a,b'
        @((Get-RuleFinding (Get-Result $r) 'globs-match').message | Where-Object { $_ -match "unclosed '\{'" }).Count | Should -Be 1
    }
    It 'fails enforce mode on a stale glob' {
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'moved/**'
        { Test-OctoAgentDocs -Path $r -Mode enforce 6>$null 3>$null } | Should -Throw '*error-severity finding*'
    }
    It 'can be switched off by the repository and is explained' {
        $r = New-Fixture
        Write-TestDoc -Root $r -Applies 'moved/**'
        Set-Override $r '{"schemaVersion":1,"rules":{"globs-match":["off"]}}'
        (Get-RuleFinding (Get-Result $r) 'globs-match').Count | Should -Be 0
        $row = ((Test-OctoAgentDocs -Explain globs-match -Json 6>$null) | ConvertFrom-Json).data.rules[0]
        $row.tier | Should -Be 3
        $row.nonRelaxable | Should -BeFalse
    }
}

Describe 'the shipped ruleset' {
    It 'documents every rule the module implements with a tier, a why and a fix' {
        $rules = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../modules/agent-docs.rules.json') -Raw | ConvertFrom-Json -AsHashtable
        $ids = @(Get-OctoAgentDocsRuleIdList | Sort-Object)
        @($rules.rules.Keys | Sort-Object) | Should -Be $ids
        @($rules.ruleDocs.Keys | Sort-Object) | Should -Be $ids
        foreach ($id in $ids) {
            $rules.ruleDocs[$id].tier | Should -BeIn 1, 2, 3, 4
            $rules.ruleDocs[$id].why | Should -Not -BeNullOrEmpty
            $rules.ruleDocs[$id].fix | Should -Not -BeNullOrEmpty
        }
    }
}

Describe 'opening sentence and closed set of headings' {
    BeforeAll {
        function Write-TestEntry { param([string]$Root, [string]$Text) Write-File -Path (Join-Path $Root 'AGENTS.md') -Text $Text }
        function Get-Entry { param([string]$Root) Get-Content -LiteralPath (Join-Path $Root 'AGENTS.md') -Raw }
        function Get-SectionMessage { param([string]$Root) @((Get-RuleFinding (Get-Result $Root) 'required-sections') | ForEach-Object { "$($_.severity): $($_.message)" }) }
    }
    It 'reports an extra level-2 heading as an error' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("## Rules`n", "## Rules`n`n## Repository Overview`n`nText.`n"))
        Get-SectionMessage $r | Should -Be @("error: Section '## Repository Overview' is not a required section")
    }
    It 'reports headings out of order as an error' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("## Before you commit`n`n## Rules`n", "## Rules`n`n## Before you commit`n"))
        $m = @(Get-SectionMessage $r)
        $m.Count | Should -Be 1
        $m[0] | Should -BeLike "error: Sections out of order or repeated: *'## Rules', '## Before you commit' - the order is '## What this repo is', *"
    }
    It 'reports a missing overview heading as an error' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("## What this repo is`n`n", ''))
        Get-SectionMessage $r | Should -Be @("error: Missing section '## What this repo is'")
    }
    It 'allows level-3 and lower headings inside a section' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace('Run the build.', "### Tests`n`nRun them.`n`n#### Fast loop`n`nText."))
        (Get-Result $r).data.findings.Count | Should -Be 0
    }
    It 'reports <case> as an error' -ForEach @(
        @{ case = 'a missing opening sentence'; replace = ''; expect = 'Opening sentence is missing below the title (run with -Fix)' }
        @{ case = 'a changed opening sentence'; replace = 'Design rationale lives in `docs/`; read the matching file before changing the code it covers.'; expect = 'First paragraph below the title is not the opening sentence (run with -Fix)' }
    ) {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("$script:Opening`n`n", $(if ($replace) { "$replace`n`n" } else { '' })))
        Get-SectionMessage $r | Should -Be @("error: $expect")
    }
    It 'accepts the sentence wrapped at any point' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace($script:Opening, $script:Opening.Replace("`n", ' ').Replace('; read', ";`nread")))
        (Get-Result $r).data.findings.Count | Should -Be 0
    }
    It 'reports an entry point that does not start with a title' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("# Entry`n`n", ''))
        Get-SectionMessage $r | Should -Be @("error: Does not start with a '# ' title")
    }
    It 'with -Fix <case>, and a second run is clean and writes nothing' -ForEach @(
        @{ case = 'inserts a missing sentence below the title'; replace = '' }
        @{ case = 'replaces a different first paragraph'; replace = "Design rationale lives in docs/.`nSecond line.`n`n" }
    ) {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("$script:Opening`n`n", $replace))
        (Get-Result $r @{ Fix = $true }).data.filesWritten | Should -Be @('AGENTS.md')
        Get-Entry $r | Should -Be $script:Entry.Replace("<!-- <<< end", "| When you change | Read first |`n|---|---|`n| ``src/**`` | ``docs/one.md`` |`n<!-- <<< end")
        $again = Get-Result $r @{ Fix = $true }
        $again.data.findings.Count | Should -Be 0
        $again.data.filesWritten.Count | Should -Be 0
    }
    It 'with -Fix replaces the whole paragraph and stops at a heading that follows without a blank line' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace("$script:Opening`n`n", "Old opening, see`n#123 for why.`n  ## What this repo is`n").Replace("## What this repo is`n`n## Read", "## Read"))
        Test-OctoAgentDocs -Path $r -Fix 6>$null 3>$null | Out-Null
        (Get-Entry $r).StartsWith("# Entry`n`n$script:Opening`n`n  ## What this repo is`n## Read") | Should -BeTrue
    }
    It 'compares headings with exact case' {
        $r = New-Fixture
        Write-TestEntry -Root $r -Text ((Get-Entry $r).Replace('## Build & test', '## Build & Test'))
        $m = @(Get-SectionMessage $r)
        $m | Should -Contain "error: Missing section '## Build & test'"
        $m | Should -Contain "error: Section '## Build & Test' is not a required section"
    }
    It 'with -Fix -WhatIf names the write and changes nothing' {
        $r = New-Fixture
        $broken = (Get-Entry $r).Replace("$script:Opening`n`n", '')
        Write-TestEntry -Root $r -Text $broken
        $res = Get-Result $r @{ Fix = $true; WhatIf = $true }
        (Get-RuleFinding $res 'required-sections')[0].message | Should -Match 'would be written \(run without -WhatIf\)'
        Get-Entry $r | Should -Be $broken
    }
    It 'with -Fix keeps CRLF line endings and leaves the headings alone' {
        $r = New-Fixture
        $text = (Get-Entry $r).Replace("$script:Opening`n`n", '').Replace("## Rules`n", "## Rules`n`n## Extra`n")
        Write-TestEntry -Root $r -Text $text.Replace("`n", "`r`n")
        Test-OctoAgentDocs -Path $r -Fix 6>$null 3>$null | Out-Null
        $after = [System.IO.File]::ReadAllText((Join-Path $r 'AGENTS.md'))
        $after | Should -Be ("# Entry`n`n$script:Opening`n`n" + $text.Substring("# Entry`n`n".Length)).Replace("`n", "`r`n")
        Get-SectionMessage $r | Should -Be @("error: Section '## Extra' is not a required section")
    }
    It 'checks a CLAUDE.md entry point only for missing sections, and never writes into it' {
        $r = New-Fixture -Legacy
        $p = Join-Path $r 'CLAUDE.md'
        $text = (Get-Content -LiteralPath $p -Raw).Replace("$script:Opening`n`n", '').Replace("## Rules`n", "## Rules`n`n## Extra`n")
        Write-File $p $text
        (Get-Result $r @{ Fix = $true }).data.filesWritten.Count | Should -Be 0
        (Get-RuleFinding (Get-Result $r) 'required-sections').Count | Should -Be 0
        Get-Content -LiteralPath $p -Raw | Should -Be $text
    }
}
