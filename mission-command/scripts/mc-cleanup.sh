#!/usr/bin/env bash
# mc-cleanup.sh [--dry-run] [--discard-ignored] [--into REF] <dispatch.json>
# mc-cleanup.sh [--dry-run] [--discard-ignored] [--into REF] --sweep <dispatch dir>
# The conductor's command at integration time, after a unit is merged: remove
# the unit's worktree and branch only when its content is provably in the
# integration branch ("into"), else keep both and say why. Appends one row to
# <dispatch dir>/cleanup.tsv per decided run, prints one summary line per dispatch.
# Never --force, never pushes, never deletes a remote branch, never prunes or gcs.
# Contract: references/landing.md, "Conductor scripts".
set -uo pipefail

die() { printf 'mc-cleanup: %s\n' "$*" >&2; exit 2; }
# mc_norm_path (one path normaliser, cygpath-aware) comes from the hook library.
. "$(dirname "$0")/mc-hook-lib.sh" || { printf '%s: cannot source mc-hook-lib.sh\n' "${0##*/}" >&2; exit 2; }
command -v jq >/dev/null 2>&1 || die "jq is required and missing: install it (Windows: winget install jqlang.jq; Debian/Ubuntu: apt install jq; macOS: brew install jq)"
usage="usage: mc-cleanup.sh [--dry-run] [--discard-ignored] [--into REF] <dispatch.json>
       mc-cleanup.sh [--dry-run] [--discard-ignored] [--into REF] --sweep <dispatch dir>
  Removes the dispatch's worktree (git worktree remove, no --force) and its
  branch (git update-ref -d) only when the worktree is clean (no operation in
  progress, no changed or untracked file, no hidden edit to a skip-worktree or
  assume-unchanged file, no ref of the worktree's own under refs/worktree or
  refs/bisect, no ignored file unless --discard-ignored) and the
  branch's content is in REF: its tip is an ancestor of REF, or merging it
  into REF would change nothing (git merge-tree --write-tree; a squash merge
  or a cherry-pick). REF is --into, else the dispatch's \"into\": a branch,
  remote-tracking branch or tag, resolved in the main working tree. Otherwise
  keeps both and prints why. One row in <dispatch dir>/cleanup.tsv per run
  that reaches a decision; --dry-run prints the decision and changes no ref,
  worktree or record.
  Exit: 0 removed or nothing, 1 kept, 2 usage or a broken dispatch."

dry=0 discard_ignored=0 into_arg="" sweep="" disp_arg=""
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) dry=1; shift ;;
    --discard-ignored) discard_ignored=1; shift ;;
    --into) [ $# -ge 2 ] && [ -n "$2" ] || die "$usage"; into_arg="$2"; shift 2 ;;
    --sweep) [ $# -ge 2 ] && [ -n "$2" ] || die "$usage"; sweep="$2"; shift 2 ;;
    -h|--help) printf '%s\n' "$usage"; exit 0 ;;
    -*) die "$usage" ;;
    *) [ -z "$disp_arg" ] || die "$usage"; disp_arg="$1"; shift ;;
  esac
done
if [ -n "$sweep" ]; then [ -z "$disp_arg" ] || die "$usage"; else [ -n "$disp_arg" ] || die "$usage"; fi
tmpd="$(mktemp -d "${TMPDIR:-/tmp}/mc-cleanup.XXXXXX")" || die "cannot create a temporary directory"
trap 'rm -rf "$tmpd"' EXIT

# ck OUT NAME GIT-ARGS...: run git with stdout in file OUT. A failing git leaves
# reason "cannot check: NAME failed: <git's first line>" and returns 1, so a
# check that cannot run keeps the unit instead of passing as clean.
ck() {
  local out="$1" name="$2" rc msg; shift 2
  git "$@" > "$out" 2> "$tmpd/err" && return 0
  rc=$?
  msg="$(head -1 "$tmpd/err" | tr '\t\r' '  ')"
  reason="cannot check: $name failed: ${msg:-exit $rc}"
  return 1
}

# judge DISPATCH: sets result (removed|kept|nothing), detail, reason, branch,
# tip, into, unit; err on a usage or dispatch error. Returns 0, 1 or 2.
# Changes nothing except under REMOVED without --dry-run.
judge() {
  local disp="$1" wt landing top main b_into into_ref head
  result="" detail="" reason="" branch="" tip="" into="" unit="" err=""
  f() { mc_jq -r --arg f "$1" '.[$f] // empty | if type == "array" then .[] else . end' "$disp" 2>/dev/null; }
  [ -f "$disp" ] || { err="no dispatch file: $disp"; return 2; }
  jq -e 'type == "object"' "$disp" >/dev/null 2>&1 || { err="dispatch is not a JSON object: $disp"; return 2; }
  unit="$(f unit)"; wt="$(f worktree)"; landing="$(f landing)"
  [ -n "$unit" ] && [ -n "$wt" ] || { err="dispatch lacks unit or worktree: $disp"; return 2; }
  unit="$(printf '%s' "$unit" | tr '\t\n' '  ')"
  # A relative worktree would be resolved against the caller's cwd; so would a
  # drive-letter path where no cygpath translates it.
  case "$wt" in
    /*) ;;
    [A-Za-z]:[\\/]*) command -v cygpath >/dev/null 2>&1 || { err="worktree must be an absolute path: $wt ($disp)"; return 2; } ;;
    *) err="worktree must be an absolute path: $wt ($disp)"; return 2 ;;
  esac
  wt="$(mc_norm_path "$wt")"

  # a. Nothing this script could clean.
  if [ "$landing" = "return-only" ] || { [ -d "$wt" ] && ! top="$(git -C "$wt" rev-parse --show-toplevel 2>/dev/null)"; }; then
    result=nothing reason="no worktree or branch to clean"; return 0
  fi
  # b. The worktree directory is gone: its branch cannot be read from it.
  if [ ! -d "$wt" ]; then result=nothing reason="already clean"; return 0; fi
  top="$(mc_norm_path "$top")"
  # mc_norm_path resolves symlinks, so a symlinked root compares equal here.
  [ "$wt" = "$top" ] || { err="worktree is not the root of its worktree: $wt (root: $top)"; return 2; }
  # The worktree is the repository's main working tree when its git directory
  # is the common one. Repository-level commands run with -C <common dir>: the
  # first entry of `git worktree list` is the git directory itself in a
  # submodule or under core.worktree, and git runs in a git directory as in a
  # bare repository (HEAD there is the main working tree's HEAD).
  local gitdir
  gitdir="$(git -C "$top" rev-parse --absolute-git-dir 2>/dev/null)" \
    && main="$(git -C "$top" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" \
    && [ -n "$gitdir" ] && [ -n "$main" ] || { err="cannot read the git directories of $top"; return 2; }
  gitdir="$(mc_norm_path "$gitdir")" main="$(mc_norm_path "$main")"
  head="$(git -C "$top" symbolic-ref -q HEAD 2>/dev/null)"
  case "$head" in refs/heads/?*) branch="${head#refs/heads/}" ;; esac
  [ -n "$branch" ] && tip="$(git -C "$top" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null)"

  # c. The integration ref.
  into="${into_arg:-$(f into)}"
  [ -n "$into" ] || { err="no --into and no \"into\" in $disp
$usage"; return 2; }
  # Resolved in the main working tree (HEAD-relative names there never mean the
  # unit), and only a branch, remote-tracking branch or tag: a branch wins over
  # a tag of the same name. The full name accepted must spell the input, so
  # `@{u}`, `HEAD`, `u~0` and a sha all fail. A full name is used as given.
  local full
  into_ref=""
  case "$into" in
    refs/heads/*) git -C "$main" show-ref -q --verify "$into" 2>/dev/null && into_ref="$into" ;;
    refs/*) ;;
    *) git -C "$main" show-ref -q --verify "refs/heads/$into" 2>/dev/null && into_ref="refs/heads/$into" ;;
  esac
  if [ -z "$into_ref" ]; then
    full="$(git -C "$main" rev-parse -q --symbolic-full-name "$into" 2>/dev/null | head -1)"
    case "$full" in
      refs/remotes/*|refs/tags/*)
        [ "$full" = "$into" ] || [ "$full" = "refs/remotes/$into" ] || [ "$full" = "refs/tags/$into" ] || full="" ;;
      *) full="" ;;
    esac
    [ -n "$full" ] || { err="into must be a branch, remote-tracking branch or tag: $into"; return 2; }
    into_ref="$full"
  fi
  b_into="$(git -C "$main" rev-parse -q --verify "$into_ref^{commit}" 2>/dev/null)" \
    || { err="into does not resolve to a commit in $main: $into"; return 2; }

  # A unit that worked on the integration branch itself has nothing of its own
  # to remove or lose, even in the main working tree.
  if [ -n "$branch" ] && [ "refs/heads/$branch" = "$into_ref" ]; then
    result=nothing reason="branch $branch is $into itself: the unit has no worktree or branch of its own"; return 0
  fi
  # d. Reasons to keep, in order.
  result=kept
  if [ "$gitdir" = "$main" ]; then reason="main working tree: never removed"; return 1; fi
  if [ -z "$branch" ]; then reason="detached HEAD: no branch to judge"; return 1; fi
  # The clean checks: plain `git status` misses all but b, and `git worktree
  # remove` without --force deletes what it misses.
  local n op gp tag file idx mode obj
  for op in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply sequencer BISECT_LOG; do
    gp="$(git -C "$top" rev-parse --path-format=absolute --git-path "$op" 2>/dev/null)"
    if [ -n "$gp" ] && [ -e "$gp" ]; then reason="operation in progress: $op"; return 1; fi
  done
  ck "$tmpd/st" "git status" -C "$top" status --porcelain --untracked-files=all || return 1
  n="$(grep -c . "$tmpd/st")"
  if [ "$n" -gt 0 ]; then reason="dirty: $n paths; run mc-land.sh first"; return 1; fi
  # Tracked files status hides: lowercase tag = assume-unchanged, S/s = skip-worktree.
  ck "$tmpd/lsv" "git ls-files" -C "$top" ls-files -v -z || return 1
  while IFS= read -r -d '' file; do
    tag="${file%% *}" file="${file#* }"
    case "$tag" in [a-z]|S) ;; *) continue ;; esac
    ck "$tmpd/lss" "git ls-files" -C "$top" ls-files -s -z -- ":(literal)$file" || return 1
    idx="$(tr '\0' '\n' < "$tmpd/lss" | head -1)"
    mode="${idx%% *}" obj="${idx#* }" obj="${obj%% *}"
    if [ ! -e "$top/$file" ] && [ ! -L "$top/$file" ]; then
      # Sparse checkout leaves every file outside its cone skip-worktree and
      # absent; an absent file has nothing on disk to lose.
      case "$tag" in [Ss]) continue ;; esac
      reason="hidden local edit: $file (skip-worktree or assume-unchanged)"; return 1
    fi
    if [ "$mode" = 120000 ]; then
      [ -L "$top/$file" ] && [ "$(printf '%s' "$(readlink "$top/$file")" | git -C "$top" hash-object --stdin)" = "$obj" ] && continue
    elif [ -f "$top/$file" ] && [ ! -L "$top/$file" ] && {
           [ "$(git -C "$top" hash-object --path="$file" -- "$top/$file" 2>/dev/null)" = "$obj" ] ||
           [ "$(git -C "$top" hash-object --no-filters -- "$top/$file" 2>/dev/null)" = "$obj" ]; }; then
      continue
    fi
    reason="hidden local edit: $file (skip-worktree or assume-unchanged)"; return 1
  done < "$tmpd/lsv"
  # `git worktree remove` deletes the worktree's own refs with it.
  ck "$tmpd/wref" "git for-each-ref" -C "$top" for-each-ref --format='%(refname)' refs/worktree/ refs/bisect/ || return 1
  local wref; wref="$(head -1 "$tmpd/wref")"
  if [ -n "$wref" ]; then reason="per-worktree refs exist: $wref"; return 1; fi
  if [ "$discard_ignored" -eq 0 ]; then
    ck "$tmpd/ign" "git status" -C "$top" status --porcelain --ignored --untracked-files=all || return 1
    local ign; ign="$(sed -n 's/^!! //p' "$tmpd/ign")"
    n="$(printf '%s' "$ign" | grep -c .)"
    if [ "$n" -gt 0 ]; then
      reason="$n ignored paths ($(printf '%s\n' "$ign" | sed 's/^"//; s|/.*||' | awk '!seen[$0]++' | head -3 | paste -sd, - | sed 's/,/, /g')): check them, then rerun with --discard-ignored"
      return 1
    fi
  fi
  # e. The content test.
  # merge-base and merge-tree may fail quietly: there failure means "not proven".
  local how="" t
  if git -C "$top" merge-base --is-ancestor "$tip" "$b_into" 2>/dev/null; then
    how="tip is an ancestor of $into"
  elif t="$(git -C "$top" merge-tree --write-tree "$b_into" "$tip" 2>/dev/null)"; then
    ck "$tmpd/tree" "git rev-parse" -C "$top" rev-parse "$b_into^{tree}" || return 1
    [ "$(printf '%s\n' "$t" | head -1)" = "$(head -1 "$tmpd/tree")" ] && how="merging it into $into changes nothing"
  fi
  if [ -z "$how" ]; then reason="content not proven to be in $into"; return 1; fi

  # A branch checked out twice cannot be deleted: removing this worktree
  # would leave a kept row with the worktree gone.
  local other="" w
  ck "$tmpd/wtl" "git worktree list" -C "$main" worktree list --porcelain || return 1
  while IFS= read -r w; do
    [ "$(mc_norm_path "$w")" = "$top" ] || { other="$w"; break; }
  done < <(awk -v b="branch refs/heads/$branch" '
    /^worktree / { w = substr($0, 10) } $0 == b { print w }' "$tmpd/wtl")
  if [ -n "$other" ]; then
    reason="branch is checked out in another worktree: $other"
    [ -d "$other" ] || reason="$reason; directory missing: run git worktree prune"
    return 1
  fi

  # f. Remove.
  result=removed reason="$how"
  [ "$dry" -eq 1 ] && return 0
  local out
  if ! out="$(git -C "$main" worktree remove "$top" 2>&1)"; then
    result=kept reason="git worktree remove failed: $(printf '%s' "$out" | tr '\n\t' '  ')"; return 1
  fi
  # update-ref takes no options from the name and refuses if the tip moved.
  if ! out="$(git -C "$main" update-ref -d "refs/heads/$branch" "$tip" 2>&1)"; then
    result=kept reason="worktree removed, deleting branch $branch failed: $(printf '%s' "$out" | tr '\n\t' '  ')"; return 1
  fi
  return 0
}

# run_one DISPATCH: judge, print one line, append one row. Returns judge's code.
run_one() {
  local disp rc rows label
  disp="$(mc_norm_path "$1")"
  judge "$disp"; rc=$?
  if [ $rc -eq 2 ]; then printf 'mc-cleanup: %s\n' "$err" >&2; return 2; fi
  case "$result" in
    removed) detail="worktree and branch $branch removed (tip $tip; $reason)" ;;
    kept) detail="$reason${branch:+ (branch $branch${tip:+ at ${tip:0:12}})}" ;;
    *) detail="$reason" ;;
  esac
  label="$result"
  if [ "$dry" -eq 1 ]; then
    label="would-$result"
    [ "$result" = removed ] && detail="worktree and branch $branch (tip $tip; $reason)"
  else
    rows="$(dirname "$disp")/cleanup.tsv"
    [ -s "$rows" ] || printf 'date\tunit\tresult\tbranch\ttip\tinto\treason\n' >> "$rows"
    printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$unit" "$result" "$branch" "$tip" "$into" \
      "$(printf '%s' "$reason" | tr '\t\n' '  ')" >> "$rows"
  fi
  printf 'mc-cleanup: %s %s: %s\n' "$unit" "$label" "$detail"
  return $rc
}

if [ -z "$sweep" ]; then run_one "$disp_arg"; exit $?; fi

sweep="$(mc_norm_path "$sweep")"
[ -d "$sweep" ] || die "no dispatch dir: $sweep"
R=0 K=0 N=0 E=0
for d in "$sweep"/*.json; do
  [ -f "$d" ] || continue
  # Unparseable JSON is broken (it may be a truncated dispatch); valid JSON
  # without unit and worktree (a run record) is not a dispatch.
  if ! jq empty "$d" >/dev/null 2>&1; then
    printf 'mc-cleanup: not parseable JSON: %s\n' "$d" >&2; E=$((E + 1)); continue
  fi
  jq -e 'type == "object" and has("unit") and has("worktree")' "$d" >/dev/null 2>&1 || continue
  run_one "$d"
  case $? in 2) E=$((E + 1)); continue ;; esac
  case "$result" in removed) R=$((R + 1)) ;; kept) K=$((K + 1)) ;; *) N=$((N + 1)) ;; esac
done
err_note=""; [ "$E" -eq 0 ] || err_note=" ($E broken, see stderr)"
w=""; [ "$dry" -eq 0 ] || w="would-"
printf 'mc-cleanup: sweep: %s %sremoved, %s %skept, %s %snothing%s\n' "$R" "$w" "$K" "$w" "$N" "$w" "$err_note"
[ "$E" -eq 0 ] || exit 2
[ "$K" -eq 0 ] || exit 1
exit 0
