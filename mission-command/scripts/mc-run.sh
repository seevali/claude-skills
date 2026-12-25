#!/usr/bin/env bash
# mc-run.sh [--dry-run] [--harness claude|agy] [--model MODEL] <dispatch.json> <agent> <brief-file>
# Headless launcher. Runs `claude -p` or `agy -p` from the worktree with the
# dispatch's cap and permission mode and the definition's model/effort; output
# JSON to <dispatch dir>/<unit>.run.json. Exits 3 on max-turns / cap so a loop
# can call mc-land.sh. --dry-run prints the command and runs nothing.
set -uo pipefail

die() { printf 'mc-run: %s\n' "$*" >&2; exit 2; }
# mc_norm_path (one path normaliser, cygpath-aware) comes from the hook library.
. "$(dirname "$0")/mc-hook-lib.sh" || { printf '%s: cannot source mc-hook-lib.sh\n' "${0##*/}" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || die "jq is required and missing: install it (Windows: winget install jqlang.jq; Debian/Ubuntu: apt install jq; macOS: brew install jq)"
dry=0; cli_harness=""; cli_model=""; args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --harness) [ $# -ge 2 ] || die "--harness requires an argument"; cli_harness="$2"; shift 2 ;;
    --harness=*) cli_harness="${1#--harness=}"; shift ;;
    --model) [ $# -ge 2 ] || die "--model requires an argument"; cli_model="$2"; shift 2 ;;
    --model=*) cli_model="${1#--model=}"; shift ;;
    -h|--help) sed -n '2,7p' "$0"; exit 0 ;;
    *) args+=("$1"); shift ;;
  esac
done
[ ${#args[@]} -eq 3 ] || die "usage: mc-run.sh [--dry-run] [--harness claude|agy] [--model MODEL] <dispatch.json> <agent> <brief-file>"
disp="$(mc_norm_path "${args[0]}")"; agent="${args[1]}"; brief="$(mc_norm_path "${args[2]}")"
[ -f "$disp" ] || die "no dispatch file: $disp"
[ -f "$brief" ] || die "no brief file: $brief"
f() { mc_jq -r --arg f "$1" '.[$f] // empty' "$disp"; }
unit="$(f unit)"; wt="$(mc_norm_path "$(f worktree)")"; cap="$(f cap)"; mode="$(f permission_mode)"
[ -n "$unit" ] && [ -n "$wt" ] && [ -n "$cap" ] || die "dispatch lacks unit, worktree or cap"
[ -n "$mode" ] || mode=bypassPermissions

harness="$cli_harness"
[ -n "$harness" ] || harness="$(f harness)"
if [ -n "$harness" ]; then
  case "$harness" in claude|agy) ;; *) die "--harness must be claude or agy (got: $harness)" ;; esac
fi

# The definition's frontmatter (model, effort) is read from the copy shipped
# next to this script when the agent is one of ours, so a plugin install reads
# nothing outside the plugin; a plugin-qualified name (plugin:agent) is looked
# up by its last segment. Otherwise it is read from the user-level copy at
# <config dir>/agents/<name>.md, where mc-install-agents.sh puts it.
script_dir="$(mc_norm_path "$(dirname "$0")")"
name="${agent##*:}"
shipped="$(mc_norm_path "$script_dir/../agents")/$name.md"
global="$(mc_config_dir)/agents/$name.md"
agy_shipped="$(mc_norm_path "$script_dir/../agy/agents")/$name.md"
agy_global="$(mc_agy_config_dir)/agents/$name.md"

resolve_agy_def() {
  for d in "$wt/.agents/agents/$name.md" "$PWD/.agents/agents/$name.md" "$agy_global" "$agy_shipped"; do
    [ -f "$d" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

[ -n "$harness" ] || harness=claude

if [ "$harness" = "agy" ]; then
  def="$(resolve_agy_def)" || die "no agent definition for '$agent' in agy/agents, $(mc_agy_config_dir)/agents, or .agents/agents"
else
  if [ -f "$shipped" ]; then
    def="$shipped"
    [ -f "$global" ] || printf 'mc-run: note: no user-level copy at %s; fine when the skill loads as a plugin (claude plugin list shows mission-command@…; address the agent as mission-command:%s), only a copy that does not needs scripts/mc-install-agents.sh first\n' "$global" "$name" >&2
  elif [ -f "$global" ]; then
    def="$global"
  else
    for d in "$PWD/.claude/agents/$agent.md" "$wt/.claude/agents/$agent.md"; do
      [ -f "$d" ] && die "'$agent' is defined only at $d; a headless run cannot see project definitions — run scripts/mc-install-agents.sh to install it at $global"
    done
    die "no agent definition for '$agent' at $global; run scripts/mc-install-agents.sh to install the shipped ones"
  fi
fi

fm() { awk -v k="$1" 'NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} index($0, k":")==1{sub(/^[^:]*:[ \t]*/,""); gsub(/[ \t"'"'"']/,""); print; exit}' "$def"; }
model="$(fm model)"; effort="$(fm effort)"

prompt="MC_DISPATCH=$disp
Read the brief at $brief and work it."
if [ "$harness" = "agy" ]; then
  agy_model=""; tier_env=""
  if [ -n "$cli_model" ]; then
    agy_model="$cli_model"
  else
    case "$model" in
      flash)      agy_model="${MC_AGY_MODEL_FLASH:-${MC_AGY_MODEL:-}}"; tier_env="MC_AGY_MODEL_FLASH" ;;
      flash_lite) agy_model="${MC_AGY_MODEL_FLASH_LITE:-${MC_AGY_MODEL_FLASH:-${MC_AGY_MODEL:-}}}"; tier_env="MC_AGY_MODEL_FLASH_LITE" ;;
      pro)        agy_model="${MC_AGY_MODEL_PRO:-${MC_AGY_MODEL:-}}"; tier_env="MC_AGY_MODEL_PRO" ;;
      ""|inherit) agy_model="${MC_AGY_MODEL:-}"; tier_env="" ;;
      *)          agy_model="$model" ;;
    esac
  fi
  cmd=(agy -p "$prompt" --agent "$agent")
  if [ -n "$agy_model" ]; then
    cmd+=(--model "$agy_model")
  elif [ "$dry" != 1 ]; then
    hint="${tier_env:+$tier_env / }MC_AGY_MODEL"
    printf 'mc-run: warning: agy -p ignores agent frontmatter model (%s) and uses CLI default; pass --model <id> (see agy models) or set %s\n' "${model:-inherit}" "$hint" >&2
  fi
  [ -n "$effort" ] && cmd+=(--effort "$effort")
  cmd+=(--output-format json)
  [ "$mode" != "plan" ] && cmd+=(--disable-slash-commands)
  case "$mode" in
    bypassPermissions|dontAsk) cmd+=(--dangerously-skip-permissions) ;;
    acceptEdits|accept-edits)  cmd+=(--mode accept-edits) ;;
    plan)                      cmd+=(--mode plan) ;;
    default|auto)              cmd+=(--mode auto) ;;
    *)                         die "unsupported permission_mode for agy: $mode" ;;
  esac
else
  cmd=(claude -p "$prompt" --agent "$agent" --max-turns "$cap")
  [ -n "$cli_model" ] && cmd+=(--model "$cli_model")
  [ -n "$effort" ] && cmd+=(--effort "$effort")
  cmd+=(--output-format json --strict-mcp-config --mcp-config '{"mcpServers":{}}' --disable-slash-commands --permission-mode "$mode")
fi

out="$(dirname "$disp")/$unit.run.json"
if [ "$dry" = 1 ]; then
  printf 'cd %q && ' "$wt"; printf '%q ' "${cmd[@]}"; printf '< /dev/null > %q\n' "$out"
  if [ "$harness" = "agy" ]; then
    printf '# harness=agy model=%s effort=%s cap=%s mode=%s\n' "${agy_model:-cli-default}" "${effort:-default}" "$cap" "$mode"
  else
    printf '# model=%s effort=%s cap=%s mode=%s\n' "${cli_model:-${model:-default}}" "${effort:-default}" "$cap" "$mode"
  fi
  exit 0
fi

[ -d "$wt" ] || die "no worktree: $wt"
( cd "$wt" && "${cmd[@]}" < /dev/null ) > "$out"
rc=$?
if [ "$harness" = "agy" ]; then
  cid="$(mc_jq -r '.conversation_id // empty' "$out" 2>/dev/null)"
  if [ -n "$cid" ]; then
    safe_cid="$(printf '%s' "$cid" | tr -c 'A-Za-z0-9._-' '_')"
    rm -rf "${MC_HOOK_TMP:-/tmp/mc-hooks}/$safe_cid.turns" \
           "${MC_HOOK_TMP:-/tmp/mc-hooks}/$safe_cid.turns.lock" \
           "${MC_HOOK_TMP:-/tmp/mc-hooks}/$safe_cid.stop_blocked" \
           "${MC_HOOK_TMP:-/tmp/mc-hooks}/$safe_cid.dispatch" 2>/dev/null || true
  fi
  status="$(mc_jq -r '.status // .subtype // empty' "$out" 2>/dev/null)"
  turns="$(mc_jq -r '.num_turns // .turns // empty' "$out" 2>/dev/null)"
  gauge="$(head -1 "$disp.gauge" 2>/dev/null)"
  printf '[mc-run] %s: status=%s turns=%s gauge: %s\n' "$unit" "${status:-unknown}" "${turns:-?}" "${gauge:-none}"
  if [ "$status" = "error_max_turns" ] || grep -qE '^event: [^ ]+ cap [0-9]+$' "$disp.gauge" 2>/dev/null; then
    exit 3
  fi
  [ "$rc" -eq 0 ] || exit "$rc"
  if [ -n "$status" ]; then exit 0; fi
  [ -s "$out" ] && jq -e . "$out" >/dev/null 2>&1 || exit 1
  exit 0
fi
subtype="$(mc_jq -r '.subtype // empty' "$out" 2>/dev/null)"
turns="$(mc_jq -r '.num_turns // empty' "$out" 2>/dev/null)"
gauge="$(head -1 "$disp.gauge" 2>/dev/null)"
printf '[mc-run] %s: subtype=%s num_turns=%s gauge: %s\n' "$unit" "${subtype:-unknown}" "${turns:-?}" "${gauge:-none}"
[ "$subtype" = "error_max_turns" ] && exit 3
[ "$rc" -eq 0 ] || exit "$rc"
[ -n "$subtype" ] || exit 1
exit 0
