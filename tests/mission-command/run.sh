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
  MSYS2_ARG_CONV_EXCL='*' jq -n --arg wt "$1" --arg rf "$dir/ret.md" --arg tr "$dir/TRACKER.md" --argjson x "${2:-{\}}" \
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
# MSYS2 (Git Bash): a copied binary cannot start away from its msys-2.0.dll, so
# the folder holds exec wrappers instead (still no jq in it), and a drive-form
# $T (D:/...) would split PATH at its colon.
NOJQ="$(cd "$T/nojq" && pwd)"
PATH="$NOJQ" dirname / >/dev/null 2>&1 || { rm -f "$T/nojq"/*; for b in bash cat dirname mkdir date tr git grep realpath mv rm; do
  printf '#!%s\nexec %s "$@"\n' "$BASH_BIN" "$(command -v $b)" > "$T/nojq/$b"; chmod +x "$T/nojq/$b"; done; }
check "missing jq: one line in errors.log (finding 12)" bash -c "o=\$(printf '{}' | PATH='$NOJQ' MC_HOOK_TMP='$T/nojqtmp' '$BASH_BIN' '$S/mc-reserve.sh' 2>&1); [ -z \"\$o\" ] && [ \$(wc -l < '$T/nojqtmp/errors.log') -eq 1 ] && grep -q 'mc-reserve.sh: jq missing' '$T/nojqtmp/errors.log'"

check "conductor scripts without jq: exit 2, one line naming the install" bash -c 'for c in mc-dispatch mc-land mc-run; do o=$(PATH="$1" "$2" "$3/$c.sh" x y z 2>&1 >/dev/null); rc=$?; [ $rc -eq 2 ] && [ $(printf "%s\n" "$o" | wc -l) -eq 1 ] && printf "%s" "$o" | grep -qF "winget install jqlang.jq" && printf "%s" "$o" | grep -qF "apt install jq" || exit 1; done' _ "$NOJQ" "$BASH_BIN" "$S"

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
# "Already landed" is the script's own marker, never a heading the worker wrote (B1).
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"gate":"test -f base.txt"}')"; D="$(dirname "$DISP")"; RF="$D/ret.md"
printf '# Return: W-1\n\n## Return\nDid the thing because of the reason.\nChanged foo.ts; test passed 12/12.\nCommand: bash tests/run.sh, 30 cases.\n\n## Landing\nturns: 9\ncommit: abc\ngate: 0\n' > "$RF"; echo left > "$WT/left.txt"
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land: a worker-written '## Landing' heading without the marker still lands: gate runs, leftovers committed, one row" bash -c "[ -f '$D/W-1.gate.log' ] && [ -z \"\$(git -C '$WT' status --porcelain)\" ] && git -C '$WT' log -1 --format=%s | grep -qF 'wip(W-1)' && [ \$(wc -l < '$D/outcomes.tsv') -eq 2 ]"
check "mc-land: after a worker-written heading its own section is appended with the note line" bash -c "[ \$(grep -c '^## Landing' '$RF') -eq 2 ] && grep -q '^- date: ' '$RF' && grep -A1 -- '^- outside owns: ' '$RF' | tail -n 1 | grep -qxF -- '- note: the return file already had a \"## Landing\" heading before this landing'"
check "mc-land: the summary after a worker-written heading does not say already landed" bash -c "printf '%s' '$o' | grep -q '^\[mc-land\] W-1: ' && ! printf '%s' '$o' | grep -q 'already landed'"
check "mc-land: after a landing the marker holds exactly the printed summary line" bash -c "[ -n '$o' ] && [ \"\$(cat '$DISP.landed')\" = '$o' ]"
WT="$(mk_wt)"; DISP="$(mk_disp "$WT" '{"gate":"true"}')"; D="$(dirname "$DISP")"; RF="$D/ret.md"; filled "$RF"; echo left > "$WT/left.txt"
echo '[mc-land] W-1: turns=7/40 leftovers=clean gate=0 log=/x/W-1.gate.log outside=0' > "$DISP.landed"; H1="$(git -C "$WT" rev-parse HEAD)"
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land: the marker alone means already landed: no commit, no gate, no row, no section" bash -c "[ \"\$(git -C '$WT' rev-parse HEAD)\" = '$H1' ] && git -C '$WT' status --porcelain | grep -q left.txt && [ ! -e '$D/W-1.gate.log' ] && [ ! -e '$D/outcomes.tsv' ] && ! grep -q '^## Landing' '$RF'"
check "mc-land: the marker alone prints the saved line with (already landed; nothing done)" [ "$o" = "[mc-land] W-1: turns=7/40 leftovers=clean gate=0 log=/x/W-1.gate.log outside=0 (already landed; nothing done)" ]
WT="$(mk_wt)"; D="$(mktemp -d "$T/d.XXXXXX")"; DISP="$D/W-3.dispatch.json"
redispatch() { bash "$S/mc-dispatch.sh" --unit W-3 --agent fake --cap 40 --worktree "$WT" --return "$D/ret.md" --gate "true" --out "$DISP" >/dev/null 2>&1; }
redispatch; filled "$D/ret.md"; bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
m_before="$([ -s "$DISP.landed" ] && echo yes)"; rm -f "$D/W-3.gate.log"; redispatch
check "mc-dispatch written again with the same --out removes the landed marker" bash -c "[ '$m_before' = yes ] && [ ! -e '$DISP.landed' ]"
o="$(bash "$S/mc-land.sh" "$DISP")"
check "mc-land after a re-dispatch lands again: the gate runs again and outcomes.tsv has a second row" bash -c "[ -f '$D/W-3.gate.log' ] && [ \$(awk -F'\t' '\$2==\"W-3\"' '$D/outcomes.tsv' | wc -l) -eq 2 ] && ! printf '%s' '$o' | grep -q 'already landed' && [ -s '$DISP.landed' ]"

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

# --- jq that writes CR LF (native Windows jq.exe) --------------------------------
# A shim named jq, first on PATH for these cases only (crlf CMD...), runs the
# real jq and ends every output line with CR LF, as a native Windows jq.exe does.
REAL_JQ="$(command -v jq)"; CRLF_BIN="$T/crlf-bin"; mkdir -p "$CRLF_BIN"
cat > "$CRLF_BIN/jq" <<SHIM
#!/usr/bin/env bash
"$REAL_JQ" "\$@" | awk '{ printf "%s\r\n", \$0 }'
exit "\${PIPESTATUS[0]}"
SHIM
chmod +x "$CRLF_BIN/jq"
crlf() { PATH="$CRLF_BIN:$PATH" "$@"; }
lib() { crlf bash -c '. "$1/mc-hook-lib.sh"; shift; "$@"' _ "$S" "$@"; }
CJ="$T/crlf.json"; printf '{"a":["x","y"],"m":"l1\\nl2"}' > "$CJ"
check "CR LF: the shim ends every line with CR LF (control)" [ "$(crlf jq -r '.a[]' "$CJ" | od -An -c | tr -d ' \n')" = 'x\r\ny\r\n' ]
check "CR LF: mc_jq returns a list with no CR" [ "$(lib mc_jq -r '.a[]' "$CJ")" = $'x\ny' ]
check "CR LF: mc_jq returns a multi-line string with no CR" [ "$(lib mc_jq -r '.m' "$CJ")" = $'l1\nl2' ]
o="$(lib mc_jq -r -e '.a[], .missing' "$CJ" 2>/dev/null)"; rc=$?
check "CR LF: mc_jq keeps jq's exit status (-e ending on a missing key is 1) and its lines lose the CR" [ "$rc" -eq 1 -a "$o" = $'x\ny\nnull' ]
rc_real="$(printf '{"a":1}\n{"a":2}\n{bad' | jq -r .a >/dev/null 2>&1; echo $?)"; o="$(printf '{"a":1}\n{"a":2}\n{bad' | lib mc_jq -r .a 2>/dev/null)"; rc=$?
check "CR LF: mc_jq keeps jq's exit status on a parse error and the lines before it lose the CR" [ "$rc_real" -ne 0 -a "$rc" -eq "$rc_real" -a "$o" = $'1\n2' ]
check "CR LF: mc_jq passes stdin through, its lines without CR" [ "$(printf '{"s":["a","b"]}' | lib mc_jq -r '.s[]')" = $'a\nb' ]
WT="$(mk_wt)"; mkdir -p "$WT/src" "$WT/docs" "$WT/tests"; echo s > "$WT/src/a.ts"; echo d > "$WT/docs/a.md"; echo t > "$WT/tests/a.test"
git -C "$WT" add -A && git -C "$WT" commit -q -m layout >/dev/null 2>&1
DISP="$(mk_disp "$WT" "$(jq -nc --arg b "$(git -C "$WT" rev-parse HEAD)" '{owns:["src","docs"],base:$b,gate:"true"}')")"; RF="$(dirname "$DISP")/ret.md"; filled "$RF"
echo code > "$WT/src/a.ts"; echo skip > "$WT/tests/a.test"; git -C "$WT" add -A; git -C "$WT" commit -q -m 'wip: unit'
o="$(crlf bash "$S/mc-land.sh" "$DISP" 2>&1)"
check "CR LF: mc-land with two owns pathspecs names only the file outside them" bash -c "grep -qx -- '- outside owns: 1 (tests/a.test)' '$RF' && printf '%s' '$o' | grep -q ' outside=1\$'"
WT="$(mk_wt)"; mkdir -p "$WT/unit" "$WT/other"; DISP="$(mk_disp "$WT" '{"scope":["unit"]}')"; filled "$(dirname "$DISP")/ret.md"
echo dirt > "$WT/unit/y.txt"; echo dirt > "$WT/other/x.txt"
crlf bash "$S/mc-land.sh" "$DISP" >/dev/null 2>&1
check "CR LF: mc-land commits dirt inside the scope as the wip leftovers commit" bash -c "git -C '$WT' log -1 --format=%s | grep -qF 'wip(W-1)' && [ \"\$(git -C '$WT' show --name-only --format= HEAD)\" = unit/y.txt ] && git -C '$WT' status --porcelain | grep -q other/"
WT="$(mk_wt)"; mkdir -p "$WT/unit" "$WT/other"; DISP="$(mk_disp "$WT" '{"scope":["unit"]}')"; filled "$(dirname "$DISP")/ret.md"; TR="$(mk_transcript 20 "$T/crlf-tr.jsonl" "$DISP")"
echo dirt > "$WT/unit/y.txt"
check "CR LF: stop gate with a scope blocks on dirt inside it" has "$(crlf stop "$TR")" "dirty worktree: 1 paths"
WT="$(mk_wt)"; DISP="$(mk_disp "$WT")"; filled "$(dirname "$DISP")/ret.md"; TR="$(mk_transcript 36 "$T/crlf-tr36.jsonl" "$DISP")"; INWT="$(jq -nc --arg c "$WT" '{cwd:$c}')"
check "CR LF: reserve allows a multi-line git commit -F - heredoc" empty "$(crlf pre_bash "$TR" "git -C $WT commit -F - <<'EOF'
subject
body line
EOF" "$INWT")"
check "CR LF: reserve still denies a non-landing command (control)" denied "$(crlf pre_bash "$TR" "pnpm test" "$INWT")"
check "CR LF: PATH is restored, later sections run the real jq" [ "$(command -v jq)" = "$REAL_JQ" ]

# --- mc-cleanup.sh (and mc-dispatch.sh --into)--------------------------------------
WT="$(mk_wt)"
(cd "$P" && HOME="$T/home" bash "$S/mc-dispatch.sh" --unit W-IN --agent fake --worktree "$WT" --return "$T/rin/W-IN.md" --out "$T/rin/W-IN.dispatch.json" --into main) >/dev/null
check "mc-dispatch --into records into" jq -e '.into == "main"' "$T/rin/W-IN.dispatch.json"
check "mc-dispatch without --into writes no into key" jq -e 'has("into") | not' "$T/r9/W-9.dispatch.json"

gc() { git -C "$1" -c user.email=t@t -c user.name=t -c commit.gpgsign=false "${@:2}"; }
# mk_unit → sets REPO (main working tree), INTO (its branch), UWT (unit worktree on branch u), UTIP;
# the unit commits one file u.txt.
mk_unit() {
  REPO="$(mk_wt)"; INTO="$(git -C "$REPO" symbolic-ref --short HEAD)"; UWT="$(mktemp -d "$T/uwt.XXXXXX")"; rmdir "$UWT"
  git -C "$REPO" worktree add -q -b u "$UWT" >/dev/null 2>&1
  echo u > "$UWT/u.txt"; gc "$UWT" add u.txt; gc "$UWT" commit -q -m unit
  UTIP="$(git -C "$UWT" rev-parse HEAD)"
}
gone() { [ ! -e "$UWT" ] && ! git -C "$REPO" show-ref -q --verify refs/heads/u; }
both() { [ -d "$UWT" ] && git -C "$REPO" show-ref -q --verify refs/heads/u; }

mk_unit; gc "$REPO" merge -q --no-ff -m merge u
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes worktree and branch after a real merge" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 removed: ' && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone"

mk_unit; gc "$REPO" merge -q --squash u >/dev/null 2>&1; gc "$REPO" commit -q -m squash
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes worktree and branch after a squash merge" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 removed: ' && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup second run: already clean, one removed row holding the old tip" bash -c "[ $rc -eq 0 ] && [ '$o' = 'mc-cleanup: W-1 nothing: already clean' ] && [ \$(wc -l < '$(dirname "$D")/cleanup.tsv') -eq 3 ] && awk -F'\t' 'NR==3 && \$2==\"W-1\" && \$3==\"nothing\" && \$7==\"already clean\"' '$(dirname "$D")/cleanup.tsv' | grep -q . && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone && [ \$(awk -F'\t' '\$3==\"removed\"' '$(dirname "$D")/cleanup.tsv' | wc -l) -eq 1 ] && awk -F'\t' 'NR==2 && \$2==\"W-1\" && \$3==\"removed\" && \$4==\"u\" && \$5==\"$UTIP\" && \$6==\"$INTO\"' '$(dirname "$D")/cleanup.tsv' | grep -q . && head -1 '$(dirname "$D")/cleanup.tsv' | grep -qx \"date\$(printf '\t')unit\$(printf '\t')result\$(printf '\t')branch\$(printf '\t')tip\$(printf '\t')into\$(printf '\t')reason\""

mk_unit; gc "$REPO" merge -q --squash u >/dev/null 2>&1; gc "$REPO" commit -q -m squash; echo dirt > "$UWT/dirt.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps both when the worktree is dirty" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 kept: dirty: 1 paths; run mc-land.sh first' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; gc "$REPO" merge -q --squash u >/dev/null 2>&1; gc "$REPO" commit -q -m squash; echo more > "$UWT/v.txt"; gc "$UWT" add v.txt; gc "$UWT" commit -q -m more
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps both when the branch has a commit not in into" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: content not proven to be in $INTO' && $(declare -f both); UWT='$UWT' REPO='$REPO' both && awk -F'\t' 'NR==2 && \$3==\"kept\"' '$(dirname "$D")/cleanup.tsv' | grep -q ."

mk_unit; D="$(mk_disp "$REPO" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup: the main working tree on into itself is nothing and keeps everything" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -qF 'nothing: branch $INTO is $INTO itself: the unit has no worktree or branch of its own' && [ -d '$REPO/.git' ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; git -C "$UWT" checkout -q --detach; D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a detached HEAD" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: detached HEAD: no branch to judge' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" --dry-run "$D")"; rc=$?
check "mc-cleanup --dry-run changes nothing and writes no cleanup.tsv" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 would-removed: ' && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"

D="$(mk_disp "$UWT" '{"landing":"return-only"}')"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup: a return-only dispatch is nothing" bash -c "[ $rc -eq 0 ] && [ '$o' = 'mc-cleanup: W-1 nothing: no worktree or branch to clean' ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; gc "$REPO" branch other "$(git -C "$REPO" rev-parse HEAD~1)"
D="$(mk_disp "$UWT" '{"into":"other"}')"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup judges against the dispatch's into (other: not merged, kept)" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: content not proven to be in other' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"
o="$(bash "$S/mc-cleanup.sh" --into "$INTO" "$D")"; rc=$?
check "mc-cleanup --into overrides the dispatch value" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 removed: ' && awk -F'\t' 'NR==3 && \$6==\"$INTO\"' '$(dirname "$D")/cleanup.tsv' | grep -q . && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone"

mk_unit; D="$(mk_disp "$UWT")"
check "mc-cleanup without into exits 2 and changes nothing" bash -c "bash '$S/mc-cleanup.sh' '$D' >/dev/null 2>&1; [ \$? -eq 2 ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"
check "mc-cleanup with an unresolvable into exits 2" bash -c "bash '$S/mc-cleanup.sh' --into no-such-ref '$D' >/dev/null 2>&1; [ \$? -eq 2 ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"

SW="$T/sweep"; mkdir -p "$SW"
mk_unit; gc "$REPO" merge -q --squash u >/dev/null 2>&1; gc "$REPO" commit -q -m squash
jq -n --arg w "$UWT" --arg i "$INTO" '{unit:"S-1",worktree:$w,into:$i}' > "$SW/S-1.dispatch.json"; R1="$REPO" U1="$UWT"
mk_unit; echo dirt > "$UWT/dirt.txt"
jq -n --arg w "$UWT" --arg i "$INTO" '{unit:"S-2",worktree:$w,into:$i}' > "$SW/S-2.dispatch.json"
jq -n --arg w "$UWT" '{unit:"S-3",worktree:$w,landing:"return-only"}' > "$SW/S-3.dispatch.json"
echo '{"subtype":"success"}' > "$SW/S-1.run.json"
o="$(bash "$S/mc-cleanup.sh" --sweep "$SW")"; rc=$?
check "mc-cleanup --sweep: three lines, the totals, exit 1 when one is kept" bash -c "[ $rc -eq 1 ] && [ \$(printf '%s\n' '$o' | wc -l) -eq 4 ] && printf '%s' '$o' | grep -q '^mc-cleanup: S-1 removed: ' && printf '%s' '$o' | grep -q '^mc-cleanup: S-2 kept: dirty: 1 paths' && printf '%s' '$o' | grep -qx 'mc-cleanup: S-3 nothing: no worktree or branch to clean' && printf '%s' '$o' | tail -1 | grep -qx 'mc-cleanup: sweep: 1 removed, 1 kept, 1 nothing' && [ ! -e '$U1' ] && ! git -C '$R1' show-ref -q --verify refs/heads/u && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

# Each case below failed on the pre-M3 script (refuter V2's reproductions).
mk_unit; gc "$REPO" merge -q --no-ff -m merge u; echo .env >> "$REPO/.git/info/exclude"; echo SECRET > "$UWT/.env"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps an ignored .env without --discard-ignored" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: 1 ignored paths (.env): check them, then rerun with --discard-ignored' && [ -f '$UWT/.env' ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both"
o="$(bash "$S/mc-cleanup.sh" --discard-ignored "$D")"; rc=$?
check "mc-cleanup --discard-ignored removes a worktree holding only ignored files" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 removed: ' && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$REPO" config status.showUntrackedFiles no; echo precious > "$UWT/notes.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps an untracked file under status.showUntrackedFiles=no" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: dirty: 1 paths' && [ -f '$UWT/notes.txt' ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

for flag in skip-worktree assume-unchanged; do
  mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" update-index "--$flag" u.txt; echo LOCALEDIT > "$UWT/u.txt"
  D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
  o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
  check "mc-cleanup keeps an edit hidden by $flag" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: hidden local edit: u.txt (skip-worktree or assume-unchanged)' && grep -qx LOCALEDIT '$UWT/u.txt' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"
done
mk_unit; git -C "$UWT" update-index --skip-worktree u.txt; gc "$REPO" merge -q --no-ff -m merge u
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes when a skip-worktree file is unchanged" bash -c "[ $rc -eq 0 ] && $(declare -f gone); UWT='$UWT' REPO='$REPO' gone"

mk_unit; gc "$REPO" checkout -q -b cp; echo u > "$REPO/u.txt"; gc "$REPO" add u.txt; gc "$REPO" commit -q -m same
gc "$REPO" checkout -q "$INTO"; gc "$REPO" merge -q --no-ff -m merge u; gc "$UWT" cherry-pick cp >/dev/null 2>&1
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a cherry-pick in progress" bash -c "[ -e '$(git -C "$UWT" rev-parse --path-format=absolute --git-path CHERRY_PICK_HEAD)' ] && [ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: operation in progress: CHERRY_PICK_HEAD' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; D="$(mk_disp "$UWT")"
for bad in HEAD~0 "$UTIP"; do
  check "mc-cleanup into=${bad:0:7} exits 2 and removes nothing" bash -c "o=\$(bash '$S/mc-cleanup.sh' --into '$bad' '$D' 2>&1); [ \$? -eq 2 ] && printf '%s' \"\$o\" | grep -qF 'into must be a branch, remote-tracking branch or tag' && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"
done
git -C "$REPO" tag "$INTO" u
o="$(bash "$S/mc-cleanup.sh" --into "$INTO" "$D" 2>/dev/null)"; rc=$?
check "mc-cleanup: a tag named like the integration branch does not win over it" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: content not proven to be in $INTO' && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; D="$(mk_disp . "{\"into\":\"$INTO\"}")"
rc="$(cd "$UWT" && bash "$S/mc-cleanup.sh" "$D" >/dev/null 2>&1; echo $?)"
check "mc-cleanup: a relative worktree exits 2 and removes nothing" bash -c "[ $rc -eq 2 ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"
mkdir "$UWT/sub"; D="$(mk_disp "$UWT/sub" "{\"into\":\"$INTO\"}")"
check "mc-cleanup: a subdirectory worktree exits 2 and removes nothing" bash -c "bash '$S/mc-cleanup.sh' '$D' >/dev/null 2>&1; [ \$? -eq 2 ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both && [ ! -e '$(dirname "$D")/cleanup.tsv' ]"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; WT2="$T/wt2.$RANDOM"; git -C "$REPO" worktree add -q -f "$WT2" u >/dev/null 2>&1
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a branch checked out in a second worktree, both worktrees present" bash -c "[ $rc -eq 1 ] && printf '%s' '$o' | grep -qF 'kept: branch is checked out in another worktree: ' && [ -d '$WT2' ] && $(declare -f both); UWT='$UWT' REPO='$REPO' both"

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$REPO" update-ref refs/heads/-x "$UTIP"; git -C "$UWT" symbolic-ref HEAD refs/heads/-x
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes a branch named -x cleanly" bash -c "[ $rc -eq 0 ] && printf '%s' '$o' | grep -q '^mc-cleanup: W-1 removed: worktree and branch -x removed' && [ ! -e '$UWT' ] && ! git -C '$REPO' show-ref -q --verify refs/heads/-x"

mk_unit; D="$(mk_disp "$REPO" "{\"into\":\"$INTO\",\"unit\":\"a\\tb\\nc\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup flattens a tab and newline in unit" bash -c "[ $rc -eq 0 ] && [ \$(printf '%s\n' '$o' | wc -l) -eq 1 ] && [ \$(wc -l < '$(dirname "$D")/cleanup.tsv') -eq 2 ] && awk -F'\t' 'NR==2 && NF==7 && \$2==\"a b c\"' '$(dirname "$D")/cleanup.tsv' | grep -q ."

# Each case below failed on f159e9d (refuter V3's findings), or let a wrong script pass (V3 Item 3).
# They run in this shell (check ... eval), reading the fixture variables directly.
mk_unit; gc "$REPO" merge -q --no-ff -m merge u; echo p > "$UWT/p.txt"; gc "$UWT" add p.txt; gc "$UWT" commit -q -m parked
PARKED="$(git -C "$UWT" rev-parse HEAD)"; git -C "$UWT" update-ref refs/worktree/keep "$PARKED"; git -C "$UWT" reset -q --hard HEAD~1
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a commit held only by a per-worktree ref" eval '[ $rc -eq 1 ] && has "$o" "kept: per-worktree refs exist: refs/worktree/keep" && both && [ "$(git -C "$UWT" rev-parse refs/worktree/keep)" = "$PARKED" ]'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u
gc "$REPO" checkout -q -b s "$INTO~1"; echo s1 > "$REPO/u.txt"; gc "$REPO" add u.txt; gc "$REPO" commit -q -m s1
echo s2 > "$REPO/s2.txt"; gc "$REPO" add s2.txt; gc "$REPO" commit -q -m s2; gc "$REPO" checkout -q "$INTO"
gc "$UWT" cherry-pick s~1 s >/dev/null 2>&1; gc "$UWT" checkout -q --ours u.txt; gc "$UWT" add u.txt; gc "$UWT" commit -q --allow-empty --no-edit
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a pending cherry-pick sequence (sequencer, no CHERRY_PICK_HEAD)" eval '[ -d "$(git -C "$UWT" rev-parse --path-format=absolute --git-path sequencer)" ] && [ $rc -eq 1 ] && has "$o" "kept: operation in progress: sequencer" && both'

mk_unit; mkdir "$UWT/in" "$UWT/out"; echo a > "$UWT/in/a"; echo b > "$UWT/out/b"; gc "$UWT" add in out; gc "$UWT" commit -q -m dirs
gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" sparse-checkout set in >/dev/null 2>&1
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes a merged sparse-checkout worktree" eval '[ ! -e "$UWT/out/b" ] && [ $rc -eq 0 ] && has "$o" "W-1 removed: " && gone'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" update-index --skip-worktree u.txt; rm "$UWT/u.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes when a skip-worktree file was deleted by hand" eval '[ $rc -eq 0 ] && has "$o" "W-1 removed: " && gone'
mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" update-index --assume-unchanged u.txt; rm "$UWT/u.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps when an assume-unchanged file was deleted by hand" eval '[ $rc -eq 1 ] && has "$o" "kept: hidden local edit: u.txt (skip-worktree or assume-unchanged)" && both'

mk_unit; printf 'a\r\nb\r\n' > "$UWT/crlf.txt"; gc "$UWT" add crlf.txt; gc "$UWT" commit -q -m crlf
gc "$REPO" merge -q --no-ff -m merge u; git -C "$REPO" config core.autocrlf true; git -C "$UWT" update-index --skip-worktree crlf.txt
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes an unchanged CRLF skip-worktree file under core.autocrlf true" eval '[ $rc -eq 0 ] && has "$o" "W-1 removed: " && gone'

# Without cygpath, C:/ is relative: here it would resolve through a symlink named C: to a merged worktree.
if ! command -v cygpath >/dev/null 2>&1; then
  mk_unit; gc "$REPO" merge -q --no-ff -m merge u; CWD="$(mktemp -d "$T/cwd.XXXXXX")"; ln -s "$UWT" "$CWD/C:"
  D="$(mk_disp "C:/" "{\"into\":\"$INTO\"}")"
  rc="$(cd "$CWD" && bash "$S/mc-cleanup.sh" "$D" >/dev/null 2>&1; echo $?)"
  check "mc-cleanup: a drive-letter worktree without cygpath exits 2 and removes nothing" eval '[ $rc -eq 2 ] && both && [ ! -e "$(dirname "$D")/cleanup.tsv" ]'
fi

mk_unit; gc "$REPO" merge -q --no-ff -m merge u
D="$(mk_disp "$UWT" "{\"into\":\"refs/heads/$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup accepts into=refs/heads/<branch> and records it as given" eval '[ $rc -eq 0 ] && has "$o" "W-1 removed: " && gone && awk -F"\t" -v i="refs/heads/$INTO" "NR==2 && \$6==i" "$(dirname "$D")/cleanup.tsv" | grep -q .'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u
git -C "$REPO" update-ref refs/remotes/origin/main "$INTO~1"; git -C "$REPO" update-ref refs/heads/refs/remotes/origin/main "$UTIP"
D="$(mk_disp "$UWT" '{"into":"refs/remotes/origin/main"}')"
o="$(bash "$S/mc-cleanup.sh" "$D" 2>&1)"; rc=$?
check "mc-cleanup: into=refs/remotes/... never means a local branch of that name (ambiguous: exit 2)" eval '[ $rc -eq 2 ] && has "$o" "into must be a branch, remote-tracking branch or tag" && both && [ ! -e "$(dirname "$D")/cleanup.tsv" ]'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; WT2="$T/wt2.$RANDOM"; git -C "$REPO" worktree add -q -f "$WT2" u >/dev/null 2>&1; rm -rf "$WT2"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup names a missing sibling worktree directory and the way out" eval '[ $rc -eq 1 ] && printf "%s" "$o" | grep -q "kept: branch is checked out in another worktree: .*; directory missing: run git worktree prune (branch u" && both'

SW="$T/sweep-dry"; mkdir -p "$SW"; mk_unit; gc "$REPO" merge -q --no-ff -m merge u
jq -n --arg w "$UWT" --arg i "$INTO" '{unit:"S-1",worktree:$w,into:$i}' > "$SW/S-1.dispatch.json"
o="$(bash "$S/mc-cleanup.sh" --dry-run --sweep "$SW")"; rc=$?
check "mc-cleanup --dry-run --sweep words the totals as would-" eval '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$o" | tail -1)" = "mc-cleanup: sweep: 1 would-removed, 0 would-kept, 0 would-nothing" ] && both && [ ! -e "$SW/cleanup.tsv" ]'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$REPO" config status.showUntrackedFiles no; echo precious > "$UWT/notes.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" --discard-ignored "$D")"; rc=$?
check "mc-cleanup --discard-ignored keeps an untracked file under status.showUntrackedFiles=no" eval '[ $rc -eq 1 ] && has "$o" "kept: dirty: 1 paths" && [ -f "$UWT/notes.txt" ] && both'
mk_unit; gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" update-index --skip-worktree u.txt; echo LOCALEDIT > "$UWT/u.txt"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" --discard-ignored "$D")"; rc=$?
check "mc-cleanup --discard-ignored keeps a skip-worktree edit" eval '[ $rc -eq 1 ] && has "$o" "kept: hidden local edit: u.txt" && grep -qx LOCALEDIT "$UWT/u.txt" && both'

# @{u} must be refused even where it resolves: main's branch and the unit both have upstreams, the unit's at its tip.
mk_unit; git -C "$REPO" config remote.origin.url "$REPO"; git -C "$REPO" config remote.origin.fetch '+refs/heads/*:refs/remotes/origin/*'
git -C "$REPO" update-ref "refs/remotes/origin/$INTO" "$INTO"; git -C "$REPO" config "branch.$INTO.remote" origin; git -C "$REPO" config "branch.$INTO.merge" "refs/heads/$INTO"
git -C "$REPO" update-ref refs/remotes/origin/u "$UTIP"; git -C "$REPO" config branch.u.remote origin; git -C "$REPO" config branch.u.merge refs/heads/u
D="$(mk_disp "$UWT" '{"into":"@{u}"}')"
o="$(bash "$S/mc-cleanup.sh" "$D" 2>&1)"; rc=$?
check "mc-cleanup into=@{u} exits 2 and removes nothing" eval '[ "$(git -C "$REPO" rev-parse --symbolic-full-name "@{u}")" = "refs/remotes/origin/$INTO" ] && [ $rc -eq 2 ] && has "$o" "into must be a branch, remote-tracking branch or tag" && both && [ ! -e "$(dirname "$D")/cleanup.tsv" ]'

mk_unit; gc "$REPO" merge -q --no-ff -m merge u; gc "$REPO" branch m "$INTO"; gc "$REPO" commit -q --allow-empty -m empty; gc "$REPO" branch -f m HEAD; gc "$REPO" reset -q --hard HEAD~1
gc "$UWT" merge -q --no-ff --no-commit m >/dev/null 2>&1
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a merge in progress" eval '[ -e "$(git -C "$UWT" rev-parse --path-format=absolute --git-path MERGE_HEAD)" ] && [ $rc -eq 1 ] && has "$o" "kept: operation in progress: MERGE_HEAD" && both'

# The tip moves while the worktree is removed: a git shim moves refs/heads/u to a new commit then.
mk_unit; gc "$REPO" merge -q --no-ff -m merge u
NEWC="$(gc "$REPO" commit-tree -p "$UTIP" -m later "$UTIP^{tree}")"; SHIM="$(mktemp -d "$T/shim.XXXXXX")"
printf '#!/usr/bin/env bash\n"%s" "$@"; rc=$?\ncase " $* " in *" worktree remove "*) "%s" -C "%s" update-ref refs/heads/u "%s" ;; esac\nexit $rc\n' \
  "$(command -v git)" "$(command -v git)" "$REPO" "$NEWC" > "$SHIM/git"; chmod +x "$SHIM/git"
D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
o="$(PATH="$SHIM:$PATH" bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup does not delete a branch whose tip moved after the check" eval '[ $rc -eq 1 ] && has "$o" "deleting branch u failed" && [ "$(git -C "$REPO" rev-parse -q --verify refs/heads/u)" = "$NEWC" ]'

# Fail closed: a git shim first on PATH fails the one command whose arguments contain $MC_FAIL_ARGS
# (and, when $MC_FAIL_NOT_C is set, not run with -C that directory); every case failed on df3c106.
FSHIM="$(mktemp -d "$T/fshim.XXXXXX")"
printf '#!/usr/bin/env bash\ncase " $* " in *"$MC_FAIL_ARGS"*) if [ -z "${MC_FAIL_NOT_C:-}" ] || [[ " $* " != *" -C $MC_FAIL_NOT_C "* ]]; then echo "fatal: injected failure" >&2; echo "second line" >&2; exit 1; fi ;; esac\nexec "%s" "$@"\n' \
  "$(command -v git)" > "$FSHIM/git"; chmod +x "$FSHIM/git"
for fc in "status --porcelain --untracked-files=all|git status|merge" "ls-files -v -z|git ls-files|merge" "ls-files -s -z|git ls-files|skip" \
          "for-each-ref|git for-each-ref|merge" "status --porcelain --ignored|git status|merge" "^{tree}|git rev-parse|squash" "worktree list|git worktree list|merge"; do
  fa="${fc%%|*}" fn="${fc#*|}" fx="${fn#*|}" fn="${fn%%|*}"
  mk_unit
  case "$fx" in
    squash) gc "$REPO" merge -q --squash u >/dev/null 2>&1; gc "$REPO" commit -q -m squash ;;
    skip) gc "$REPO" merge -q --no-ff -m merge u; git -C "$UWT" update-index --skip-worktree u.txt ;;
    *) gc "$REPO" merge -q --no-ff -m merge u ;;
  esac
  nc=""; [ "$fa" = "worktree list" ] && nc="$UWT"
  D="$(mk_disp "$UWT" "{\"into\":\"$INTO\"}")"
  o="$(PATH="$FSHIM:$PATH" MC_FAIL_ARGS="$fa" MC_FAIL_NOT_C="$nc" bash "$S/mc-cleanup.sh" "$D" 2>&1)"; rc=$?
  check "mc-cleanup keeps when $fa fails (fail closed)" eval '[ $rc -eq 1 ] && has "$o" "W-1 kept: cannot check: $fn failed: fatal: injected failure (branch u" && both'
done

# Submodules: the main working tree's git directory is <super>/.git/modules/sm, which is also the
# first entry of `git worktree list` there. mk_sub sets SM (the submodule's main working tree) and SB (its branch).
mk_sub() {
  local sup src; sup="$(mk_wt)"; src="$(mk_wt)"
  git -C "$sup" -c protocol.file.allow=always submodule add -q "$src" sm >/dev/null 2>&1
  SM="$sup/sm"; SB="$(git -C "$SM" symbolic-ref --short HEAD)"
}
mk_sub; gc "$SM" checkout -q -b u; echo u > "$SM/u.txt"; gc "$SM" add u.txt; gc "$SM" commit -q -m unit
gc "$SM" checkout -q "$SB"; gc "$SM" merge -q --no-ff -m merge u; gc "$SM" checkout -q u
D="$(mk_disp "$SM" "{\"into\":\"$SB\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps a submodule's main working tree as the main working tree" eval '[ $rc -eq 1 ] && has "$o" "W-1 kept: main working tree: never removed (branch u at" && [ -f "$SM/u.txt" ] && git -C "$SM" show-ref -q --verify refs/heads/u'
mk_sub; UWT="$(mktemp -d "$T/suwt.XXXXXX")"; rmdir "$UWT"; git -C "$SM" worktree add -q -b u "$UWT" >/dev/null 2>&1
echo u > "$UWT/u.txt"; gc "$UWT" add u.txt; gc "$UWT" commit -q -m unit; gc "$SM" merge -q --no-ff -m merge u; REPO="$SM"
D="$(mk_disp "$UWT" "{\"into\":\"$SB\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup removes a merged linked worktree of a submodule and its branch" eval '[ $rc -eq 0 ] && has "$o" "W-1 removed: worktree and branch u removed" && gone && [ -d "$SM" ] && [ "$(git -C "$SM" worktree list --porcelain | grep -c "^worktree ")" -eq 1 ]'
mk_sub; UWT="$(mktemp -d "$T/suwt.XXXXXX")"; rmdir "$UWT"; git -C "$SM" worktree add -q -b u "$UWT" >/dev/null 2>&1
echo u > "$UWT/u.txt"; gc "$UWT" add u.txt; gc "$UWT" commit -q -m unit; REPO="$SM"
D="$(mk_disp "$UWT" "{\"into\":\"$SB\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup keeps an unmerged linked worktree of a submodule" eval '[ $rc -eq 1 ] && has "$o" "W-1 kept: content not proven to be in $SB" && both'

o="$(bash "$S/mc-dispatch.sh" --help 2>&1)"; rc=$?
check "mc-dispatch --help prints the header comment only" eval '[ $rc -eq 0 ] && has "$o" "--into" && hasnt "$o" "set -euo pipefail" && hasnt "$o" "#!/usr/bin/env"'

SW="$T/sweep-bad"; mkdir -p "$SW"; mk_unit; gc "$REPO" merge -q --no-ff -m merge u
jq -n --arg w "$UWT" --arg i "$INTO" '{unit:"S-1",worktree:$w,into:$i}' > "$SW/S-1.dispatch.json"
echo '{"subtype":"success"}' > "$SW/x.run.json"; printf '{"unit":"S-2","worktree":"/tm' > "$SW/bad.json"
o="$(bash "$S/mc-cleanup.sh" --sweep "$SW" 2>"$T/sweep-bad.err")"; rc=$?; e="$(cat "$T/sweep-bad.err")"
check "mc-cleanup --sweep counts an unparseable *.json as broken and skips one without unit or worktree" eval '[ $rc -eq 2 ] && gone && [ "$(printf "%s\n" "$o" | tail -1)" = "mc-cleanup: sweep: 1 removed, 0 kept, 0 nothing (1 broken, see stderr)" ] && [ "$(printf "%s\n" "$e" | grep -c .)" -eq 1 ] && has "$e" "bad.json" && hasnt "$e" "x.run.json"'

# --- mc-cleanup.sh: a unit on the integration branch itself -----------------------
# ib_unit → sets IR (main working tree on branch IB) and IW (a linked worktree on branch x with one commit of its own).
ib_unit() {
  IR="$(mk_wt)"; IB="$(git -C "$IR" symbolic-ref --short HEAD)"; IW="$(mktemp -d "$T/ibwt.XXXXXX")"; rmdir "$IW"
  git -C "$IR" worktree add -q -b x "$IW" >/dev/null 2>&1
  echo x > "$IW/x.txt"; git -C "$IW" add x.txt; git -C "$IW" commit -q -m x >/dev/null 2>&1
}
ib_both() { [ -d "$IW" ] && git -C "$IR" show-ref -q --verify refs/heads/x; }
IBR="branch x is x itself: the unit has no worktree or branch of its own"

ib_unit; D="$(mk_disp "$IW" '{"into":"x"}')"; R="$(dirname "$D")/cleanup.tsv"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup: a linked worktree on the into branch itself is nothing, exit 0, worktree and branch stay, one nothing row" eval '[ $rc -eq 0 ] && [ "$o" = "mc-cleanup: W-1 nothing: $IBR" ] && ib_both && [ "$(wc -l < "$R")" -eq 2 ] && awk -F"\t" "NR==2 && \$3==\"nothing\" && \$4==\"x\"" "$R" | grep -q .'

ib_unit; D="$(mk_disp "$IR" "{\"into\":\"$IB\"}")"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup: the main working tree on the into branch itself is nothing, exit 0" eval '[ $rc -eq 0 ] && [ "$o" = "mc-cleanup: W-1 nothing: branch $IB is $IB itself: the unit has no worktree or branch of its own" ] && [ -d "$IR/.git" ]'

IR="$(mk_wt)"; git -C "$IR" branch y; git -C "$IR" checkout -q -b m; echo m > "$IR/m.txt"; git -C "$IR" add m.txt; git -C "$IR" commit -q -m m >/dev/null 2>&1
D="$(mk_disp "$IR" '{"into":"y"}')"
o="$(bash "$S/mc-cleanup.sh" "$D")"; rc=$?
check "mc-cleanup: the main working tree on another branch than into is still kept" eval '[ $rc -eq 1 ] && has "$o" "W-1 kept: main working tree: never removed" && git -C "$IR" show-ref -q --verify refs/heads/m'

SW="$T/ib-sweep"; mkdir -p "$SW"; ib_unit
jq -n --arg w "$IW" '{unit:"S-1",worktree:$w,into:"x"}' > "$SW/S-1.dispatch.json"
o="$(bash "$S/mc-cleanup.sh" --sweep "$SW")"; rc=$?
check "mc-cleanup --sweep over a unit on the into branch itself is clean: exit 0, 1 nothing, 0 kept" eval '[ $rc -eq 0 ] && [ "$(printf "%s\n" "$o" | tail -1)" = "mc-cleanup: sweep: 0 removed, 0 kept, 1 nothing" ] && ib_both'

ib_unit; D="$(mk_disp "$IW" '{"into":"x"}')"
o="$(bash "$S/mc-cleanup.sh" --dry-run "$D")"; rc=$?
check "mc-cleanup --dry-run on a unit on the into branch itself prints would-nothing and writes no row" eval '[ $rc -eq 0 ] && [ "$o" = "mc-cleanup: W-1 would-nothing: $IBR" ] && [ ! -e "$(dirname "$D")/cleanup.tsv" ] && ib_both'

echo "passed $PASS failed $FAIL"
[ "$FAIL" -eq 0 ]
