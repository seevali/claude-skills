# The landing contract

How a mission-command worker lands before its turn cap instead of crashing into it. This file is the specification that `scripts/`, `agents/` and the repository-level `tests/mission-command/` implement; SKILL.md states the doctrine, this file states the mechanics. Written 2026-09-27 against Claude Code 2.1.283.

## Why a contract

A worker is a Claude Code sub-agent with `maxTurns` set. The harness stops it at the cap with **no final message**: the parent gets `error_max_turns` (headless) or a result marked *partial* (in-session), and the worker's Stop hook does not fire. Nothing in the harness tells a running agent how many turns it has used. So the worker cannot land on its own; the hooks below give it a gauge, a reserve in which only landing actions are allowed, and a gate that refuses a stop with work still on disk.

## Facts the contract rests on (observed 2026-09-27)

- **A turn is one model call.** One assistant message that issues three parallel tool calls is one turn. `--max-turns 3` ran exactly three assistant messages, then cut. Parallel tool calls are therefore the cheapest way to do more per turn.
- The harness's reported `num_turns` counts user-side messages (prompt plus tool results) and is not the number to gauge against; the model-call count is the count of **distinct `message.id` values on `type: "assistant"` lines** of the transcript.
- Frontmatter `hooks:` in an agent definition fire for that agent both in-session (Agent tool) and headless (`claude -p --agent`). `PostToolUse` `additionalContext` is visible to the model. A frontmatter `Stop` hook fires as `Stop` headless and as `SubagentStop` in-session.
- Hook input carries `session_id`, `transcript_path`, `cwd`, `agent_type`, `hook_event_name`, `tool_name`, `tool_input` and, only in-session, `agent_id`. No turn count, no token count.
- Transcript location. Headless: `transcript_path` is the worker's own transcript. In-session: the worker's transcript is `${transcript_path%.jsonl}/subagents/agent-${agent_id}.jsonl`.
- **The transcript lags the current turn by one message.** When PreToolUse, PostToolUse or Stop fires during turn N, the transcript holds the assistant lines of turns 1..N−1 only; the current turn's line is written after its tools finish. So the turn the model is in is `distinct assistant ids + 1`, in every hook. (Live probe 2026-09-27: the first tool result read "turn 0 of 10", and a nine-turn worker's last gauge reading was 7.) A turn with no tool call (text only) produces no gauge line, so consecutive gauge readings may skip a number.
- Headless `--max-turns` overrides the definition's `maxTurns`; headless does not honor the definition's `effort` (a definition saying `low` ran at `high`), so the launcher passes `--effort`. Headless does honor the definition's `model`.
- A headless run starts in the worktree, so it finds only **global** agent definitions (`~/.claude/agents/<name>.md`) and plugin-scoped ones; a definition in a project's `.claude/agents/` is invisible to it. Worker definitions used headless live in the plugin, or in `~/.claude/agents/` (`$CLAUDE_CONFIG_DIR/agents/` when that variable is set).
- **A plugin ignores the `hooks` key in its agents' frontmatter** (observed 2026-11-07: two workers with the same brief and dispatch, one the plugin's `mission-command:mc-worker-sonnet`, one the user-level copy `mc-worker-sonnet`; the plugin worker wrote no gauge file, saw no gauge text and met no stop gate, the copy did all three). So the plugin registers the same three commands in `hooks/hooks.json`, which Claude Code honours for every session where the plugin is enabled, and the frontmatter hooks serve only copies installed outside a plugin by `mc-install-agents.sh`. In-session, a worker's stop at plugin level is the `SubagentStop` event; headless (the worker is its session's main agent) it is `Stop`; `hooks.json` registers the stop gate under both and the script treats them alike.
- **A skill folder is a plugin.** A folder under `~/.claude/skills/` or a project's `.claude/skills/` that carries `.claude-plugin/plugin.json` loads as the plugin `<name>@skills-dir`, hooks, agents and MCP servers included (Claude Code skills documentation, read 2026-11-07; observed on Claude Code 2.1.319, where `claude plugin list` shows `mission-command@skills-dir` for a symlinked `~/.claude/skills/mission-command` and the `mission-command:mc-worker-*` agents exist). So `npx skills` and a manual copy give the plugin route, the same as the marketplace, and `mc-install-agents.sh` is only for a copy that is not a plugin; it refuses while `claude plugin list` shows the plugin. Until 1.4.0 the docs sent every skills-folder install through the installer, which gave the user-level workers every hook twice (frontmatter and `hooks.json`). A project-level folder loads as a plugin only after the workspace trust dialog is accepted, and managed settings can block skills-directory plugins. Changes to `hooks/` and `agents/` take effect after `/reload-plugins` or a new session; `SKILL.md` text reloads live.
- In-session, a worker's `cwd` is the conductor's cwd, not its worktree. The dispatch file therefore names the worktree explicitly, and the hooks find the dispatch file through the prompt, not through `cwd`.

## Files

### The dispatch file

Written by the conductor before launch, one per worker, anywhere on disk (by convention in the operation's `returns/` folder as `<unit>.dispatch.json`). The hooks read it on every call, so it stays small.

```json
{
  "unit": "W-12",
  "agent": "mission-command:mc-worker-opus",
  "worktree": "/abs/path/to/worktree",
  "return_file": "/abs/path/to/returns/W-12.md",
  "tracker": "/abs/path/to/TRACKER.md",
  "cap": 40,
  "reserve": 6,
  "gate": "pnpm --dir /abs/path/to/worktree typecheck && pnpm --dir /abs/path/to/worktree test",
  "permission_mode": "bypassPermissions",
  "owns": ["src/billing", "tests/billing/*.test.ts"],
  "base": "3f2a9c1e0b7d4a6f8c5e2d1b0a9f8e7d6c5b4a39"
}
```

- `cap` is copied from the agent definition's `maxTurns` by `mc-dispatch.sh`; the definition is the number's only home. A headless launch passes the same number as `--max-turns`.
- `reserve` is the number of turns at the end in which only landing actions are allowed. Default 6.
- `gate` is the deterministic gate `mc-land.sh` runs; empty string means none.
- `agent` is the `--agent` name the dispatch was written for (since 1.5.0, 2026-11-14). No hook reads it; `mc-land.sh` copies it into the outcome row.
- `owns` (since 1.5.0, optional) is the list of paths this unit may change, as git pathspecs relative to `worktree`: a directory, a file, or a glob. No hook enforces it while the worker runs; `mc-land.sh` checks it afterwards against `base`. Why afterwards and not in a hook: a worker has Bash, so a PreToolUse check on Edit and Write would miss every file a shell command writes, while the committed diff misses nothing.
- `base` (since 1.5.0) is the worktree's `HEAD` when `mc-dispatch.sh` ran, the commit the unit starts from. Absent when the worktree was not a git repository at dispatch.
- `tracker` is optional; when present it is a second file the worker may write in the reserve.
- `landing` is `"commit"` (default) or `"return-only"`. A read-only unit (inventory, review, a dossier) lands with the return file alone: the reserve then allows only the return file and tracker, and the stop gate checks only the return file.
- `scope` is an optional array of paths, relative to `worktree`, that the stop gate's dirty check is limited to (`git status --porcelain -- <scope...>`). Default: the whole worktree. Use it when the worktree is a shared checkout with unrelated dirt.

### The prompt header

The first line of every worker's prompt is:

```
MC_DISPATCH=/abs/path/to/W-12.dispatch.json
```

The hooks discover the dispatch file by reading the first `user` line of the worker's transcript and extracting that token. A worker whose prompt has no `MC_DISPATCH=` line runs with the hooks inert (exit 0, no output); the definitions therefore stay usable for ad-hoc dispatches.

### The return file

The worker's report, at `return_file`. The worker creates it on its first turn and keeps it real as it goes. It may live inside or outside the worktree. Required shape:

```
# Return: W-12

## Return
<decisions with their why, changes with their proof, commands and counts — real content>

## Landing
<appended by mc-land.sh only, which the conductor runs after every return>
```

The stop gate's rule for "filled" is under the stop gate below.

### The gauge file

`<dispatch file>.gauge`, maintained by the gauge hook. Overwritten on every tool call with one line:

```
turns=17 cap=40 reserve_at=35 updated=2026-09-27T10:11:12Z
```

Only that first line is rewritten on each call. Any hook event worth recording (a stop-gate block, a release, an internal error) is appended below it, prefixed `event:`, and survives later rewrites. The conductor and `mc-land.sh` read this file for the true turn count; they never trust the worker's own report of it.

### Hook scratch

`${MC_HOOK_TMP:-/tmp/mc-hooks}/<key>.*` where `<key>` is `agent_id` when present else `session_id`. Used for the cached dispatch path and `errors.log`. Safe to delete at any time.

## The hooks

All three are shell scripts under `scripts/`, read hook JSON on stdin, need only `bash`, `jq`, `git`, and must finish in well under 100 ms on an 800 KB transcript. On any internal error they exit 0 with no output (stderr included: every helper call is redirected) and append `event: error <what>` to the gauge file if the dispatch is known; when `jq` itself is missing they append one line to `${MC_HOOK_TMP:-/tmp/mc-hooks}/errors.log` instead, so an unguarded fleet is at least visible. A hook must never fail a tool call by accident. `MC_HOOKS_OFF=1` in the environment makes all three inert.

Shared library `scripts/mc-hook-lib.sh` (sourced) provides: `mc_read_input` (stdin into `$MC_IN`), `mc_key`, `mc_transcript` (per the facts above), `mc_dispatch` (cached discovery), `mc_turns` (distinct assistant message ids in the transcript), `mc_field <name>` (dispatch field), `mc_gauge_write`, `mc_gauge_event`, and `mc_norm_path` (the one path normaliser: a Windows-form path goes through `cygpath -u` when `cygpath` exists, as under Git Bash, then every path goes through `realpath -m`; every path the hooks and the conductor scripts compare or join passes through it, and the conductor scripts source the library for it).

### 1. Gauge (`mc-gauge.sh`, PostToolUse, matcher `""`)

Let `T` = the turn the model is in (`distinct assistant ids in the transcript + 1`, per the lag fact above), `C` = cap, `R` = reserve, `S` = `C − R + 1` (first reserve turn). Writes the gauge file, then emits (for a `return-only` unit the same bands, with "commit what is on disk" and the git clause dropped, since no git is allowed):

- `T < S − 3`: `[mc] turn T of C. Reserve opens at turn S.`
- `S − 3 ≤ T < S`: `[mc] turn T of C. Reserve opens at turn S: land now — commit what is on disk, then fill '## Return' in <return_file>.`
- `T ≥ S`: `[mc] RESERVE: turn T of C. Only git add/commit/status/diff and the return file are allowed. Commit, fill '## Return', stop.`

as `{"hookSpecificOutput":{"hookEventName":"PostToolUse","additionalContext":"..."}}`.

### 2. Reserve (`mc-reserve.sh`, PreToolUse, matcher `""`)

When `T ≥ S`, allow only the landing set and deny everything else:

- `Bash`, in this order, each step denying on failure:
  1. **Heredocs.** Only a quoted-tag heredoc (`<<'TAG'` or `<<"TAG"`) is recognised, and only in the two landing forms: `git commit -F - <<'TAG'` (the opener is the last token of its segment) and `git commit -m "$(cat <<'TAG' … TAG)"`. Their bodies are stripped before any other check. A body ends at the first line that, after trimming, *starts with* the tag (bash itself ends a `$(cat <<'TAG'` body at `TAG)`), and whatever follows the tag on that line is scanned as command text like any other; the scanner must never end a body later than bash would, because the text after the real end is what bash executes. Any other occurrence of `<<` (an unquoted tag, a `<<` inside a quoted string, a heredoc on any other command) is denied: bash expands `$(...)` inside an unquoted body, and a `<<` inside quotes is not a heredoc at all.
  2. **Split** the remainder on `&&`, `||`, `;`, `|`, `&` and newlines outside quotes. Every segment must match `^\s*git(\s+-C\s+\S+)?\s+(add|commit|status|diff|log|rev-parse|show)\b`.
  3. **No escape hatches** in any segment: command substitution (`$(`, backticks) other than the recognised `$(cat <<'TAG'` opener, process substitution (`<(`, `>(`), unquoted redirections (`>`, `>>`, `<` other than the recognised `<<`), and the `--output` option of `diff`/`log`/`show` (any abbreviation). Two stderr forms are allowed because workers add them by habit and they cannot write a file: `2>&1` and `2>/dev/null`.
  4. **The repository is the worktree.** A `-C <dir>` is accepted with surrounding single or double quotes and a leading `~` (both are normalised before resolving) and must resolve to `worktree`; any other directory is denied. A segment with no `-C` is allowed only when the hook input's `cwd` resolves to the worktree; otherwise it is denied with a reason that says to use `git -C <worktree>`, because an in-session worker's `cwd` is the conductor's checkout and a bare `git add -A` there stages the whole superproject.
  A reserve command longer than 2,000 bytes is denied with a reason that says to put the message in `git commit -F - <<'EOF'` (the quote-aware scanner is linear in bash and a long inline `-m` message takes it past the time budget; the heredoc path is fast). For a `return-only` unit every `Bash` call is denied. The denial reason names the allowed forms so a worker does not spend reserve turns guessing: `git -C <worktree> add …`, `git -C <worktree> commit -m "…"`, `git -C <worktree> commit -F - <<'EOF'`, `git -C <worktree> commit -m "$(cat <<'EOF' … EOF)"`.
- `Read`, `Write`, `Edit`: `tool_input.file_path` resolves (realpath, or plain string compare when the file does not exist yet) to `return_file` or `tracker`.

Denial output: `{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":"[mc] Reserve: turn T of C. Only landing actions are allowed: <the forms above>, and Read/Write/Edit of <return_file>. Commit what is on disk, fill '## Return', then stop."}}` (return-only: without the git clauses). Before `S`, with no dispatch, or with a dispatch missing `worktree` or `return_file` (an internal error, logged as an `event: error` to the gauge file when it can be located, once per worker rather than on every call), the hook exits 0 silently: a broken dispatch must never deny a worker its landing.

`T` here is the same `distinct assistant ids + 1` as in the gauge; the live probe of 2026-09-27 showed the lag applies to PreToolUse as well.

### 3. Stop gate (`mc-stop-gate.sh`; Stop in frontmatter and headless, SubagentStop at plugin level in-session; matcher none)

With a dispatch known and both `worktree` and `return_file` present (otherwise: inert, `event: error` in the gauge file), check two things: `git -C <worktree> status --porcelain [-- <scope>]` is empty (untracked files count as dirty; a failing `git status` is an `event: error`, not dirt), and `## Return` is filled per the return-file rule. If either fails and `stop_hook_active` is false, output `{"decision":"block","reason":"[mc] Not landed: <dirty worktree: N paths | '## Return' is empty or placeholder>. <Commit everything on disk | Fill '## Return' in <return_file> | Commit everything on disk and fill '## Return' in <return_file>>, then stop."}`, where the instruction names only the check that failed (so a `return-only` unit, whose worktree is never checked, is never told to commit; until 1.3.1 the reason always said both), and append `event: stop-gate blocked (<what>)` to the gauge file. On the stop that follows a block the harness sets `stop_hook_active` to true; the gate then re-checks once and never blocks again: landed now → exit 0 silently; still not landed → exit 0 and append `event: stop-gate released, still unlanded (<what>)` so the conductor sees it. There is no block counter: one block, one re-check.

The return-file rule: a content line is a non-blank line under a `## Return` heading, before the next `#`/`##` heading, that is not itself a heading (`#…`). A repeated `## Return` heading reopens the section rather than ending it, so every `## Return` section in the file counts as one: a worker that appends a second `## Return` block instead of filling the skeleton is read by its content, not as empty (until 1.3.1 the second heading ended the first, empty, section). `## Return` is filled when at least three content lines exist and none is a placeholder. A placeholder is a line that is wholly `<…>`, contains `_fill_`, or starts (after optional list or quote markers: brackets, dashes, asterisks, `>`, backticks, digits with a dot, whitespace; any case) with `TBD` or `TODO` as a whole word (`TODO:` and `[TBD]` are placeholders; `Todoist sync fixed` is not).

## Conductor scripts

### `mc-dispatch.sh`

```
mc-dispatch.sh --unit W-12 --agent mc-worker-opus --worktree DIR --return FILE [--tracker FILE] [--gate "CMD"] [--reserve 6] [--cap N] [--landing commit|return-only] [--scope PATH ...] [--owns PATHSPEC ...] [--permission-mode MODE] --out FILE
```

Reads `maxTurns:` from `<cwd>/.claude/agents/<agent>.md`, else the copy shipped in the skill's `agents/` (a `plugin:agent` name by its last segment), else `<config dir>/agents/<agent>.md` where the config dir is `$CLAUDE_CONFIG_DIR` or `~/.claude`; `--cap` overrides; exits 2 when no cap can be found. Refuses an `--out` or `--return` path containing whitespace (the `MC_DISPATCH=` token is read up to the first space). Records `--agent` as `agent`, every `--owns` as `owns`, and the worktree's `HEAD` as `base`. Writes the dispatch JSON to `--out`, creates the return file with the required skeleton if absent, and prints the prompt header line `MC_DISPATCH=<out>` so the conductor pastes it.

### `mc-land.sh <dispatch.json>`

The conductor's one command after every worker returns, capped or not (until 1.5.0 it was run only for a capped worker, which left the gate result of every other worker resting on that worker's own report). In the worktree: if dirty (within `scope` when set), `git add -A [-- <scope>] && git commit -q -m "wip(<unit>): capped worker's leftovers, unreviewed"`; read `turns` from the gauge file; if `gate` is non-empty, run it in the worktree with output to `<dispatch dir>/<unit>.gate.log`; append a `## Landing` section to the return file (date, turns, leftover commit hash or `clean`, gate exit code and log path, files outside `owns`); append one outcome row to `<dispatch dir>/outcomes.tsv`; when the return file is inside the worktree, commit that append too as `land(<unit>): landing record`; print one summary line. Idempotent: when `## Landing` already exists it neither commits, nor runs the gate, nor appends to either file; it prints the existing summary. Never pushes, never touches the tracker.

**The owns check.** With `owns` and `base` both in the dispatch, the script takes `git diff --name-only <base> HEAD` (after the leftovers commit, so a capped worker's leftovers are included), removes the files matching the `owns` pathspecs, and removes the return file and the tracker when they live inside the worktree, since those are the worker's to write. What remains is listed in `## Landing` as `- outside owns: 2 (tests/a.test, ci/build.yml)`, or `- outside owns: none`; without `owns` or `base` the line is `- outside owns: not checked (no owns or no base in the dispatch)`. The summary line ends `outside=<count|unchecked>`. The script reports and never reverts: a file outside `owns` is a blocker for the conductor to rule on (SKILL.md, "The gate is part of the diff"). Only committed changes are compared; uncommitted dirt outside `scope` is left alone and stays out of the list.

**The outcome row.** One tab-separated line per dispatch in `<dispatch dir>/outcomes.tsv`, with a header line written when the file is new: `date`, `unit`, `agent`, `version` (from the skill's `.claude-plugin/plugin.json`), `turns` (gauge file), `cap`, `ended`, `gate` (exit code or `none`), `outside_owns` (count or `unchecked`), `leftovers`. `ended` is `cap` when the gauge reached the cap; `unlanded` when the worker stopped short of the cap but left work this script had to commit, or the gauge file records `stop-gate released, still unlanded`; otherwise `landed`. Every field comes from the dispatch, the gauge file, git or the gate run, never from the worker's return. A unit dispatched twice has two rows, which is how retries are counted. A stall (a worker that stops making progress without ending) is not visible to this script; the conductor records it from the harness.

### `mc-run.sh <dispatch.json> <agent> <brief-file>`

Headless launcher for unattended fleets. Reads `cap` and `permission_mode` from the dispatch and `model`/`effort` from the agent definition: the copy shipped in the skill's `agents/` when the agent is one of ours (so a plugin install reads nothing outside the plugin; a note on stderr says when the user-level copy a skills-folder install needs is missing), else `<config dir>/agents/<agent>.md` (`$CLAUDE_CONFIG_DIR`, else `~/.claude`). A headless run starts in the worktree and cannot see a project's `.claude/agents/`; the script exits 2 with that message when the definition is only there. `--dry-run` prints the command instead of running it. It then runs from the worktree:

```
claude -p "MC_DISPATCH=<dispatch>
Read the brief at <brief-file> and work it." \
  --agent <agent> --max-turns <cap> --effort <effort> \
  --output-format json --strict-mcp-config --mcp-config '{"mcpServers":{}}' \
  --disable-slash-commands --permission-mode <mode> < /dev/null
```

Output JSON goes to `<dispatch dir>/<unit>.run.json`; the script prints `subtype`, `num_turns` and the gauge line, and exits 3 on `error_max_turns`. A loop calls `mc-land.sh` after every run; the exit code only tells it whether to dispatch a fresh worker on the remainder.

## Agent definitions

`agents/mc-worker-opus.md` and `agents/mc-worker-sonnet.md` carry the three hooks in their frontmatter, and `hooks/hooks.json` registers the same three at plugin level: `PreToolUse` (reserve) and `PostToolUse` (gauge) with an empty matcher, and the stop gate under both `Stop` and `SubagentStop`. Which registration reaches a worker follows the install route (facts above): any install that loads as a plugin, the marketplace or a skill folder under `~/.claude/skills/` or `.claude/skills/`, is guarded by `hooks.json` and addresses the workers as `mission-command:<name>`; only a copy that is not a plugin needs `mc-install-agents.sh`, which copies the definitions to the user level, where frontmatter hooks run. Never both: a worker reached by both routes gets every hook twice, and the installer refuses while the plugin is listed. Plugin hooks run in every session where the plugin is enabled, so the inert path is part of the contract: a hook that finds no `MC_DISPATCH=` token in the session's first user line caches that per session key (an empty `$MC_TMP/<key>.dispatch`) and exits with no output; measured 2026-11-07 on WSL 2 at about 19 ms per call for each of the three once cached. Every hook entry carries `shell: bash` and its command is `"${CLAUDE_PLUGIN_ROOT}/scripts/mc-hook.sh <gauge|reserve|stop-gate>"` (in `hooks.json` the placeholder is double-quoted inside the command string, because `claude plugin validate` warns about an unquoted one there), which runs the **wrapper**, never a hook script directly. The shipped definitions reference `${CLAUDE_PLUGIN_ROOT}` and work as-is under any plugin install, headless included (`--agent mission-command:<name>`); for a copy that is not a plugin, run `scripts/mc-install-agents.sh` once, which copies them to `~/.claude/agents/` (`$CLAUDE_CONFIG_DIR/agents/` when set) with the path filled in. Why this form: on Windows the harness runs `command:` strings through Git Bash when Git for Windows is installed and otherwise through PowerShell, which does not run a bash script; `shell: bash` forces Git Bash, so a missing Git Bash fails visibly instead of falling through to PowerShell. The path is spelled literally as `${CLAUDE_PLUGIN_ROOT}/scripts/…` and the wrapper is run directly, with no `bash` prefix, because Anthropic's plugin-directory validator follows only that form; so the wrapper's executable bit and shebang are load-bearing (git records every script in `scripts/` as 100755). The wrapper is the only file a definition points at and is never edited in a fix pass: it honours `MC_HOOKS_OFF`, runs `bash -n` on the real script, runs it in a child bash with stdin passed through, prints its stdout only when it exited 0, logs anything else to `errors.log`, and always exits 0. Reason (2026-09-27): a fix worker's half-edited reserve script had a parse error; bash exits 2 on a parse error, the harness reads exit 2 from PreToolUse as a denial, and the worker was locked out of every tool including the one it needed to repair the file. With the wrapper, a broken hook script degrades to an unguarded worker plus a log line, never to a locked session. Project-level frontmatter hooks run only after the workspace trust dialog is accepted once for that folder. The harness reloads agent definitions when their files change, so an edited definition is live for the next dispatch in the same session; a session that edits the hook scripts themselves runs its workers under `MC_HOOKS_OFF=1` or from a copy, since the installed skill is a symlink to the working tree.

## Tests

`tests/mission-command/run.sh` (in the repository root, outside the installed skill folder) builds a temporary git repository as the worktree, a synthetic transcript with a chosen number of distinct assistant message ids, and a dispatch file, then feeds hook JSON on stdin and asserts on stdout, the gauge file and exit codes. It must cover: gauge text at each of the three bands; reserve allow/deny for each landing action and for a compound `git add -A && git commit`, a denied `pnpm test`, a denied `Edit` of a source file, an allowed `Write` of the return file; stop gate blocking on dirty, blocking on placeholder return, passing when clean and filled, releasing on the re-check after one block; hooks inert without `MC_DISPATCH`; `mc-land.sh` committing leftovers and appending `## Landing`; `mc-dispatch.sh` reading `maxTurns` from a definition; `hooks/hooks.json` parsing, registering exactly PreToolUse, PostToolUse, Stop and SubagentStop, every command being the wrapper by its `${CLAUDE_PLUGIN_ROOT}` path. It runs from the repository root with `bash tests/mission-command/run.sh` and prints one line per case and a final count. The refute cases from L-4 are covered too: the reserve denies a background `&`, process substitution, a `<<` inside a quoted message, unquoted-tag heredocs in both landing forms and a heredoc on any other command, unquoted `>`/`>>` redirections, `--output`, and a bare `git` from a `cwd` outside the worktree (whose reason names `git -C <worktree>`), and allows a quoted or `~`-prefixed `-C <worktree>`; hooks stay inert with an `event: error` on an unreadable dispatch or one missing `worktree` or `return_file`, print nothing on stderr with `PATH=/nonexistent`, and log one `errors.log` line without `jq`; the stop gate blocks once, then its `stop_hook_active` re-check releases with `event: stop-gate released, still unlanded` or passes silently once landed, and treats `TBD - later`, `TODO: write this`, `tbd`, `[TBD]` and heading-only sections as unfilled, reads a file with two `## Return` headings by their joint content, and tells a `return-only` worker only to fill the return while a commit-landing worker with both problems is told both; `mc-land.sh` is idempotent on a second run, commits its record when the return file is inside the worktree, and limits leftovers to `scope`; and the `mc-hook.sh` wrapper exits 0 silently with one `errors.log` line on a broken target and passes stdin through to the real hook; `mc-install-agents.sh` refuses (exit 2, nothing written) when a stand-in `claude plugin list` on `PATH` shows `mission-command@`, writes when it shows nothing, and writes under `--force` regardless. Since 1.5.0: `mc-dispatch.sh` records `owns`, `agent` and the worktree's `HEAD` as `base`, and writes no `owns` key without `--owns`; `mc-land.sh` lists a test file changed outside `owns` while a file with a space in its name inside `owns` does not count, reports `none` when the return file and tracker inside the worktree are the only other changes, says `not checked` without `owns`, writes a header and one outcome row with `ended` as `cap`, `landed` or `unlanded`, and adds no second row on a second run.

## Antigravity CLI (agy) Support

Mission Command supports Antigravity CLI (`agy`) natively alongside Claude Code while preserving full Claude Code compatibility.

- **Packaging & discovery**: `.antigravity-plugin/plugin.json` declares the native AGY plugin manifest (strict `additionalProperties: false` schema), and the root `hooks.json` registers the plugin's lifecycle hooks under the `"mission-command"` top-level key using `./scripts/mc-hook.sh` (AGY runs plugin/agent hook commands with CWD equal to the folder containing `hooks.json`, so no `${PLUGIN_ROOT}` expansion is needed; native AGY plugins do not stage `hooks/hooks.json`). `hooks.json` uses AGY's required mixed event shape: `PreInvocation` and `Stop` are flat arrays of `{type, command}` handler objects, while `PreToolUse` and `PostToolUse` are nested `{matcher, hooks: [...]}` groups; a nested entry under `PreInvocation`/`Stop` causes `agy` to drop the entire `hooks.json` (logged only, exit 0), whereas a flat entry under `PreToolUse`/`PostToolUse` is ignored while the remaining hooks load.
- **Agent definitions**: `agy/agents/mc-worker-pro.md` (`model: pro`) and `agy/agents/mc-worker-flash.md` (`model: flash`) use AGY's custom-agent frontmatter (`excludeDefaultComponents: true`, `mainAgent: true`, `subagent: true`, `tools: [read_file, edit_file, write_file, run_command, send_message]`). Turn caps live in an HTML comment (`<!-- mc-max-turns: 40 -->` / `<!-- mc-max-turns: 30 -->`) immediately after the frontmatter closing `---`, so `mc-dispatch.sh --harness agy` reads the cap without violating AGY's strict frontmatter validator. Because the shared `agents/` directory contains Claude Code's workers (`mc-worker-opus.md`, `mc-worker-sonnet.md`), `agy plugin validate` reports 2 expected frontmatter errors on those files (`components.agents: 0`) and 1 expected warning on `hooks/hooks.json` while loading `SKILL.md` and root `hooks.json`. AGY users therefore install `agy/agents/*.md` into `$AGY_CONFIG_DIR/agents/` (else `~/.gemini/config/agents/`) via `mc-install-agents.sh --harness agy`; the installer omits `hooks:` injection when `agy plugin list` already shows `mission-command` (avoiding double hooks) and injects `hooks: [<root>/hooks.json]` for non-plugin setups.
- **Turn cap via `PreInvocation` (`mc-cap.sh`)**: AGY has no `maxTurns` frontmatter key, so `hooks.json` registers `./scripts/mc-hook.sh cap` on `PreInvocation`. `mc-cap.sh` increments a per-worker turn counter and emits `{"terminationBehavior":"terminate"}` once turns exceed the dispatch's cap, logging `cap <N>` in `.gauge`.
- **Hook wire protocol & tool mapping**: AGY passes camelCase fields on stdin (`conversationId`, `transcriptPath`, `lastUserInput`, `invocationNum`, `continuationActive`, `terminationReason`, `toolCall.name`, and `toolCall.args` including `CommandLine`, `Cwd`, `Path`) and expects strict protojson stdout: `{overwriteResult}` streamed on `PostToolUse` when `.result` is present; `{decision:"deny",reason}` on `PreToolUse` reserve; `{terminationBehavior:"terminate"}` on `PreInvocation` `mc-cap.sh`; and `{decision:"continue",reason}` on `Stop` gated by both `continuationActive` and our prior block marker. Note that a `Stop` hook returning `decision: "continue"` short-circuits later `Stop` hooks, so another plugin or agent hook continuing earlier skips `mc-stop-gate`. Tool names map from Claude Code's `Bash`/`Read`/`Write`/`Edit` to AGY's `run_command`, `read_file`, `write_file`, and `edit_file`.
- **Conductor scripts (`--harness agy`)**: `mc-install-agents.sh --harness agy` installs `agy/agents/*.md` for AGY setups; `mc-dispatch.sh --harness agy` reads `<!-- mc-max-turns: N -->` from AGY agent definitions; `mc-run.sh --harness agy` launches headless `agy -p` worker sessions. Because `agy -p --agent` ignores frontmatter `model:`, `mc-run.sh` resolves `--model` from `--model <id>` (CLI flag), an explicit non-tier `model:` in frontmatter, or `MC_AGY_MODEL_{FLASH,FLASH_LITE,PRO}` / `MC_AGY_MODEL` env vars (emitting a stderr warning on live runs when no model ID is resolved and the CLI default is used, rather than refusing to run). It maps `permission_mode` (`bypassPermissions|dontAsk` -> `--dangerously-skip-permissions`, `acceptEdits|accept-edits` -> `--mode accept-edits`, `plan` -> `--mode plan`, `default|auto` -> `--mode auto`), omits `--disable-slash-commands` for `permission_mode=plan` so AGY's internal `/plan` expansion runs, and notes that `accept-edits` and `auto` execute without interactive prompting in `-p` print mode.
