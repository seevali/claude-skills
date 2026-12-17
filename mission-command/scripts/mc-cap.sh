#!/usr/bin/env bash
# mc-cap.sh — Antigravity CLI PreInvocation hook: increments the per-worker
# turn counter and terminates the run once turns exceed the dispatch's cap.
[ "${MC_HOOKS_OFF:-}" = "1" ] && exit 0
set -u
{ . "$(dirname "$0")/mc-hook-lib.sh"; } 2>/dev/null || exit 0

main() {
  mc_require_jq || return 0
  mc_read_input
  [ "$(mc_harness)" = "agy" ] || return 0
  MC_DISPATCH_FILE="$(mc_dispatch)"
  [ -n "$MC_DISPATCH_FILE" ] || return 0
  if ! mc_numbers; then mc_gauge_event "error cap: turns or cap unknown"; return 0; fi
  local t
  t="$(mc_turn_counter_inc)"
  case "$t" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$MC_C" -gt 0 ] && [ "$t" -gt "$MC_C" ]; then
    mc_gauge_event "cap $t"
    printf '{"terminationBehavior":"terminate"}\n'
  fi
}

main 2>/dev/null || true
exit 0
