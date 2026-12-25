#!/usr/bin/env bash
# mc-dispatch.sh — write a worker's dispatch file and return skeleton, print
# the prompt header. Contract: references/landing.md, "Conductor scripts".
#
#   mc-dispatch.sh --unit W-12 --agent mc-worker-opus --worktree DIR --return FILE
#     [--tracker FILE] [--gate "CMD"] [--reserve 6] [--cap N]
#     [--permission-mode MODE] [--landing commit|return-only] [--harness claude|agy]
#     [--scope PATH]... [--owns PATHSPEC]... [--into REF] --out FILE
# --owns names what the unit may change (git pathspecs relative to the
# worktree). The dispatch also records "base", the worktree's HEAD at dispatch,
# and mc-land.sh reports every file changed since base that is outside owns.
# --into names the integration branch the unit will be merged into (e.g. main),
# recorded as "into"; mc-cleanup.sh tests the unit's content against it.
set -euo pipefail

die() { printf 'mc-dispatch: %s\n' "$*" >&2; exit 2; }
# mc_norm_path (one path normaliser, cygpath-aware) comes from the hook library.
. "$(dirname "$0")/mc-hook-lib.sh" || { printf '%s: cannot source mc-hook-lib.sh\n' "${0##*/}" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || die "jq is required and missing: install it (Windows: winget install jqlang.jq; Debian/Ubuntu: apt install jq; macOS: brew install jq)"

unit="" agent="" worktree="" ret="" tracker="" gate="" reserve=6 cap="" mode="bypassPermissions" landing="commit" harness="" into="" out=""
scope=() owns=()
while [ $# -gt 0 ]; do
  case "$1" in
    --unit) unit="${2:?}"; shift 2 ;;
    --agent) agent="${2:?}"; shift 2 ;;
    --worktree) worktree="${2:?}"; shift 2 ;;
    --return) ret="${2:?}"; shift 2 ;;
    --tracker) tracker="${2:?}"; shift 2 ;;
    --gate) gate="${2-}"; shift 2 ;;
    --reserve) reserve="${2:?}"; shift 2 ;;
    --cap) cap="${2:?}"; shift 2 ;;
    --permission-mode) mode="${2:?}"; shift 2 ;;
    --landing) landing="${2:?}"; shift 2 ;;
    --harness) harness="${2:?}"; shift 2 ;;
    --scope) scope+=("${2:?}"); shift 2 ;;
    --owns) owns+=("${2:?}"); shift 2 ;;
    --into) into="${2:?}"; shift 2 ;;
    --out) out="${2:?}"; shift 2 ;;
    -h|--help) awk 'NR == 1 { next } !/^#/ { exit } { print }' "$0"; exit 0 ;;
    *) die "unknown argument: $1" ;;
  esac
done
[ -n "$unit" ] && [ -n "$agent" ] && [ -n "$worktree" ] && [ -n "$ret" ] && [ -n "$out" ] \
  || die "--unit, --agent, --worktree, --return and --out are required"
case "$landing" in commit|return-only) ;; *) die "--landing must be commit or return-only" ;; esac
if [ -n "$harness" ]; then
  case "$harness" in claude|agy) ;; *) die "--harness must be claude or agy" ;; esac
fi

# Turn cap from the definition's frontmatter (maxTurns:) or <!-- mc-max-turns: N -->
# comment. Checks Claude paths and Antigravity (.agents/agents, agy/agents,
# $(mc_agy_config_dir)/agents) paths; a plugin-qualified name (plugin:agent)
# is looked up by its last segment.
if [ -z "$cap" ]; then
  script_dir="$(mc_norm_path "$(dirname "$0")")"
  claude_defs=(
    "$PWD/.claude/agents/$agent.md"
    "$(mc_norm_path "$script_dir/../agents")/${agent##*:}.md"
    "$(mc_config_dir)/agents/${agent##*:}.md"
  )
  agy_defs=(
    "$PWD/.agents/agents/${agent##*:}.md"
    "$(mc_norm_path "$script_dir/../agy/agents")/${agent##*:}.md"
    "$(mc_agy_config_dir)/agents/${agent##*:}.md"
  )
  if [ "$harness" = "agy" ]; then
    defs=("${agy_defs[@]}")
  else
    defs=("${claude_defs[@]}")
  fi
  for def in "${defs[@]}"; do
    [ -f "$def" ] || continue
    cap="$(awk 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} /^maxTurns:/{sub(/^maxTurns:[ \t]*/,""); gsub(/[ \t"'"'"']/,""); print; exit}' "$def")"
    [ -n "$cap" ] || cap="$(sed -n 's/.*<!--[[:space:]]*mc-max-turns:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*-->.*/\1/p' "$def" | head -1)"
    [ -n "$cap" ] && break
  done
fi
if [ -z "$cap" ]; then
  if [ "$harness" = "agy" ]; then
    die "no maxTurns or mc-max-turns for agent '$agent' in ./.agents/agents, shipped agy/agents, or $(mc_agy_config_dir)/agents, and no --cap"
  else
    die "no maxTurns or mc-max-turns for agent '$agent' in ./.claude/agents, shipped agents, or $(mc_config_dir)/agents, and no --cap"
  fi
fi
case "$cap$reserve" in *[!0-9]*) die "cap and reserve must be integers (cap=$cap reserve=$reserve)" ;; esac
[ "$reserve" -lt "$cap" ] || die "reserve ($reserve) must be below cap ($cap)"

abs() { mc_norm_path "$1"; }
worktree="$(abs "$worktree")"; ret="$(abs "$ret")"; out="$(abs "$out")"
# The MC_DISPATCH= token is read up to the first whitespace.
case "$out$ret" in *[[:space:]]*) die "--out and --return must not contain whitespace ($out, $ret)" ;; esac
[ -n "$tracker" ] && tracker="$(abs "$tracker")"

mkdir -p "$(dirname "$out")"
scope_json='null'
[ ${#scope[@]} -gt 0 ] && scope_json="$(printf '%s\n' "${scope[@]}" | jq -R . | jq -sc .)"
owns_json='null'
[ ${#owns[@]} -gt 0 ] && owns_json="$(printf '%s\n' "${owns[@]}" | jq -R . | jq -sc .)"
# The commit the unit starts from: what mc-land.sh diffs against for the owns
# check. Empty when the worktree is not a git repository (yet).
base="$(git -C "$worktree" rev-parse --verify -q HEAD 2>/dev/null || true)"
jq -n --arg unit "$unit" --arg agent "$agent" --arg worktree "$worktree" --arg return_file "$ret" \
  --arg tracker "$tracker" --argjson cap "$cap" --argjson reserve "$reserve" \
  --arg gate "$gate" --arg permission_mode "$mode" --arg landing "$landing" \
  --arg harness "$harness" --arg into "$into" \
  --argjson scope "$scope_json" --argjson owns "$owns_json" --arg base "$base" '
  {unit: $unit, agent: $agent, worktree: $worktree, return_file: $return_file}
  + (if $tracker != "" then {tracker: $tracker} else {} end)
  + {cap: $cap, reserve: $reserve, gate: $gate, permission_mode: $permission_mode, landing: $landing}
  + (if $harness != "" then {harness: $harness} else {} end)
  + (if $scope != null then {scope: $scope} else {} end)
  + (if $owns != null then {owns: $owns} else {} end)
  + (if $base != "" then {base: $base} else {} end)
  + (if $into != "" then {into: $into} else {} end)' > "$out"
# A dispatch written again is a new dispatch: it lands again.
rm -f "$out.landed"

if [ ! -e "$ret" ]; then
  mkdir -p "$(dirname "$ret")"
  printf '# Return: %s\n\n## Return\n' "$unit" > "$ret"
fi

printf 'MC_DISPATCH=%s\n' "$out"
