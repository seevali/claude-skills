#!/usr/bin/env bash
# mc-install-agents.sh [--force] [--harness claude|agy] — installs worker agent
# definitions for standalone use or AGY setups. A Claude skill folder under
# ~/.claude/skills or .claude/skills with .claude-plugin/plugin.json loads as
# mission-command@skills-dir (hooks and agents included), so Claude plugin users
# need nothing here; otherwise it copies agents/mc-worker-{opus,sonnet}.md to
# $CLAUDE_CONFIG_DIR/agents (else ~/.claude/agents) with ${CLAUDE_PLUGIN_ROOT}
# resolved, refusing when claude plugin list already shows mission-command@.
# With --harness agy, copies agy/agents/*.md into $(mc_agy_config_dir)/agents/
# and injects hooks: - <root>/hooks.json unless agy plugin list already shows
# mission-command (the AGY plugin ships hooks.json but zero agents, so skipping
# hooks: avoids double-firing). Refuses to overwrite existing files unless --force
# is passed; --force overrides file overwrite (and Claude's plugin check).
set -euo pipefail

die() { printf 'mc-install-agents: %s\n' "$*" >&2; exit 2; }
# mc_norm_path (one path normaliser, cygpath-aware) comes from the hook library.
. "$(dirname "$0")/mc-hook-lib.sh" || die "cannot source mc-hook-lib.sh"

force=0; harness="claude"
while [ $# -gt 0 ]; do
  case "$1" in
    --force) force=1; shift ;;
    --harness) [ $# -ge 2 ] || die "--harness requires an argument"; harness="$2"; shift 2 ;;
    --harness=*) harness="${1#--harness=}"; shift ;;
    -h|--help) sed -n '2,13p' "$0"; exit 0 ;;
    *) die "usage: mc-install-agents.sh [--force] [--harness claude|agy]" ;;
  esac
done
case "$harness" in claude|agy) ;; *) die "--harness must be claude or agy" ;; esac

root="$(mc_norm_path "$(cd "$(dirname "$0")/.." && pwd)")"
# The copies carry the root unquoted in a hook command string, which bash splits on whitespace.
case "$root" in *[[:space:]]*) die "skill root contains whitespace: $root; move the skill to a path without spaces" ;; esac
esc="$(printf '%s' "$root" | sed 's/[\\&|]/\\&/g')"

if [ "$harness" = "agy" ]; then
  agy_has_plugin=0
  if command -v agy >/dev/null 2>&1 \
     && agy plugin list 2>/dev/null | grep -Ev '\(disabled[,)]' | grep -Eq '(^|[[:space:]])mission-command([[:space:]@(]|$)'; then
    agy_has_plugin=1
  fi
  dest="$(mc_agy_config_dir)/agents"
  shopt -s nullglob
  src_files=("$root/agy/agents"/*.md)
  shopt -u nullglob
  [ ${#src_files[@]} -gt 0 ] || die "no agent definitions in $root/agy/agents"
  for src in "${src_files[@]}"; do
    n="${src##*/}"
    if [ -e "$dest/$n" ] && [ "$force" != 1 ]; then
      die "$dest/$n exists; rerun with --force to overwrite"
    fi
  done
  mkdir -p "$dest"
  for src in "${src_files[@]}"; do
    n="${src##*/}"
    if [ "$agy_has_plugin" = 1 ]; then
      sed 's|\${CLAUDE_PLUGIN_ROOT}|'"$esc"'|g; s|\${AGY_PLUGIN_ROOT}|'"$esc"'|g' "$src" > "$dest/$n"
      printf 'wrote %s (hooks provided by mission-command plugin)\n' "$dest/$n"
    else
      sed 's|\${CLAUDE_PLUGIN_ROOT}|'"$esc"'|g; s|\${AGY_PLUGIN_ROOT}|'"$esc"'|g' "$src" \
        | awk -v hfile="$root/hooks.json" '
            NR==1 && $0=="---" { in_fm=1 }
            in_fm && NR>1 && /^hooks:/ { has_hooks=1 }
            in_fm && NR>1 && $0=="---" {
              if (!has_hooks) { printf "hooks:\n  - %s\n", hfile }
              in_fm=0
            }
            { print }
          ' > "$dest/$n"
      printf 'wrote %s (hooks: %s/hooks.json)\n' "$dest/$n" "$root"
    fi
  done
  exit 0
fi

if [ "$force" != 1 ] && command -v claude >/dev/null 2>&1; then
  if claude plugin list 2>/dev/null | grep -q 'mission-command@'; then
    die "mission-command already loads as a plugin (claude plugin list shows mission-command@…): hooks/hooks.json registers the landing hooks and the workers are mission-command:mc-worker-opus and mission-command:mc-worker-sonnet, so there is nothing to install. A copy here would give those workers every hook twice. Use --force only if that listing is wrong."
  fi
fi
dest="$(mc_config_dir)/agents"
names=(mc-worker-opus.md mc-worker-sonnet.md)

for n in "${names[@]}"; do
  [ -f "$root/agents/$n" ] || die "missing $root/agents/$n"
  if [ -e "$dest/$n" ] && [ "$force" != 1 ]; then
    die "$dest/$n exists; rerun with --force to overwrite"
  fi
done

mkdir -p "$dest"
# Escape the sed replacement's specials (\, & and the | delimiter); the path may contain /.
for n in "${names[@]}"; do
  sed 's|\${CLAUDE_PLUGIN_ROOT}|'"$esc"'|g' "$root/agents/$n" > "$dest/$n"
  printf 'wrote %s (hooks at %s/scripts/mc-hook.sh)\n' "$dest/$n" "$root"
done
