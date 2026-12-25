#!/usr/bin/env bash
# mc-hook-lib.sh — shared functions for the mission-command landing hooks.
# Sourced, never executed. Contract: references/landing.md.
# Every function tolerates missing input/files and yields empty output instead
# of failing; callers treat empty as "unknown" and stay inert.

MC_IN="${MC_IN:-}"
MC_TMP="${MC_HOOK_TMP:-/tmp/mc-hooks}"
MC_DISPATCH_FILE="${MC_DISPATCH_FILE:-}"
MC_HARNESS="${MC_HARNESS:-}"

# The one path normaliser: every path that is compared or joined goes through it.
# Git Bash (cygpath present): C:\x\y and C:/x/y become /c/x/y first; then
# realpath -m. Empty in, empty out; the input unchanged if realpath fails.
# cygpath is looked up only for a path in Windows form (drive letter or a
# backslash): a POSIX path needs no conversion, and a PATH scan that misses
# costs ~100 ms per call under WSL, whose PATH carries the /mnt/c directories.
mc_norm_path() {
  local p="${1:-}"
  [ -n "$p" ] || return 0
  case "$p" in [A-Za-z]:*|*\\*)
    if command -v cygpath >/dev/null 2>&1; then p="$(cygpath -u "$p" 2>/dev/null || printf '%s' "$p")"; fi ;;
  esac
  realpath -m -- "$p" 2>/dev/null || printf '%s' "$p"
}

# Claude Code's per-user config directory: $CLAUDE_CONFIG_DIR when set (the
# documented way to relocate ~/.claude), else ~/.claude. The conductor scripts
# touch only its agents/ folder, and only when an agent definition is not
# shipped next to them; nothing under it is read by the hooks.
mc_config_dir() {
  mc_norm_path "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
}

# Antigravity CLI's per-user config directory: $AGY_CONFIG_DIR when set,
# else ~/.gemini/config.
mc_agy_config_dir() {
  mc_norm_path "${AGY_CONFIG_DIR:-$HOME/.gemini/config}"
}

# Detect harness once from $MC_IN, avoiding jq when "conversationId" is absent.
mc_detect_harness() {
  case "$MC_IN" in
    *'"conversationId"'*)
      if printf '%s' "$MC_IN" | jq -e '.conversationId != null' >/dev/null 2>&1; then
        MC_HARNESS="agy"; return 0
      fi ;;
  esac
  MC_HARNESS="claude"
}

# Active harness ("agy" or "claude"), inferred from hook stdin JSON.
mc_harness() {
  [ -n "${MC_HARNESS:-}" ] || mc_detect_harness
  printf '%s' "$MC_HARNESS"
}

# jq present, else one line to $MC_TMP/errors.log (no dispatch can be read
# without jq, so the gauge file is out of reach) and return 1: the hook goes inert.
mc_require_jq() {
  command -v jq >/dev/null 2>&1 && return 0
  { mkdir -p "$MC_TMP" && printf '%s %s: jq missing, hook inert\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${0##*/}" >> "$MC_TMP/errors.log"; } 2>/dev/null
  return 1
}

# mc_jq ARGS...: jq for text the shell reads. A native Windows jq.exe ends
# every output line with CR LF, and a CR left on a list element or inside
# a multi-line value breaks every comparison and pathspec made from it.
# Exit status is jq's.
mc_jq() {
  local out rc
  out="$(jq "$@")"; rc=$?
  out="${out//$'\r'/}"
  [ -z "$out" ] || printf '%s\n' "$out"
  return $rc
}

# The dispatch fields every guarding hook needs. Returns 1 and logs
# `event: error` when one is missing (an unreadable dispatch reads as empty),
# once per worker key: $MC_TMP/<key>.errlogged marks it logged.
mc_require_fields() {
  local f miss="" key m=""
  for f in worktree return_file; do [ -n "$(mc_field "$f")" ] || miss="$miss $f"; done
  [ -z "$miss" ] && return 0
  key="$(mc_key)"
  if [ -n "$key" ]; then m="$MC_TMP/$key.errlogged"; [ -e "$m" ] && return 1; fi
  mc_gauge_event "error $1: dispatch missing or unreadable:$miss"
  [ -n "$m" ] && { mkdir -p "$MC_TMP" && : > "$m"; } 2>/dev/null
  return 1
}

# stdin into $MC_IN, once.
mc_read_input() {
  if [ -z "${MC_IN_READ:-}" ]; then
    MC_IN="$(cat 2>/dev/null || true)"
    MC_IN_READ=1
    MC_HARNESS=""
    mc_detect_harness
  fi
}

# jq over the hook input; empty on any failure.
mc_in() {
  printf '%s' "$MC_IN" | mc_jq -r "$1 // empty" 2>/dev/null || true
}

# Worker key: conversationId (agy), or agent_id / session_id (claude).
# Sanitised for use as a file name. One jq call.
mc_key() {
  local k
  k="$(mc_in '(if .conversationId != null then .conversationId else (.agent_id // .session_id) end)')"
  printf '%s' "$k" | tr -c 'A-Za-z0-9._-' '_'
}

# The worker's own transcript: for agy, .transcriptPath normalised; for claude,
# in-session (agent_id present) lives under <transcript without .jsonl>/subagents/agent-<agent_id>.jsonl.
mc_transcript() {
  if [ "$(mc_harness)" = "agy" ]; then
    mc_norm_path "$(mc_in '.transcriptPath')"
    return 0
  fi
  local tp aid
  tp="$(mc_in '.transcript_path')"
  [ -n "$tp" ] || return 0
  aid="$(mc_in '.agent_id')"
  if [ -n "$aid" ]; then
    printf '%s' "${tp%.jsonl}/subagents/agent-${aid}.jsonl"
  else
    printf '%s' "$tp"
  fi
}

# Dispatch file path from the first user line carrying MC_DISPATCH=<path>
# (or .lastUserInput / transcript text fields under agy).
# Cached per key (a negative result is cached as an empty file). Sets and
# prints $MC_DISPATCH_FILE; empty when unknown or the file does not exist.
mc_dispatch() {
  local key cache tr p="" lui=""
  if [ -n "$MC_DISPATCH_FILE" ]; then printf '%s' "$MC_DISPATCH_FILE"; return 0; fi
  key="$(mc_key)"
  cache=""
  if [ -n "$key" ]; then
    cache="$MC_TMP/$key.dispatch"
    if [ -f "$cache" ]; then
      p="$(cat "$cache" 2>/dev/null || true)"
      if [ -n "$p" ] && [ -f "$p" ]; then MC_DISPATCH_FILE="$p"; printf '%s' "$p"; fi
      return 0
    fi
  fi
  if [ "$(mc_harness)" = "agy" ]; then
    lui="$(mc_in '.lastUserInput')"
    if [ -n "$lui" ]; then
      p="$(printf '%s' "$lui" | grep -oE 'MC_DISPATCH=[^[:space:]"'\''`]+' | head -1 | sed 's/^MC_DISPATCH=//')"
    fi
    tr="$(mc_transcript)"
    if [ -z "$p" ] && [ -n "$tr" ] && [ -f "$tr" ]; then
      p="$(mc_jq -rRn '
          first(inputs | fromjson?
            | select(type == "object")
            | .. | strings
            | select(test("MC_DISPATCH="))
            | capture("MC_DISPATCH=(?<p>[^\\s\"'"'"'`]+)").p)
        ' "$tr" 2>/dev/null || true)"
    fi
    [ -n "$p" ] && p="$(mc_norm_path "$p")"
    if [ -n "$cache" ] && { [ -n "$p" ] || [ -n "$lui" ] || { [ -n "$tr" ] && [ -f "$tr" ]; }; }; then
      mkdir -p "$MC_TMP" 2>/dev/null && printf '%s' "$p" > "$cache" 2>/dev/null || true
    fi
    if [ -n "$p" ] && [ -f "$p" ]; then MC_DISPATCH_FILE="$p"; printf '%s' "$p"; fi
    return 0
  fi
  tr="$(mc_transcript)"
  [ -n "$tr" ] && [ -f "$tr" ] || return 0
  p="$(mc_jq -rRn '
      first(inputs | fromjson? | select(type == "object" and .type == "user")
        | .message.content
        | if type == "string" then .
          elif type == "array" then (map(select(type == "object" and .type == "text") | .text // "") | join("\n"))
          else "" end
        | select(test("MC_DISPATCH="))
        | capture("MC_DISPATCH=(?<p>[^\\s\"'"'"'`]+)").p)
    ' "$tr" 2>/dev/null || true)"
  if [ -n "$cache" ]; then
    mkdir -p "$MC_TMP" 2>/dev/null && printf '%s' "$p" > "$cache" 2>/dev/null || true
  fi
  if [ -n "$p" ] && [ -f "$p" ]; then MC_DISPATCH_FILE="$p"; printf '%s' "$p"; fi
  return 0
}

# Per-key turn counter file (used by agy PreInvocation hook mc-cap.sh).
mc_turn_counter_file() {
  local key
  key="$(mc_key)"
  [ -n "$key" ] || return 0
  printf '%s/%s.turns' "$MC_TMP" "$key"
}

# Print the current turn counter value, or 0 when absent/unparseable.
mc_turn_counter_get() {
  local f n=""
  f="$(mc_turn_counter_file)"
  [ -n "$f" ] && [ -f "$f" ] && n="$(cat "$f" 2>/dev/null || true)"
  case "$n" in ''|*[!0-9]*) printf '0' ;; *) printf '%s' "$n" ;; esac
}

# Per-key stop-blocked marker file (used by agy Stop hook mc-stop-gate.sh).
mc_stop_blocked_file() {
  local key
  key="$(mc_key)"
  [ -n "$key" ] || return 0
  printf '%s/%s.stop_blocked' "$MC_TMP" "$key"
}

# Return 0 if PID exists (including EPERM on another user's live process).
_mc_pid_alive() {
  local p="$1" err
  [ -n "$p" ] || return 1
  if err="$(kill -0 "$p" 2>&1)"; then
    return 0
  fi
  case "$err" in *[Pp]erm*|*EPERM*) return 0 ;; esac
  [ -d "/proc/$p" ] && return 0
  return 1
}

# Atomically increment the turn counter and print the new integer count.
mc_turn_counter_inc() {
  local f lock i=0 no_meta=0 got=0 n=0 tmp now lpid lts line
  f="$(mc_turn_counter_file)"
  [ -n "$f" ] || { printf '0'; return 0; }
  mkdir -p "$MC_TMP" 2>/dev/null || true
  lock="$f.lock"
  now="${EPOCHSECONDS:-$(date +%s 2>/dev/null || printf 0)}"
  while [ "$i" -lt 120 ]; do
    if mkdir "$lock" 2>/dev/null; then
      { printf 'pid=%s\nts=%s\n' "$$" "$now" > "$lock/meta"; } 2>/dev/null || true
      got=1
      break
    fi
    if [ -f "$lock/meta" ]; then
      no_meta=0
      lpid=""; lts=""
      {
        while IFS='=' read -r line; do
          case "$line" in
            pid=*) lpid="${line#pid=}" ;;
            ts=*)  lts="${line#ts=}" ;;
          esac
        done < "$lock/meta"
      } 2>/dev/null || true
      now="${EPOCHSECONDS:-$(date +%s 2>/dev/null || printf 0)}"
      case "$lpid" in ''|*[!0-9]*) lpid="" ;; esac
      case "$lts" in ''|*[!0-9]*) lts="" ;; esac
      if { [ -n "$lpid" ] && ! _mc_pid_alive "$lpid"; } \
         || { [ -n "$lts" ] && [ $(( now - lts )) -gt 5 ]; }; then
        rm -rf "$lock" 2>/dev/null || true
        if mkdir "$lock" 2>/dev/null; then
          { printf 'pid=%s\nts=%s\n' "$$" "$now" > "$lock/meta"; } 2>/dev/null || true
          got=1
          break
        fi
      fi
    else
      no_meta=$(( no_meta + 1 ))
      if [ "$no_meta" -ge 6 ] && [ ! -e "$lock/meta" ]; then
        rm -rf "$lock" 2>/dev/null || true
        no_meta=0
        if mkdir "$lock" 2>/dev/null; then
          { printf 'pid=%s\nts=%s\n' "$$" "$now" > "$lock/meta"; } 2>/dev/null || true
          got=1
          break
        fi
      fi
    fi
    i=$(( i + 1 ))
    sleep 0.005 2>/dev/null || true
  done
  if [ -f "$f" ]; then
    n="$(cat "$f" 2>/dev/null || true)"
    case "$n" in ''|*[!0-9]*) n=0 ;; esac
  fi
  n=$(( n + 1 ))
  tmp="$f.$$.tmp"
  printf '%s\n' "$n" > "$tmp" 2>/dev/null && mv -f "$tmp" "$f" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  if [ "$got" = 1 ]; then
    { mv "$lock" "$lock.rel.$$" && rm -rf "$lock.rel.$$"; } 2>/dev/null || rm -rf "$lock" 2>/dev/null || true
  fi
  printf '%s' "$n"
}

# Model calls completed so far: distinct message.id on type=="assistant"
# lines, one jq pass. Lines that do not parse (a half-written last line) are
# skipped. The transcript lags the current turn by one message (its own line
# is written after its tools finish), so this raw count is one less than the
# turn the model is actually in; use mc_turns for that.
mc_assistant_ids() {
  local tr
  tr="$(mc_transcript)"
  [ -n "$tr" ] && [ -f "$tr" ] || return 0
  mc_jq -rRn '[inputs | fromjson? | select(type == "object" and .type == "assistant") | .message.id // empty] | unique | length' "$tr" 2>/dev/null || true
}

# The turn the model is in right now. Under claude: distinct assistant ids + 1
# (the lag fact in references/landing.md). Under agy: prefer the turn counter,
# else .invocationNum + 1, else transcript assistant/model turns + 1, else 1.
mc_turns() {
  if [ "$(mc_harness)" = "agy" ]; then
    local c inv tr n
    c="$(mc_turn_counter_get)"
    case "$c" in ''|*[!0-9]*) c=0 ;; esac
    if [ "$c" -gt 0 ]; then
      printf '%s' "$c"
      return 0
    fi
    inv="$(printf '%s' "$MC_IN" | mc_jq -r 'if .invocationNum != null then .invocationNum else empty end' 2>/dev/null || true)"
    case "$inv" in
      ''|*[!0-9]*) ;;
      *) printf '%s' $(( inv + 1 )); return 0 ;;
    esac
    tr="$(mc_transcript)"
    if [ -n "$tr" ] && [ -f "$tr" ]; then
      n="$(mc_jq -rRn '
        [inputs | fromjson? | select(type == "object")
         | select(.type == "assistant" or .type == "model" or .role == "assistant" or .role == "model" or .message.role == "assistant" or .message.role == "model")]
        | if length == 0 then 0
          elif (map(.message.id // empty) | length) > 0 then (map(.message.id // empty) | unique | length)
          else length end
      ' "$tr" 2>/dev/null || true)"
      case "$n" in ''|*[!0-9]*) n=0 ;; esac
      printf '%s' $(( n + 1 ))
      return 0
    fi
    printf '1'
    return 0
  fi
  local n
  n="$(mc_assistant_ids)"
  case "$n" in ''|*[!0-9]*) return 0 ;; esac
  printf '%s' $(( n + 1 ))
}

# A dispatch field as text (arrays one element per line); empty when absent.
mc_field() {
  local d
  d="$(mc_dispatch)"
  [ -n "$d" ] && [ -f "$d" ] || return 0
  mc_jq -r --arg f "$1" '.[$f] // empty | if type == "array" then .[] else . end' "$d" 2>/dev/null || true
}

# Rewrite the gauge line; keep any event: lines already below it.
# Usage: mc_gauge_write TURNS CAP RESERVE_AT
mc_gauge_write() {
  local d g tmp
  d="$(mc_dispatch)"
  [ -n "$d" ] || return 0
  g="$d.gauge"
  tmp="$g.$$.tmp"
  {
    printf 'turns=%s cap=%s reserve_at=%s updated=%s\n' "$1" "$2" "$3" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    [ -f "$g" ] && grep '^event:' "$g" 2>/dev/null || true
  } > "$tmp" 2>/dev/null && mv -f "$tmp" "$g" 2>/dev/null || rm -f "$tmp" 2>/dev/null
  return 0
}

# Append "event: <text>" to the gauge file.
mc_gauge_event() {
  local d
  d="$(mc_dispatch)"
  [ -n "$d" ] || return 0
  printf 'event: %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$d.gauge" 2>/dev/null || true
  return 0
}

# Common arithmetic: sets MC_T MC_C MC_R MC_S. Returns 1 when unknown.
mc_numbers() {
  MC_T="$(mc_turns)"; MC_C="$(mc_field cap)"; MC_R="$(mc_field reserve)"
  [ -n "$MC_R" ] || MC_R=6
  case "$MC_T$MC_C$MC_R" in *[!0-9]*|'') return 1 ;; esac
  [ -n "$MC_T" ] && [ -n "$MC_C" ] || return 1
  MC_S=$(( MC_C - MC_R + 1 ))
  return 0
}

# "commit" (default) or "return-only".
mc_landing() {
  local l
  l="$(mc_field landing)"
  [ "$l" = "return-only" ] && printf 'return-only' || printf 'commit'
}
