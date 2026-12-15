#!/bin/sh
# Category 45 — the opt-in pre-push pass cache (hooks/common/prepush_cache.sh).
#
# Protects: identical retried pushes of an unchanged clean tree from re-running
#   a slow downstream gate (stm32n6570's unit suite took 10-18 min on a loaded
#   bench host on 2026-11-29), without ever skipping a gate when remote, target
#   ref, remote base tip, commit SHA, submodule state, provider readiness, or
#   hashing changes.
# Detects: a cache that is on by default, serves a failed gate, skips on a
#   dirty worktree or dirty ignored submodule, reuses across different remotes,
#   refs, remote tips or commits with the same tree, bypasses provider
#   executability or repo-resolution checks, or tolerates hash failures; or
#   reuses a pass across provider inputs outside the tree (a LEFTHOOK_CONFIG
#   override, LEFTHOOK_EXCLUDE, lefthook `extends`, `git -c` or
#   GIT_CONFIG_COUNT pairs), which let a failing default gate be skipped.
# Needs: Git and local bare remotes; the default gate is a counting
#   .git-guard/pre-push.local, ignored through .git/info/exclude so that editing
#   it changes neither the tree nor the status.
# Breadcrumb: hooks/pre-push (git_guard_provider_id, the cache block before the
#   provider dispatch) and hooks/common/prepush_cache.sh.
#
# Load-bearing assertions:
#   * Off by default: a second push runs the gate again.
#   * On: an identical retry after remote rejection skips the gate, prints the
#     cached-pass line and receipt, and lands the ref on the remote.
#   * A failing gate is never recorded: the retry runs it again and fails again.
#   * Separate negatives miss the cache (or block): changed target ref, changed
#     remote, changed previous remote tip, changed commit SHA with identical
#     tree, GIT_GUARD_PREPUSH_CACHE=0, changed salt, dirty worktree, dirty
#     submodule under submodule.<name>.ignore=all, hidden index flags in parent
#     or submodule, uninitialized <-> initialized submodule transitions,
#     mid-gate source edits restored afterward, clean-filtered provider edits,
#     clean-filtered tracked source edits (root repo, mid-gate post-validation,
#     and initialized submodules), ref with a different tree, changed gate file,
#     non-executable downstream provider, repo-resolution mismatch, and
#     hash-object failure.
#   * Outside inputs (t_ppc_outside_inputs): removing a passing LEFTHOOK_CONFIG
#     override runs the failing default gate; a LEFTHOOK_* variable or an
#     `extends` config is never cached; a pass under `git -c` or a
#     GIT_CONFIG_COUNT pair does not serve a push without it, while the
#     identical retry with the same setting still hits (positive controls for
#     both the default gate and lefthook).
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

# t_ppc_reject_remote REMOTE_GIT on|off — make bare remote reject after pre-push passes.
t_ppc_reject_remote() {
  _rg="$1"; _mode="$2"
  if [ "$_mode" = on ]; then
    git -C "$_rg" config core.hooksPath "$_rg/hooks"
    printf '#!/bin/sh\necho "remote rejected after pre-push" >&2\nexit 1\n' > "$_rg/hooks/pre-receive"
    chmod +x "$_rg/hooks/pre-receive"
  else
    rm -f "$_rg/hooks/pre-receive"
    git -C "$_rg" config --unset core.hooksPath 2>/dev/null || true
  fi
}

# t_ppc_push REPO LOG REFSPEC... — push to origin with the hooks; returns git's status.
t_ppc_push() {
  _pr="$1"; _pl="$2"; shift 2
  ( cd "$_pr" && git push -q origin "$@" ) >"$_pl" 2>&1
}

t_case_prepush_cache() {
  t_begin "45 pre-push pass cache: opt-in, exact push transaction, validated provider"
  r="$(t_ppc_repo)" || { t_fail "fixture could not be created"; return 1; }
  log="$r.lab/push.log"
  skip_re='downstream gate skipped: this clean tree passed it'
  receipt_re='^git-guard pre-push [^ :]+: [0-9]+ ref\(s\) checked$'

  # --- off by default ------------------------------------------------------
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/off1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "default: simulated remote rejection failed push"; else t_fail "default: simulated remote rejection failed push"; fi
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/off1; rc=$?
  t_expect_rc 0 "$rc" "default: identical retry passes"
  t_ppc_runs_is "$r" 2 "default: the gate ran on both pushes (cache is opt-in)"
  if grep -q "$skip_re" "$log"; then t_fail "default: no cached-pass line"; else t_ok "default: no cached-pass line"; fi

  # --- on: identical retry after remote refusal hits cache -----------------
  git -C "$r" config gitGuard.prepushCache true
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/on1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "on: first push ran pre-push then hit simulated remote refusal"; else t_fail "on: first push ran pre-push then hit simulated remote refusal"; fi
  t_ppc_runs_is "$r" 3 "on: the first push ran the gate"
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/on1; rc=$?
  t_expect_rc 0 "$rc" "on: identical retry passes"
  t_ppc_runs_is "$r" 3 "on: identical retry did not re-run the gate"
  grep -q "$skip_re" "$log"; t_assert $? "on: identical retry prints the cached-pass line"
  grep -Eq "$receipt_re" "$log"; t_assert $? "on: identical retry still prints the receipt"
  git -C "$r.lab/remote.git" rev-parse -q --verify refs/heads/on1 >/dev/null; t_assert $? "on: retried ref reached the remote"

  # --- negative: changed target ref misses ---------------------------------
  t_ppc_push "$r" "$log" HEAD:refs/heads/on2; rc=$?
  t_expect_rc 0 "$rc" "changed ref: push passes"
  t_ppc_runs_is "$r" 4 "changed ref: pushing same commit to a different target ref runs the gate"

  # --- negative: changed remote misses -------------------------------------
  git init -q --bare "$r.lab/mirror.git" || t_fail "fixture: mirror.git"
  git -C "$r" remote add mirror "$r.lab/mirror.git"
  ( cd "$r" && git push -q mirror HEAD:refs/heads/on1 ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "changed remote: push to mirror passes"
  t_ppc_runs_is "$r" 5 "changed remote: pushing same ref to a different remote runs the gate"

  # --- negative: changed previous remote tip (base) misses -----------------
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/base1; rc=$?
  t_ppc_runs_is "$r" 6 "changed base: initial push to base1 ran the gate"
  t_ppc_reject_remote "$r.lab/remote.git" off
  # Advance refs/heads/base1 on the remote so the next push has a non-zero remote tip.
  _init_sha="$(git -C "$r" rev-parse HEAD)"
  ( cd "$r" && printf 'base2\n' > base2.txt && git add base2.txt && git -c core.hooksPath=/dev/null commit -q -m "base2" ) || t_fail "fixture: base2"
  _base2_sha="$(git -C "$r" rev-parse HEAD)"
  git -C "$r.lab/remote.git" update-ref refs/heads/base1 "$_init_sha"
  # Push base2 over old tip (_init_sha) with refusal -> caches (_init_sha -> _base2_sha).
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/base1; rc=$?
  t_ppc_runs_is "$r" 7 "changed base: first attempt against old tip ran the gate"
  t_ppc_reject_remote "$r.lab/remote.git" off
  # Reset remote ref to absent (0000...): remote base tip changed, must miss!
  git -C "$r.lab/remote.git" update-ref -d refs/heads/base1
  t_ppc_push "$r" "$log" HEAD:refs/heads/base1; rc=$?
  t_expect_rc 0 "$rc" "changed base: push after remote tip change passes"
  t_ppc_runs_is "$r" 8 "changed base: different previous remote tip runs the gate"
  [ -n "$_base2_sha" ] || t_fail "fixture: base2 sha"

  # --- negative: changed commit SHA with identical tree misses -------------
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/sametree; rc=$?
  t_ppc_runs_is "$r" 9 "same tree: first commit push ran the gate"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && git -c core.hooksPath=/dev/null commit --amend -q -m "base2 amended same tree" ) || t_fail "fixture: amend"
  t_ppc_push "$r" "$log" HEAD:refs/heads/sametree; rc=$?
  t_expect_rc 0 "$rc" "same tree: amended commit push passes"
  t_ppc_runs_is "$r" 10 "same tree: changed commit SHA with identical tree runs the gate"

  # --- override, salt and dirty worktree -----------------------------------
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/ovr1; rc=$?
  t_ppc_runs_is "$r" 11 "override setup: cached ovr1"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_PREPUSH_CACHE=0 git push -q origin HEAD:refs/heads/ovr1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 12 "GIT_GUARD_PREPUSH_CACHE=0 runs the gate despite cached identical transaction"

  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/salt1; rc=$?
  t_ppc_runs_is "$r" 13 "salt setup: cached salt1"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_PREPUSH_CACHE_SALT=toolchain-2 git push -q origin HEAD:refs/heads/salt1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 14 "a new salt runs the gate"

  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/dirty1; rc=$?
  t_ppc_runs_is "$r" 15 "dirty setup: cached dirty1"
  t_ppc_reject_remote "$r.lab/remote.git" off
  printf 'scratch\n' > "$r/untracked.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/dirty1; rc=$?
  t_expect_rc 0 "$rc" "dirty: push passes"
  t_ppc_runs_is "$r" 16 "dirty: an untracked file makes the gate run"
  rm -f "$r/untracked.txt"

  # --- a pushed ref whose tree is not HEAD's --------------------------------
  ( cd "$r" && git branch -q other && git checkout -q other && printf 'b\n' > b.txt &&
    git add b.txt && git -c core.hooksPath=/dev/null commit -q -m other && git checkout -q main ) || t_fail "fixture: branch other"
  # Since #170 (tests/50-prepush-ref-binding.t.sh) pre-push refuses a changed
  # ref whose commit is not HEAD before any gate or cache lookup, because the
  # worktree gate would qualify the checkout instead. The hook therefore never
  # consults the cache for such a ref. The cache keeps its own guard as defence
  # in depth (gg_pc_key requires every published ref to carry HEAD's tree), so
  # that guard is checked directly, with a HEAD positive control.
  t_ppc_push "$r" "$log" other:refs/heads/other; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "other tree: ref binding refuses a commit that is not checked out (rc=$rc)"; else t_fail "other tree: ref binding refuses a commit that is not checked out (rc=$rc)"; fi
  grep -q 'publishes commits that are not checked out' "$log"; t_assert $? "other tree: the refusal names the ref binding"
  t_ppc_runs_is "$r" 16 "other tree: refused before the gate or the cache runs"
  _ppc_zero=0000000000000000000000000000000000000000
  printf 'refs/heads/other %s refs/heads/other %s\n' "$(git -C "$r" rev-parse other)" "$_ppc_zero" > "$r.lab/other.refs"
  printf 'refs/heads/main %s refs/heads/other %s\n' "$(git -C "$r" rev-parse HEAD)" "$_ppc_zero" > "$r.lab/head.refs"
  _ppc_key="$(cd "$r" && sh "$GG_ROOT/hooks/common/prepush_cache.sh" key "$r.lab/other.refs" pre-push.local origin "$r.lab/remote.git")"; rc=$?
  if [ "$rc" -ne 0 ] && [ -z "$_ppc_key" ]; then t_ok "other tree: the cache declines a key for a ref whose tree differs from HEAD"; else t_fail "other tree: the cache declines a key for a ref whose tree differs from HEAD (rc=$rc)"; fi
  _ppc_key="$(cd "$r" && sh "$GG_ROOT/hooks/common/prepush_cache.sh" key "$r.lab/head.refs" pre-push.local origin "$r.lab/remote.git")"; rc=$?
  if [ "$rc" -eq 0 ] && [ -n "$_ppc_key" ]; then t_ok "other tree: control: the same call keys HEAD's tree"; else t_fail "other tree: control: the same call keys HEAD's tree (rc=$rc)"; fi

  # --- a failing gate is never recorded -------------------------------------
  ( cd "$r" && printf 'c\n' > c.txt && git add c.txt && git -c core.hooksPath=/dev/null commit -q -m c ) || t_fail "fixture: commit c"
  : > "$r.lab/fail"
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "fail: a failing gate refuses the push (rc=$rc)"; else t_fail "fail: a failing gate refuses the push (rc=$rc)"; fi
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "fail: identical retry is refused again (rc=$rc)"; else t_fail "fail: identical retry is refused again (rc=$rc)"; fi
  t_ppc_runs_is "$r" 18 "fail: the retry ran the gate (a failure is never cached)"
  rm -f "$r.lab/fail"
  t_ppc_push "$r" "$log" HEAD:refs/heads/fail1; rc=$?
  t_expect_rc 0 "$rc" "fail: once the gate passes the push passes"
  t_ppc_runs_is "$r" 19 "fail: the passing run executed the gate"

  # --- a changed gate file changes the key ----------------------------------
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/gate1; rc=$?
  t_ppc_runs_is "$r" 20 "gate: initial run cached gate1"
  printf '# v2\n' >> "$r/.git-guard/pre-push.local"
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/gate1; rc=$?
  t_expect_rc 0 "$rc" "gate: push with the changed gate passes"
  t_ppc_runs_is "$r" 21 "gate: a changed gate file runs the gate"

  # --- provider readiness: external downstream chmod -x & repo resolution ---
  _ext="$r.lab/ext-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nexit 0\n' "$r.lab" > "$_ext"
  chmod +x "$_ext"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_ext" git push -q origin HEAD:refs/heads/ext1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 22 "ext provider: initial push ran external gate"
  t_ppc_reject_remote "$r.lab/remote.git" off
  if gg_is_windows; then
    t_skip "ext provider: chmod -x non-executable mode NOT_TESTED on Windows"
  else
    chmod -x "$_ext"
    ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_ext" git push -q origin HEAD:refs/heads/ext1 ) >"$log" 2>&1; rc=$?
    t_expect_rc 1 "$rc" "ext provider: chmod -x blocks push instead of hitting cache"
    grep -q 'git-guard BLOCK' "$log"; t_assert $? "ext provider: chmod -x refusal is LOUD"
    chmod +x "$_ext"
  fi
  # Repo-resolution check: pushing via --git-dir from outside the worktree must BLOCK even when cached.
  _outside="$r.lab/outside"
  mkdir -p "$_outside"
  ( cd "$_outside" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_ext" git --git-dir="$r/.git" push -q origin HEAD:refs/heads/ext1 ) >"$log" 2>&1; rc=$?
  t_expect_rc 1 "$rc" "repo resolution: out-of-worktree --git-dir push blocks instead of hitting cache"
  grep -q 'git-guard BLOCK' "$log"; t_assert $? "repo resolution: refusal is LOUD"

  # --- negative: unsuccessful hashing declines reuse ------------------------
  # Cache a push first, then invoke hooks/pre-push directly with a PATH wrapper
  # that makes git hash-object fail (calling git push directly lets git prepend
  # GIT_EXEC_PATH ahead of PATH on Git for Windows).
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/hashfail; rc=$?
  t_ppc_runs_is "$r" 23 "hash failure setup: cached hashfail"
  t_ppc_reject_remote "$r.lab/remote.git" off
  _real_git="$(command -v git)"
  _badgit="$r.lab/badgit"
  mkdir -p "$_badgit"
  printf '#!/bin/sh\nfor _a in "$@"; do [ "$_a" = "hash-object" ] && exit 1; done\nexec "%s" "$@"\n' "$_real_git" > "$_badgit/git"
  chmod +x "$_badgit/git"
  _hf_sha="$(git -C "$r" rev-parse HEAD)"
  _hf_refs="$r.lab/hashfail.refs"
  printf 'refs/heads/main %s refs/heads/hashfail 0000000000000000000000000000000000000000\n' "$_hf_sha" > "$_hf_refs"
  ( cd "$r" && PATH="$_badgit:$PATH" sh "$GG_ROOT/hooks/pre-push" origin "$r.lab/remote.git" < "$_hf_refs" ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "hash failure: hook still succeeds by falling back to running the gate"
  t_ppc_runs_is "$r" 24 "hash failure: failed provider hashing declines cache reuse and runs the gate"

  # --- negative: hidden tracked edits (assume-unchanged / skip-worktree) ----
  # Neither direction may reuse a pass: a cached clean pass must not be reused
  # under hidden edits, and a pass under substituted worktree content must not
  # be recorded for HEAD and later reused once HEAD is restored.
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && git update-index --assume-unchanged a.txt ) || t_fail "fixture: assume-unchanged write"
  printf 'substituted-before-record\n' > "$r/a.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden0; rc=$?
  t_ppc_runs_is "$r" 25 "assume-unchanged record: gate ran against substituted source"
  ( cd "$r" && git update-index --no-assume-unchanged a.txt && git checkout -q -- a.txt ) || t_fail "fixture: restore assume-unchanged write"
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden0; rc=$?
  t_expect_rc 0 "$rc" "assume-unchanged record: clean retry after restoring HEAD passes"
  t_ppc_runs_is "$r" 26 "assume-unchanged record: pass under substituted source was never cached for HEAD"

  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden1; rc=$?
  t_ppc_runs_is "$r" 27 "hidden flags setup: clean push cached hidden1"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && git update-index --assume-unchanged a.txt ) || t_fail "fixture: assume-unchanged"
  printf 'substituted-assume\n' > "$r/a.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden1; rc=$?
  t_expect_rc 0 "$rc" "assume-unchanged: push passes by running gate"
  t_ppc_runs_is "$r" 28 "assume-unchanged: hidden tracked edit misses cache and runs the gate"
  ( cd "$r" && git update-index --no-assume-unchanged a.txt && git checkout -q -- a.txt ) || t_fail "fixture: restore assume-unchanged"

  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden2; rc=$?
  t_ppc_runs_is "$r" 29 "skip-worktree setup: clean push cached hidden2"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && git update-index --skip-worktree a.txt ) || t_fail "fixture: skip-worktree"
  printf 'substituted-skip\n' > "$r/a.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/hidden2; rc=$?
  t_expect_rc 0 "$rc" "skip-worktree: push passes by running gate"
  t_ppc_runs_is "$r" 30 "skip-worktree: hidden tracked edit misses cache and runs the gate"
  ( cd "$r" && git update-index --no-skip-worktree a.txt && git checkout -q -- a.txt ) || t_fail "fixture: restore skip-worktree"

  # --- negative: dirty submodule & hidden submodule index flags -------------
  _subsrc="$(gg_mktemp_repo)" || { t_fail "fixture: subsrc"; gg_rmrepo "$r"; gg_rmrepo "$r.lab"; return 1; }
  (
    cd "$_subsrc" || exit 1
    git checkout -q -b main
    printf 'sub1\n' > sub.txt
    git add sub.txt && git -c core.hooksPath=/dev/null commit -q -m "sub init"
  ) || t_fail "fixture: subsrc"
  (
    cd "$r" || exit 1
    git -c protocol.file.allow=always -c core.hooksPath=/dev/null submodule -q add "$_subsrc" sub || exit 1
    git config submodule.sub.ignore all
    git add .gitmodules sub && git -c core.hooksPath=/dev/null commit -q -m "add sub"
  ) || t_fail "fixture: add submodule"
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/sub1; rc=$?
  t_ppc_runs_is "$r" 31 "submodule setup: clean submodule push ran and cached"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r/sub" && git update-index --assume-unchanged sub.txt ) || t_fail "fixture: sub assume-unchanged"
  printf 'sub-hidden-assume\n' >> "$r/sub/sub.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/sub1; rc=$?
  t_expect_rc 0 "$rc" "submodule assume-unchanged: push passes by running gate"
  t_ppc_runs_is "$r" 32 "submodule assume-unchanged: hidden submodule edit misses cache and runs the gate"
  ( cd "$r/sub" && git update-index --no-assume-unchanged sub.txt && git checkout -q -- sub.txt ) || t_fail "fixture: restore sub assume-unchanged"
  git -C "$r.lab/remote.git" update-ref -d refs/heads/sub1
  ( cd "$r/sub" && git update-index --skip-worktree sub.txt ) || t_fail "fixture: sub skip-worktree"
  printf 'sub-hidden-skip\n' >> "$r/sub/sub.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/sub1; rc=$?
  t_expect_rc 0 "$rc" "submodule skip-worktree: push passes by running gate"
  t_ppc_runs_is "$r" 33 "submodule skip-worktree: hidden submodule edit misses cache and runs the gate"
  ( cd "$r/sub" && git update-index --no-skip-worktree sub.txt && git checkout -q -- sub.txt ) || t_fail "fixture: restore sub skip-worktree"
  git -C "$r.lab/remote.git" update-ref -d refs/heads/sub1
  printf 'dirty-sub\n' >> "$r/sub/sub.txt"
  t_ppc_push "$r" "$log" HEAD:refs/heads/sub1; rc=$?
  t_expect_rc 0 "$rc" "submodule dirty: push passes by running gate"
  t_ppc_runs_is "$r" 34 "submodule dirty: dirty submodule with ignore=all misses cache and runs the gate"
  ( cd "$r/sub" && git checkout -q -- sub.txt ) || t_fail "fixture: restore dirty sub"

  # --- negative: uninitialized <-> initialized submodule transitions --------
  # A pass recorded while a submodule is uninitialized must not be reused after
  # `git submodule update --init` populates files that fail the gate (nor vice
  # versa after `git submodule deinit`).
  _subgate="$r.lab/sub-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif [ -f sub/sub.txt ]; then\n  echo "submodule check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" > "$_subgate"
  chmod +x "$_subgate"
  ( cd "$r" && git submodule -q deinit -f sub ) || t_fail "fixture: deinit sub"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_subgate" git push -q origin HEAD:refs/heads/subinit1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 35 "submodule init: pass recorded while submodule is uninitialized"
  ( cd "$r" && git -c protocol.file.allow=always submodule -q update --init --recursive ) || t_fail "fixture: init sub"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_subgate" git push -q origin HEAD:refs/heads/subinit1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "submodule init: push after submodule init fails gate instead of hitting cache (rc=$rc)"; else t_fail "submodule init: push after submodule init fails gate instead of hitting cache (rc=$rc)"; fi
  t_ppc_runs_is "$r" 36 "submodule init: initializing submodule invalidates cache and runs the gate"
  if grep -q "$skip_re" "$log"; then t_fail "submodule init: no cached-pass line after init"; else t_ok "submodule init: no cached-pass line after init"; fi

  # Reverse direction: initialized pass must not be reused after deinit.
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/subinit2; rc=$?
  t_ppc_runs_is "$r" 37 "submodule deinit: pass recorded while submodule is initialized"
  ( cd "$r" && git submodule -q deinit -f sub ) || t_fail "fixture: deinit sub reverse"
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/subinit2; rc=$?
  t_expect_rc 0 "$rc" "submodule deinit: push after deinit passes by running gate"
  t_ppc_runs_is "$r" 38 "submodule deinit: deinitializing submodule invalidates cache and runs the gate"
  if grep -q "$skip_re" "$log"; then t_fail "submodule deinit: no cached-pass line after deinit"; else t_ok "submodule deinit: no cached-pass line after deinit"; fi
  ( cd "$r" && git -c protocol.file.allow=always submodule -q update --init --recursive ) || t_fail "fixture: re-init sub"

  # --- negative: mid-gate source edit restored afterward --------------------
  # If a tracked file is edited during gate execution so the gate passes,
  # post-gate revalidation must decline to record the pre-gate key; restoring
  # HEAD afterward must therefore miss the cache and fail the gate.
  ( cd "$r" && printf 'fail-source\n' > midgate.txt && git add midgate.txt && git -c core.hooksPath=/dev/null commit -q -m "add midgate fixture" ) || t_fail "fixture: midgate commit"
  _mggate="$r.lab/midgate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif [ -e "%s/midgate-edit" ]; then\n  rm -f "%s/midgate-edit"\n  printf "pass-source\\n" > midgate.txt\nfi\nif [ "$(cat midgate.txt)" != "pass-source" ]; then\n  echo "midgate check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" "$r.lab" "$r.lab" > "$_mggate"
  chmod +x "$_mggate"
  : > "$r.lab/midgate-edit"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && QA_DEBUG=1 GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_mggate" git push -q origin HEAD:refs/heads/midgate1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 39 "mid-gate edit: gate ran and edited worktree during execution"
  grep -q 'pass not cached' "$log"; t_assert $? "mid-gate edit: QA_DEBUG=1 explains post-gate revalidation skipped recording"
  ( cd "$r" && git checkout -q -- midgate.txt ) || t_fail "fixture: restore midgate.txt"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_mggate" git push -q origin HEAD:refs/heads/midgate1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "mid-gate edit: retry after restoring HEAD fails gate instead of reusing pass (rc=$rc)"; else t_fail "mid-gate edit: retry after restoring HEAD fails gate instead of reusing pass (rc=$rc)"; fi
  t_ppc_runs_is "$r" 40 "mid-gate edit: post-gate revalidation prevented caching modified-source pass"
  if grep -q "$skip_re" "$log"; then t_fail "mid-gate edit: no cached-pass line after restore"; else t_ok "mid-gate edit: no cached-pass line after restore"; fi

  # --- negative: configured Git clean filter on provider file ---------------
  # A clean filter collapsing provider content to a constant must not make a
  # modified, failing provider reuse a previous pass (--no-filters hashes raw
  # bytes on disk).
  printf '*.local filter=constgate\n' > "$r/.git/info/attributes"
  git -C "$r" config filter.constgate.clean 'printf constant-gate'
  printf '#!/bin/sh\necho run >> "%s/runs"\nexit 0\n' "$r.lab" > "$r/.git-guard/pre-push.local"
  chmod +x "$r/.git-guard/pre-push.local"
  t_ppc_reject_remote "$r.lab/remote.git" on
  t_ppc_push "$r" "$log" HEAD:refs/heads/filter1; rc=$?
  t_ppc_runs_is "$r" 41 "clean filter: initial passing provider cached filter1"
  printf '#!/bin/sh\necho run >> "%s/runs"\necho "filtered provider FAILED" >&2\nexit 7\n' "$r.lab" > "$r/.git-guard/pre-push.local"
  chmod +x "$r/.git-guard/pre-push.local"
  t_ppc_reject_remote "$r.lab/remote.git" off
  t_ppc_push "$r" "$log" HEAD:refs/heads/filter1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "clean filter: modified failing provider blocks push instead of hitting cache (rc=$rc)"; else t_fail "clean filter: modified failing provider blocks push instead of hitting cache (rc=$rc)"; fi
  t_ppc_runs_is "$r" 42 "clean filter: --no-filters detects raw provider byte change and runs the gate"
  if grep -q "$skip_re" "$log"; then t_fail "clean filter: no cached-pass line for modified provider"; else t_ok "clean filter: no cached-pass line for modified provider"; fi

  # --- negative: clean alternate GIT_INDEX_FILE cannot hide dirty default index ---
  # hooks/pre-push scrubs GIT_INDEX_FILE before running providers, so a provider
  # inspects the repository's default index. Staging into the default index while
  # passing a clean alternate GIT_INDEX_FILE must miss the cache (and refuse to
  # record a pass) instead of bypassing a provider that rejects the push.
  _idxgate="$r.lab/idx-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif ! git diff --cached --quiet; then\n  echo "default index check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" > "$_idxgate"
  chmod +x "$_idxgate"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_idxgate" git push -q origin HEAD:refs/heads/altidx1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 43 "alternate GIT_INDEX_FILE: initial clean push cached altidx1"
  _clean_idx="$r.lab/clean.index"
  cp "$r/.git/index" "$_clean_idx" || t_fail "fixture: copy clean index"
  # Modify ONLY the default index while keeping worktree files identical to HEAD.
  ( cd "$r" && printf 'staged-only\n' > a.txt && git add a.txt && git show HEAD:a.txt > a.txt ) || t_fail "fixture: dirty default index"
  _alt_st="$(cd "$r" && GIT_INDEX_FILE="$_clean_idx" git status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
  if [ -z "$_alt_st" ]; then t_ok "alternate GIT_INDEX_FILE: caller index appears clean while default index is dirty"; else t_fail "alternate GIT_INDEX_FILE: expected clean caller index, got: $_alt_st"; fi
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_INDEX_FILE="$_clean_idx" GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_idxgate" git push -q origin HEAD:refs/heads/altidx1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "alternate GIT_INDEX_FILE: dirty default index rejects push instead of hitting cache (rc=$rc)"; else t_fail "alternate GIT_INDEX_FILE: dirty default index rejects push instead of hitting cache (rc=$rc)"; fi
  t_ppc_runs_is "$r" 44 "alternate GIT_INDEX_FILE: provider-context check missed cache and ran the gate"
  if grep -q "$skip_re" "$log"; then t_fail "alternate GIT_INDEX_FILE: no cached-pass line"; else t_ok "alternate GIT_INDEX_FILE: no cached-pass line"; fi

  # Record-side protection: a pass run while default index is dirty under a clean
  # alternate GIT_INDEX_FILE must never be recorded for clean HEAD.
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_INDEX_FILE="$_clean_idx" GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_ext" git push -q origin HEAD:refs/heads/altidx2 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 45 "alternate GIT_INDEX_FILE record: gate ran under dirty default index"
  ( cd "$r" && git reset -q HEAD -- a.txt ) || t_fail "fixture: reset default index"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_ext" git push -q origin HEAD:refs/heads/altidx2 ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "alternate GIT_INDEX_FILE record: clean retry after resetting default index passes"
  t_ppc_runs_is "$r" 46 "alternate GIT_INDEX_FILE record: dirty-default-index run was never cached for HEAD"
  if grep -q "$skip_re" "$log"; then t_fail "alternate GIT_INDEX_FILE record: no cached-pass line after reset"; else t_ok "alternate GIT_INDEX_FILE record: no cached-pass line after reset"; fi

  # --- negative: clean-filtered tracked source edits (root, mid-gate, sub) --
  # A Git clean filter that maps modified tracked source back to HEAD keeps
  # `git status` clean. Raw tracked worktree hashing (--no-filters) must detect
  # raw on-disk edits on both cache lookup and post-gate revalidation, in both
  # the root repo and initialized submodules.
  ( cd "$r" && printf 'pass-source\n' > filtered-src.txt && git add filtered-src.txt && git -c core.hooksPath=/dev/null commit -q -m "add filtered-src fixture" ) || t_fail "fixture: filtered-src commit"
  printf 'filtered-src.txt filter=hidesrc\n' >> "$r/.git/info/attributes"
  git -C "$r" config filter.hidesrc.clean 'cat >/dev/null; printf "pass-source\n"'
  _fsrcgate="$r.lab/fsrc-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif [ "$(cat filtered-src.txt)" != "pass-source" ]; then\n  echo "filtered source check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" > "$_fsrcgate"
  chmod +x "$_fsrcgate"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fsrcgate" git push -q origin HEAD:refs/heads/fsrc1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 47 "filtered source: initial clean push cached fsrc1"
  printf 'fail-source\n' > "$r/filtered-src.txt"
  _fsrc_st="$(git -C "$r" status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
  if [ -z "$_fsrc_st" ]; then t_ok "filtered source: clean filter hides tracked edit from git status"; else t_fail "filtered source: expected clean status under filter, got: $_fsrc_st"; fi
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fsrcgate" git push -q origin HEAD:refs/heads/fsrc1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "filtered source: modified tracked file fails gate instead of reusing stale pass (rc=$rc)"; else t_fail "filtered source: modified tracked file fails gate instead of reusing stale pass (rc=$rc)"; fi
  t_ppc_runs_is "$r" 48 "filtered source: raw content hash missed cache and ran the gate"
  if grep -q "$skip_re" "$log"; then t_fail "filtered source: no cached-pass line for modified source"; else t_ok "filtered source: no cached-pass line for modified source"; fi
  printf 'pass-source\n' > "$r/filtered-src.txt"
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fsrcgate" git push -q origin HEAD:refs/heads/fsrc1 ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "filtered source: restoring original passing bytes hits cache and passes"
  t_ppc_runs_is "$r" 48 "filtered source: unchanged raw bytes still reuse cached pass"
  grep -q "$skip_re" "$log"; t_assert $? "filtered source: restored bytes print cached-pass line"

  # Post-gate revalidation under clean filter: a gate that mutates a filtered
  # tracked file so it passes (while git status stays clean) must NOT record a
  # pass for HEAD.
  ( cd "$r" && printf 'fail-source\n' > filtered-mid.txt && git add filtered-mid.txt && git -c core.hooksPath=/dev/null commit -q -m "add filtered-mid fixture" ) || t_fail "fixture: filtered-mid commit"
  printf 'filtered-mid.txt filter=hidemid\n' >> "$r/.git/info/attributes"
  git -C "$r" config filter.hidemid.clean 'cat >/dev/null; printf "fail-source\n"'
  _fmidgate="$r.lab/fmid-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif [ -e "%s/fmid-edit" ]; then\n  rm -f "%s/fmid-edit"\n  printf "pass-source\\n" > filtered-mid.txt\nfi\nif [ "$(cat filtered-mid.txt)" != "pass-source" ]; then\n  echo "filtered midgate check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" "$r.lab" "$r.lab" > "$_fmidgate"
  chmod +x "$_fmidgate"
  : > "$r.lab/fmid-edit"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && QA_DEBUG=1 GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fmidgate" git push -q origin HEAD:refs/heads/fmid1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 49 "filtered mid-gate: gate ran and mutated filtered tracked file"
  grep -q 'pass not cached' "$log"; t_assert $? "filtered mid-gate: QA_DEBUG=1 confirms post-gate revalidation skipped recording"
  _fmid_st="$(git -C "$r" status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
  if [ -z "$_fmid_st" ]; then t_ok "filtered mid-gate: clean filter hid mid-gate edit from git status"; else t_fail "filtered mid-gate: expected clean status under filter, got: $_fmid_st"; fi
  printf 'fail-source\n' > "$r/filtered-mid.txt"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fmidgate" git push -q origin HEAD:refs/heads/fmid1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "filtered mid-gate: retry after restoring HEAD fails gate instead of reusing pass (rc=$rc)"; else t_fail "filtered mid-gate: retry after restoring HEAD fails gate instead of reusing pass (rc=$rc)"; fi
  t_ppc_runs_is "$r" 50 "filtered mid-gate: post-gate revalidation prevented caching modified filtered pass"
  if grep -q "$skip_re" "$log"; then t_fail "filtered mid-gate: no cached-pass line after restore"; else t_ok "filtered mid-gate: no cached-pass line after restore"; fi

  # Submodule clean filter: editing a tracked file inside an initialized
  # submodule while the submodule's clean filter keeps both submodule and root
  # git status clean must still miss the cache and run the gate.
  (
    cd "$r/sub" || exit 1
    _sub_attr="$(git rev-parse --git-path info/attributes)" || exit 1
    mkdir -p "$(dirname "$_sub_attr")" || exit 1
    printf 'sub.txt filter=subhide\n' >> "$_sub_attr"
    git config filter.subhide.clean 'cat >/dev/null; printf "sub1\n"'
  ) || t_fail "fixture: submodule clean filter"
  _fsubgate="$r.lab/fsub-gate.sh"
  printf '#!/bin/sh\necho run >> "%s/runs"\nif [ "$(cat sub/sub.txt)" != "sub1" ]; then\n  echo "filtered submodule check FAILED" >&2\n  exit 7\nfi\nexit 0\n' \
    "$r.lab" > "$_fsubgate"
  chmod +x "$_fsubgate"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fsubgate" git push -q origin HEAD:refs/heads/fsub1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 51 "filtered submodule: initial clean push cached fsub1"
  printf 'sub2\n' > "$r/sub/sub.txt"
  _fsub_root_st="$(git -C "$r" status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
  _fsub_sub_st="$(git -C "$r/sub" status --porcelain=v1 --untracked-files=all --ignore-submodules=none)"
  if [ -z "$_fsub_root_st" ] && [ -z "$_fsub_sub_st" ]; then
    t_ok "filtered submodule: clean filter hides submodule edit from both root and submodule status"
  else
    t_fail "filtered submodule: expected clean status under filter (root='$_fsub_root_st', sub='$_fsub_sub_st')"
  fi
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$_fsubgate" git push -q origin HEAD:refs/heads/fsub1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "filtered submodule: modified submodule file fails gate instead of reusing stale pass (rc=$rc)"; else t_fail "filtered submodule: modified submodule file fails gate instead of reusing stale pass (rc=$rc)"; fi
  t_ppc_runs_is "$r" 52 "filtered submodule: submodule raw content hash missed cache and ran the gate"
  if grep -q "$skip_re" "$log"; then t_fail "filtered submodule: no cached-pass line for modified submodule"; else t_ok "filtered submodule: no cached-pass line for modified submodule"; fi
  printf 'sub1\n' > "$r/sub/sub.txt"

  # Provider precedence mismatch: after caching a lefthook pass, creating an
  # ignored executable directory at .git-guard/pre-push.local must NOT fall
  # through to the cached lefthook identity — dispatch selects pre-push.local
  # because it is executable and fails loudly, so the cache must miss and let
  # dispatch fail.
  _lhbin="$r.lab/lhbin"
  mkdir -p "$_lhbin"
  printf '#!/bin/sh\nif [ "$1" = "version" ]; then echo "1.99.0"; exit 0; fi\necho run >> "%s/runs"\nexit 0\n' \
    "$r.lab" > "$_lhbin/lefthook"
  chmod +x "$_lhbin/lefthook"
  ( cd "$r" && printf 'pre-push:\n  commands:\n    noop:\n      run: "true"\n' > lefthook.yml && git add lefthook.yml && git -c core.hooksPath=/dev/null commit -q -m "add lefthook.yml fixture" ) || t_fail "fixture: lefthook.yml commit"
  rm -rf "$r/.git-guard/pre-push.local"
  printf '.git-guard/\n' >> "$r/.git/info/exclude"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && PATH="$_lhbin:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lhdir1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 53 "provider precedence: initial lefthook push cached lhdir1"
  mkdir -p "$r/.git-guard/pre-push.local"
  chmod +x "$r/.git-guard/pre-push.local"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && PATH="$_lhbin:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lhdir1 ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "provider precedence: executable directory at pre-push.local fails instead of hitting lefthook cache (rc=$rc)"; else t_fail "provider precedence: executable directory at pre-push.local fails instead of hitting lefthook cache (rc=$rc)"; fi
  if grep -q "$skip_re" "$log"; then t_fail "provider precedence: no cached-pass line when pre-push.local dir shadows lefthook"; else t_ok "provider precedence: no cached-pass line when pre-push.local dir shadows lefthook"; fi
  t_ppc_runs_is "$r" 53 "provider precedence: lefthook did not run while shadowed by pre-push.local dir"
  rmdir "$r/.git-guard/pre-push.local" "$r/.git-guard" 2>/dev/null || true
  ( cd "$r" && PATH="$_lhbin:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lhdir1 ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "provider precedence: removing shadowing dir restores cached lefthook pass"
  grep -q "$skip_re" "$log"; t_assert $? "provider precedence: restored lefthook prints cached-pass line"

  # Local lefthook override path sensitivity: renaming an ignored override from
  # lefthook-local.yml to lefthook-local.toml with identical content changes how
  # lefthook parses it, so provider identity must include the override path and
  # miss the cache.
  printf 'lefthook-local.*\n' >> "$r/.git/info/exclude"
  printf 'pre-push:\n  commands:\n    noop:\n      run: "true"\n' > "$r/lefthook-local.yml"
  t_ppc_reject_remote "$r.lab/remote.git" on
  ( cd "$r" && PATH="$_lhbin:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lhov1 ) >"$log" 2>&1
  t_ppc_runs_is "$r" 54 "lefthook override path: initial lefthook-local.yml push cached lhov1"
  mv "$r/lefthook-local.yml" "$r/lefthook-local.toml"
  t_ppc_reject_remote "$r.lab/remote.git" off
  ( cd "$r" && PATH="$_lhbin:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lhov1 ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "lefthook override path: push after renaming .yml to .toml succeeds via fresh run"
  t_ppc_runs_is "$r" 55 "lefthook override path: renaming .yml to .toml with same bytes misses cache"
  if grep -q "$skip_re" "$log"; then t_fail "lefthook override path: no cached-pass line after rename"; else t_ok "lefthook override path: no cached-pass line after rename"; fi
  rm -f "$r/lefthook-local.toml"

  t_ppc_outside_inputs
  gg_rmrepo "$_subsrc"; gg_rmrepo "$r"; gg_rmrepo "$r.lab"
}

# t_ppc_outside_inputs — provider inputs that are not files in the tree.
# Why: the codex review of da3c54a8 (P1) found that with real lefthook 2.2.2 a
# pass recorded under a passing LEFTHOOK_CONFIG override was reused after the
# override was removed, so the failing default gate never ran. LEFTHOOK_*
# variables and `extends`/`remotes` configs therefore decline the cache, and
# command-scope Git config (`git -c`, GIT_CONFIG_COUNT pairs) is bound into the
# provider identity. Each negative below hits the cache without the fix. The
# positive controls prove the cache is on and hits in this fixture, so every
# miss is the fix and not a dead cache.
t_ppc_outside_inputs() {
  r2="$(t_ppc_repo)" || { t_fail "outside inputs: fixture could not be created"; return 1; }
  log2="$r2.lab/push.log"
  git -C "$r2" config gitGuard.prepushCache true

  # Positive control: an identical retry with no outside input hits.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  t_ppc_push "$r2" "$log2" HEAD:refs/heads/oi1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  t_ppc_push "$r2" "$log2" HEAD:refs/heads/oi1; rc=$?
  t_expect_rc 0 "$rc" "outside inputs: positive control retry passes"
  grep -q "$skip_re" "$log2"; t_assert $? "outside inputs: positive control retry hits the cache"
  t_ppc_runs_is "$r2" 1 "outside inputs: positive control ran the gate once"

  # A pass under `git -c` must not serve the same push without it.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && git -c gg.test.probe=1 push -q origin HEAD:refs/heads/oi2 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  t_ppc_push "$r2" "$log2" HEAD:refs/heads/oi2; rc=$?
  t_expect_rc 0 "$rc" "git -c: retry without the setting passes"
  t_ppc_runs_is "$r2" 3 "git -c: a pass under git -c does not serve a push without it"
  if grep -q "$skip_re" "$log2"; then t_fail "git -c: no cached-pass line once the setting is gone"; else t_ok "git -c: no cached-pass line once the setting is gone"; fi

  # The setting is bound, not declined: the identical retry with it hits.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && git -c gg.test.probe=1 push -q origin HEAD:refs/heads/oi3 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && git -c gg.test.probe=1 push -q origin HEAD:refs/heads/oi3 ) >"$log2" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "git -c: identical retry with the setting passes"
  grep -q "$skip_re" "$log2"; t_assert $? "git -c: identical retry with the same setting hits the cache"
  t_ppc_runs_is "$r2" 4 "git -c: identical retry with the same setting skipped the gate"

  # GIT_CONFIG_COUNT pairs are command scope too.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=gg.test.probe GIT_CONFIG_VALUE_0=2 git push -q origin HEAD:refs/heads/oi4 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  t_ppc_push "$r2" "$log2" HEAD:refs/heads/oi4; rc=$?
  t_expect_rc 0 "$rc" "GIT_CONFIG_COUNT: retry without the pair passes"
  t_ppc_runs_is "$r2" 6 "GIT_CONFIG_COUNT: a pass under a config pair does not serve a push without it"

  # Lefthook provider: a fake that honors LEFTHOOK_CONFIG and fails any config
  # carrying the FAILGATE marker, as real lefthook would fail its command.
  _lh2="$r2.lab/lhbin"
  mkdir -p "$_lh2"
  printf '#!/bin/sh\nif [ "$1" = "version" ]; then echo "1.99.0"; exit 0; fi\necho run >> "%s/runs"\nif grep -q FAILGATE "${LEFTHOOK_CONFIG:-lefthook.yml}"; then echo "lefthook gate FAILED" >&2; exit 9; fi\nexit 0\n' \
    "$r2.lab" > "$_lh2/lefthook"
  chmod +x "$_lh2/lefthook"
  rm -f "$r2/.git-guard/pre-push.local"
  ( cd "$r2" && printf 'pre-push:\n  commands:\n    gate:\n      run: "false" # FAILGATE\n' > lefthook.yml &&
    git add lefthook.yml && git -c core.hooksPath=/dev/null commit -q -m "failing default lefthook gate" ) || t_fail "outside inputs: failing lefthook.yml commit"
  printf 'pre-push:\n  commands:\n    gate:\n      run: "true"\n' > "$r2.lab/override.yml"

  # The reported bypass: pass under the override, then remove it.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" LEFTHOOK_CONFIG="$r2.lab/override.yml" git push -q origin HEAD:refs/heads/lh1 ) >"$log2" 2>&1
  t_ppc_runs_is "$r2" 7 "LEFTHOOK_CONFIG: the override gate ran and passed"
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh1 ) >"$log2" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "LEFTHOOK_CONFIG: removing a passing override runs the failing default gate (rc=$rc)"; else t_fail "LEFTHOOK_CONFIG: removing a passing override runs the failing default gate (rc=$rc)"; fi
  if grep -q "$skip_re" "$log2"; then t_fail "LEFTHOOK_CONFIG: no cached-pass line once the override is gone"; else t_ok "LEFTHOOK_CONFIG: no cached-pass line once the override is gone"; fi
  t_ppc_runs_is "$r2" 8 "LEFTHOOK_CONFIG: the default gate ran"

  # A passing default config for the remaining lefthook cases.
  ( cd "$r2" && printf 'pre-push:\n  commands:\n    gate:\n      run: "true"\n' > lefthook.yml &&
    git add lefthook.yml && git -c core.hooksPath=/dev/null commit -q -m "passing default lefthook gate" ) || t_fail "outside inputs: passing lefthook.yml commit"

  # Lefthook positive control: with no LEFTHOOK_* variable the retry hits.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh2 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh2 ) >"$log2" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "lefthook positive control: retry passes"
  grep -q "$skip_re" "$log2"; t_assert $? "lefthook positive control: retry hits the cache"
  t_ppc_runs_is "$r2" 9 "lefthook positive control: the gate ran once"

  # LEFTHOOK_EXCLUDE drops commands: a pass under it must not serve without it.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" LEFTHOOK_EXCLUDE=gate git push -q origin HEAD:refs/heads/lh3 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh3 ) >"$log2" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "LEFTHOOK_EXCLUDE: retry without it passes"
  t_ppc_runs_is "$r2" 11 "LEFTHOOK_EXCLUDE: a pass under it does not serve a push without it"

  # Declined, not bound: even the identical retry under the override runs.
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" LEFTHOOK_CONFIG="$r2.lab/override.yml" git push -q origin HEAD:refs/heads/lh4 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" LEFTHOOK_CONFIG="$r2.lab/override.yml" git push -q origin HEAD:refs/heads/lh4 ) >"$log2" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "LEFTHOOK_CONFIG: identical retry under the override passes"
  t_ppc_runs_is "$r2" 13 "LEFTHOOK_CONFIG: a push under a LEFTHOOK_* variable is never cached"

  # `extends` loads a file outside the tree whose edits the key cannot see.
  printf 'pre-push:\n  commands:\n    extra:\n      run: "true"\n' > "$r2.lab/ext.yml"
  ( cd "$r2" && printf 'extends:\n  - %s\npre-push:\n  commands:\n    gate:\n      run: "true"\n' "$r2.lab/ext.yml" > lefthook.yml &&
    git add lefthook.yml && git -c core.hooksPath=/dev/null commit -q -m "lefthook extends" ) || t_fail "outside inputs: extends lefthook.yml commit"
  t_ppc_reject_remote "$r2.lab/remote.git" on
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh5 ) >"$log2" 2>&1
  t_ppc_reject_remote "$r2.lab/remote.git" off
  ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin HEAD:refs/heads/lh5 ) >"$log2" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "extends: retry passes"
  t_ppc_runs_is "$r2" 15 "extends: a config with extends is never cached"
  if grep -q "$skip_re" "$log2"; then t_fail "extends: no cached-pass line"; else t_ok "extends: no cached-pass line"; fi

  # Lefthook accepts single-quoted YAML keys. The review of a013305c reused a
  # stale pass under 'extends': because the detector matched only bare and
  # double-quoted keys. Each case below hits the cache without the fix.
  for _oi_key in extends remotes; do
    ( cd "$r2" && printf "'%s':\n  - %s\npre-push:\n  commands:\n    gate:\n      run: \"true\"\n" "$_oi_key" "$r2.lab/ext.yml" > lefthook.yml &&
      git add lefthook.yml && git -c core.hooksPath=/dev/null commit -q -m "lefthook quoted $_oi_key" ) || t_fail "outside inputs: quoted $_oi_key lefthook.yml commit"
    _oi_before="$(t_ppc_runs "$r2")"
    t_ppc_reject_remote "$r2.lab/remote.git" on
    ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin "HEAD:refs/heads/lhq-$_oi_key" ) >"$log2" 2>&1
    t_ppc_reject_remote "$r2.lab/remote.git" off
    ( cd "$r2" && PATH="$_lh2:$PATH" GIT_GUARD_DOWNSTREAM_PRE_PUSH="" git push -q origin "HEAD:refs/heads/lhq-$_oi_key" ) >"$log2" 2>&1; rc=$?
    t_expect_rc 0 "$rc" "'$_oi_key': retry passes"
    t_ppc_runs_is "$r2" "$((_oi_before + 2))" "'$_oi_key': a config with a single-quoted $_oi_key key is never cached"
    if grep -q "$skip_re" "$log2"; then t_fail "'$_oi_key': no cached-pass line"; else t_ok "'$_oi_key': no cached-pass line"; fi
  done

  gg_rmrepo "$r2"; gg_rmrepo "$r2.lab"
}
