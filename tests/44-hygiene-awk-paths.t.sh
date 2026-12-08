#!/bin/sh
# Category 44 — hygiene passes its temp-file paths to awk without escape
# processing.
#
# Why: on Windows hosts whose PATH lists a native mktemp first, HYG_TMP comes
# back as C:/Users/.../Temp\git-guard-hygiene.X. `awk -v co="$HYG_TMP/..."`
# expands backslash escapes, so "\g" became "g": every `hygiene report` printed
# "awk: warning: escape sequence `\g' treated as plain `g'" and getline read
# nothing, so merged local branches were never counted as stale (seen on
# dtm-p1gen9, 2026-12-07). hooks/common/hygiene.sh now hands those paths to awk
# through ENVIRON.
#
# Load-bearing assertions:
#   * Positive control: with a plain TMPDIR, `hygiene.sh report` lists a merged
#     local branch as stale.
#   * With a TMPDIR whose path holds "\g", the same branch is still listed and
#     awk prints no escape-sequence warning. Before the fix both failed.
# Breadcrumb: hooks/common/hygiene.sh, hyg_stale_branches.
# shellcheck shell=sh

# t_ap_repo DIR — a repo in DIR with main pushed to a bare origin and a local
# branch `done-work` at main's tip (merged, so stale). Hooks are disabled for
# the fixture; the case runs hygiene.sh directly.
t_ap_repo() {
  _d="$1"
  mkdir -p "$_d/no-hooks" || return 1
  git init -q --bare "$_d/origin.git" || return 1
  git init -q "$_d/repo" || return 1
  (
    cd "$_d/repo" || exit 1
    git config core.hooksPath "$_d/no-hooks"
    git config user.name "git-guard test"
    git config user.email "test@example.invalid"
    git checkout -q -b main
    printf '# fixture\n' > README.md
    git add README.md
    git commit -q -m "initial" || exit 1
    git remote add origin "$_d/origin.git"
    git push -q origin main 2>/dev/null || exit 1
    git remote set-head origin main >/dev/null 2>&1 || exit 1
    git branch done-work
  )
}

# t_ap_report REPO TMPDIR LOG — run `hygiene.sh report` with TMPDIR; output and
# errors go to LOG.
t_ap_report() {
  (cd "$1" && TMPDIR="$2" sh "$GG_ROOT/hooks/common/hygiene.sh" report) > "$3" 2>&1
}

t_case_hygiene_awk_paths() {
  t_begin "44 hygiene reads its temp files when TMPDIR holds a backslash"
  ap_dir="$(mktemp -d "$GG_T_TMPROOT/awkpaths44.XXXXXX")" || { t_fail "mktemp"; return 1; }
  ap_had_gcg="${GIT_CONFIG_GLOBAL+x}"
  ap_old_gcg="${GIT_CONFIG_GLOBAL-}"
  GIT_CONFIG_GLOBAL="$ap_dir/empty-global"
  : > "$GIT_CONFIG_GLOBAL"
  export GIT_CONFIG_GLOBAL

  if ! t_ap_repo "$ap_dir"; then
    t_fail "fixture repo could not be created"
  else
    # On POSIX the backslash is part of one directory name; on Windows it is a
    # separator. Either way the path string handed to awk contains "\g".
    ap_plain="$ap_dir/plain-tmp"
    ap_bs="$ap_dir/bs\\gtmp"
    mkdir -p "$ap_plain" "$ap_bs"

    t_ap_report "$ap_dir/repo" "$ap_plain" "$ap_dir/plain.log"
    if grep -q 'done-work' "$ap_dir/plain.log"; then
      t_ok "positive control: plain TMPDIR lists the merged branch as stale"
    else
      t_fail "positive control: plain TMPDIR did not list done-work: $(cat "$ap_dir/plain.log")"
    fi

    t_ap_report "$ap_dir/repo" "$ap_bs" "$ap_dir/bs.log"
    if grep -q 'done-work' "$ap_dir/bs.log"; then
      t_ok "TMPDIR holding \\g still lists the merged branch as stale"
    else
      t_fail "TMPDIR holding \\g lost the merged branch: $(cat "$ap_dir/bs.log")"
    fi
    if grep -q 'escape sequence' "$ap_dir/bs.log"; then
      t_fail "awk warned about an escape sequence in a temp-file path"
    else
      t_ok "awk prints no escape-sequence warning for a backslash TMPDIR"
    fi
  fi

  if [ -n "$ap_had_gcg" ]; then GIT_CONFIG_GLOBAL="$ap_old_gcg"; export GIT_CONFIG_GLOBAL
  else unset GIT_CONFIG_GLOBAL; fi
}
