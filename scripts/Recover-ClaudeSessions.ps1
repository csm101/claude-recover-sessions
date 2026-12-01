<#
.SYNOPSIS
    Reopens the Claude Code sessions you actually worked on recently, one terminal tab each.

.DESCRIPTION
    After a crash, a power cut or an unplanned reboot, the conversations are still on disk
    under ~/.claude/projects — but getting them back means running `claude --resume` once per
    project, picking each session out of a list by hand.

    This script does it in bulk: it scans the transcripts, keeps the sessions that contain a
    real human message inside the requested time window, resolves the working directory each
    one belongs to, and opens them all as tabs of a single Windows Terminal window.

    Selection is based on message timestamps, not on file modification time. A plain
    `claude --resume` rewrites the transcript without you typing anything, so an mtime-based
    filter happily "recovers" sessions you never actually worked in.

    A session whose last human turn is the /done command (commands/done.md, installed by
    install.ps1) counts as concluded: the picker shows it unticked and marked "closed", and -All
    leaves it out. Typing a new prompt in it afterwards makes it recoverable again.

    A session Claude Code still runs in the background survives the terminals being closed, and
    `claude --resume` does not bring it back. The script asks Claude Code for its running sessions
    (`claude agents --json`) and reattaches those with `claude attach`, marked "background" in
    the list. Moving a session into the background forks it under a new id; the transcript the fork
    left behind still holds the earlier prompts, and is not offered: reopening it would bring back
    the conversation as it was before the fork.

.PARAMETER Days
    How far back to look, in calendar days. 1 means "since yesterday at midnight", so it covers
    both yesterday and today — the usual shape of an overnight crash. 0 limits the search to
    today. Called with nothing at all, the script prints its usage and opens nothing.

.PARAMETER ClaudeArgs
    Anything left on the command line is forwarded verbatim to every `claude` invocation, so
    the recovered sessions can be started with the flags you would have typed yourself:
    --dangerously-skip-permissions, --model, and so on.

.PARAMETER WindowName
    Target Windows Terminal window. '0' (default) reuses the current one, matching what
    Windows Terminal does when it is configured to reuse an existing window. Any other string
    names a dedicated window, which keeps recovered sessions grouped together.

.PARAMETER Exclude
    Session ids, full or partial, to leave alone. The current session excludes itself.

.PARAMETER Include
    Session ids, full or partial, comma-separated. Given, only these are reopened. This is the
    non-interactive half of picking: list with -DryRun, then reopen the ones you want. Separate
    the ids with commas rather than spaces, or the second one is taken for a forwarded argument.

.PARAMETER SampleLines
    How many lines of a session's opening prompt to show before cutting it off. Default 10. The
    first line of a prompt is often just a preamble, so one line is rarely enough to recognise
    what the session was about.

.PARAMETER Grouping
    How the reopened sessions are spread over windows. 'single' (default) puts every tab in one
    window, 'workdir' gives each working directory a window of its own so related conversations
    stay together, 'session' gives every session its own window.

    Whatever is confirmed on the arrangement screen is remembered in
    recover-sessions-options.json, next to the transcripts, and becomes the starting point of the
    next run in place of the default. Given here, the value wins for this run only, unless it is
    confirmed on that screen.

.PARAMETER Order
    Launch order within a window. 'oldest' (default) opens oldest first, which leaves the most
    recent session as the active tab. 'newest' reverses it. Remembered like -Grouping.

.PARAMETER NoPrompt
    Skip the confirmation screen that would otherwise let you change grouping and order before
    anything opens.

.PARAMETER All
    Reopen everything found, skipping the list you would otherwise choose from. Naming sessions
    with -Include has the same effect: the choice is already made.

.PARAMETER Pick
    Accepted and ignored. Choosing from the list is the default; this exists so the old spelling
    is not mistaken for an argument meant for claude.

.PARAMETER DryRun
    List what would be reopened and stop.

.EXAMPLE
    ./Recover-ClaudeSessions.ps1
    Reopen everything worked on since yesterday midnight.

.EXAMPLE
    ./Recover-ClaudeSessions.ps1 -Days 3 -DryRun
    Show, without opening anything, the sessions worked on in the last three days.

.EXAMPLE
    ./Recover-ClaudeSessions.ps1 3 --dangerously-skip-permissions
    Reopen the last three days, each session started without permission prompts.

.LINK
    https://github.com/csm101/claude-recover-sessions
#>
# PositionalBinding is off so that a forwarded flag cannot be bound to -Days and rejected as a
# malformed integer. Every loose token reaches $ClaudeArgs, and the leading day count is taken
# out of it below.
[CmdletBinding(PositionalBinding = $false)]
param(
    [int]$Days = 1,
    [string]$WindowName = '0',
    [string[]]$Exclude = @(),
    [string[]]$Include = @(),
    [int]$SampleLines = 10,
    [ValidateSet('single', 'workdir', 'session')]
    [string]$Grouping = 'single',
    [ValidateSet('oldest', 'newest')]
    [string]$Order = 'oldest',
    [switch]$All,

    # Accepted and ignored: picking is the default now. Declared so that a -Pick typed from
    # memory is not swept into $ClaudeArgs and handed to claude, which would not understand it.
    [switch]$Pick,

    [switch]$NoPrompt,
    [switch]$DryRun,

    # Everything not recognised above — including bare --flags — lands here and is handed to
    # `claude` untouched.
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$ClaudeArgs = @()
)

$ErrorActionPreference = 'Stop'

function Show-Usage {
    $me = if ($PSCommandPath) { Split-Path $PSCommandPath -Leaf } else { 'Recover-ClaudeSessions.ps1' }
    $lines = @(
        '',
        'Reopens the Claude Code sessions you actually worked on, one terminal tab each.',
        '',
        "  $me <days> [-All] [-DryRun] [-Include <id>] [-Exclude <id>] [-WindowName <name>] [claude flags...]",
        '',
        '  <days>            how far back to look. 1 covers yesterday and today, 0 today only.',
        '  -All              reopen everything, skipping the list you would otherwise choose from.',
        '  -DryRun           list what would reopen, open nothing.',
        '  -Include          reopen only these session ids, full or partial. Comma-separated.',
        '  -Exclude          session ids, full or partial, to leave alone. Comma-separated.',
        '  -SampleLines      how many lines of the opening prompt to show. Default 10.',
        '  -Grouping         single (default) | workdir | session — how tabs spread over windows.',
        '  -Order            oldest (default) | newest — launch order within a window.',
        '  -NoPrompt         skip the screen that asks about grouping and order.',
        '  -WindowName       target window when grouping is single. 0 (default) reuses the current one.',
        '  claude flags      anything else is forwarded verbatim to each recovered session.',
        '',
        'Examples:',
        "  $me 1                                    choose from what you worked on since yesterday",
        "  $me 3 -All                               reopen the last three days without choosing",
        "  $me 3 -DryRun                            list the last three days, open nothing",
        "  $me 3 -Include b47087de,eb3865e1         reopen just those two",
        "  $me 1 --dangerously-skip-permissions     reopen without permission prompts",
        "  $me 7 --model opus                       last week, each session on a chosen model",
        '',
        'Sessions already open in another tab are skipped, so running it twice is safe.',
        'A session still running in the background is reattached with claude attach, not resumed.',
        'A transcript a fork has left behind is not offered: the conversation goes on in the fork.',
        'Sessions ended with /done (see install.ps1) start unticked, marked closed; -All skips them.',
        'The grouping and order you confirm are remembered as the defaults for the next run.',
        ''
    )
    foreach ($line in $lines) { Write-Host $line }
}

# Called bare, say what this does rather than reopening a week of work unasked.
if ($PSBoundParameters.Count -eq 0 -and $ClaudeArgs.Count -eq 0) {
    Show-Usage
    return
}

# A leading bare number is the day count; everything after it belongs to claude.
if (-not $PSBoundParameters.ContainsKey('Days') -and $ClaudeArgs.Count -gt 0 -and $ClaudeArgs[0] -match '^\d+$') {
    $Days = [int]$ClaudeArgs[0]
    $ClaudeArgs = @($ClaudeArgs | Select-Object -Skip 1)
}

$From = (Get-Date).Date.AddDays(-$Days)
$To   = Get-Date

function Get-ClaudeConfigDir {
    if ($env:CLAUDE_CONFIG_DIR) { return $env:CLAUDE_CONFIG_DIR }
    return (Join-Path $HOME '.claude')
}

function Get-ClaudeProjectRoot {
    return (Join-Path (Get-ClaudeConfigDir) 'projects')
}

# Session ids the picker was told 'no' for, remembered across runs so the next recovery does not
# ask again about the same session. Lives next to the transcripts rather than the script, since a
# clone of the repo should not start out claiming to know what you have already declined.
function Get-DeselectionStorePath {
    return (Join-Path (Get-ClaudeConfigDir) 'recover-sessions-deselected.json')
}

# Grouping and order as last confirmed on the arrangement screen, so the next recovery starts from
# the same arrangement instead of the defaults. Kept beside the deselection store, for the same reason.
function Get-OptionsStorePath {
    return (Join-Path (Get-ClaudeConfigDir) 'recover-sessions-options.json')
}

# Claude Code names each project directory after its working directory, flattening the
# characters that are illegal in a path. The mapping is lossy, so it is only ever used to
# recognise a candidate cwd, never to reconstruct one.
function ConvertTo-ProjectDirName([string]$Path) {
    return ($Path -replace '[:\\/_.]', '-')
}

function Test-HumanPrompt($Entry) {
    if ($Entry.isMeta -or $Entry.toolUseResult -or -not $Entry.timestamp) { return $false }
    return $true
}

function Get-PromptText($Entry) {
    if ($Entry.message.content -is [string]) { return $Entry.message.content }
    return ($Entry.message.content | Where-Object { $_.type -eq 'text' } | Select-Object -First 1).text
}

# User-role entries also carry tool results, injected reminders and hook output. Only text the
# person actually typed counts as evidence that the session was in use.
function Test-UserAuthored([string]$Text) {
    if (-not $Text) { return $false }
    foreach ($prefix in '<', 'Caveat:', '[Request interrupted') {
        if ($Text.StartsWith($prefix)) { return $false }
    }
    return $true
}

# /done is a prompt command, so its invocation is recorded as a user turn whose text is the
# <command-name> tag (preceded by <command-message> in older Claude Code versions). Anchored to
# the start of the text: a prompt that merely quotes the tag is not a closing.
function Test-ClosingCommand([string]$Text) {
    return $Text -match '^\s*(<command-message>[^<]*</command-message>\s*)?<command-name>/done</command-name>'
}

# Built-in commands whose arguments configure Claude Code or the session rather than ask for
# work. `/plugin enable x` is recorded exactly like `/plan <request>`, so nothing in the
# transcript tells them apart — only the name does. Commands not listed here, custom ones and
# skills included, count: what follows their name is a request.
$script:HousekeepingCommands = @(
    'add-dir', 'agents', 'clear', 'color', 'compact', 'config', 'context', 'cost', 'doctor',
    'effort', 'export', 'fast', 'help', 'hooks', 'ide', 'keybindings', 'login', 'logout', 'mcp',
    'memory', 'model', 'output-style', 'permissions', 'plugin', 'reload-plugins', 'remote-control',
    'rename', 'resume', 'status', 'statusline', 'terminal-setup', 'theme', 'usage', 'vim'
)

# What the person typed in a user turn, or $null when the turn holds nothing of theirs. A prompt
# command given arguments (`/plan <request>`) is recorded wrapped in <command-name>/<command-args>
# tags, which Test-UserAuthored would throw away whole — and a session started that way may hold
# no other prompt at all. The arguments are the request, so they count; a bare command does not.
function Get-TypedText([string]$Text) {
    if ($Text -notmatch '^\s*<command-') {
        if (Test-UserAuthored $Text) { return $Text }
        return $null
    }
    if ($Text -notmatch '<command-name>/([^<]+)</command-name>') { return $null }
    if ($script:HousekeepingCommands -contains $Matches[1]) { return $null }
    $name = '/' + $Matches[1]
    if ($Text -notmatch '<command-args>([\s\S]*?)</command-args>' -or -not $Matches[1].Trim()) { return $null }
    return '{0} {1}' -f $name, $Matches[1].Trim()
}

# `claude --resume <id>` looks the session up relative to the current directory, so the tab has
# to start in the cwd whose encoded form matches the project directory holding the transcript.
# That is not always the first cwd recorded in the file: a session continued elsewhere keeps its
# original cwd in the early entries.
function Resolve-SessionCwd([System.IO.FileInfo]$Jsonl, [string[]]$CwdsSeen) {
    foreach ($cwd in $CwdsSeen) {
        if ((ConvertTo-ProjectDirName $cwd) -eq $Jsonl.Directory.Name) { return $cwd }
    }
    if ($CwdsSeen.Count -gt 0) { return $CwdsSeen[0] }
    return $null
}

function Expand-JsonString([string]$Raw) {
    return $Raw -replace '\\n', ' ' -replace '\\t', ' ' -replace '\\"', '"' -replace '\\\\', '\'
}

function Get-WorkedSession([System.IO.FileInfo]$Jsonl) {
    $cwds = [System.Collections.Generic.List[string]]::new()
    $times = [System.Collections.Generic.List[datetime]]::new()
    $firstPrompt = $null
    $aiTitle = $null
    $customTitle = $null
    # Tracked over the whole transcript, not just the -Days window: what decides whether the
    # session is closed is whether /done came after the last thing typed, whenever that was.
    $lastPrompt = [datetime]::MinValue
    $closedAt = $null
    # Also over the whole transcript: the uuids of the prompts typed in it, and the latest one.
    # A fork repeats the prompts of the transcript it came from under their original uuids, which
    # is how Get-ForkSuccessor recognises the transcript a fork has left behind.
    $promptIds = [System.Collections.Generic.HashSet[string]]::new()
    $lastPromptId = $null

    # Transcripts reach hundreds of megabytes, so lines are streamed and only the ones that can
    # possibly be user turns are handed to the JSON parser.
    foreach ($line in [System.IO.File]::ReadLines($Jsonl.FullName)) {
        if ($line -notmatch '"type":"user"') {
            if ($cwds.Count -eq 0 -and $line -match '"cwd":"((?:[^"\\]|\\.)*)"') {
                $cwds.Add(($Matches[1] -replace '\\\\', '\'))
            }
            # Claude Code names the conversation as it goes and rewrites the entry each time, so
            # the last one wins. Older sessions predate the feature and simply have none.
            if ($line -match '"aiTitle":"((?:[^"\\]|\\.)*)"') {
                $aiTitle = Expand-JsonString $Matches[1]
            }
            # /rename writes its own entry, and Claude Code keeps refreshing the ai-title
            # afterwards, so a renamed session cannot be resolved by recency: a custom title wins
            # outright whenever the transcript carries one.
            if ($line -match '"customTitle":"((?:[^"\\]|\\.)*)"') {
                $customTitle = Expand-JsonString $Matches[1]
            }
            continue
        }
        try { $entry = $line | ConvertFrom-Json } catch { continue }
        if ($entry.cwd -and -not $cwds.Contains($entry.cwd)) { $cwds.Add($entry.cwd) }
        # A prompt handed over by `claude -p` or the Agent SDK (entrypoint sdk-cli, sdk-ts, ...)
        # was sent by a program, not typed: a scripted run is nothing to reopen, and it often ran
        # in a scratch folder deleted since. Only that turn is ignored, not the session, so one
        # resumed interactively and worked on still counts. Older entries carry no entrypoint.
        if ($entry.entrypoint -like 'sdk-*') { continue }
        if (-not (Test-HumanPrompt $entry)) { continue }

        $when = ([datetime]$entry.timestamp).ToLocalTime()
        $text = Get-PromptText $entry
        if (Test-ClosingCommand $text) {
            if (-not $closedAt -or $when -gt $closedAt) { $closedAt = $when }
            continue
        }
        $text = Get-TypedText $text
        if (-not $text) { continue }
        if ($entry.uuid) { $promptIds.Add($entry.uuid) | Out-Null }
        if ($when -gt $lastPrompt) {
            $lastPrompt = $when
            $lastPromptId = $entry.uuid
        }

        if ($when -lt $From -or $when -gt $To) { continue }

        $times.Add($when)
        if (-not $firstPrompt) { $firstPrompt = ($text -replace '\s+', ' ').Trim() }
    }

    if ($times.Count -eq 0) { return $null }
    return [pscustomobject]@{
        Id        = $Jsonl.BaseName
        Path      = $Jsonl.FullName
        Cwd       = Resolve-SessionCwd $Jsonl $cwds
        Title     = if ($customTitle) { $customTitle } else { $aiTitle }
        Prompts   = $times.Count
        FirstSeen = ($times | Measure-Object -Minimum).Minimum
        LastSeen  = ($times | Measure-Object -Maximum).Maximum
        Sample    = $firstPrompt
        Closed    = [bool]$closedAt -and $closedAt -gt $lastPrompt
        LastPrompt   = $lastPrompt
        LastPromptId = $lastPromptId
        PromptIds    = $promptIds
        Created      = $Jsonl.CreationTime
        # Set later, from the sessions Claude Code reports as running (Get-LiveSession).
        InBackground = $false
    }
}

# Claude Code can fork a session: moving it into its background daemon, for one, continues the
# conversation under a new id (`--fork-session`), in a new transcript that starts by repeating the
# old one's messages with their original uuids. The old transcript keeps those prompts, so it
# looks worked on, carries the same title, and would be offered as a session of its own — while
# reopening it brings back the conversation as it stood before the fork, without anything done
# since. A transcript is superseded when its last typed prompt reappears in another one that
# goes past it with prompts of its own. When nothing has been typed since the fork, the two end
# on the same prompt: the copy Claude Code still runs wins, and failing that the transcript
# created later, which is the fork. A branch worked on after the fork has prompts of its own,
# and is never superseded. Returns, for each superseded session id, the id that took over.
function Get-ForkSuccessor([object[]]$Sessions, [System.Collections.Generic.HashSet[string]]$RunningIds) {
    $successor = @{}
    foreach ($older in $Sessions) {
        if (-not $older.LastPromptId) { continue }
        foreach ($newer in $Sessions) {
            if ($newer.Id -eq $older.Id) { continue }
            if (-not $newer.PromptIds.Contains($older.LastPromptId)) { continue }
            if ($newer.LastPromptId -ne $older.LastPromptId) {
                $goesPast = $newer.LastPrompt -gt $older.LastPrompt
            } else {
                # Decided one way only, so two copies never supersede each other.
                $newerRuns = $RunningIds.Contains($newer.Id)
                $olderRuns = $RunningIds.Contains($older.Id)
                $goesPast = if ($newerRuns -ne $olderRuns) { $newerRuns } else { $newer.Created -gt $older.Created }
            }
            if (-not $goesPast) { continue }
            $successor[$older.Id] = $newer.Id
            break
        }
    }
    return $successor
}

# When this script runs as a child of Claude Code, the environment carries variables that the
# recovered sessions would inherit: NO_COLOR=1 strips the colours from their UI, and
# CLAUDECODE / CLAUDE_CODE_* convince a fresh instance that it is nested inside another one.
# wt.exe passes its own environment on to the tabs it opens, so the cleanup has to happen here,
# before it is invoked — doing it inside the tab command would mean another layer of quoting.
# The variables are put back afterwards: the caller may be a long-lived shell that goes on to
# run this script again, and a permanently stripped CLAUDE_CODE_SESSION_ID would stop the second
# run from recognising — and skipping — the session it is running in.
function Clear-InheritedClaudeEnv {
    $names = @('NO_COLOR', 'CLAUDECODE', 'CLAUDE_PID') +
             @(Get-ChildItem Env: | Where-Object Name -like 'CLAUDE_CODE_*' | Select-Object -ExpandProperty Name)
    $saved = @{}
    foreach ($name in $names) {
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($null -ne $value) { $saved[$name] = $value }
        Remove-Item "Env:$name" -ErrorAction SilentlyContinue
    }
    return $saved
}

function Restore-InheritedClaudeEnv([hashtable]$Saved) {
    foreach ($name in $Saved.Keys) {
        Set-Item "Env:$name" $Saved[$name]
    }
}

# A session already live in another tab must not be opened twice. Its id appears in the command
# line of the shell hosting it.
#
# Do not narrow this by searching for 'claude --resume' in the command lines: that string also
# ends up in the command line of the process doing the search, which then kills itself.
function Get-AlreadyOpenSessionId {
    $ids = [System.Collections.Generic.List[string]]::new()
    $guid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}'
    foreach ($p in Get-CimInstance Win32_Process -Filter "Name='pwsh.exe' OR Name='powershell.exe'") {
        if ($p.ProcessId -eq $PID -or -not $p.CommandLine) { continue }
        foreach ($m in [regex]::Matches($p.CommandLine, $guid)) {
            if (-not $ids.Contains($m.Value)) { $ids.Add($m.Value) }
        }
    }
    return $ids
}

# Claude Code lists the sessions it is running with `claude agents --json`: one entry each, of
# kind 'interactive' (open in a terminal) or 'background' (kept by its daemon). A background
# session outlives the console it was shown in: closing that console, or every terminal, leaves
# it running, and `claude --resume <id>` then does not bring it back — it only says the session
# runs in the background. It has to be reattached, with `claude attach <id>`. The list does not
# say whether a console is attached, so that comes from the command lines of the
# `claude attach <id|name>` processes. With a Claude Code that lacks the command the sets come
# back empty, and Get-AlreadyOpenSessionId is all there is, as before.
function Get-LiveSession {
    $live = [pscustomobject]@{
        Interactive = [System.Collections.Generic.HashSet[string]]::new()
        Background  = [System.Collections.Generic.HashSet[string]]::new()
        Attached    = [System.Collections.Generic.HashSet[string]]::new()
    }
    $agents = $null
    $saved = Clear-InheritedClaudeEnv
    try {
        $output = & claude agents --json 2>$null
        if ($LASTEXITCODE -eq 0 -and $output) { $agents = ($output -join "`n") | ConvertFrom-Json }
    } catch {
        Write-Warning "Could not list the running sessions with 'claude agents --json': $($_.Exception.Message)"
    } finally {
        Restore-InheritedClaudeEnv $saved
    }
    if (-not $agents) { return $live }

    $names = @{}
    foreach ($agent in @($agents)) {
        if (-not $agent.sessionId) { continue }
        if ($agent.kind -eq 'background') {
            $live.Background.Add($agent.sessionId) | Out-Null
        } else {
            $live.Interactive.Add($agent.sessionId) | Out-Null
        }
        $names[$agent.sessionId] = [string]$agent.name
    }

    # `claude attach` takes an id, the start of one, or part of the session name.
    foreach ($p in Get-CimInstance Win32_Process -Filter "Name='claude.exe'") {
        if (-not $p.CommandLine -or $p.CommandLine -notmatch '\sattach\s+(?:"([^"]+)"|(\S+))') { continue }
        $target = if ($Matches[1]) { $Matches[1] } else { $Matches[2] }
        foreach ($id in $live.Background) {
            $byId = $id.StartsWith($target, [StringComparison]::OrdinalIgnoreCase)
            $byName = $names[$id] -and $names[$id].IndexOf($target, [StringComparison]::OrdinalIgnoreCase) -ge 0
            if ($byId -or $byName) { $live.Attached.Add($id) | Out-Null }
        }
    }
    return $live
}

# Ids read as strings, never resolved against anything here — a session gone from disk is
# handled separately, by Get-PrunedDeselection, so a transient read error does not wipe memory.
#
# Every return below is `, $ids` rather than `$ids`: an empty HashSet is still IEnumerable, and
# PowerShell unrolls a returned IEnumerable into the pipeline — zero elements in means the caller
# captures $null instead of an empty set. Same trick Get-Conversation uses, same reason.
function Get-DeselectedIds([string]$Path) {
    $ids = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    if (-not (Test-Path -LiteralPath $Path)) { return , $ids }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch {
        Write-Warning "Could not read $Path, starting with no remembered deselections: $($_.Exception.Message)"
        return , $ids
    }
    foreach ($id in @($raw)) { if ($id) { $ids.Add([string]$id) | Out-Null } }
    return , $ids
}

function Save-DeselectedIds([string]$Path, [System.Collections.Generic.HashSet[string]]$Ids) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $sorted = @($Ids | Sort-Object)
    # The unary comma keeps ConvertTo-Json from unrolling a one-item (or empty) array into a bare
    # scalar before it ever sees it — the same trick Get-Conversation uses for the same reason.
    (, $sorted | ConvertTo-Json) | Set-Content -LiteralPath $Path -Encoding utf8
}

# A session deselected once and never seen again (its transcript deleted, or the whole project
# directory gone) would otherwise sit in the store forever. Checked against every transcript on
# disk, not just the current -Days window, since an old deselection must survive a narrower search.
function Get-PrunedDeselection([System.Collections.Generic.HashSet[string]]$Ids, [string[]]$ExistingSessionIds) {
    $existing = [System.Collections.Generic.HashSet[string]]::new([string[]]$ExistingSessionIds, [System.StringComparer]::OrdinalIgnoreCase)
    $pruned = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
    foreach ($id in $Ids) { if ($existing.Contains($id)) { $pruned.Add($id) | Out-Null } }
    return , $pruned
}

# What the picker returns is only the ones kept; what has to be remembered is the ones dropped.
# Diffed against every session the picker showed, not just $Picked, so ticking a session back on
# forgets its old deselection instead of leaving a stale entry the next run would still honour.
function Get-UpdatedDeselection([object[]]$Shown, [object[]]$Picked, [System.Collections.Generic.HashSet[string]]$Current) {
    $pickedIds = [System.Collections.Generic.HashSet[string]]::new([string[]]@($Picked | ForEach-Object Id), [System.StringComparer]::OrdinalIgnoreCase)
    $updated = [System.Collections.Generic.HashSet[string]]::new($Current, [System.StringComparer]::OrdinalIgnoreCase)
    foreach ($s in $Shown) {
        if ($pickedIds.Contains($s.Id)) { $updated.Remove($s.Id) | Out-Null } else { $updated.Add($s.Id) | Out-Null }
    }
    return , $updated
}

# The values -Grouping and -Order accept. The param block has to spell them out as attribute
# literals; everything else that needs them reads them from here.
$script:Groupings = @('single', 'workdir', 'session')
$script:Orders = @('oldest', 'newest')

# Only values still in those lists come back: a hand-edited or outdated file must not hand the
# script a grouping it has no case for. Whatever is missing or unreadable is left out, and the
# caller keeps its default for it.
function Get-RememberedOptions([string]$Path) {
    $options = @{}
    if (-not (Test-Path -LiteralPath $Path)) { return $options }
    try {
        $raw = Get-Content -LiteralPath $Path -Raw -ErrorAction Stop | ConvertFrom-Json
    } catch {
        Write-Warning "Could not read $Path, starting with the default grouping and order: $($_.Exception.Message)"
        return $options
    }
    if ($raw.Grouping -in $script:Groupings) { $options.Grouping = [string]$raw.Grouping }
    if ($raw.Order -in $script:Orders) { $options.Order = [string]$raw.Order }
    return $options
}

function Save-RememberedOptions([string]$Path, [string]$Grouping, [string]$Order) {
    $dir = Split-Path $Path -Parent
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    [ordered]@{ Grouping = $Grouping; Order = $Order } | ConvertTo-Json | Set-Content -LiteralPath $Path -Encoding utf8
}

# [Console]::WindowWidth throws an invalid-handle error when the output is redirected, which is
# exactly what happens when another program runs the script and reads what it prints.
function Get-ConsoleSize([string]$Dimension, [int]$Fallback) {
    try {
        $value = if ($Dimension -eq 'Width') { [Console]::WindowWidth } else { [Console]::WindowHeight }
        if ($value -gt 0) { return $value }
    } catch { }
    return $Fallback
}

# Clear-Host maps to [Console]::Clear(), which under Windows Terminal's conpty goes through a
# full screen-buffer round trip and is noticeably slow when called on every single keystroke of
# a redraw loop. A raw VT clear (home cursor, wipe from there to end of screen) is handled
# terminal-side and is effectively instant — but only safe to assume where WT_SESSION says the
# terminal actually understands VT sequences. Anywhere else (plain conhost, ISE) falls back.
$script:UseFastClear = [bool]$env:WT_SESSION

function Clear-ScreenFast {
    if ($script:UseFastClear) {
        [Console]::Out.Write("$([char]27)[H$([char]27)[0J")
    } else {
        Clear-Host
    }
}

# Ansi 3/4-bit SGR codes for the ConsoleColor names this script's -ForegroundColor /
# -BackgroundColor hashtables actually use — just enough to translate a colour once a redraw is
# being buffered instead of written straight to the console.
$script:AnsiFgCodes = @{
    Black = 30; DarkRed = 31; DarkGreen = 32; DarkYellow = 33; DarkBlue = 34; DarkMagenta = 35
    DarkCyan = 36; Gray = 37; DarkGray = 90; Red = 91; Green = 92; Yellow = 93; Blue = 94
    Magenta = 95; Cyan = 96; White = 97
}

function ConvertTo-AnsiText([string]$Text, [hashtable]$Colour) {
    if (-not $Text -or -not $Colour -or $Colour.Count -eq 0) { return $Text }
    $codes = [System.Collections.Generic.List[int]]::new()
    if ($Colour.ForegroundColor) { $codes.Add($script:AnsiFgCodes[[string]$Colour.ForegroundColor]) }
    if ($Colour.BackgroundColor) { $codes.Add($script:AnsiFgCodes[[string]$Colour.BackgroundColor] + 10) }
    if ($codes.Count -eq 0) { return $Text }
    return "$([char]27)[$($codes -join ';')m$Text$([char]27)[0m"
}

# A redraw loop that clears then paints through many separate Write-Host calls flickers: the
# terminal repaints as each call lands, so the eye catches the screen half-drawn between them.
# While a frame is open, Write-Truncated/Write-Segments append to $script:FrameBuffer instead of
# writing; End-Frame flushes the clear-plus-content as one Console write, which lands as a single
# repaint. Only meaningful where $script:UseFastClear also holds — the plain-Clear-Host fallback
# has no per-call VT clear to race against, so it keeps writing straight through as before.
$script:FrameBuffer = $null

function Start-Frame {
    if (-not $script:UseFastClear) {
        Clear-Host
        return
    }
    $script:FrameBuffer = [System.Text.StringBuilder]::new()
    $script:FrameBuffer.Append("$([char]27)[H$([char]27)[0J") | Out-Null
}

function End-Frame {
    if (-not $script:FrameBuffer) { return }
    [Console]::Out.Write($script:FrameBuffer.ToString())
    $script:FrameBuffer = $null
}

function Get-SessionBadge($Session) {
    if ($Session.Closed) { return 'closed  ' }
    if ($Session.InBackground) { return 'background, reattach  ' }
    return ''
}

function Format-SessionLine($Session) {
    $line = '{0}  {1}  {2,3} prompts  {3}' -f $Session.Id.Substring(0, 8),
                                              $Session.LastSeen.ToString('MM-dd HH:mm'),
                                              $Session.Prompts,
                                              ((Get-SessionBadge $Session) + $Session.Cwd)
    if ($Session.Title) { $line += '  — ' + $Session.Title }
    return $line
}

function Write-Truncated([string]$Text, [int]$Width, [hashtable]$Colour) {
    if ($Text.Length -gt $Width) { $Text = $Text.Substring(0, [Math]::Max(0, $Width - 1)) + '…' }
    if ($script:FrameBuffer) {
        $script:FrameBuffer.Append((ConvertTo-AnsiText $Text $Colour)).Append("`n") | Out-Null
        return
    }
    Write-Host $Text @Colour
}

# Prints a line built from differently-coloured pieces, truncating (with a trailing ellipsis)
# at the first piece that would overflow the width instead of at a fixed character count —
# so colour never gets cut off mid-escape-sequence and a later piece never renders past $Width.
function Write-Segments([object[]]$Segments, [int]$Width) {
    $used = 0
    foreach ($segment in $Segments) {
        $remaining = $Width - $used
        if ($remaining -le 0) { break }
        $text = $segment.Text
        if ($text.Length -gt $remaining) {
            $text = $text.Substring(0, [Math]::Max(0, $remaining - 1)) + '…'
            $used = $Width
        } else {
            $used += $text.Length
        }
        $colour = $segment.Colour
        if ($script:FrameBuffer) {
            $script:FrameBuffer.Append((ConvertTo-AnsiText $text $colour)) | Out-Null
        } else {
            Write-Host $text @colour -NoNewline
        }
    }
    if ($script:FrameBuffer) { $script:FrameBuffer.Append("`n") | Out-Null } else { Write-Host '' }
}

# The picker packs id/date/prompt-count/folder/title onto one row when they fit; when the title
# would not (the common case for a real conversation summary), it drops to a second row of its
# own instead of being truncated away — the two-row layout used by Write-SessionRow.
function Get-SessionLayout($Session, [int]$Width) {
    $prefixWidth = 6   # "> [x] "
    $meta = '{0}  {1}  {2,3} prompts  ' -f $Session.Id.Substring(0, 8),
                                            $Session.LastSeen.ToString('MM-dd HH:mm'),
                                            $Session.Prompts
    $badge = Get-SessionBadge $Session
    $oneLineWidth = $Width - $prefixWidth
    $combined = if ($Session.Title) { '{0}{1}{2}  — {3}' -f $meta, $badge, $Session.Cwd, $Session.Title } else { $meta + $badge + $Session.Cwd }
    $twoRow = [bool]$Session.Title -and $combined.Length -gt $oneLineWidth

    return @{ Meta = $meta; Badge = $badge; Cwd = $Session.Cwd; Title = $Session.Title; TwoRow = $twoRow; RowCount = $(if ($twoRow) { 2 } else { 1 }) }
}

function Write-SessionRow($Session, [bool]$IsCursor, [bool]$IsChosen, [int]$Width) {
    $layout = Get-SessionLayout $Session $Width
    $prefix = '{0} {1} ' -f $(if ($IsCursor) { '>' } else { ' ' }), $(if ($IsChosen) { '[x]' } else { '[ ]' })
    $titleSuffix = if (-not $layout.TwoRow -and $layout.Title) { '  — ' + $layout.Title } else { '' }

    if ($IsCursor) {
        $uniform = @{ ForegroundColor = 'Black'; BackgroundColor = 'Gray' }
        Write-Truncated ($prefix + $layout.Meta + $layout.Badge + $layout.Cwd + $titleSuffix) $Width $uniform
        if ($layout.TwoRow) { Write-Truncated ('      — ' + $layout.Title) $Width $uniform }
        return
    }

    # Chosen: folder and title each get their own colour so the two things you actually scan
    # for — where it was, what it was about — stand out from the rest. Unticked: all of it dims,
    # except the closed badge, which says why this one starts out unticked.
    $dim = @{ ForegroundColor = 'DarkGray' }
    $baseColour  = if ($IsChosen) { @{} } else { $dim }
    $cwdColour   = if ($IsChosen) { @{ ForegroundColor = 'DarkCyan' } } else { $dim }
    $titleColour = if ($IsChosen) { @{ ForegroundColor = 'DarkYellow' } } else { $dim }

    $segments = @(@{ Text = $prefix + $layout.Meta; Colour = $baseColour })
    if ($layout.Badge) { $segments += @{ Text = $layout.Badge; Colour = @{ ForegroundColor = 'Magenta' } } }
    $segments += @{ Text = $layout.Cwd; Colour = $cwdColour }
    if ($titleSuffix) { $segments += @{ Text = $titleSuffix; Colour = $titleColour } }
    Write-Segments $segments $Width

    if ($layout.TwoRow) {
        Write-Segments @(@{ Text = '      — ' + $layout.Title; Colour = $titleColour }) $Width
    }
}

# An opening prompt is often a paragraph, and its first line rarely says what the session is
# about. Wrapping it over a few lines is what makes the list recognisable.
function Format-Wrapped([string]$Text, [int]$Width, [int]$MaxLines) {
    $lines = [System.Collections.Generic.List[string]]::new()
    if (-not $Text -or $Width -lt 10) { return $lines }

    $rest = $Text
    while ($rest.Length -gt 0 -and $lines.Count -lt $MaxLines) {
        if ($rest.Length -le $Width) {
            $lines.Add($rest)
            $rest = ''
            break
        }
        $break = $rest.LastIndexOf(' ', $Width)
        # A word longer than the line has no break point to find; split it mid-way instead.
        if ($break -lt [int]($Width / 2)) { $break = $Width }
        $lines.Add($rest.Substring(0, $break).TrimEnd())
        $rest = $rest.Substring($break).TrimStart()
    }

    if ($rest.Length -gt 0) {
        $last = $lines[$lines.Count - 1]
        if ($last.Length -ge $Width) { $last = $last.Substring(0, $Width - 1) }
        $lines[$lines.Count - 1] = $last + '…'
    }
    return $lines
}

function Write-SessionSample($Session, [int]$Width, [int]$MaxLines, [string]$Indent) {
    # @() matters: PowerShell unrolls the returned list, and a single wrapped line would arrive
    # as a bare string whose indexer yields characters instead of lines.
    $wrapped = @(Format-Wrapped $Session.Sample ($Width - $Indent.Length - 2) $MaxLines)
    for ($i = 0; $i -lt $wrapped.Count; $i++) {
        $prefix = if ($i -eq 0) { '> ' } else { '  ' }
        Write-Truncated ($Indent + $prefix + $wrapped[$i]) $Width @{ ForegroundColor = 'DarkGray' }
    }
}

# Only what was said: tool calls, their results and injected reminders are left out, because the
# question the reader is answering is "which conversation was this", not "what did it run".
function Get-Conversation([string]$Path) {
    $messages = [System.Collections.Generic.List[object]]::new()
    foreach ($line in [System.IO.File]::ReadLines($Path)) {
        if ($line -notmatch '"type":"(user|assistant)"') { continue }
        try { $entry = $line | ConvertFrom-Json } catch { continue }
        if ($entry.isMeta -or $entry.toolUseResult) { continue }

        $text = if ($entry.message.content -is [string]) {
            $entry.message.content
        } else {
            (($entry.message.content | Where-Object { $_.type -eq 'text' }).text) -join "`n"
        }
        if (-not $text) { continue }
        if ($entry.type -eq 'user') {
            $text = Get-TypedText $text
            if (-not $text) { continue }
        }

        $messages.Add([pscustomobject]@{
            Role = $entry.type
            When = if ($entry.timestamp) { ([datetime]$entry.timestamp).ToLocalTime() } else { $null }
            Text = ($text -replace "`r", '')   # parenthesised: inside a method call the comma would split arguments
        })
    }
    return , $messages
}

function Get-ConversationDisplay($Messages, [int]$Width) {
    $lines = [System.Collections.Generic.List[object]]::new()
    foreach ($message in $Messages) {
        $who = if ($message.Role -eq 'user') { 'you' } else { 'claude' }
        if ($message.When) { $who += '   ' + $message.When.ToString('MM-dd HH:mm') }
        $lines.Add(@{
            Text   = $who
            Colour = @{ ForegroundColor = if ($message.Role -eq 'user') { 'Cyan' } else { 'DarkYellow' } }
        })
        foreach ($paragraph in ($message.Text -split "`n")) {
            if (-not $paragraph.Trim()) {
                $lines.Add(@{ Text = ''; Colour = @{} })
                continue
            }
            foreach ($wrapped in @(Format-Wrapped $paragraph ($Width - 2) 5000)) {
                $lines.Add(@{ Text = '  ' + $wrapped; Colour = @{} })
            }
        }
        $lines.Add(@{ Text = ''; Colour = @{} })
    }
    if ($lines.Count -eq 0) { $lines.Add(@{ Text = '(nothing said in this session)'; Colour = @{} }) }
    return , $lines
}

# Keys pressed while something slow is happening are not commands for the screen that appears
# afterwards. Left in the buffer, an impatient escape typed during a long read would be consumed
# the instant the reader opens, and the next one — the one meant to leave the reader — would
# reach the picker and cancel it.
function Clear-InputBuffer {
    while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
}

# Console.ReadKey blocks, so a plain read-key loop only notices a resized window on the next
# keystroke. Polling window size between keystrokes and bailing out (without consuming a key)
# the moment it changes lets the caller redraw immediately — `continue` back to the top of its
# loop recomputes width/height from Get-ConsoleSize and repaints at the new size.
function Read-KeyOrResize {
    $startWidth = [Console]::WindowWidth
    $startHeight = [Console]::WindowHeight
    while (-not [Console]::KeyAvailable) {
        if ([Console]::WindowWidth -ne $startWidth -or [Console]::WindowHeight -ne $startHeight) { return $null }
        Start-Sleep -Milliseconds 100
    }
    return [Console]::ReadKey($true)
}

function Show-Conversation($Session) {
    $width = [Math]::Max(60, (Get-ConsoleSize Width 120) - 1)
    Start-Frame
    Write-Truncated 'Reading the conversation…' $width @{ ForegroundColor = 'DarkGray' }
    End-Frame

    # A transcript this large is worth guarding: one malformed entry must not take the picker
    # down with it, losing a selection the user has been building.
    try {
        $lines = Get-ConversationDisplay (Get-Conversation $Session.Path) $width
    } catch {
        $lines = [System.Collections.Generic.List[object]]::new()
        $lines.Add(@{ Text = "Could not read this transcript: $($_.Exception.Message)"; Colour = @{ ForegroundColor = 'Red' } })
    }

    Clear-InputBuffer
    $offset = 0

    while ($true) {
        $viewport = [Math]::Max(3, (Get-ConsoleSize Height 30) - 4)
        $maxOffset = [Math]::Max(0, $lines.Count - $viewport)
        if ($offset -gt $maxOffset) { $offset = $maxOffset }
        if ($offset -lt 0) { $offset = 0 }

        Start-Frame
        $heading = '{0}  {1}' -f $Session.Id.Substring(0, 8), $Session.Cwd
        if ($Session.Title) { $heading += '  — ' + $Session.Title }
        Write-Truncated $heading $width @{ ForegroundColor = 'Cyan' }
        Write-Truncated ('↑↓ scroll   pgup/pgdn page   home/end   esc back    {0}-{1} of {2}' -f
                    ($offset + 1), [Math]::Min($offset + $viewport, $lines.Count), $lines.Count) $width @{ ForegroundColor = 'DarkGray' }
        Write-Truncated '' $width @{}

        for ($i = $offset; $i -lt [Math]::Min($offset + $viewport, $lines.Count); $i++) {
            Write-Truncated $lines[$i].Text $width $lines[$i].Colour
        }
        End-Frame

        $key = Read-KeyOrResize
        if ($null -eq $key) { continue }
        switch ($key.Key) {
            'UpArrow'   { $offset-- }
            'DownArrow' { $offset++ }
            'PageUp'    { $offset -= $viewport }
            'PageDown'  { $offset += $viewport }
            'Home'      { $offset = 0 }
            'End'       { $offset = $maxOffset }
            'Escape'    { Clear-InputBuffer; return }
            default {
                switch ($key.KeyChar) {
                    'k' { $offset-- }
                    'j' { $offset++ }
                    'q' { Clear-InputBuffer; return }
                    ' ' { $offset += $viewport }
                }
            }
        }
    }
}

# Leaving the picker throws away a selection that took reading to build, so it is worth one key.
function Confirm-Cancel {
    Clear-ScreenFast
    Write-Host 'Cancel and open nothing?' -ForegroundColor Yellow
    Write-Host 'y to cancel — any other key goes back to the list' -ForegroundColor DarkGray
    $answer = [Console]::ReadKey($true)
    if ($answer.KeyChar -eq 'y' -or $answer.KeyChar -eq 'Y') {
        Clear-ScreenFast
        return $true
    }
    return $false
}

# Arrow keys to move, space to toggle, enter to confirm. Everything starts selected except
# sessions declined in an earlier run or closed with /done, because the common case is still
# "give me all of it" and deselecting two is quicker than selecting twenty — the exception is
# whatever you already said no to. Returns the chosen sessions, or $null when the user backs out.
function Invoke-SessionPicker([object[]]$Sessions, [System.Collections.Generic.HashSet[string]]$DeselectedIds) {
    $chosen = [bool[]]::new($Sessions.Count)
    for ($i = 0; $i -lt $chosen.Count; $i++) {
        $chosen[$i] = -not $Sessions[$i].Closed -and -not $DeselectedIds.Contains($Sessions[$i].Id)
    }
    $closedCount = @($Sessions | Where-Object Closed).Count
    $remembered = ($chosen | Where-Object { -not $_ }).Count - $closedCount
    # One line for both, not two: the viewport arithmetic below budgets a single line for this.
    $notes = @()
    if ($remembered -gt 0) { $notes += '{0} pre-deselected — declined in an earlier run' -f $remembered }
    if ($closedCount -gt 0) { $notes += '{0} closed with /done' -f $closedCount }
    $cursor = 0
    $offset = 0

    # Reserve the detail area for the longest prompt in the set rather than for the one under the
    # cursor, so the list does not jump up and down as you move through it. This scan is O(Sessions)
    # and only depends on $width, so it is cached across redraws — recomputing it on every arrow key
    # (as opposed to only on a resize) was the main cost behind a slow-feeling picker on long lists.
    $detailHeightWidth = -1
    $detailHeight = 1

    while ($true) {
        $width = [Math]::Max(60, (Get-ConsoleSize Width 120) - 1)

        if ($width -ne $detailHeightWidth) {
            $detailHeightWidth = $width
            $detailHeight = 1
            foreach ($s in $Sessions) {
                $needed = @(Format-Wrapped $s.Sample ($width - 4) $SampleLines).Count
                if ($needed -gt $detailHeight) { $detailHeight = $needed }
            }
        }

        $viewport = [Math]::Max(3, (Get-ConsoleSize Height 30) - 7 - $detailHeight)
        if ($viewport -gt $Sessions.Count) { $viewport = $Sessions.Count }

        # Sessions can now render as one or two rows (title wraps to its own line when it does
        # not fit next to the folder), so "how many sessions are visible" is not a fixed count
        # any more — it depends on how many rows each one actually needs.
        if ($cursor -lt $offset) { $offset = $cursor }
        while ($offset -lt $cursor) {
            $rows = 0
            for ($i = $offset; $i -le $cursor; $i++) { $rows += (Get-SessionLayout $Sessions[$i] $width).RowCount }
            if ($rows -le $viewport) { break }
            $offset++
        }

        Start-Frame
        Write-Truncated ("Select the sessions to reopen — {0} of {1}" -f ($chosen | Where-Object { $_ }).Count, $Sessions.Count) $width @{ ForegroundColor = 'Cyan' }
        Write-Truncated '↑↓ move   space toggle   a all/none   v view conversation   enter reopen   esc cancel' $width @{ ForegroundColor = 'DarkGray' }
        if ($notes.Count -gt 0) {
            Write-Truncated ($notes -join '   ·   ') $width @{ ForegroundColor = 'DarkGray' }
        }
        Write-Truncated '' $width @{}

        $rowsUsed = 0
        $lastShown = $offset - 1
        for ($i = $offset; $i -lt $Sessions.Count; $i++) {
            $rowCount = (Get-SessionLayout $Sessions[$i] $width).RowCount
            if ($rowsUsed + $rowCount -gt $viewport -and $i -gt $offset) { break }
            Write-SessionRow $Sessions[$i] ($i -eq $cursor) $chosen[$i] $width
            $rowsUsed += $rowCount
            $lastShown = $i
        }

        if ($offset -gt 0 -or $lastShown -lt $Sessions.Count - 1) {
            Write-Truncated ("  … {0}-{1} of {2}" -f ($offset + 1), ($lastShown + 1), $Sessions.Count) $width @{ ForegroundColor = 'DarkGray' }
        }
        Write-Truncated '' $width @{}
        Write-SessionSample $Sessions[$cursor] $width $SampleLines '  '
        End-Frame

        $key = Read-KeyOrResize
        if ($null -eq $key) { continue }
        switch ($key.Key) {
            'UpArrow'   { if ($cursor -gt 0) { $cursor-- } }
            'DownArrow' { if ($cursor -lt $Sessions.Count - 1) { $cursor++ } }
            'Home'      { $cursor = 0 }
            'End'       { $cursor = $Sessions.Count - 1 }
            'PageUp'    { $cursor = [Math]::Max(0, $cursor - $viewport) }
            'PageDown'  { $cursor = [Math]::Min($Sessions.Count - 1, $cursor + $viewport) }
            'Spacebar'  { $chosen[$cursor] = -not $chosen[$cursor] }
            'Enter'     {
                Clear-ScreenFast
                $picked = @(for ($i = 0; $i -lt $Sessions.Count; $i++) { if ($chosen[$i]) { $Sessions[$i] } })
                return $picked
            }
            'Escape'    { if (Confirm-Cancel) { return $null } }
            default {
                switch ($key.KeyChar) {
                    'a' {
                        $turnOn = ($chosen | Where-Object { $_ }).Count -lt $Sessions.Count
                        for ($i = 0; $i -lt $chosen.Count; $i++) { $chosen[$i] = $turnOn }
                    }
                    'k' { if ($cursor -gt 0) { $cursor-- } }
                    'j' { if ($cursor -lt $Sessions.Count - 1) { $cursor++ } }
                    'v' { Show-Conversation $Sessions[$cursor] }
                    'q' { if (Confirm-Cancel) { return $null } }
                }
            }
        }
    }
}

function Get-GroupingLabel([string]$Value) {
    switch ($Value) {
        'single'  { return 'everything in one window' }
        'workdir' { return 'one window per working directory' }
        'session' { return 'one window per session' }
    }
}

function Get-OrderLabel([string]$Value) {
    if ($Value -eq 'oldest') { return 'oldest prompt first — the most recent ends up active' }
    return 'most recent prompt first'
}

# Asked rather than assumed: how the tabs are spread over windows is a matter of taste, and the
# moment to decide it is when you can see how many sessions came back.
function Invoke-OptionsPrompt([object[]]$Sessions, [string]$Grouping, [string]$Order) {
    $groupings = $script:Groupings
    $orders = $script:Orders

    $width = [Math]::Max(60, (Get-ConsoleSize Width 120) - 1)
    while ($true) {
        $windows = switch ($Grouping) {
            'single'  { 1 }
            'workdir' { @($Sessions | Select-Object -ExpandProperty Cwd -Unique).Count }
            'session' { $Sessions.Count }
        }

        Start-Frame
        Write-Truncated ("About to reopen {0} session(s) in {1} window(s)." -f $Sessions.Count, $windows) $width @{ ForegroundColor = 'Cyan' }
        Write-Truncated '' $width @{}
        Write-Truncated ('  g   grouping   ' + (Get-GroupingLabel $Grouping)) $width @{}
        Write-Truncated ('  o   order      ' + (Get-OrderLabel $Order)) $width @{}
        Write-Truncated '' $width @{}
        Write-Truncated '  enter reopen   esc cancel' $width @{ ForegroundColor = 'DarkGray' }
        End-Frame

        $key = [Console]::ReadKey($true)
        switch ($key.Key) {
            'Enter'  { Clear-ScreenFast; return @{ Grouping = $Grouping; Order = $Order } }
            'Escape' { Clear-ScreenFast; return $null }
            default {
                switch ($key.KeyChar) {
                    'g' { $Grouping = $groupings[(($groupings.IndexOf($Grouping)) + 1) % $groupings.Count] }
                    'o' { $Order = $orders[(($orders.IndexOf($Order)) + 1) % $orders.Count] }
                    'q' { Clear-ScreenFast; return $null }
                }
            }
        }
    }
}

# Sessions of the same working directory must be launched consecutively, or their tabs would be
# interleaved with other windows' — so groups are ordered by their own most recent session, and
# the chosen order applies both between groups and inside them.
function Sort-ForLaunch([object[]]$Sessions, [string]$Grouping, [string]$Order) {
    $descending = $Order -eq 'newest'
    if ($Grouping -ne 'workdir') {
        return @($Sessions | Sort-Object LastSeen -Descending:$descending)
    }

    $groups = $Sessions | Group-Object Cwd | ForEach-Object {
        [pscustomobject]@{
            Members = @($_.Group | Sort-Object LastSeen -Descending:$descending)
            Latest  = ($_.Group | Measure-Object LastSeen -Maximum).Maximum
        }
    }
    return @($groups | Sort-Object Latest -Descending:$descending | ForEach-Object { $_.Members })
}

function Get-TargetWindow($Session, [string]$Grouping) {
    switch ($Grouping) {
        'single'  { return $WindowName }
        'session' { return $Session.Id }
        'workdir' {
            # Window names have to be stable and distinct: the leaf alone collides between
            # unrelated repositories that happen to share a folder name.
            $leaf = Split-Path $Session.Cwd -Leaf
            $hash = [Math]::Abs($Session.Cwd.ToLowerInvariant().GetHashCode()) % 100000
            return ('{0}-{1}' -f $leaf, $hash)
        }
    }
}

# The picker and the arrangement screen need a keyboard, and a script invoked through a tool call
# has none: its stdin is a pipe. Refusing there would mean the interactive half of this tool is
# unreachable from the very command most people use, so instead it hands itself a real console —
# a terminal tab running the same invocation, which the user then drives.
#
# $Bound is the script's own $PSBoundParameters, handed in on purpose: inside a function that
# automatic variable describes the function's parameters, not the script's, and reading it here
# would silently rebuild the command line without any of the flags the caller actually passed.
function Start-InteractiveConsole($Bound) {
    # Exclude is rebuilt rather than copied: the current session id has to join it, and emitting
    # the parameter twice would be an error rather than a merge.
    $excludeList = @($Exclude)
    if ($env:CLAUDE_CODE_SESSION_ID -and $excludeList -notcontains $env:CLAUDE_CODE_SESSION_ID) {
        $excludeList += $env:CLAUDE_CODE_SESSION_ID
    }

    $quoted = [System.Collections.Generic.List[string]]::new()

    # Always passed by name: a day count given as a bare leading number never reached
    # $PSBoundParameters, and the new console would silently fall back to the default.
    $quoted.Add('-Days')
    $quoted.Add([string]$Days)

    foreach ($name in $Bound.Keys) {
        if ($name -in 'Days', 'Exclude', 'ClaudeArgs') { continue }
        $value = $Bound[$name]
        if ($value -is [switch]) {
            if ($value.IsPresent) { $quoted.Add("-$name") }
            continue
        }
        if ($value -is [array]) {
            $quoted.Add("-$name")
            $quoted.Add((($value | ForEach-Object { Format-ShellArgument $_ }) -join ','))
            continue
        }
        $quoted.Add("-$name")
        $quoted.Add((Format-ShellArgument ([string]$value)))
    }
    if ($excludeList.Count -gt 0) {
        $quoted.Add('-Exclude')
        $quoted.Add((($excludeList | ForEach-Object { Format-ShellArgument $_ }) -join ','))
    }
    foreach ($arg in $ClaudeArgs) { $quoted.Add((Format-ShellArgument $arg)) }

    $shell = Get-TabShell
    $command = "& '{0}' {1}" -f $PSCommandPath, ($quoted -join ' ')
    $savedEnv = Clear-InheritedClaudeEnv
    try {
        if (Get-Command wt.exe -ErrorAction SilentlyContinue) {
            wt.exe -w $WindowName new-tab --title 'recover sessions' -d (Split-Path $PSCommandPath) $shell -NoLogo -NoExit -Command $command
        } else {
            Start-Process $shell -ArgumentList '-NoLogo', '-NoExit', '-Command', $command
        }
    } finally {
        Restore-InheritedClaudeEnv $savedEnv
    }
    Write-Host 'Opened a terminal tab with the session picker — choose there.' -ForegroundColor Cyan
}

function Get-TabShell {
    foreach ($candidate in 'pwsh', 'powershell') {
        $found = Get-Command $candidate -ErrorAction SilentlyContinue
        if ($found) { return $candidate }
    }
    throw 'No PowerShell host found on PATH.'
}

# The tab is launched through `pwsh -Command <string>`, so a forwarded argument carrying spaces
# or quotes has to survive one more round of parsing.
function Format-ShellArgument([string]$Value) {
    if ($Value -match "^[-\w./:=@]+$") { return $Value }
    return "'" + ($Value -replace "'", "''") + "'"
}

function Open-Session($Session, [string]$Shell, [bool]$UseWindowsTerminal, [string]$Window) {
    # A session still running in the background is reattached, not resumed: `claude --resume`
    # would not reach it. The forwarded flags stay out: they configure a session being started,
    # and that one is already running with its own.
    if ($Session.InBackground) {
        $resume = "claude attach $($Session.Id)"
    } else {
        $resume = "claude --resume $($Session.Id)"
        foreach ($arg in $ClaudeArgs) {
            $resume += ' ' + (Format-ShellArgument $arg)
        }
    }
    $title = '{0} {1}' -f (Split-Path $Session.Cwd -Leaf), $Session.Id.Substring(0, 8)

    if ($UseWindowsTerminal) {
        wt.exe -w $Window new-tab --title $title -d $Session.Cwd $Shell -NoLogo -NoExit -Command $resume
        # Tabs fired back to back at `-w 0` can race and land in windows of their own.
        Start-Sleep -Milliseconds 600
        return
    }
    Start-Process $Shell -WorkingDirectory $Session.Cwd -ArgumentList '-NoLogo', '-NoExit', '-Command', $resume
}

$projectRoot = Get-ClaudeProjectRoot
if (-not (Test-Path -LiteralPath $projectRoot)) {
    throw "Claude Code transcripts not found at $projectRoot. Set CLAUDE_CONFIG_DIR if yours live elsewhere."
}

# CLAUDE_CODE_SESSION_ID is set when the command runs inside Claude Code: that is how this
# session recognises, and skips, itself.
$excluded = @($Exclude) + @($env:CLAUDE_CODE_SESSION_ID) | Where-Object { $_ }
$alreadyOpen = Get-AlreadyOpenSessionId
$live = Get-LiveSession
$runningIds = [System.Collections.Generic.HashSet[string]]::new($live.Interactive)
$runningIds.UnionWith($live.Background)

# A subagent's own transcript sits under a 'subagents' folder, sometimes several levels deep
# (spawned from a workflow, it lands under subagents/workflows/<wf-id>/) — so the immediate
# parent's name is not always 'subagents'. Checking the whole path for that segment, at any
# depth, catches those too instead of only the direct case.
$allTranscripts = Get-ChildItem $projectRoot -Recurse -Filter *.jsonl -File |
    Where-Object { $_.FullName -notmatch '[\\/]subagents[\\/]' }
$candidates = $allTranscripts | Where-Object { $_.LastWriteTime -gt $From }

# Loaded against every transcript on disk, not just $candidates, so a session declined outside
# today's -Days window is not mistaken for one that no longer exists and pruned from memory.
$deselectedPath = Get-DeselectionStorePath
$deselected = Get-DeselectedIds $deselectedPath
$prunedDeselected = Get-PrunedDeselection $deselected @($allTranscripts.BaseName)
if ($prunedDeselected.Count -ne $deselected.Count) { Save-DeselectedIds $deselectedPath $prunedDeselected }
$deselected = $prunedDeselected

# The arrangement confirmed last time is where this run starts, -DryRun's listing included. A
# -Grouping or -Order on the command line wins over it for this run.
$optionsPath = Get-OptionsStorePath
$rememberedOptions = Get-RememberedOptions $optionsPath
if (-not $PSBoundParameters.ContainsKey('Grouping') -and $rememberedOptions.Grouping) { $Grouping = $rememberedOptions.Grouping }
if (-not $PSBoundParameters.ContainsKey('Order') -and $rememberedOptions.Order) { $Order = $rememberedOptions.Order }

$found = @(foreach ($f in $candidates) {
    $s = Get-WorkedSession $f
    if ($s) { $s }
})

# Over every session found, open ones included: a fork already open in a tab still means the
# transcript it left behind is not worth reopening.
$successors = Get-ForkSuccessor $found $runningIds

$skipped = [System.Collections.Generic.List[string]]::new()
$superseded = [System.Collections.Generic.List[string]]::new()
$worked = foreach ($s in $found) {
    if ($excluded | Where-Object { $s.Id.StartsWith($_) }) { continue }
    if ($successors.ContainsKey($s.Id)) {
        $superseded.Add(('{0} -> {1}' -f $s.Id.Substring(0, 8), $successors[$s.Id].Substring(0, 8)))
        continue
    }
    if ($alreadyOpen -contains $s.Id -or $live.Interactive.Contains($s.Id) -or $live.Attached.Contains($s.Id)) {
        $skipped.Add($s.Id.Substring(0, 8))
        continue
    }
    if (-not $s.Cwd -or -not (Test-Path -LiteralPath $s.Cwd)) {
        Write-Warning "Skipping $($s.Id.Substring(0,8)): working directory is gone ($($s.Cwd))"
        continue
    }
    $s.InBackground = $live.Background.Contains($s.Id)
    $s
}

# The same session id can appear under more than one project directory when a conversation was
# carried into another working directory. Only the latest copy is worth reopening.
$worked = @($worked | Group-Object Id | ForEach-Object {
    $_.Group | Sort-Object LastSeen -Descending | Select-Object -First 1
})

# Most recent first: that's what the picker shows top-of-list. Launch order is unaffected — it's
# decided separately by Sort-ForLaunch/-Order once the picker (or -All/-Include) settles $worked.
$worked = @($worked | Sort-Object LastSeen -Descending)

if ($Include.Count -gt 0) {
    $worked = @($worked | Where-Object { $id = $_.Id; $Include | Where-Object { $id.StartsWith($_) } })
}

# Choosing is the default. -All skips the list, and so does naming the sessions with -Include,
# which is already a choice made.
$interactive = -not $All -and -not $DryRun -and $Include.Count -eq 0

# A session closed with /done stays in the picker, unticked, so it can still be brought back
# by hand. Without the picker nobody would get that chance, so -All and -DryRun leave it out —
# but naming it with -Include is a choice made, and wins over the closing.
$closedIds = @()
if (-not $interactive -and $Include.Count -eq 0) {
    $closedIds = @($worked | Where-Object Closed | ForEach-Object { $_.Id.Substring(0, 8) })
    $worked = @($worked | Where-Object { -not $_.Closed })
}

Write-Host ("Sessions worked on since {0}: {1}" -f $From.ToString('yyyy-MM-dd HH:mm'), $worked.Count) -ForegroundColor Cyan
if ($skipped.Count -gt 0) {
    Write-Host ("Already open, left alone: {0}" -f (($skipped | Select-Object -Unique) -join ', ')) -ForegroundColor DarkYellow
}
if ($superseded.Count -gt 0) {
    Write-Host ("Left behind by a fork, the conversation goes on in the second: {0}" -f (($superseded | Select-Object -Unique) -join ', ')) -ForegroundColor DarkYellow
}
if ($closedIds.Count -gt 0) {
    Write-Host ("Closed with /done, left alone: {0}" -f ($closedIds -join ', ')) -ForegroundColor DarkYellow
}
if ($worked.Count -eq 0) { return }

if ($interactive) {
    if ([Console]::IsInputRedirected) {
        Start-InteractiveConsole $PSBoundParameters
        return
    }
    # Closed sessions are not offered to the deselection memory: they start unticked anyway, and
    # remembering them would leave one unticked even after a new prompt has reopened it.
    $shown = @($worked | Where-Object { -not $_.Closed })
    $picked = Invoke-SessionPicker $worked $deselected
    # $null means cancelled — nothing was decided, so memory is left alone. An empty but non-null
    # result means every session was deliberately unticked, which is still a decision to remember.
    if ($null -ne $picked) {
        Save-DeselectedIds $deselectedPath (Get-UpdatedDeselection $shown $picked $deselected)
    }
    $worked = $picked
    if (-not $worked -or $worked.Count -eq 0) {
        Write-Host 'Nothing selected.' -ForegroundColor DarkYellow
        return
    }
}

# Sorted before it is printed, so -DryRun shows the order the tabs would actually open in.
$worked = Sort-ForLaunch $worked $Grouping $Order

$listWidth = [Math]::Max(60, (Get-ConsoleSize Width 120) - 1)
foreach ($s in $worked) {
    Write-Host ('  ' + (Format-SessionLine $s))
    Write-SessionSample $s $listWidth $SampleLines '            '
}
if ($ClaudeArgs.Count -gt 0) {
    Write-Host ("Each session starts with: {0}" -f ($ClaudeArgs -join ' ')) -ForegroundColor Yellow
}
if ($DryRun) { return }

if (-not $NoPrompt -and -not [Console]::IsInputRedirected) {
    $answer = Invoke-OptionsPrompt $worked $Grouping $Order
    if (-not $answer) {
        Write-Host 'Cancelled, nothing opened.' -ForegroundColor DarkYellow
        return
    }
    $Grouping = $answer.Grouping
    $Order = $answer.Order
    # Only a confirmed screen is a decision worth remembering: esc above, and -NoPrompt with a
    # one-off -Grouping, leave the store as it was.
    Save-RememberedOptions $optionsPath $Grouping $Order
    $worked = Sort-ForLaunch $worked $Grouping $Order   # the answers may have changed both
}

$shell = Get-TabShell
$useWindowsTerminal = [bool](Get-Command wt.exe -ErrorAction SilentlyContinue)
if (-not $useWindowsTerminal) {
    Write-Host ("Windows Terminal not found; opening {0} separate console windows..." -f $worked.Count) -ForegroundColor Yellow
} else {
    $windowCount = @($worked | ForEach-Object { Get-TargetWindow $_ $Grouping } | Select-Object -Unique).Count
    Write-Host ("Opening {0} tabs across {1} window(s) — {2}, {3}." -f
                $worked.Count, $windowCount, (Get-GroupingLabel $Grouping), (Get-OrderLabel $Order)) -ForegroundColor Cyan
}

$savedEnv = Clear-InheritedClaudeEnv
try {
    foreach ($s in $worked) {
        Open-Session $s $shell $useWindowsTerminal (Get-TargetWindow $s $Grouping)
    }
} finally {
    Restore-InheritedClaudeEnv $savedEnv
}
Write-Host 'Done.' -ForegroundColor Green
