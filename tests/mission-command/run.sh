#!/usr/bin/env bash
# tests/mission-command/run.sh — the landing contract's cases (mission-command/references/landing.md, "Tests").
# bash tests/mission-command/run.sh   → one line per case, then "passed X failed Y".
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$HERE/../../mission-command/scripts"
T="$(mktemp -d "${TMPDIR:-/tmp}/mc-test.XXXXXX")"
trap 'rm -rf "$T"' EXIT
export MC_HOOK_TMP="$T/hooktmp"
ROOT_PLUGIN="$HERE/../../mission-command/.claude-plugin/plugin.json"
unset MC_HOOKS_OFF CLAUDE_CONFIG_DIR
PASS=0 FAIL=0

check() { # check NAME COMMAND...
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then echo "ok $name"; PASS=$((PASS + 1)); else echo "FAIL $name"; FAIL=$((FAIL + 1)); fi
}
has() { printf '%s' "$1" | grep -qF -- "$2"; }
hasnt() { ! printf '%s' "$1" | grep -qF -- "$2"; }
empty() { [ -z "$1" ]; }

# --- fixtures -----------------------------------------------------------------
# Fixture helpers run inside $(...), so unique names come from mktemp, not counters.
mk_wt() { # fresh git repo with one commit; prints its path
  local d; d="$(mktemp -d "$T/wt.XXXXXX")"
  git -C "$d" init -q && git -C "$d" config user.email t@t && git -C "$d" config user.name t \
    && git -C "$d" config commit.gpgsign false && echo base > "$d/base.txt" && git -C "$d" add -A && git -C "$d" commit -q -m base >/dev/null 2>&1
  printf '%s' "$d"
}
filled() { printf '# Return: W-1\n\n## Return\nDid the thing because of the reason.\nChanged foo.ts; test passed 12/12.\nCommand: bash tests/run.sh, 30 cases.\n' > "$1"; }
placeholder() { printf '# Return: W-1\n\n## Return\n<decisions with their why>\nStatus: TBD\n_fill_\n' > "$1"; }

mk_disp() { # mk_disp WORKTREE [EXTRA_JSON] → dispatch path; return file is <dir>/ret.md, tracker <dir>/TRACKER.md
  local dir; dir="$(mktemp -d "$T/d.XXXXXX")"
  jq -n --arg wt "$1" --arg rf "$dir/ret.md" --arg tr "$dir/TRACKER.md" --argjson x "${2:-{\}}" \
    '{unit:"W-1",worktree:$wt,return_file:$rf,tracker:$tr,cap:40,reserve:6,gate:"",permission_mode:"bypassPermissions"} + $x' > "$dir/W-1.dispatch.json"
  printf '%s' "$dir/W-1.dispatch.json"
}

# mk_transcript N [FILE] [DISPATCH] [array] — N assistant messages with distinct
# ids; every even message has two tool_use lines sharing its id (so a
# line count would be wrong). First user line carries MC_DISPATCH= unless
# DISPATCH is "-". "array" writes the prompt as text blocks.
mk_transcript() {
  local n="$1" f="${2:-$T/transcript.jsonl}" d="${3:-${DISP:-}}" form="${4:-string}" i prompt
  mkdir -p "$(dirname "$f")"; : > "$f"
  echo '{"type":"agent-setting","id":null}' >> "$f"
  if [ "$d" = "-" ]; then prompt="Read the brief and work it."; else prompt="MC_DISPATCH=$d
Read the brief and work it."; fi
  if [ "$form" = array ]; then
    jq -nc --arg p "$prompt" '{type:"user",message:{role:"user",content:[{type:"text",text:$p}]}}' >> "$f"
  else
    jq -nc --arg p "$prompt" '{type:"user",message:{role:"user",content:$p}}' >> "$f"
  fi
  for ((i = 1; i <= n; i++)); do
    printf '{"type":"assistant","message":{"id":"msg_%04d","role":"assistant","content":[{"type":"thinking","thinking":""}]}}\n' "$i" >> "$f"
    printf '{"type":"assistant","message":{"id":"msg_%04d","role":"assistant","content":[{"type":"tool_use","id":"tu_%da","name":"Bash","input":{}}]}}\n' "$i" "$i" >> "$f"
    printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_%da","content":"x"}]}}\n' "$i" >> "$f"
    if (( i % 2 == 0 )); then
      printf '{"type":"assistant","message":{"id":"msg_%04d","role":"assistant","content":[{"type":"tool_use","id":"tu_%db","name":"Read","input":{}}]}}\n' "$i" "$i" >> "$f"
      printf '{"type":"user","message":{"role":"user","content":[{"type":"tool_result","tool_use_id":"tu_%db","content":"y"}]}}\n' "$i" >> "$f"
    fi
  done
  printf '%s' "$f"
}

# hook EVENT SCRIPT TRANSCRIPT [TOOL] [TOOL_INPUT_JSON] [EXTRA_JSON] → stdout of the hook
# (fresh session id per call, so the dispatch cache never leaks between cases).
# A non-zero hook exit prints HOOK-EXIT-<rc>, which fails every assertion.
hook() {
  local sid; sid="$(basename "$(mktemp -u "$T/sess.XXXXXXXX")")"
  local ev="$1" sc="$2" tp="$3" tool="${4:-}" ti="${5:-{\}}" x="${6:-{\}}" in
  in="$(jq -nc --arg s "$sid" --arg tp "$tp" --arg ev "$ev" --arg tool "$tool" --argjson ti "$ti" --argjson x "$x" \
    '{session_id:$s,transcript_path:$tp,cwd:"/",agent_type:"mc-worker-opus",hook_event_name:$ev}
     + (if $tool != "" then {tool_name:$tool,tool_input:$ti} else {} end) + $x')"
  local out rc
  out="$(printf '%s' "$in" | bash "$S/$sc")"; rc=$?
  printf '%s' "$out"; [ "$rc" -eq 0 ] || printf 'HOOK-EXIT-%s' "$rc"
}
post() { hook PostToolUse mc-gauge.sh "$1" Bash '{"command":"ls"}'; }
pre_bash() { hook PreToolUse mc-reserve.sh "$1" Bash "$(jq -nc --arg c "$2" '{command:$c}')" "${3:-{\}}"; }
pre_file() { hook PreToolUse mc-reserve.sh "$1" "$2" "$(jq -nc --arg p "$3" '{file_path:$p}')"; }
stop() { hook Stop mc-stop-gate.sh "$1" "" '{}' "${2:-{\"stop_hook_active\":false\}}"; }
denied() { printf '%s' "$1" | jq -e '.hookSpecificOutput.permissionDecision == "deny" and .hookSpecificOutput.hookEventName == "PreToolUse"'; }
blocked() { printf '%s' "$1" | jq -e '.decision == "block" and (.reason | startswith("[mc] Not landed: "))'; }
ctx() { printf '%s' "$1" | jq -er '.hookSpecificOutput | select(.hookEventName == "PostToolUse") | .additionalContext'; }

# --- gauge ----------------------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
o="$(post "$(mk_transcript 10)")"
check "gauge band 1 text" [ "$(ctx "$o")" = "[mc] turn 11 of 40. Reserve opens at turn 35." ]
check "gauge file line" grep -qE '^turns=11 cap=40 reserve_at=35 updated=[0-9T:-]+Z$' "$DISP.gauge"
check "gauge counts ids not lines (10 ids, 25 assistant lines)" [ "$(grep -c '"assistant"' "$T/transcript.jsonl")" -eq 25 ]
o="$(post "$(mk_transcript 33)")"
check "gauge band 2 text" [ "$(ctx "$o")" = "[mc] turn 34 of 40. Reserve opens at turn 35: land now — commit what is on disk, then fill '## Return' in $RF." ]
o="$(post "$(mk_transcript 31)")"
check "gauge band 2 starts at S-3" has "$(ctx "$o")" "land now"
o="$(post "$(mk_transcript 30)")"
check "gauge band 1 ends at S-4" hasnt "$(ctx "$o")" "land now"
o="$(post "$(mk_transcript 34)")"
check "gauge band 3 text" [ "$(ctx "$o")" = "[mc] RESERVE: turn 35 of 40. Only git add/commit/status/diff and the return file are allowed. Commit, fill '## Return', stop." ]
o="$(post "$(mk_transcript 12 "$T/arr.jsonl" "$DISP" array)")"
check "gauge with array prompt content" has "$(ctx "$o")" "turn 13 of 40"
check "gauge keeps event lines" bash -c "echo 'event: x kept' >> '$DISP.gauge'; printf '%s' '$(jq -nc --arg tp "$T/arr.jsonl" '{session_id:"g-ev",transcript_path:$tp,hook_event_name:"PostToolUse",tool_name:"Bash",tool_input:{}}')' | bash '$S/mc-gauge.sh' >/dev/null; head -1 '$DISP.gauge' | grep -q '^turns=13' && grep -q '^event: x kept' '$DISP.gauge'"
mkdir -p "$T/main"; mk_transcript 7 "$T/main/sess/subagents/agent-a1.jsonl" "$DISP" >/dev/null
o="$(hook PostToolUse mc-gauge.sh "$T/main/sess.jsonl" Bash '{}' '{"agent_id":"a1"}')"
check "gauge finds in-session transcript via agent_id" has "$(ctx "$o")" "turn 8 of 40"

# --- reserve --------------------------------------------------------------------
TR="$(mk_transcript 33)"
check "reserve silent before S" empty "$(pre_bash "$TR" "pnpm test")"
TR="$(mk_transcript 36)"; INWT="$(jq -nc --arg c "$WT" '{cwd:$c}')"
for c in "git add -A" "git commit -m 'wip'" "git status" "git diff --stat" "git -C $WT log --oneline -3" "git rev-parse HEAD" "git show HEAD"; do
  check "reserve allows: $c" empty "$(pre_bash "$TR" "$c" "$INWT")"
done
check "reserve allows compound git add -A && git commit" empty "$(pre_bash "$TR" "git -C $WT add -A && git -C $WT commit -q -m \"fix: a; b | c\"" "$INWT")"
check "reserve allows git commit heredoc (-F -)" empty "$(pre_bash "$TR" "git commit -F - <<'EOF'
subject; with | separators
body && more
EOF" "$INWT")"
check "reserve denies git -C of a foreign directory" denied "$(pre_bash "$TR" "git -C $T add -A")"
check "reserve denies command substitution \$(...)" denied "$(pre_bash "$TR" "git commit -m \"\$(rm -rf src)\"")"
check "reserve denies backtick substitution" denied "$(pre_bash "$TR" "git commit -m \"\`rm -rf src\`\"")"
check "reserve allows commit heredoc idiom \$(cat <<'EOF' ...)" empty "$(pre_bash "$TR" "git commit -m \"\$(cat <<'EOF'
msg
EOF
)\"" "$INWT")"
check "reserve denies background & (finding 1)" denied "$(pre_bash "$TR" "git status & rm -rf src")"
check "reserve denies process substitution <( (finding 4)" denied "$(pre_bash "$TR" "git diff <(touch pwned)")"
check "reserve denies << inside a quoted message (finding 5)" denied "$(pre_bash "$TR" "git commit -m \"a <<EOF\"
rm -rf src
EOF")"
check "reserve denies unquoted-tag heredoc -F - (finding 6)" denied "$(pre_bash "$TR" "git commit -F - <<EOF
\$(touch pwned)
EOF")"
check "reserve denies unquoted-tag \$(cat <<EOF) (finding 6)" denied "$(pre_bash "$TR" "git commit -m \"\$(cat <<EOF
\$(touch pwned)
EOF
)\"")"
check "reserve denies a heredoc on another command" denied "$(pre_bash "$TR" "cat <<'EOF'
x
EOF")"
check "reserve denies \$(pnpm test) as commit message" denied "$(pre_bash "$TR" "git commit -m \"\$(pnpm test)\"")"
check "reserve denies pnpm test" denied "$(pre_bash "$TR" "pnpm test")"
check "reserve denial reason text" has "$(pre_bash "$TR" "pnpm test" | jq -r .hookSpecificOutput.permissionDecisionReason)" "[mc] Reserve: turn 37 of 40. Only landing actions are allowed: git -C $WT add …, git -C $WT commit -m \"…\", git -C $WT commit -F - <<'EOF', git -C $WT commit -m \"\$(cat <<'EOF' … EOF)\", and Read/Write/Edit of $RF. Commit what is on disk, fill '## Return', then stop."
check "reserve denies redirection > (finding 2)" denied "$(pre_bash "$TR" "git status > src/a.ts" "$INWT")"
check "reserve denies redirection >> (finding 2)" denied "$(pre_bash "$TR" "git status >> /etc/x" "$INWT")"
check "reserve denies --output (finding 3)" denied "$(pre_bash "$TR" "git log --output=src/a.ts -1" "$INWT")"
check "reserve allows 2>/dev/null after a git segment" empty "$(pre_bash "$TR" "git -C $WT status 2>/dev/null")"
check "reserve allows 2>&1 after a git segment" empty "$(pre_bash "$TR" "git -C $WT status 2>&1")"
check "reserve denies 2>x" denied "$(pre_bash "$TR" "git -C $WT status 2>x")"
check "reserve denies >/dev/null" denied "$(pre_bash "$TR" "git -C $WT status >/dev/null")"
check "reserve allows > inside a quoted message" empty "$(pre_bash "$TR" "git commit -m 'a > b'" "$INWT")"
check "reserve allows -C \"<worktree>\" (finding 7)" empty "$(pre_bash "$TR" "git -C \"$WT\" status")"
check "reserve allows -C '<worktree>' (finding 7)" empty "$(pre_bash "$TR" "git -C '$WT' status")"
check "reserve allows -C ~/<worktree> (finding 8)" empty "$(HOME="$(dirname "$WT")" pre_bash "$TR" "git -C ~/$(basename "$WT") status")"
o="$(pre_bash "$TR" "git add -A && git commit -m x")"
check "reserve denies bare git outside the worktree (finding 14)" denied "$o"
check "reserve bare-git reason names git -C <worktree>" has "$o" "use git -C $WT."
check "reserve denial reason contains -F -" has "$(pre_bash "$TR" "pnpm test")" "-F -"
check "reserve denies git add && pnpm test" denied "$(pre_bash "$TR" "git add -A && pnpm test")"
check "reserve denies git status; rm" denied "$(pre_bash "$TR" "git status; rm -rf src")"
check "reserve denies git push" denied "$(pre_bash "$TR" "git push")"
check "reserve denies Edit of a source file" denied "$(pre_file "$TR" Edit "$WT/base.txt")"
check "reserve denies Read of a source file" denied "$(pre_file "$TR" Read "$WT/base.txt")"
check "reserve allows Write of the return file" empty "$(pre_file "$TR" Write "$RF")"
check "reserve allows Write of the return file via .. path" empty "$(pre_file "$TR" Write "$(dirname "$RF")/../$(basename "$(dirname "$RF")")/ret.md")"
check "reserve allows Read of the return file" empty "$(pre_file "$TR" Read "$RF")"
check "reserve allows Edit of the tracker (not yet on disk)" empty "$(pre_file "$TR" Edit "$(dirname "$DISP")/TRACKER.md")"
check "reserve denies other tools" denied "$(hook PreToolUse mc-reserve.sh "$TR" Glob '{"pattern":"**"}')"
# second refute (L-4b)
check "reserve denies text after EOF) in a \$(cat body (L-4b finding 1)" denied "$(pre_bash "$TR" "git -C $WT commit --allow-empty -m \"\$(cat <<'EOF'
body
EOF)\"
touch $T/pwned1
EOF
)\"")"
check "reserve denies text after EOF ) in a \$(cat body (L-4b finding 1)" denied "$(pre_bash "$TR" "git -C $WT commit --allow-empty -m \"\$(cat <<'EOF'
body
EOF )\"
touch $T/pwned1
EOF
)\"")"
check "reserve allows the one-line EOF)\" end of a \$(cat body" empty "$(pre_bash "$TR" "git -C $WT commit -m \"\$(cat <<'EOF'
body
EOF)\"")"
check "reserve denies text after the tag in a -F - body" denied "$(pre_bash "$TR" "git -C $WT commit -F - <<'EOF'
body
EOF; touch $T/pwned1")"
LONG="$(head -c 2100 /dev/zero | tr '\0' a)"
IN2K="$(jq -nc --arg tp "$TR" --arg c "git -C $WT commit -m \"$LONG\"" '{session_id:"long-m",transcript_path:$tp,cwd:"/",hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:$c}}')"
t0=$(date +%s%N); o="$(printf '%s' "$IN2K" | bash "$S/mc-reserve.sh")"; ms=$(( ($(date +%s%N) - t0) / 1000000 ))
check "reserve denies a 2,100-byte -m message in under 100 ms (L-4b finding 2; ${ms} ms)" bash -c '[ "$2" -lt 100 ] && printf "%s" "$1" | jq -e ".hookSpecificOutput.permissionDecision == \"deny\"" >/dev/null' _ "$o" "$ms"
check "reserve long-command reason ends with the -F - sentence (L-4b finding 2)" bash -c '[[ "$1" == *"$2" ]]' _ "$(printf '%s' "$o" | jq -r .hookSpecificOutput.permissionDecisionReason)" "Put a long message in git -C $WT commit -F - <<'EOF'."
check "reserve allows a 2,100-byte -F - body (L-4b finding 2)" empty "$(pre_bash "$TR" "git -C $WT commit -F - <<'EOF'
$LONG
EOF")"

# --- path normaliser (Git Bash: a fake cygpath on PATH) ---------------------------
mkdir -p "$T/cyg"
cat > "$T/cyg/cygpath" <<'EOF'
#!/usr/bin/env bash
[ "$1" = -u ] && shift
p="${1//\\//}"
case "$p" in [A-Za-z]:/*) p="/$(printf '%s' "${p:0:1}" | tr A-Z a-z)${p:2}" ;; esac
printf '%s\n' "$p"
EOF
chmod +x "$T/cyg/cygpath"
norm_cyg() { ( PATH="$T/cyg:$PATH"; . "$S/mc-hook-lib.sh"; mc_norm_path "$1" ); }
check "mc_norm_path under cygpath: C:\\x\\y and C:/x/y become /c/x/y" bash -c '[ "$1" = /c/x/y ] && [ "$2" = /c/x/y ]' _ "$(norm_cyg 'C:\x\y')" "$(norm_cyg 'C:/x/y')"
check "mc_norm_path without cygpath is realpath -m" [ "$(. "$S/mc-hook-lib.sh"; mc_norm_path /a/b/../c)" = /a/c ]
CW="/c/Users/me/wt"; DC="$(mk_disp "$CW")"; TRC="$(mk_transcript 38 "$T/cyg.jsonl" "$DC")"
check "reserve under cygpath: -C C:/Users/me/wt is the worktree /c/Users/me/wt" empty "$(PATH="$T/cyg:$PATH"; pre_bash "$TRC" "git -C C:/Users/me/wt status")"
check "reserve under cygpath: cwd C:\\Users\\me\\wt is the worktree /c/Users/me/wt" empty "$(PATH="$T/cyg:$PATH"; pre_bash "$TRC" "git status" '{"cwd":"C:\\Users\\me\\wt"}')"
check "reserve without cygpath: cwd C:\\Users\\me\\wt is not /c/Users/me/wt (control)" denied "$(pre_bash "$TRC" "git status" '{"cwd":"C:\\Users\\me\\wt"}')"
PATH="$T/cyg:$PATH" bash "$S/mc-dispatch.sh" --unit W-C --agent none --cap 10 --worktree 'C:\Users\me\wt' --return "$T/rc/W-C.md" --out "$T/rc/W-C.json" >/dev/null 2>&1
check "mc-dispatch under cygpath: --worktree C:\\Users\\me\\wt written as /c/Users/me/wt" jq -e '.worktree == "/c/Users/me/wt"' "$T/rc/W-C.json"

# --- stop gate --------------------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; RF="$(dirname "$DISP")/ret.md"; TR="$(mk_transcript 20)"
filled "$RF"; echo new > "$WT/new.txt"
o="$(stop "$TR")"
check "stop gate blocks on dirty worktree" blocked "$o"
check "stop gate reports path count" has "$o" "dirty worktree: 1 paths"
git -C "$WT" add -A && git -C "$WT" commit -q -m done >/dev/null
placeholder "$RF"
o="$(stop "$TR")"
check "stop gate blocks on placeholder return" has "$o" "'## Return' is empty or placeholder"
filled "$RF"
check "stop gate passes when clean and filled" empty "$(stop "$TR")"
check "stop gate never blocks when stop_hook_active" empty "$(placeholder "$RF"; stop "$TR" '{"stop_hook_active":true}')"
# one block, then the stop_hook_active re-check releases with an event (finding 13)
IN="$(jq -nc --arg tp "$TR" '{session_id:"rel-1",transcript_path:$tp,hook_event_name:"Stop",stop_hook_active:false}')"
o1="$(printf '%s' "$IN" | bash "$S/mc-stop-gate.sh")"; o2="$(printf '%s' "$IN" | jq -c '.stop_hook_active = true' | bash "$S/mc-stop-gate.sh")"; rc2=$?
check "stop gate blocks once, then re-check releases (finding 13)" bash -c '[ -n "$1" ] && [ -z "$2" ] && [ "$3" -eq 0 ]' _ "$o1" "$o2" "$rc2"
check "stop gate blocked event in gauge file" grep -q "^event: .*stop-gate blocked ('## Return' is empty or placeholder)" "$DISP.gauge"
check "stop gate release event in gauge file (finding 13)" grep -q "^event: .*stop-gate released, still unlanded ('## Return' is empty or placeholder)" "$DISP.gauge"
check "stop gate blocks again on a fresh stop, no counter (finding 16)" blocked "$(printf '%s' "$IN" | bash "$S/mc-stop-gate.sh")"
filled "$RF"; nrel="$(grep -c 'released' "$DISP.gauge")"
check "stop gate re-check passes silently once landed (finding 16)" bash -c "[ -z '$(stop "$TR" '{"stop_hook_active":true}')' ] && [ \$(grep -c released '$DISP.gauge') -eq $nrel ]"
two='# Return: W-1\n\n## Return\nDid the thing because of the reason.\nChanged foo.ts; test passed 12/12.\n'
for ph in "TBD - later" "TODO: write this" "tbd" "[TBD]" "TODO:" "- tbd later" "* TODO" "**TODO** later" "1. TODO later" "\`TODO\` later" "> TODO later"; do
  printf "$two%s\n" "$ph" > "$RF"
  check "stop gate: '$ph' is a placeholder (finding 15)" blocked "$(stop "$TR")"
done
for ct in "Todoist sync fixed" "TBDx"; do
  printf "$two%s\n" "$ct" > "$RF"
  check "stop gate: '$ct' is content (whole-word rule)" empty "$(stop "$TR")"
done
printf '# Return: W-1\n\n## Return\n### Decisions\n### Changes\n### Commands\n' > "$RF"
check "stop gate: headings are not content lines (finding 15)" blocked "$(stop "$TR")"
printf '# Return: W-1\n\n## Return\nfixed the TODO in foo.ts\nwrote <return_file> into the prompt text\nall green\n' > "$RF"
check "stop gate accepts prose mentioning TODO and <...>" empty "$(stop "$TR")"
printf '# Return: W-1\n\n## Return\n\n## Return\nDid the thing because of the reason.\nChanged foo.ts; test passed 12/12.\nCommand: bash tests/run.sh, 30 cases.\n' > "$RF"
check "stop gate: a repeated '## Return' heading reopens the section (1.3.1)" empty "$(stop "$TR")"
printf '# Return: W-1\n\n## Return\nDid the thing because of the reason.\n\n## Notes\nignored here\n\n## Return\nChanged foo.ts; test passed 12/12.\nCommand: bash tests/run.sh, 30 cases.\n' > "$RF"
check "stop gate: split '## Return' sections count jointly, other sections do not" empty "$(stop "$TR")"
printf '# Return: W-1\n\n## Return\n<decisions with their why>\n\n## Return\nDid the thing because of the reason.\nChanged foo.ts; test passed 12/12.\nCommand: bash tests/run.sh, 30 cases.\n' > "$RF"
check "stop gate: a placeholder left in an earlier '## Return' section still blocks" blocked "$(stop "$TR")"
printf '# Return: W-1\n\n## Return\nDid the thing because of the reason.\n\n## Landing\nturns: 9\ncommit: abc\ngate: 0\n' > "$RF"
check "stop gate: '## Landing' lines are not return content" blocked "$(stop "$TR")"
filled "$RF"; echo dirt > "$WT/dirt.txt"
check "stop gate reason, dirty only: commit, no fill (1.3.1)" [ "$(stop "$TR" | jq -r .reason)" = "[mc] Not landed: dirty worktree: 1 paths. Commit everything on disk, then stop." ]
placeholder "$RF"
check "stop gate reason, dirty and empty: both" [ "$(stop "$TR" | jq -r .reason)" = "[mc] Not landed: dirty worktree: 1 paths; '## Return' is empty or placeholder. Commit everything on disk and fill '## Return' in $RF, then stop." ]
rm -f "$WT/dirt.txt"
check "stop gate reason, empty only: fill, no commit" [ "$(stop "$TR" | jq -r .reason)" = "[mc] Not landed: '## Return' is empty or placeholder. Fill '## Return' in $RF, then stop." ]

# --- landing: return-only -------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"landing":"return-only"}')"; RF="$(dirname "$DISP")/ret.md"; TR="$(mk_transcript 36)"
check "return-only: reserve denies git commit" denied "$(pre_bash "$TR" "git commit -m x")"
check "return-only: reserve allows Write of return file" empty "$(pre_file "$TR" Write "$RF")"
filled "$RF"; echo dirt > "$WT/dirt.txt"
check "return-only: stop gate ignores dirty worktree" empty "$(stop "$TR")"
placeholder "$RF"
check "return-only: stop gate still checks the return" blocked "$(stop "$TR")"
check "return-only: block reason never says commit (1.3.1)" [ "$(stop "$TR" | jq -r .reason)" = "[mc] Not landed: '## Return' is empty or placeholder. Fill '## Return' in $RF, then stop." ]

# --- scope ----------------------------------------------------------------------
WT="$(mk_wt)"; mkdir -p "$WT/unit" "$WT/other"; DISP="$(mk_disp "$WT" '{"scope":["unit"]}')"; RF="$(dirname "$DISP")/ret.md"; TR="$(mk_transcript 20)"
filled "$RF"; echo dirt > "$WT/other/x.txt"
check "scope: dirt outside the scope does not block" empty "$(stop "$TR")"
echo dirt > "$WT/unit/y.txt"
check "scope: dirt inside the scope blocks" has "$(stop "$TR")" "dirty worktree: 1 paths"

# --- inert / robustness ----------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; TR="$(mk_transcript 38 "$T/nodisp.jsonl" -)"; echo dirt > "$WT/d.txt"
check "inert without MC_DISPATCH: gauge" empty "$(post "$TR")"
check "inert without MC_DISPATCH: reserve" empty "$(pre_bash "$TR" "pnpm test")"
check "inert without MC_DISPATCH: stop gate" empty "$(stop "$TR")"
TR="$(mk_transcript 38)"
check "MC_HOOKS_OFF=1 makes hooks inert" bash -c "export MC_HOOKS_OFF=1; printf '%s' '{\"session_id\":\"off\",\"transcript_path\":\"$TR\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"pnpm test\"}}' | bash '$S/mc-reserve.sh' | grep -q . && exit 1; exit 0"
check "garbage stdin: exit 0, no output" bash -c "for h in mc-gauge mc-reserve mc-stop-gate; do o=\$(echo 'not json{' | bash '$S/'\$h.sh) || exit 1; [ -z \"\$o\" ] || exit 1; done"
check "missing transcript: exit 0, no output" empty "$(post "$T/does-not-exist.jsonl")"
check "missing dispatch file: inert" empty "$(pre_bash "$(mk_transcript 38 "$T/gone.jsonl" "$T/gone.dispatch.json")" "pnpm test")"
D9="$(mktemp -d "$T/d9.XXXXXX")/W-1.dispatch.json"; echo '{not json' > "$D9"; TR9="$(mk_transcript 37 "$T/f9.jsonl" "$D9")"
check "unreadable dispatch: stop gate inert with event: error (finding 9)" bash -c "[ -z '$(stop "$TR9")' ] && grep -q '^event: .* error stop-gate: dispatch missing or unreadable' '$D9.gauge'"
WT="$(mk_wt)"; echo dirt > "$WT/d.txt"
D10="$(mk_disp "$WT")"; jq 'del(.return_file)' "$D10" > "$D10.x" && mv "$D10.x" "$D10"; TR10="$(mk_transcript 37 "$T/f10.jsonl" "$D10")"
check "dispatch without return_file: stop gate inert with event: error (finding 10)" bash -c "[ -z '$(stop "$TR10")' ] && grep -q '^event: .* error stop-gate: dispatch missing or unreadable: return_file' '$D10.gauge'"
D11="$(mk_disp "$WT")"; jq 'del(.worktree)' "$D11" > "$D11.x" && mv "$D11.x" "$D11"; TR11="$(mk_transcript 37 "$T/f11.jsonl" "$D11")"
check "dispatch without worktree: reserve inert on pnpm test and Write (finding 11)" bash -c "[ -z '$(pre_bash "$TR11" "pnpm test")' ] && [ -z '$(pre_file "$TR11" Write "$WT/any.txt")' ] && grep -q '^event: .* error reserve: dispatch missing or unreadable: worktree' '$D11.gauge'"
D12="$(mk_disp "$WT")"; jq 'del(.worktree)' "$D12" > "$D12.x" && mv "$D12.x" "$D12"; TR12="$(mk_transcript 37 "$T/f12.jsonl" "$D12")"
IN12="$(jq -nc --arg tp "$TR12" '{session_id:"err-once",transcript_path:$tp,cwd:"/",hook_event_name:"PreToolUse",tool_name:"Bash",tool_input:{command:"pnpm test"}}')"
printf '%s' "$IN12" | bash "$S/mc-reserve.sh" >/dev/null; printf '%s' "$IN12" | bash "$S/mc-reserve.sh" >/dev/null
check "broken dispatch: event: error logged once per worker key" [ "$(grep -c '^event: .* error ' "$D12.gauge")" -eq 1 ]
BASH_BIN="$(command -v bash)"
check "PATH=/nonexistent: all hooks silent on stderr (finding 12)" bash -c "for h in mc-gauge mc-reserve mc-stop-gate; do e=\$(printf '{}' | PATH=/nonexistent '$BASH_BIN' '$S/'\$h.sh 2>&1); [ -z \"\$e\" ] || exit 1; done"
mkdir -p "$T/nojq"; for b in bash cat dirname mkdir date tr git grep realpath mv rm; do cp "$(command -v $b)" "$T/nojq/$b"; done
check "missing jq: one line in errors.log (finding 12)" bash -c "o=\$(printf '{}' | PATH='$T/nojq' MC_HOOK_TMP='$T/nojqtmp' '$BASH_BIN' '$S/mc-reserve.sh' 2>&1); [ -z \"\$o\" ] && [ \$(wc -l < '$T/nojqtmp/errors.log') -eq 1 ] && grep -q 'mc-reserve.sh: jq missing' '$T/nojqtmp/errors.log'"

check "conductor scripts without jq: exit 2, one line naming the install" bash -c 'for c in mc-dispatch mc-land mc-run; do o=$(PATH="$1" "$2" "$3/$c.sh" x y z 2>&1 >/dev/null); rc=$?; [ $rc -eq 2 ] && [ $(printf "%s\n" "$o" | wc -l) -eq 1 ] && printf "%s" "$o" | grep -qF "winget install jqlang.jq" && printf "%s" "$o" | grep -qF "apt install jq" || exit 1; done' _ "$T/nojq" "$BASH_BIN" "$S"

# --- mc-hook.sh wrapper ---------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; TR="$(mk_transcript 10)"
B="$T/broken"; cp -r "$S" "$B"; printf '\nif then fi (\n' >> "$B/mc-reserve.sh"
check "wrapper: broken target exits 0, no stdout, one errors.log line" bash -c "o=\$(printf '{}' | MC_HOOK_TMP='$T/wrap1' bash '$B/mc-hook.sh' reserve); rc=\$?; [ \$rc -eq 0 ] && [ -z \"\$o\" ] && [ \$(wc -l < '$T/wrap1/errors.log') -eq 1 ] && grep -q 'mc-reserve.sh: syntax error' '$T/wrap1/errors.log'"
IN="$(jq -nc --arg tp "$TR" '{session_id:"wrap-g",transcript_path:$tp,hook_event_name:"PostToolUse",tool_name:"Bash",tool_input:{}}')"
o="$(printf '%s' "$IN" | bash "$S/mc-hook.sh" gauge)"
check "wrapper: passes stdin through, prints the gauge JSON" [ "$(ctx "$o")" = "[mc] turn 11 of 40. Reserve opens at turn 35." ]

# --- mc-land.sh -----------------------------------------------------------------
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"gate":"test -f base.txt"}')"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
echo 'turns=41 cap=40 reserve_at=35 updated=x' > "$DISP.gauge"; echo left > "$WT/left.txt"
o="$(bash "$S/mc-land.sh" "$DISP")"; rc=$?
check "mc-land exits 0" [ $rc -eq 0 ]
check "mc-land commits leftovers" bash -c "[ -z \"\$(git -C '$WT' status --porcelain)\" ] && git -C '$WT' log -1 --format=%s | grep -qF \"wip(W-1): capped worker's leftovers, unreviewed\""
check "mc-land appends ## Landing" bash -c "grep -q '^## Landing' '$RF' && grep -q 'turns: 41 of 40' '$RF' && grep -q \"leftovers: \$(git -C '$WT' rev-parse --short HEAD)\" '$RF' && grep -q 'gate: exit 0, log $(dirname "$DISP")/W-1.gate.log' '$RF'"
check "mc-land prints one summary line" bash -c "[ \$(printf '%s\n' '$o' | wc -l) -eq 1 ] && printf '%s' '$o' | grep -q '^\[mc-land\] W-1: turns=41/40'"
H1="$(git -C "$WT" rev-parse HEAD)"; rm -f "$(dirname "$DISP")/W-1.gate.log"
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land second run: no commit, no gate, one ## Landing (finding 18)" bash -c "[ \"\$(git -C '$WT' rev-parse HEAD)\" = '$H1' ] && [ ! -e '$(dirname "$DISP")/W-1.gate.log' ] && [ \$(grep -c '^## Landing' '$RF') -eq 1 ]"
check "mc-land second run prints the existing summary (finding 18)" has "$o" "[mc-land] W-1: turns=41/40 leftovers=$(git -C "$WT" rev-parse --short HEAD) gate=0 log=$(dirname "$DISP")/W-1.gate.log outside=unchecked (already landed"
check "mc-land without owns: Landing says not checked, the row says cap (1.5.0)" bash -c "grep -qx -- '- outside owns: not checked (no owns or no base in the dispatch)' '$RF' && [ \$(wc -l < '$(dirname "$DISP")/outcomes.tsv') -eq 2 ] && awk -F'\t' 'NR==2 && \$2==\"W-1\" && \$3==\"?\" && \$5==41 && \$6==40 && \$7==\"cap\" && \$8==0 && \$9==\"unchecked\"' '$(dirname "$DISP")/outcomes.tsv' | grep -q ."
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; jq --arg rf "$WT/ret.md" '.return_file = $rf' "$DISP" > "$DISP.x" && mv "$DISP.x" "$DISP"; filled "$WT/ret.md"; echo left > "$WT/left.txt"
bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
check "mc-land commits its record inside the worktree (finding 19)" bash -c "[ -z \"\$(git -C '$WT' status --porcelain)\" ] && git -C '$WT' log -1 --format=%s | grep -qx 'land(W-1): landing record' && git -C '$WT' log -1 --skip=1 --format=%s | grep -q '^wip(W-1)' && grep -q '^## Landing' '$WT/ret.md'"
WT="$(mk_wt)"; mkdir -p "$WT/unit"; DISP="$(mk_disp "$WT" '{"scope":["unit"]}')"; filled "$(dirname "$DISP")/ret.md"; echo o > "$WT/other.txt"; H1="$(git -C "$WT" rev-parse HEAD)"
bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
check "mc-land limits leftovers to scope, usage says so (finding 17)" bash -c "[ \"\$(git -C '$WT' rev-parse HEAD)\" = '$H1' ] && git -C '$WT' status --porcelain | grep -q other.txt && bash '$S/mc-land.sh' 2>&1 | grep -q scope"
# owns check and outcome rows (1.5.0): a worker that owns src/ and also loosens a test
mk_owned() { # mk_owned → worktree with src/ and tests/ committed; prints its path
  local d; d="$(mk_wt)"; mkdir -p "$d/src" "$d/tests"; echo s > "$d/src/a.ts"; echo 'expect(1)' > "$d/tests/a.test"
  git -C "$d" add -A && git -C "$d" commit -q -m layout >/dev/null 2>&1; printf '%s' "$d"
}
owned_disp() { mk_disp "$1" "$(jq -nc --arg b "$(git -C "$1" rev-parse HEAD)" '{owns:["src"],base:$b,agent:"mc-worker-opus",gate:"true"}')"; }
WT="$(mk_owned)"; DISP="$(owned_disp "$WT")"; RF="$(dirname "$DISP")/ret.md"; ROWS="$(dirname "$DISP")/outcomes.tsv"; filled "$RF"
echo 'turns=22 cap=40 reserve_at=35 updated=x' > "$DISP.gauge"
echo code > "$WT/src/a.ts"; echo skip > "$WT/tests/a.test"; echo n > "$WT/src/new file.ts"; git -C "$WT" add -A; git -C "$WT" commit -q -m 'wip: unit'
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land lists a file changed outside owns" bash -c "grep -qx -- '- outside owns: 1 (tests/a.test)' '$RF' && printf '%s' '$o' | grep -q ' outside=1\$'"
check "mc-land writes a header and one outcome row from the artifacts" bash -c "[ \$(wc -l < '$ROWS') -eq 2 ] && head -1 '$ROWS' | grep -q \"^date\$(printf '\t')unit\$(printf '\t')agent\$(printf '\t')version\" && awk -F'\t' -v v=\"\$(jq -r .version '$ROOT_PLUGIN')\" 'NR==2 && \$2==\"W-1\" && \$3==\"mc-worker-opus\" && \$4==v && \$5==22 && \$6==40 && \$7==\"landed\" && \$8==0 && \$9==1 && \$10==\"clean\"' '$ROWS' | grep -q ."
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land second run: no second row, summary keeps outside=1" bash -c "[ \$(wc -l < '$ROWS') -eq 2 ] && printf '%s' '$o' | grep -q 'outside=1 (already landed'"
WT="$(mk_owned)"; DISP="$(owned_disp "$WT")"; jq --arg rf "$WT/returns/ret.md" --arg tr "$WT/TRACKER.md" '.return_file = $rf | .tracker = $tr' "$DISP" > "$DISP.x" && mv "$DISP.x" "$DISP"
mkdir -p "$WT/returns"; filled "$WT/returns/ret.md"; echo row > "$WT/TRACKER.md"; echo code > "$WT/src/a.ts"; git -C "$WT" add -A; git -C "$WT" commit -q -m 'wip: unit'
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land: inside owns only, the return file and tracker in the worktree never count" bash -c "grep -qx -- '- outside owns: none' '$WT/returns/ret.md' && printf '%s' '$o' | grep -q ' outside=0\$'"
WT="$(mk_owned)"; DISP="$(owned_disp "$WT")"; filled "$(dirname "$DISP")/ret.md"; echo 'turns=30 cap=40 reserve_at=35 updated=x' > "$DISP.gauge"; echo dirt > "$WT/src/a.ts"
bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
check "mc-land: work left for the script to commit makes the row unlanded" bash -c "awk -F'\t' 'NR==2 && \$7==\"unlanded\" && \$9==0' '$(dirname "$DISP")/outcomes.tsv' | grep -q ."

# --- mc-dispatch.sh -------------------------------------------------------------
P="$T/proj"; mkdir -p "$P/.claude/agents" "$T/home/.claude/agents"
printf -- '---\nname: fake\nmodel: opus\neffort: low\nmaxTurns: 40\n---\nBody mentions maxTurns: 99\n' > "$P/.claude/agents/fake.md"
printf -- '---\nname: homeonly\nmaxTurns: 25\n---\n' > "$T/home/.claude/agents/homeonly.md"
WT="$(mk_wt)"
o="$(cd "$P" && HOME="$T/home" bash "$S/mc-dispatch.sh" --unit W-9 --agent fake --worktree "$WT" --return "$T/r9/W-9.md" --gate "true" --out "$T/r9/W-9.dispatch.json")"
check "mc-dispatch reads maxTurns from the definition" [ "$(jq -r .cap "$T/r9/W-9.dispatch.json")" = 40 ]
check "mc-dispatch prints the prompt header" [ "$o" = "MC_DISPATCH=$T/r9/W-9.dispatch.json" ]
check "mc-dispatch writes the return skeleton" grep -qx '## Return' "$T/r9/W-9.md"
check "mc-dispatch fields" jq -e '.unit == "W-9" and .reserve == 6 and .gate == "true" and .landing == "commit" and .permission_mode == "bypassPermissions" and (has("tracker") | not)' "$T/r9/W-9.dispatch.json"
(cd "$P" && HOME="$T/home" bash "$S/mc-dispatch.sh" --unit W-8 --agent homeonly --worktree "$WT" --return "$T/r9/W-8.md" --out "$T/r9/W-8.dispatch.json" --landing return-only --scope a --scope b) >/dev/null
check "mc-dispatch falls back to ~/.claude/agents, landing and scope" jq -e '.cap == 25 and .landing == "return-only" and .scope == ["a","b"]' "$T/r9/W-8.dispatch.json"
(cd "$P" && HOME="$T/home" bash "$S/mc-dispatch.sh" --unit W-7 --agent fake --cap 12 --worktree "$WT" --return "$T/r9/W-7.md" --out "$T/r9/W-7.dispatch.json") >/dev/null
(cd "$P" && HOME="$T/home" bash "$S/mc-dispatch.sh" --unit W-4 --agent fake --worktree "$WT" --return "$T/r9/W-4.md" --out "$T/r9/W-4.dispatch.json" --owns src --owns 'tests/unit/*.ts') >/dev/null
check "mc-dispatch records owns, the agent and the worktree's HEAD as base (1.5.0)" jq -e --arg b "$(git -C "$WT" rev-parse HEAD)" '.owns == ["src","tests/unit/*.ts"] and .agent == "fake" and .base == $b' "$T/r9/W-4.dispatch.json"
check "mc-dispatch without --owns writes no owns key" jq -e 'has("owns") | not' "$T/r9/W-9.dispatch.json"
check "mc-dispatch --cap overrides" [ "$(jq -r .cap "$T/r9/W-7.dispatch.json")" = 12 ]
check "mc-dispatch fails without a cap" bash -c "cd '$P' && HOME='$T/home' bash '$S/mc-dispatch.sh' --unit X --agent nosuch --worktree '$WT' --return '$T/x.md' --out '$T/x.json'; [ \$? -eq 2 ]"
check "mc-dispatch keeps an existing return file" bash -c "filled() { :; }; echo keep > '$T/r9/W-6.md'; cd '$P' && HOME='$T/home' bash '$S/mc-dispatch.sh' --unit W-6 --agent fake --worktree '$WT' --return '$T/r9/W-6.md' --out '$T/r9/W-6.json' >/dev/null && [ \"\$(cat '$T/r9/W-6.md')\" = keep ]"
check "mc-dispatch refuses whitespace in --out (L-4b finding 5)" bash -c "cd '$P' && HOME='$T/home' bash '$S/mc-dispatch.sh' --unit W-5 --agent fake --worktree '$WT' --return '$T/r9/W-5.md' --out '$T/r 9/W-5.json' 2>/dev/null; [ \$? -eq 2 ] && [ ! -e '$T/r 9/W-5.json' ]"
check "mc-dispatch refuses whitespace in --return (L-4b finding 5)" bash -c "cd '$P' && HOME='$T/home' bash '$S/mc-dispatch.sh' --unit W-5 --agent fake --worktree '$WT' --return '$T/r9/W 5.md' --out '$T/r9/W-5.json' 2>/dev/null; [ \$? -eq 2 ] && [ ! -e '$T/r9/W-5.json' ]"

# --- mc-run.sh (dry run only; never launches claude) ------------------------------
echo "work it" > "$T/brief.md"; cp "$P/.claude/agents/fake.md" "$T/home/.claude/agents/fake.md"
o="$(cd "$P" && HOME="$T/home" bash "$S/mc-run.sh" --dry-run "$T/r9/W-9.dispatch.json" fake "$T/brief.md")"
check "mc-run dry-run command line" bash -c 'o="$1"; for w in "claude -p" "MC_DISPATCH='"$T"'/r9/W-9.dispatch.json" "--agent fake" "--max-turns 40" "--effort low" "--output-format json" "--strict-mcp-config" "--disable-slash-commands" "--permission-mode bypassPermissions" "< /dev/null" "W-9.run.json"; do printf "%s" "$o" | grep -qF -- "$w" || exit 1; done' _ "$o"
check "mc-run dry-run runs from the worktree" has "$o" "cd $WT && "
o="$(cd "$P" && HOME="$T/home" bash "$S/mc-run.sh" --dry-run "$T/r9/W-8.dispatch.json" homeonly "$T/brief.md")"
check "mc-run omits --effort when the definition has none" hasnt "$o" "--effort"
check "mc-run rejects wrong argument count" bash -c "bash '$S/mc-run.sh' --dry-run '$T/r9/W-9.dispatch.json' fake; [ \$? -eq 2 ]"
mkdir -p "$T/emptyhome"
check "mc-run requires a global definition (project-only: exit 2, says copy)" bash -c "o=\$(cd '$P' && HOME='$T/emptyhome' bash '$S/mc-run.sh' --dry-run '$T/r9/W-9.dispatch.json' fake '$T/brief.md' 2>&1); rc=\$?; [ \$rc -eq 2 ] && [ \$(printf '%s\n' \"\$o\" | wc -l) -eq 1 ] && printf '%s' \"\$o\" | grep -qF 'cannot see project definitions' && printf '%s' \"\$o\" | grep -qF '/.claude/agents/fake.md'"
check "mc-run rejects a missing brief" bash -c "cd '$P' && HOME='$T/home' bash '$S/mc-run.sh' --dry-run '$T/r9/W-9.dispatch.json' fake '$T/nope.md'; [ \$? -eq 2 ]"

# --- shipped definitions and CLAUDE_CONFIG_DIR (nothing read under ~/.claude) -------
(cd "$P" && HOME="$T/emptyhome" bash "$S/mc-dispatch.sh" --unit W-S --agent mission-command:mc-worker-opus --worktree "$WT" --return "$T/r9/W-S.md" --out "$T/r9/W-S.dispatch.json") >/dev/null
check "mc-dispatch reads maxTurns from the shipped definition by a plugin-qualified name" [ "$(jq -r .cap "$T/r9/W-S.dispatch.json")" = 40 ]
o="$(cd "$P" && HOME="$T/emptyhome" bash "$S/mc-run.sh" --dry-run "$T/r9/W-S.dispatch.json" mc-worker-opus "$T/brief.md" 2>"$T/note.txt")"
check "mc-run reads a shipped definition with an empty home and notes the missing copy" bash -c 'printf "%s" "$1" | grep -qF -- "--effort medium" && grep -q "no user-level copy" "$2"' _ "$o" "$T/note.txt"
mkdir -p "$T/cfg/agents"; cp "$T/home/.claude/agents/homeonly.md" "$T/cfg/agents/"
(cd "$P" && HOME="$T/emptyhome" CLAUDE_CONFIG_DIR="$T/cfg" bash "$S/mc-dispatch.sh" --unit W-C --agent homeonly --worktree "$WT" --return "$T/r9/W-C.md" --out "$T/r9/W-C.dispatch.json") >/dev/null
check "CLAUDE_CONFIG_DIR relocates the agents folder for mc-dispatch" [ "$(jq -r .cap "$T/r9/W-C.dispatch.json")" = 25 ]
o="$(cd "$P" && HOME="$T/emptyhome" CLAUDE_CONFIG_DIR="$T/cfg" bash "$S/mc-run.sh" --dry-run "$T/r9/W-C.dispatch.json" homeonly "$T/brief.md")"
check "CLAUDE_CONFIG_DIR relocates the agents folder for mc-run" has "$o" "--agent homeonly"
ROOT="$(realpath -m "$S/..")"
check "hooks.json registers the four events, every command the wrapper by its plugin-root path" jq -e '(.hooks | keys | sort) == ["PostToolUse","PreToolUse","Stop","SubagentStop"] and ([.hooks[][].hooks[] | select(.type == "command" and (.command | test("^\"\\$\\{CLAUDE_PLUGIN_ROOT\\}/scripts/mc-hook\\.sh\" (gauge|reserve|stop-gate)$")))] | length) == 4 and ([.hooks[][].hooks[]] | length) == 4 and (.hooks.PreToolUse[0].hooks[0].command | endswith("reserve")) and (.hooks.PostToolUse[0].hooks[0].command | endswith("gauge")) and ([.hooks.Stop, .hooks.SubagentStop | .[0].hooks[0].command | endswith("stop-gate")] | all)' "$ROOT/hooks/hooks.json"
# A stand-in `claude` on PATH answers `plugin list` from a file, so the installer's plugin check is deterministic here.
mkdir -p "$T/fakebin"; printf '#!/usr/bin/env bash\ncat "$FAKE_PLUGIN_LIST"\n' > "$T/fakebin/claude"; chmod +x "$T/fakebin/claude"
printf '  ❯ mission-command@skills-dir\n    Version: 1.4.0\n    Scope: user\n' > "$T/pl-yes.txt"; : > "$T/pl-no.txt"
check "mc-install-agents writes into CLAUDE_CONFIG_DIR with the root filled in" bash -c "PATH='$T/fakebin:$PATH' FAKE_PLUGIN_LIST='$T/pl-no.txt' HOME='$T/emptyhome' CLAUDE_CONFIG_DIR='$T/cfg2' bash '$S/mc-install-agents.sh' >/dev/null && [ -f '$T/cfg2/agents/mc-worker-opus.md' ] && ! grep -q 'CLAUDE_PLUGIN_ROOT' '$T/cfg2/agents/mc-worker-opus.md' && grep -qF '$ROOT/scripts/mc-hook.sh' '$T/cfg2/agents/mc-worker-sonnet.md'"
check "mc-install-agents refuses while the skill loads as a plugin (1.4.0)" bash -c "o=\$(PATH='$T/fakebin:$PATH' FAKE_PLUGIN_LIST='$T/pl-yes.txt' HOME='$T/emptyhome' CLAUDE_CONFIG_DIR='$T/cfg3' bash '$S/mc-install-agents.sh' 2>&1); rc=\$?; [ \$rc -eq 2 ] && [ ! -e '$T/cfg3/agents' ] && printf '%s' "\$o" | grep -qF 'mission-command:mc-worker-opus'"
check "mc-install-agents --force overrides the plugin check" bash -c "PATH='$T/fakebin:$PATH' FAKE_PLUGIN_LIST='$T/pl-yes.txt' HOME='$T/emptyhome' CLAUDE_CONFIG_DIR='$T/cfg3' bash '$S/mc-install-agents.sh' --force >/dev/null && [ -f '$T/cfg3/agents/mc-worker-sonnet.md' ]"

# --- Antigravity CLI (agy) ----------------------------------------------------
unset AGY_CONFIG_DIR MC_AGY_MODEL MC_AGY_MODEL_FLASH MC_AGY_MODEL_FLASH_LITE MC_AGY_MODEL_PRO

check "agy hooks.json registers PreInvocation, PreToolUse, PostToolUse, Stop via ./scripts/mc-hook.sh" jq -e '(.["mission-command"] | keys | sort) == ["PostToolUse","PreInvocation","PreToolUse","Stop"] and .["mission-command"].PreInvocation[0].command == "./scripts/mc-hook.sh cap" and .["mission-command"].PreToolUse[0].hooks[0].command == "./scripts/mc-hook.sh reserve" and .["mission-command"].PostToolUse[0].hooks[0].command == "./scripts/mc-hook.sh gauge" and .["mission-command"].Stop[0].command == "./scripts/mc-hook.sh stop-gate"' "$ROOT/hooks.json"
check "agy plugin.json is valid JSON with version matching .claude-plugin/plugin.json" jq -e --slurpfile cp "$ROOT_PLUGIN" '.version == $cp[0].version and (.name | length > 0)' "$ROOT/.antigravity-plugin/plugin.json"

# mc-cap.sh via mc-hook.sh cap
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"cap":3,"reserve":1,"harness":"agy"}')"
agy_cap() {
  jq -nc --arg cid "$1" --arg d "$DISP" '{conversationId:$cid,lastUserInput:("MC_DISPATCH=" + $d + "\nwork")}' | bash "$S/mc-hook.sh" cap
}
check "agy mc-cap silent for turns 1..cap" bash -c '
  o1="$(jq -nc --arg d "'"$DISP"'" "{conversationId:\"agy-cap-1\",lastUserInput:(\"MC_DISPATCH=\" + \$d + \"\nwork\")}" | bash "'"$S"'/mc-hook.sh" cap)"
  o2="$(jq -nc --arg d "'"$DISP"'" "{conversationId:\"agy-cap-1\",lastUserInput:(\"MC_DISPATCH=\" + \$d + \"\nwork\")}" | bash "'"$S"'/mc-hook.sh" cap)"
  o3="$(jq -nc --arg d "'"$DISP"'" "{conversationId:\"agy-cap-1\",lastUserInput:(\"MC_DISPATCH=\" + \$d + \"\nwork\")}" | bash "'"$S"'/mc-hook.sh" cap)"
  [ -z "$o1" ] && [ -z "$o2" ] && [ -z "$o3" ]
'
o_cap4="$(agy_cap agy-cap-1)"
check "agy mc-cap emits terminationBehavior terminate on cap+1" jq -e '.terminationBehavior == "terminate"' <<< "$o_cap4"
check "agy mc-cap logs cap event in .gauge" grep -qE '^event: .* cap 4$' "$DISP.gauge"

# mc-gauge.sh on AGY PostToolUse
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"
o="$(jq -nc --arg d "$DISP" '{conversationId:"agy-g-1",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),invocationNum:4,result:"orig result"}' | bash "$S/mc-hook.sh" gauge)"
check "agy mc-gauge emits overwriteResult with original result and turn N of C" jq -e '.overwriteResult | (contains("orig result") and contains("turn 5 of 40"))' <<< "$o"
o_nores="$(jq -nc --arg d "$DISP" '{conversationId:"agy-g-2",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),invocationNum:6}' | bash "$S/mc-hook.sh" gauge)"; rc_nores=$?
check "agy mc-gauge without .result exits 0 silently and writes .gauge" bash -c '[ "$1" -eq 0 ] && [ -z "$2" ] && grep -qE "^turns=7 cap=40 reserve_at=35 " "$3"' _ "$rc_nores" "$o_nores" "$DISP.gauge"

# mc-reserve.sh on AGY PreToolUse
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"; RF="$(dirname "$DISP")/ret.md"
agy_pre() {
  jq -nc --arg d "$DISP" --arg wt "$WT" --arg tn "$1" --argjson args "$2" \
    '{conversationId:"agy-res-1",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),invocationNum:35,cwd:$wt,toolCall:{name:$tn,args:$args}}' \
    | bash "$S/mc-hook.sh" reserve
}
check "agy reserve allows run_command git status" empty "$(agy_pre run_command '{"CommandLine":"git status"}')"
check "agy reserve allows run_command git commit" empty "$(agy_pre run_command '{"CommandLine":"git commit -m '\''wip'\''"}')"
o_deny_cmd="$(agy_pre run_command '{"CommandLine":"pnpm test"}')"
check "agy reserve denies run_command pnpm test with decision deny" jq -e '.decision == "deny" and (.reason | startswith("[mc] Reserve:"))' <<< "$o_deny_cmd"
check "agy reserve allows write_file to return file" empty "$(agy_pre write_file "$(jq -nc --arg p "$RF" '{Path:$p}')")"
o_deny_edit="$(agy_pre edit_file "$(jq -nc --arg p "$WT/base.txt" '{Path:$p}')")"
check "agy reserve denies edit_file to source file" jq -e '.decision == "deny" and (.reason | startswith("[mc] Reserve:"))' <<< "$o_deny_edit"

# mc-stop-gate.sh on AGY Stop
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
agy_stop() {
  jq -nc --arg cid "$1" --arg d "$DISP" --argjson x "${2:-{\}}" \
    '({conversationId:$cid,lastUserInput:("MC_DISPATCH=" + $d + "\nwork")} + $x)' \
    | bash "$S/mc-hook.sh" stop-gate
}
echo dirt > "$WT/dirt.txt"
check "agy stop gate blocks dirty worktree with decision continue" jq -e '.decision == "continue" and (.reason | contains("dirty worktree: 1 paths"))' <<< "$(agy_stop agy-st-1)"
git -C "$WT" add -A && git -C "$WT" commit -q -m clean >/dev/null
placeholder "$RF"
check "agy stop gate blocks empty/placeholder return with decision continue" jq -e '.decision == "continue" and (.reason | contains("empty or placeholder"))' <<< "$(agy_stop agy-st-2)"
check "agy stop gate releases on continuationActive: true" empty "$(agy_stop agy-st-2 '{"continuationActive":true}')"
check "agy stop gate skips on terminationReason MAX_INVOCATIONS" empty "$(agy_stop agy-st-3 '{"terminationReason":"MAX_INVOCATIONS"}')"
check "agy stop gate skips on terminationReason USER_CANCELED" empty "$(agy_stop agy-st-4 '{"terminationReason":"USER_CANCELED"}')"
filled "$RF"
check "agy stop gate passes when clean and filled" empty "$(agy_stop agy-st-5)"

# mc-dispatch.sh & mc-run.sh with --harness agy
WT="$(mk_wt)"
o_disp="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" bash "$S/mc-dispatch.sh" --harness agy --unit W-AGY --agent mc-worker-flash --worktree "$WT" --return "$T/ragy/W-AGY.md" --out "$T/ragy/W-AGY.dispatch.json")"
check "agy mc-dispatch reads mc-max-turns 30 from agy/agents/mc-worker-flash.md and records harness agy" jq -e '.cap == 30 and .harness == "agy" and .agent == "mc-worker-flash"' "$T/ragy/W-AGY.dispatch.json"
check "agy mc-dispatch prints MC_DISPATCH header" [ "$o_disp" = "MC_DISPATCH=$T/ragy/W-AGY.dispatch.json" ]
o_run="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" bash "$S/mc-run.sh" --dry-run "$T/ragy/W-AGY.dispatch.json" mc-worker-flash "$T/brief.md")"
check "agy mc-run dry-run builds expected agy -p command" bash -c 'o="$1"; for w in "cd '"$WT"' && " "agy -p" "MC_DISPATCH='"$T"'/ragy/W-AGY.dispatch.json" "--agent mc-worker-flash" "--output-format json" "--disable-slash-commands" "--dangerously-skip-permissions" "model=cli-default" "W-AGY.run.json"; do printf "%s" "$o" | grep -qF -- "$w" || exit 1; done; ! printf "%s" "$o" | head -1 | grep -qF -- "--model"' _ "$o_run"

# mc-install-agents.sh --harness agy
printf '#!/usr/bin/env bash\ncat "$FAKE_AGY_PLUGIN_LIST"\n' > "$T/fakebin/agy"; chmod +x "$T/fakebin/agy"
: > "$T/agy-pl-no.txt"
check "agy mc-install-agents installs mc-worker-pro.md and mc-worker-flash.md into AGY_CONFIG_DIR/agents" bash -c "PATH='$T/fakebin:$PATH' FAKE_AGY_PLUGIN_LIST='$T/agy-pl-no.txt' HOME='$T/emptyhome' AGY_CONFIG_DIR='$T/agycfg' bash '$S/mc-install-agents.sh' --harness agy >/dev/null && [ -f '$T/agycfg/agents/mc-worker-pro.md' ] && [ -f '$T/agycfg/agents/mc-worker-flash.md' ]"

# AGY regression tests
# 1. mc-reserve.sh: toolCall.args.Cwd pointing to another repo is denied even when .cwd is worktree; git -C <worktree> with foreign Cwd is allowed
WT="$(mk_wt)"; OTHER_WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"
agy_pre_cwd() {
  jq -nc --arg d "$DISP" --arg wt "$WT" --arg tn "$1" --argjson args "$2" \
    '{conversationId:"agy-res-cwd",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),invocationNum:35,cwd:$wt,toolCall:{name:$tn,args:$args}}' \
    | bash "$S/mc-hook.sh" reserve
}
o_cwd_deny="$(agy_pre_cwd run_command "$(jq -nc --arg c "$OTHER_WT" '{CommandLine:"git status",Cwd:$c}')")"
check "agy reserve denies run_command when toolCall.args.Cwd points to another repo even if .cwd is worktree" jq -e '.decision == "deny" and (.reason | startswith("[mc] Reserve:"))' <<< "$o_cwd_deny"
check "agy reserve allows git -C <worktree> even when toolCall.args.Cwd points to another repo" empty "$(agy_pre_cwd run_command "$(jq -nc --arg cl "git -C $WT status" --arg c "$OTHER_WT" '{CommandLine:$cl,Cwd:$c}')")"

# 2. mc-stop-gate.sh: continuationActive: true without prior block still blocks, then subsequent continuationActive: true releases
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"; RF="$(dirname "$DISP")/ret.md"; placeholder "$RF"
o_cont1="$(jq -nc --arg d "$DISP" '{conversationId:"agy-st-cont",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),continuationActive:true}' | bash "$S/mc-hook.sh" stop-gate)"
check "agy stop gate still blocks on continuationActive: true without prior block marker" jq -e '.decision == "continue" and (.reason | contains("empty or placeholder"))' <<< "$o_cont1"
o_cont2="$(jq -nc --arg d "$DISP" '{conversationId:"agy-st-cont",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),continuationActive:true}' | bash "$S/mc-hook.sh" stop-gate)"
check "agy stop gate releases on subsequent continuationActive: true after prior block" bash -c '[ -z "$1" ] && grep -q "stop-gate released, still unlanded" "$2"' _ "$o_cont2" "$DISP.gauge"

# 3. mc-stop-gate.sh + mc-land.sh: abnormal terminationReason logs stop-gate released, still unlanded and records ended=unlanded; cap event with turns < cap records ended=cap
for tr_reason in ERROR USER_CANCELED MAX_TOKEN_BUDGET_EXCEEDED; do
  WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy","cap":40,"reserve":6}')"; RF="$(dirname "$DISP")/ret.md"; placeholder "$RF"
  printf 'turns=5 cap=40 reserve_at=35 updated=2026-01-01T00:00:00Z\n' > "$DISP.gauge"
  o_tr="$(jq -nc --arg cid "agy-st-$tr_reason" --arg d "$DISP" --arg tr "$tr_reason" '{conversationId:$cid,lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),terminationReason:$tr}' | bash "$S/mc-hook.sh" stop-gate)"
  check "agy stop gate on $tr_reason exits silently and logs stop-gate released, still unlanded" bash -c '[ -z "$1" ] && grep -q "stop-gate released, still unlanded" "$2"' _ "$o_tr" "$DISP.gauge"
  bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
  check "agy mc-land records ended=unlanded after $tr_reason release" bash -c "awk -F'\t' 'NR==2 && \$7==\"unlanded\"' '$(dirname "$DISP")/outcomes.tsv' | grep -q ."
done
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy","cap":10,"reserve":3}')"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
printf 'turns=7 cap=10 reserve_at=8 updated=2026-01-01T00:00:00Z\nevent: 2026-01-01T00:00:00Z cap 11\n' > "$DISP.gauge"
bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
check "agy mc-land records ended=cap when cap event exists even if turns < cap" bash -c "awk -F'\t' 'NR==2 && \$7==\"cap\"' '$(dirname "$DISP")/outcomes.tsv' | grep -q ."

# 4. mc-gauge.sh: large .result (> 150 KiB) emits valid overwriteResult without ARG_MAX failure
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy"}')"
jq -nc --arg d "$DISP" '{conversationId:"agy-g-big",lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),invocationNum:2,result:("x" * 170000)}' | bash "$S/mc-hook.sh" gauge > "$T/agy_big_g.out"
check "agy mc-gauge handles large .result (>150 KiB) without ARG_MAX failure" jq -e '(.overwriteResult | length > 170000) and (.overwriteResult | contains("turn 3 of 40"))' "$T/agy_big_g.out"

# 5. mc-hook-lib.sh: mc_turn_counter_inc clears stale .turns.lock (dead PID in meta) in < 500 ms
check "agy mc_turn_counter_inc clears stale .turns.lock (dead PID in meta) in <500ms" bash -c '
  . "'"$S"'/mc-hook-lib.sh"
  MC_IN="{\"conversationId\":\"agy-stale-lock\"}"
  f="$(mc_turn_counter_file)"
  mkdir -p "$(dirname "$f")"
  printf "2\n" > "$f"
  (exit 0) & dead_pid=$!; wait "$dead_pid"
  mkdir -p "$f.lock"
  printf "pid=%s\nts=%s\n" "$dead_pid" "$(date +%s)" > "$f.lock/meta"
  t0="$(date +%s%3N)"
  n="$(mc_turn_counter_inc)"
  t1="$(date +%s%3N)"
  [ "$n" -eq 3 ] && [ "$(cat "$f")" = "3" ] && [ ! -d "$f.lock" ] && [ "$((t1 - t0))" -lt 500 ]
'

# 6. mc-dispatch.sh without --harness rejects mc-worker-flash (exit 2)
WT="$(mk_wt)"
check "mc-dispatch without --harness rejects mc-worker-flash (exit 2)" bash -c "cd '$P' && HOME='$T/emptyhome' CLAUDE_CONFIG_DIR='$T/emptyclaude' AGY_CONFIG_DIR='$T/emptyagy' bash '$S/mc-dispatch.sh' --unit W-NOH --agent mc-worker-flash --worktree '$WT' --return '$T/rnoh/W-NOH.md' --out '$T/rnoh/W-NOH.dispatch.json' 2>/dev/null; [ \$? -eq 2 ]"

# 7. mc-run.sh permission_mode mapping & error cap non-exit-3
jq '.permission_mode = "acceptEdits"' "$T/ragy/W-AGY.dispatch.json" > "$T/ragy/W-AGY-ae.dispatch.json"
o_ae="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" bash "$S/mc-run.sh" --dry-run --harness agy "$T/ragy/W-AGY-ae.dispatch.json" mc-worker-flash "$T/brief.md")"
check "agy mc-run dry-run permission_mode=acceptEdits emits --mode accept-edits without --dangerously-skip-permissions" bash -c 'printf "%s" "$1" | grep -qF -- "--mode accept-edits" && ! printf "%s" "$1" | grep -qF -- "--dangerously-skip-permissions"' _ "$o_ae"

jq '.permission_mode = "plan"' "$T/ragy/W-AGY.dispatch.json" > "$T/ragy/W-AGY-plan.dispatch.json"
o_plan="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" bash "$S/mc-run.sh" --dry-run --harness agy "$T/ragy/W-AGY-plan.dispatch.json" mc-worker-flash "$T/brief.md")"
check "agy mc-run dry-run permission_mode=plan emits --mode plan without --dangerously-skip-permissions" bash -c 'printf "%s" "$1" | grep -qF -- "--mode plan" && ! printf "%s" "$1" | grep -qF -- "--dangerously-skip-permissions"' _ "$o_plan"

mkdir -p "$T/fakebin_run"
printf '%s\n' '#!/usr/bin/env bash' 'echo '\''{"status":"success","turns":2}'\''' > "$T/fakebin_run/agy"; chmod +x "$T/fakebin_run/agy"
DISP_EC="$(mk_disp "$WT" '{"unit":"W-ERRCAP","harness":"agy"}')"
printf 'turns=2 cap=40 reserve_at=35 updated=2026-01-01T00:00:00Z\nevent: 2026-01-01T00:00:00Z error cap: turns or cap unknown\n' > "$DISP_EC.gauge"
check "agy mc-run with error cap in .gauge exits 0 (not 3)" bash -c "PATH='$T/fakebin_run:$PATH' HOME='$T/emptyhome' AGY_CONFIG_DIR='$T/emptyagy' bash '$S/mc-run.sh' --harness agy '$DISP_EC' mc-worker-flash '$T/brief.md' >/dev/null"

# 8. mc-install-agents.sh --harness agy injects hooks: pointing to hooks.json in copied frontmatter
check "agy mc-install-agents injects hooks pointing to hooks.json in copied frontmatter" bash -c '
  for f in "'"$T"'/agycfg/agents/mc-worker-pro.md" "'"$T"'/agycfg/agents/mc-worker-flash.md"; do
    fm="$(awk '\''NR==1 && $0=="---"{f=1;next} f && $0=="---"{exit} f{print}'\'' "$f")"
    printf "%s\n" "$fm" | grep -q "^hooks:" || exit 1
    printf "%s\n" "$fm" | grep -qF "'"$ROOT"'/hooks.json" || exit 1
  done
'

# 9. G-A: permission_mode=plan omits --disable-slash-commands while acceptEdits/bypassPermissions keep it
o_bp="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" bash "$S/mc-run.sh" --dry-run --harness agy "$T/ragy/W-AGY.dispatch.json" mc-worker-flash "$T/brief.md")"
check "G-A: agy mc-run plan omits --disable-slash-commands while acceptEdits and bypassPermissions keep it" bash -c '
  printf "%s" "$1" | grep -qF -- "--mode plan" || exit 1
  ! printf "%s" "$1" | grep -qF -- "--disable-slash-commands" || exit 1
  printf "%s" "$2" | grep -qF -- "--disable-slash-commands" || exit 1
  printf "%s" "$3" | grep -qF -- "--disable-slash-commands" || exit 1
' _ "$o_plan" "$o_ae" "$o_bp"

# 10. G-B: MC_AGY_MODEL_FLASH env var and --model CLI override
o_gm="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" MC_AGY_MODEL_FLASH=gemini-4-neon-medium bash "$S/mc-run.sh" --dry-run --harness agy "$T/ragy/W-AGY.dispatch.json" mc-worker-flash "$T/brief.md")"
check "G-B: agy mc-run resolves MC_AGY_MODEL_FLASH into --model and dry-run summary" bash -c '
  printf "%s" "$1" | head -1 | grep -qF -- "--model gemini-4-neon-medium" && printf "%s" "$1" | grep -qF -- "model=gemini-4-neon-medium"
' _ "$o_gm"
o_gmo="$(cd "$P" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" MC_AGY_MODEL_FLASH=gemini-4-neon-medium bash "$S/mc-run.sh" --dry-run --harness agy --model gemini-4-carbon-medium "$T/ragy/W-AGY.dispatch.json" mc-worker-flash "$T/brief.md")"
check "G-B: agy mc-run --model overrides MC_AGY_MODEL_FLASH" bash -c '
  printf "%s" "$1" | head -1 | grep -qF -- "--model gemini-4-carbon-medium" && ! printf "%s" "$1" | grep -qF -- "gemini-4-neon-medium"
' _ "$o_gmo"

# 11. G-D: hooks.json mixed event shape and agy plugin validate check
check "G-D: agy hooks.json uses flat handlers for PreInvocation/Stop and matcher groups for PreToolUse/PostToolUse" jq -e '
  (.["mission-command"].PreInvocation | type == "array" and length > 0 and all((has("hooks") | not) and (.type | type == "string" and length > 0) and (.command | type == "string" and length > 0)))
  and (.["mission-command"].Stop | type == "array" and length > 0 and all((has("hooks") | not) and (.type | type == "string" and length > 0) and (.command | type == "string" and length > 0)))
  and (.["mission-command"].PreToolUse | type == "array" and length > 0 and all(has("matcher") and (.hooks | type == "array" and length > 0)))
  and (.["mission-command"].PostToolUse | type == "array" and length > 0 and all(has("matcher") and (.hooks | type == "array" and length > 0)))
' "$ROOT/hooks.json"
if command -v agy >/dev/null 2>&1; then
  check "G-D: agy plugin validate on root reports only expected Claude-compat findings" bash -c '
    agy plugin validate --json "$1" 2>/dev/null | jq -e '\''
      .components.hooks == 1 and .components.skills == 1
      and ([.findings[] | select(.severity == "error" and (.file != "agents/mc-worker-opus.md" and .file != "agents/mc-worker-sonnet.md"))] | length) == 0
      and ([.findings[] | select(.severity == "warning" and .file != "hooks/hooks.json")] | length) == 0
    '\''
  ' _ "$ROOT"
  check "G-D: agy plugin validate passes exit 0 with 0 findings on AGY bundle layout" bash -c '
    p="$1/agy-bundle"
    rm -rf "$p" && cp -r "$2" "$p"
    rm -rf "$p/agents" "$p/hooks"
    mv "$p/agy/agents" "$p/agents"
    out="$(agy plugin validate --json "$p")" && jq -e '\''.components.agents == 2 and .components.hooks == 1 and .components.skills == 1 and (.findings | length) == 0'\'' <<< "$out"
  ' _ "$T" "$ROOT"
fi

# 12. N2: mc_turn_counter_inc clears empty meta-less .turns.lock in < 500 ms
check "N2: agy mc_turn_counter_inc clears empty meta-less .turns.lock in <500ms" bash -c '
  . "'"$S"'/mc-hook-lib.sh"
  MC_IN="{\"conversationId\":\"agy-metaless-lock\"}"
  f="$(mc_turn_counter_file)"
  mkdir -p "$(dirname "$f")"
  printf "2\n" > "$f"
  mkdir -p "$f.lock"
  t0="$(date +%s%3N)"
  n="$(mc_turn_counter_inc)"
  t1="$(date +%s%3N)"
  [ "$n" -eq 3 ] && [ "$(cat "$f")" = "3" ] && [ ! -d "$f.lock" ] && [ "$((t1 - t0))" -lt 500 ]
'

# 13. SKILL.md byte size stays within AGY 24 KiB limit
check "SKILL.md stays within 24576-byte limit" bash -c '[ "$(wc -c < "$1/SKILL.md")" -le 24576 ]' _ "$ROOT"

# 14. N1: abnormal terminationReason with clean worktree and filled return records ended=landed
for tr_reason in ERROR MAX_TOKEN_BUDGET_EXCEEDED; do
  WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"harness":"agy","cap":40,"reserve":6}')"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
  printf 'turns=5 cap=40 reserve_at=35 updated=2026-01-01T00:00:00Z\n' > "$DISP.gauge"
  o_tr_ok="$(jq -nc --arg cid "agy-st-ok-$tr_reason" --arg d "$DISP" --arg tr "$tr_reason" '{conversationId:$cid,lastUserInput:("MC_DISPATCH=" + $d + "\nwork"),terminationReason:$tr}' | bash "$S/mc-hook.sh" stop-gate)"
  check "N1: agy stop gate on $tr_reason when landed logs no unlanded event" bash -c '[ -z "$1" ] && ! grep -q "stop-gate released, still unlanded" "$2"' _ "$o_tr_ok" "$DISP.gauge"
  bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
  check "N1: agy mc-land on $tr_reason when landed records ended=landed" bash -c "awk -F'\t' 'NR==2 && \$7==\"landed\"' '$(dirname "$DISP")/outcomes.tsv' | grep -q ."
done

# 15. mc-run inherit warning names MC_AGY_MODEL (not MC_AGY_MODEL_PRO)
WT_INH="$(mk_wt)"; mkdir -p "$WT_INH/.agents/agents"
printf -- '---\nname: inh-worker\ndescription: test\nmodel: inherit\ntools: [read_file]\n---\n<!-- mc-max-turns: 10 -->\nwork\n' > "$WT_INH/.agents/agents/inh-worker.md"
DISP_INH="$(mk_disp "$WT_INH" '{"unit":"W-INH","harness":"agy"}')"
inh_err="$(cd "$WT_INH" && HOME="$T/emptyhome" AGY_CONFIG_DIR="$T/emptyagy" PATH="$T/fakebin_run:$PATH" bash "$S/mc-run.sh" --harness agy "$DISP_INH" inh-worker "$T/brief.md" 2>&1 >/dev/null)"
check "G-B: inherit warning names MC_AGY_MODEL and not MC_AGY_MODEL_PRO" bash -c 'printf "%s" "$1" | grep -qF "MC_AGY_MODEL" && ! printf "%s" "$1" | grep -qF "MC_AGY_MODEL_PRO"' _ "$inh_err"

# 16. mc-install-agents --harness agy plugin-awareness, --force upgrade, token boundary, and --help completeness
printf -- '- mission-command (enabled, 1.6.0)\n' > "$T/agy-pl-yes.txt"
check "agy mc-install-agents omits hooks injection when plugin is already listed (including --force)" bash -c "
  PATH='$T/fakebin:$PATH' FAKE_AGY_PLUGIN_LIST='$T/agy-pl-yes.txt' HOME='$T/emptyhome' AGY_CONFIG_DIR='$T/agycfg_pl' bash '$S/mc-install-agents.sh' --harness agy >/dev/null &&
  PATH='$T/fakebin:$PATH' FAKE_AGY_PLUGIN_LIST='$T/agy-pl-yes.txt' HOME='$T/emptyhome' AGY_CONFIG_DIR='$T/agycfg_pl' bash '$S/mc-install-agents.sh' --harness agy --force >/dev/null &&
  [ -f '$T/agycfg_pl/agents/mc-worker-pro.md' ] && ! grep -q '^hooks:' '$T/agycfg_pl/agents/mc-worker-pro.md'
"
printf -- '- other-mission-command-helper (enabled, 1.0.0)\n' > "$T/agy-pl-other.txt"
check "agy mc-install-agents does not treat substring plugin name as mission-command" bash -c "
  PATH='$T/fakebin:$PATH' FAKE_AGY_PLUGIN_LIST='$T/agy-pl-other.txt' HOME='$T/emptyhome' AGY_CONFIG_DIR='$T/agycfg_other' bash '$S/mc-install-agents.sh' --harness agy >/dev/null &&
  grep -q '^hooks:' '$T/agycfg_other/agents/mc-worker-pro.md'
"
check "mc-install-agents --help prints full header cleanly" bash -c "o=\$(bash '$S/mc-install-agents.sh' --help); printf '%s' \"\$o\" | grep -qF -- \"--force overrides file overwrite\""

# 17. N2: _mc_pid_alive treats EPERM (pid=1) as alive and 15 parallel increments produce exact count with zero stderr
check "N2: _mc_pid_alive preserves live EPERM PID lock and parallel increments emit zero stderr" bash -c '
  . "'"$S"'/mc-hook-lib.sh"
  _mc_pid_alive 1 || exit 1
  MC_IN="{\"conversationId\":\"agy-par-15\"}"
  f="$(mc_turn_counter_file)"
  rm -rf "$f" "$f.lock" "$f.lock".rel.*
  err_out="$({ for _i in $(seq 1 15); do ( . "'"$S"'/mc-hook-lib.sh"; MC_IN="{\"conversationId\":\"agy-par-15\"}"; mc_turn_counter_inc >/dev/null ) & done; wait; } 2>&1)"
  [ -z "$err_out" ] && [ "$(cat "$f")" = "15" ]
'

echo "passed $PASS failed $FAIL"
[ "$FAIL" -eq 0 ]
