#!/usr/bin/env bash
# mc-stop-gate.sh — Stop hook (SubagentStop in-session): refuses a stop while
# work is uncommitted or '## Return' is unfilled. Blocks once; on the stop that
# follows (stop_hook_active) it re-checks and never blocks again.
# Contract: references/landing.md, hook 3.
[ "${MC_HOOKS_OFF:-}" = "1" ] && exit 0
set -u
{ . "$(dirname "$0")/mc-hook-lib.sh"; } 2>/dev/null || exit 0

# '## Return' is filled: >= 3 content lines (non-blank, not a heading) under
# the heading, none a placeholder. A section ends at the next '#'/'##' heading;
# a repeated '## Return' heading reopens it, so every '## Return' section in the
# file counts as one (a worker that appends a second block instead of filling
# the first is not read as empty). A placeholder is wholly <…>, contains
# _fill_, or starts with TBD/TODO after optional list or quote markers
# (brackets, dashes, asterisks, >, backticks, digits with a dot, whitespace),
# in any case, as a whole word (TODO: is one, Todoist is not).
HEAD12_RE='^#{1,2}[[:space:]]'
RETURN_RE='^##[[:space:]]+Return[[:space:]]*$'
PH_RE='^([][(){}[:space:]*>`-]|[0-9]+\.)*(tbd|todo)([^a-z0-9_]|$)'
return_filled() {
  local f="$1" line in=0 n=0 t lc
  [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" =~ $RETURN_RE ]]; then in=1; continue; fi
    [ "$in" = 1 ] || continue
    if [[ "$line" =~ $HEAD12_RE ]]; then in=0; continue; fi
    t="${line#"${line%%[![:space:]]*}"}"; t="${t%"${t##*[![:space:]]}"}"
    [ -n "$t" ] || continue
    [[ "$t" == \#* ]] && continue
    [[ "${t#[-*] }" =~ ^\<.*\>$ ]] && return 1
    [[ "$t" == *_fill_* ]] && return 1
    lc="$(printf '%s' "$t" | tr '[:upper:]' '[:lower:]')"
    [[ "$lc" =~ $PH_RE ]] && return 1
    n=$(( n + 1 ))
  done < "$f"
  [ "$n" -ge 3 ]
}

main() {
  mc_require_jq || return 0
  mc_read_input
  MC_DISPATCH_FILE="$(mc_dispatch)"
  [ -n "$MC_DISPATCH_FILE" ] || return 0
  mc_require_fields stop-gate || return 0
  local harness term_reason stop_mark k
  harness="$(mc_harness)"
  local wt rf problems="" fix="" n st scope=()
  wt="$(mc_norm_path "$(mc_field worktree)")"; rf="$(mc_norm_path "$(mc_field return_file)")"
  if [ "$(mc_landing)" = "commit" ]; then
    while IFS= read -r st; do [ -n "$st" ] && scope+=("$st"); done < <(mc_field scope)
    if st="$(git -C "$wt" status --porcelain -- "${scope[@]}" 2>/dev/null)"; then
      n="$(printf '%s' "$st" | grep -c . || true)"
      [ "${n:-0}" -gt 0 ] && { problems="dirty worktree: $n paths"; fix="Commit everything on disk"; }
    else
      mc_gauge_event "error stop-gate: git status failed in $wt"
    fi
  fi
  if ! return_filled "$rf"; then
    problems="${problems:+$problems; }'## Return' is empty or placeholder"
    if [ -n "$fix" ]; then fix="$fix and fill '## Return' in $rf"; else fix="Fill '## Return' in $rf"; fi
  fi
  if [ "$harness" = "agy" ]; then
    term_reason="$(mc_in '.terminationReason')"
    stop_mark=""
    k="$(mc_key)"
    [ -n "$k" ] && stop_mark="$MC_TMP/$k.stop_blocked"
    case "$term_reason" in
      USER_CANCELED|ERROR|MAX_INVOCATIONS|MAX_FORCED_INVOCATIONS|MAX_TOKEN_BUDGET_EXCEEDED)
        [ -n "$stop_mark" ] && rm -f "$stop_mark" 2>/dev/null || true
        [ -n "$problems" ] && mc_gauge_event "stop-gate released, still unlanded ($term_reason: $problems)"
        return 0 ;;
      TERMINAL_CUSTOM_HOOK)
        [ -n "$stop_mark" ] && rm -f "$stop_mark" 2>/dev/null || true
        [ -n "$problems" ] && mc_gauge_event "stop-gate released, still unlanded ($term_reason: $problems)"
        return 0 ;;
    esac
    if [ -z "$problems" ]; then
      [ -n "$stop_mark" ] && rm -f "$stop_mark" 2>/dev/null || true
      return 0
    fi
    if [ "$(mc_in '.continuationActive')" = "true" ] && [ -n "$stop_mark" ] && [ -f "$stop_mark" ]; then
      mc_gauge_event "stop-gate released, still unlanded ($problems)"
      rm -f "$stop_mark" 2>/dev/null || true
      return 0
    fi
    if [ -n "$stop_mark" ]; then
      mkdir -p "$MC_TMP" 2>/dev/null && : > "$stop_mark" 2>/dev/null || true
    fi
    mc_gauge_event "stop-gate blocked ($problems)"
    jq -nc --arg r "[mc] Not landed: $problems. $fix, then stop." '{decision:"continue",reason:$r}' 2>/dev/null || true
    return 0
  fi
  [ -n "$problems" ] || return 0
  # The harness sets stop_hook_active on the stop that follows a block: this is
  # the one re-check, and it never blocks.
  if [ "$(mc_in '.stop_hook_active')" = "true" ]; then
    mc_gauge_event "stop-gate released, still unlanded ($problems)"
    return 0
  fi
  mc_gauge_event "stop-gate blocked ($problems)"
  # The instruction names only what failed: a return-only unit is never told to commit.
  jq -nc --arg r "[mc] Not landed: $problems. $fix, then stop." '{decision:"block",reason:$r}' 2>/dev/null || true
}

main 2>/dev/null || true
exit 0
