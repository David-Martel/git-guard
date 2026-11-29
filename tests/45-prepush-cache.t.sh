#!/bin/sh
# Category 45 — the opt-in pre-push pass cache (hooks/common/prepush_cache.sh).
#
# Protects: retried pushes of an unchanged clean tree from re-running a slow
#   downstream gate (stm32n6570's unit suite took 10-18 min on a loaded bench
#   host on 2026-11-29), without ever skipping a gate that could fail.
# Detects: a cache that is on by default, that serves a failed gate, a dirty
#   worktree, a pushed ref whose tree differs from HEAD, a changed gate file or
#   salt, or that ignores the GIT_GUARD_PREPUSH_CACHE=0 override.
# Needs: Git and a local bare remote; the gate is a counting
#   .git-guard/pre-push.local, ignored through .git/info/exclude so that editing
#   it changes neither the tree nor the status.
# Breadcrumb: hooks/pre-push (git_guard_provider_id, the cache block before the
#   provider dispatch) and hooks/common/prepush_cache.sh.
#
# Load-bearing assertions:
#   * Off by default: a second push of the same tree runs the gate again.
#   * On: the retry skips the gate, prints the cached-pass line and still prints
#     the receipt; the pushed ref reaches the remote.
#   * A failing gate is never recorded: the retry runs it again and fails again.
#   * Not served for a dirty worktree, a ref whose tree is not HEAD's, a changed
#     gate file, a changed GIT_GUARD_PREPUSH_CACHE_SALT, or under
#     GIT_GUARD_PREPUSH_CACHE=0.
# shellcheck shell=sh

# t_ppc_repo — a repo whose ignored pre-push.local counts runs in "$lab/runs"
# and fails when "$lab/fail" exists. Echoes the repo path; the lab dir and the
# bare remote are "$repo.lab" and "$repo.lab/remote.git".
t_ppc_repo() {
  _r="$(gg_mktemp_repo)" || return 1
  _lab="$_r.lab"
  mkdir -p "$_lab" "$_r/.git-guard" || return 1
  git init -q --bare "$_lab/remote.git" || return 1
  printf '#!/bin/sh\necho run >> "%s/runs"\n[ ! -e "%s/fail" ] || { echo "gate FAILED" >&2; exit 7; }\nexit 0\n' \
    "$_lab" "$_lab" > "$_r/.git-guard/pre-push.local"
  chmod +x "$_r/.git-guard/pre-push.local"
  (
    cd "$_r" || exit 1
    git checkout -q -b main
    printf '.git-guard/\n' >> .git/info/exclude
    printf 'a\n' > a.txt
    git add . && git -c core.hooksPath=/dev/null commit -q -m "initial" || exit 1
    git remote add origin "$_lab/remote.git"
    git config core.hooksPath "$GG_ROOT/hooks"
  ) || return 1
  printf '%s' "$_r"
}

# t_ppc_runs REPO — how many times the gate ran.
t_ppc_runs() { if [ -f "$1.lab/runs" ]; then grep -c . "$1.lab/runs"; else echo 0; fi; }

# t_ppc_runs_is REPO N MSG — assert the gate has run exactly N times.
t_ppc_runs_is() {
  _n="$(t_ppc_runs "$1")"
  if [ "$_n" = "$2" ]; then t_ok "$3"; else t_fail "$3 (gate runs: expected $2, got $_n)"; fi
}

# t_ppc_push REPO LOG REFSPEC... — push with the hooks; returns git's status.
t_ppc_push() {
  _pr="$1"; _pl="$2"; shift 2
  ( cd "$_pr" && git push -q origin "$@" ) >"$_pl" 2>&1
}

t_case_prepush_cache() {
  t_begin "45 pre-push pass cache: opt-in, clean tree only, never caches a failure"
  r="$(t_ppc_repo)" || { t_fail "fixture could not be created"; return 1; }
  log="$r.lab/push.log"
  skip_re='downstream gate skipped: this clean tree passed it'
  receipt_re='^git-guard pre-push [^ :]+: [0-9]+ ref\(s\) checked$'

  # --- off by default ------------------------------------------------------
  t_ppc_push "$r" "$log" HEAD:refs/heads/off1; rc=$?
  t_expect_rc 0 "$rc" "default: first push passes"
  t_ppc_push "$r" "$log" HEAD:refs/heads/off2; rc=$?
  t_expect_rc 0 "$rc" "default: second push of the same tree passes"
  t_ppc_runs_is "$r" 2 "default: the gate ran on both pushes (cache is opt-in)"
  if grep -q "$skip_re" "$log"; then t_fail "default: no cached-pass line"; else t_ok "default: no cached-pass line"; fi

  # --- on: the retry is served from the cache --------------------------------
  git -C "$r" config gitGuard.prepushCache true
  t_ppc_push "$r" "$log" HEAD:refs/heads/on1; rc=$?
  t_expect_rc 0 "$rc" "on: first push passes"
  t_ppc_runs_is "$r" 3 "on: the first push ran the gate"
  t_ppc_push "$r" "$log" HEAD:refs/heads/on2; rc=$?
  t_expect_rc 0 "$rc" "on: the retry of the same tree passes"
  t_ppc_runs_is "$r" 3 "on: the retry did not run the gate"
  grep -q "$skip_re" "$log"; t_assert $? "on: the retry prints the cached-pass line"
  grep -Eq "$receipt_re" "$log"; t_assert $? "on: the retry still prints the receipt"
  git -C "$r.lab/remote.git" rev-parse -q --verify refs/heads/on2 >/dev/null; t_assert $? "on: the retried ref reached the remote"

  # --- override, salt and gate-file changes run the gate ---------------------
  ( cd "$r" && GIT_GUARD_PREPUSH_CACHE=0 git push -q origin HEAD:refs/heads/on3 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 4 "GIT_GUARD_PREPUSH_CACHE=0 runs the gate despite the config"
  ( cd "$r" && GIT_GUARD_PREPUSH_CACHE_SALT=toolchain-2 git push -q origin HEAD:refs/heads/salt1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 5 "a new salt runs the gate"

  # --- dirty worktree --------------------------------------------------------
  printf 'scratch\n' > "$r/untracked.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/dirty1; rc=$?
  t_expect_rc 0 "$rc" "dirty: push passes"
  t_ppc_runs_is "$r" 6 "dirty: an untracked file makes the gate run"
  rm -f "$r/untracked.txt"

  # --- a pushed ref whose tree is not HEAD's ---------------------------------
  ( cd "$r" && git branch -q other && git checkout -q other && printf 'b\n' > b.txt &&
    git add b.txt && git -c core.hooksPath=/dev/null commit -q -m other && git checkout -q main ) || t_fail "fixture: branch other"
  t_ppc_push "$r" "$log" other:refs/heads/other; rc=$?
  t_expect_rc 0 "$rc" "other tree: push passes"
  t_ppc_runs_is "$r" 7 "other tree: a ref whose tree differs from HEAD runs the gate"

  # --- a failing gate is never recorded --------------------------------------
  ( cd "$r" && printf 'c\n' > c.txt && git add c.txt && git -c core.hooksPath=/dev/null commit -q -m c ) || t_fail "fixture: commit c"
  : > "$r.lab/fail"
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "fail: a failing gate refuses the push (rc=$rc)"; else t_fail "fail: a failing gate refuses the push (rc=$rc)"; fi
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail2; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "fail: the retry is refused again (rc=$rc)"; else t_fail "fail: the retry is refused again (rc=$rc)"; fi
  t_ppc_runs_is "$r" 9 "fail: the retry ran the gate (a failure is never cached)"
  rm -f "$r.lab/fail"
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail3; rc=$?
  t_expect_rc 0 "$rc" "fail: once the gate passes the push passes"
  t_ppc_runs_is "$r" 10 "fail: the passing run executed the gate"

  # --- a changed gate file changes the key ------------------------------------
  t_ppc_push "$r" "$log" HEAD:refs/heads/gate1; rc=$?
  t_ppc_runs_is "$r" 10 "gate: positive control, the same gate is served from the cache"
  printf '# v2\n' >> "$r/.git-guard/pre-push.local"
  t_ppc_push "$r" "$log" HEAD:refs/heads/gate2; rc=$?
  t_expect_rc 0 "$rc" "gate: push with the changed gate passes"
  t_ppc_runs_is "$r" 11 "gate: a changed gate file runs the gate"

  gg_rmrepo "$r"; gg_rmrepo "$r.lab"
}
