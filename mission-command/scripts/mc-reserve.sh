#!/usr/bin/env bash
# mc-reserve.sh — PreToolUse hook (matcher ""): from the first reserve turn on,
# allows only landing actions. Contract: references/landing.md, hook 2.
[ "${MC_HOOKS_OFF:-}" = "1" ] && exit 0
set -u
{ . "$(dirname "$0")/mc-hook-lib.sh"; } 2>/dev/null || exit 0

# `git [-C dir] commit` at the start of a segment.
GIT_COMMIT_RE='^[[:space:]]*git([[:space:]]+-C[[:space:]]+("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:]]+))?[[:space:]]+commit([[:space:]]|$)'
# The two landing heredoc openers: `… commit … -F -` then `<<`, and `… commit … -m "` then `$(cat <<`.
F_HD_RE="${GIT_COMMIT_RE}(.*[[:space:]])?-F[[:space:]]+-[[:space:]]*\$"
M_HD_RE="${GIT_COMMIT_RE}(.*[[:space:]])?-m[[:space:]]*\"\$"

CAT_HD_RE='^[$][(]cat[[:space:]]+<<'
# The two allowed stderr forms, `2>&1` and `2>/dev/null`, read from the `>`.
STDERR_RE='^>(&1|/dev/null)([[:space:];|&]|$)'
# take_heredoc S POS: at S[POS] is `<<`. Accepts only a quoted tag
# (<<'TAG' or <<"TAG") that is the last token of its line; the body ends at the
# first line that, after leading blanks, starts with TAG. Bash ends a
# `$(cat <<'TAG'` body at `TAG)`, so a body may end on a line that goes on after
# the tag; ending wherever the line starts with TAG is never later than bash,
# and the rest of that line is scanned as command text. Sets HD_END to the index
# just after TAG on that line (or the end of S). Returns 1 otherwise.
take_heredoc() {
  local s="$1" pos="$2" n=${#1} j line t tag
  local re="^<<-?[ 	]*('([A-Za-z_][A-Za-z0-9_]*)'|\"([A-Za-z_][A-Za-z0-9_]*)\")[ 	]*"$'\n'
  [[ "${s:pos}" =~ $re ]] || return 1
  tag="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  j=$(( pos + ${#BASH_REMATCH[0]} ))
  while (( j < n )); do
    line="${s:j}"; line="${line%%$'\n'*}"
    t="${line#"${line%%[![:space:]]*}"}"
    if [[ "$t" == "$tag"* ]]; then HD_END=$(( j + ${#line} - ${#t} + ${#tag} )); return 0; fi
    j=$(( j + ${#line} + 1 ))
  done
  HD_END=$n
  return 0
}

# outside_len CMD: bytes of CMD outside quoted-tag heredoc bodies, counted line
# by line (never per character), so a long -m message is refused before the
# per-character scan in segments() and a long -F - body is not counted.
MAX_CMD=2000
outside_len() {
  local LC_ALL=C s="$1" line t tag="" len=0
  local re="<<-?[ 	]*('([A-Za-z_][A-Za-z0-9_]*)'|\"([A-Za-z_][A-Za-z0-9_]*)\")[ 	]*\$"
  while IFS= read -r line; do
    if [ -n "$tag" ]; then
      t="${line#"${line%%[![:space:]]*}"}"
      [[ "$t" == "$tag"* ]] || continue
      line="${t#"$tag"}"; tag=""
    fi
    len=$(( len + ${#line} + 1 ))
    [[ "$line" =~ $re ]] && tag="${BASH_REMATCH[2]}${BASH_REMATCH[3]}"
  done <<< "$s"
  printf '%s' "$len"
}

# segments CMD: contract steps 1-2. Prints one segment per line: split on
# unquoted && || ; | & and newlines (newlines inside quotes become spaces),
# with the two landing heredocs stripped (the $(cat <<'TAG' … TAG) idiom is
# replaced by COMMIT_HEREDOC). Returns 1 (deny) on any other unquoted `<<`,
# on unquoted process substitution and on any unquoted redirection (> >> <)
# other than a whole-word `2>&1` or `2>/dev/null`, which is dropped.
segments() {
  local s="$1" n=${#1} i=0 c nx q="" seg="" dq=-1 out=""
  while (( i < n )); do
    c="${s:i:1}"; nx="${s:i+1:1}"
    if [ "$q" = "'" ]; then
      [ "$c" = "'" ] && q=""
      [ "$c" = $'\n' ] && c=' '
      seg+="$c"; i=$(( i + 1 )); continue
    fi
    if [ "$q" = '"' ]; then
      if [ "$c" = "\\" ]; then
        [ "$nx" = $'\n' ] && nx=' '
        seg+="$c$nx"; i=$(( i + 2 )); continue
      fi
      if [ "$c" = '$' ] && (( i == dq + 1 )) && [[ "${s:i}" =~ $CAT_HD_RE ]] \
         && [[ "$seg" =~ $M_HD_RE ]]; then
        local p="${s:i}"; p="${p%%<<*}"
        take_heredoc "$s" $(( i + ${#p} )) || return 1
        [[ "${s:HD_END}" =~ ^[[:space:]]*\) ]] || return 1
        seg+="COMMIT_HEREDOC"; i=$(( HD_END + ${#BASH_REMATCH[0]} )); continue
      fi
      [ "$c" = '"' ] && q=""
      [ "$c" = $'\n' ] && c=' '
      seg+="$c"; i=$(( i + 1 )); continue
    fi
    case "$c" in
      "'"|'"') q="$c"; dq=$i; seg+="$c" ;;
      "\\") [ "$nx" = $'\n' ] && nx=' '; seg+="$c$nx"; i=$(( i + 1 )) ;;
      ';'|$'\n') out+="$seg"$'\n'; seg="" ;;
      '|'|'&') out+="$seg"$'\n'; seg=""; [ "$nx" = "$c" ] && i=$(( i + 1 )) ;;
      '<'|'>')
        if [ "$c$nx" = '<<' ]; then
          [[ "$seg" =~ $F_HD_RE ]] || return 1
          take_heredoc "$s" "$i" || return 1
          out+="$seg"$'\n'; seg=""; i=$HD_END; continue
        fi
        if [ "$c" = '>' ] && [[ "$seg" =~ [[:space:]]2$ ]] && [[ "${s:i}" =~ $STDERR_RE ]]; then
          seg="${seg%2}"; i=$(( i + 1 + ${#BASH_REMATCH[1]} )); continue
        fi
        return 1 ;;  # process substitution or an unquoted redirection
      *) seg+="$c" ;;
    esac
    i=$(( i + 1 ))
  done
  printf '%s%s\n' "$out" "$seg"
}

# norm_dir DIR CWD: a -C argument as bash would pass it: one layer of matching
# quotes stripped, a leading ~ expanded (unquoted only, as bash does), and a
# relative path taken against the hook input's cwd. A drive-letter path (C:/x,
# C:\x) is absolute; mc_norm_path turns it into /c/x under Git Bash.
norm_dir() {
  local d="$1" cwd="$2" q=""
  if [ ${#d} -ge 2 ] && { [[ "$d" == \"*\" ]] || [[ "$d" == \'*\' ]]; }; then q=1; d="${d:1:${#d}-2}"; fi
  if [ -z "$q" ]; then
    case "$d" in "~") d="$HOME" ;; "~/"*) d="$HOME/${d#\~/}" ;; esac
  fi
  case "$d" in /*|[A-Za-z]:[/\\]*) ;; *) [ -n "$cwd" ] && d="$(mc_norm_path "$cwd")/$d" ;; esac
  mc_norm_path "$d"
}

# bash_allowed CMD WORKTREE CWD. On a bare git outside the worktree sets
# DENY_NOTE so the reason can say why.
DENY_NOTE=""
bash_allowed() {
  local seg wt="$2" cwd="$3" segs dir any=0 rwt
  local re='^[[:space:]]*git([[:space:]]+-C[[:space:]]+("[^"]*"|'"'"'[^'"'"']*'"'"'|[^[:space:]]+))?[[:space:]]+(add|commit|status|diff|log|rev-parse|show)([^A-Za-z0-9_]|$)'
  [ -n "$wt" ] || return 1
  rwt="$(mc_norm_path "$wt")"
  if [ "$(outside_len "$1")" -gt "$MAX_CMD" ]; then
    DENY_NOTE=" This command is longer than $MAX_CMD bytes. Put a long message in git -C $wt commit -F - <<'EOF'."
    return 1
  fi
  segs="$(segments "$1")" || return 1
  while IFS= read -r seg; do
    [[ "$seg" =~ ^[[:space:]]*$ ]] && continue
    # Contract step 3: substitutions anywhere in a segment (quoted or not),
    # other than the recognised commit heredoc, and any `<<` left over.
    [[ "$seg" == *'$('* || "$seg" == *'`'* || "$seg" == *'<<'* || "$seg" == *'<('* || "$seg" == *'>('* ]] && return 1
    [[ "$seg" =~ $re ]] || return 1
    dir="${BASH_REMATCH[2]}"
    # --output of diff/log/show writes a file (git accepts abbreviations, so any --ou…).
    case "${BASH_REMATCH[3]}" in diff|log|show)
      [[ "$seg" =~ (^|[[:space:]])[\"\']?--ou ]] && return 1 ;;
    esac
    # Contract step 4: the repository is the worktree.
    if [ -n "$dir" ]; then
      [ "$(norm_dir "$dir" "$cwd")" = "$rwt" ] || return 1
    elif [ -z "$cwd" ] || [ "$(mc_norm_path "$cwd")" != "$rwt" ]; then
      DENY_NOTE=" A git without -C runs in ${cwd:-an unknown directory}, not the worktree: use git -C $wt."
      return 1
    fi
    any=1
  done <<< "$segs"
  [ "$any" = 1 ]
}

path_allowed() {
  local p="$1" f rp
  [ -n "$p" ] || return 1
  rp="$(mc_norm_path "$p")"
  for f in "$(mc_field return_file)" "$(mc_field tracker)"; do
    [ -n "$f" ] || continue
    [ "$p" = "$f" ] && return 0
    [ "$rp" = "$(mc_norm_path "$f")" ] && return 0
  done
  return 1
}

main() {
  mc_require_jq || return 0
  mc_read_input
  MC_DISPATCH_FILE="$(mc_dispatch)"
  [ -n "$MC_DISPATCH_FILE" ] || return 0
  mc_require_fields reserve || return 0
  mc_numbers || return 0
  [ "$MC_T" -ge "$MC_S" ] || return 0
  local tool mode rf reason wt harness cwd cmd_cwd
  harness="$(mc_harness)"
  wt="$(mc_field worktree)"
  cwd="$(mc_in '.cwd')"
  mode="$(mc_landing)"
  if [ "$harness" = "agy" ]; then
    tool="$(mc_in '.toolCall.name')"
    case "$tool" in
      run_command)
        cmd_cwd="$(mc_in '(.toolCall.args.Cwd // .toolCall.args.cwd)')"
        if [ -n "$cmd_cwd" ]; then
          case "$cmd_cwd" in
            /*|[A-Za-z]:[/\\]*) ;;
            *) [ -n "$cwd" ] && cmd_cwd="$(mc_norm_path "$cwd")/$cmd_cwd" ;;
          esac
          cmd_cwd="$(mc_norm_path "$cmd_cwd")"
        else
          cmd_cwd="$cwd"
        fi
        [ "$mode" = "commit" ] && bash_allowed "$(mc_in '(.toolCall.args.CommandLine // .toolCall.args.command)')" "$wt" "$cmd_cwd" && return 0 ;;
      read_file|write_file|edit_file|view_file|write_to_file|replace_file_content)
        path_allowed "$(mc_in '(.toolCall.args.Path // .toolCall.args.path // .toolCall.args.TargetFile // .toolCall.args.file_path)')" && return 0 ;;
    esac
  else
    tool="$(mc_in '.tool_name')"
    case "$tool" in
      Bash)
        [ "$mode" = "commit" ] && bash_allowed "$(mc_in '.tool_input.command')" "$wt" "$cwd" && return 0 ;;
      Read|Write|Edit)
        path_allowed "$(mc_in '.tool_input.file_path')" && return 0 ;;
    esac
  fi
  rf="$(mc_field return_file)"
  if [ "$mode" = "return-only" ]; then
    reason="[mc] Reserve: turn $MC_T of $MC_C. Only landing actions are allowed: Read/Write/Edit of $rf. Fill '## Return', then stop."
  else
    reason="[mc] Reserve: turn $MC_T of $MC_C. Only landing actions are allowed: git -C $wt add …, git -C $wt commit -m \"…\", git -C $wt commit -F - <<'EOF', git -C $wt commit -m \"\$(cat <<'EOF' … EOF)\", and Read/Write/Edit of $rf. Commit what is on disk, fill '## Return', then stop.$DENY_NOTE"
  fi
  if [ "$harness" = "agy" ]; then
    jq -nc --arg r "$reason" '{decision:"deny",reason:$r}' 2>/dev/null || true
  else
    jq -nc --arg r "$reason" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}' 2>/dev/null || true
  fi
}

main 2>/dev/null || true
exit 0
