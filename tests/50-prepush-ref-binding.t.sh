#!/bin/sh
# Category 50 — pre-push gates must qualify the commits being pushed, not
# whatever happens to be checked out.
#
# Why: a repo's `.git-guard/pre-push.local` and `lefthook run pre-push` run in
# the working tree. A push of a ref other than HEAD therefore ran the repo's
# gates against the checkout. On 2026-12-12 a
# sentinel-spark push of a branch that was not checked out was refused for
# what the checkout held. The reverse is the dangerous case: a failing branch
# passes because the checkout is clean, and the selection of the gate is read
# from the checkout too, so a pushed branch that declares a gate the checkout
# lacks ran no gate at all. The pre-commit framework route already refuses any
# changed update that is not HEAD (tests/31-precommit-provider.t.sh); this case
# holds the repo's other worktree providers to the same binding. The host's
# explicit GIT_GUARD_DOWNSTREAM_PRE_PUSH receives the ref list and binds itself.
#
# Every fixture commit is made with GIT_GUARD=0 so only the push is under test.
# The gate is a planted `.git-guard/pre-push.local` that fails when a file named
# BAD exists in the directory it runs in, which is exactly "what is checked out".
# shellcheck shell=sh

t_rb_gate='#!/bin/sh
if [ -e BAD ]; then echo "rb-gate: BAD present in checkout" >&2; exit 9; fi
echo "rb-gate: ran clean" >&2
exit 0
'

# t_rb_commit REPO FILE MSG — commit FILE (created with fixed content) without hooks.
t_rb_commit() {
  ( cd "$1" || exit 1
    printf '%s\n' "$3" > "$2" || exit 1
    git add -- "$2" || exit 1
    GIT_GUARD=0 git commit -q -m "$3" >/dev/null 2>&1 )
}

# t_rb_repo — repo with git-guard hooks, a pushed main, a local branch `bad`
# that adds BAD, and a bare remote origin at "$repo.remote". Echoes the path.
t_rb_repo() {
  _r="$(gg_mktemp_repo)" || return 1
  git init -q --bare "$_r.remote" || return 1
  (
    cd "$_r" || exit 1
    git config core.hooksPath "$GG_ROOT/hooks"
    git checkout -q -b main
    git remote add origin "$_r.remote"
    printf '.git-guard/\n' >> .git/info/exclude
  ) || return 1
  t_rb_commit "$_r" README.md "initial" || return 1
  ( cd "$_r" && GIT_GUARD=0 git push -q origin main >/dev/null 2>&1 ) || return 1
  ( cd "$_r" && git checkout -q -b bad ) || return 1
  t_rb_commit "$_r" BAD "adds the file the gate refuses" || return 1
  ( cd "$_r" && git checkout -q main ) || return 1
  printf '%s' "$_r"
}

# t_rb_gate_on REPO — plant the failing-on-BAD gate as an untracked pre-push.local.
t_rb_gate_on() {
  mkdir -p "$1/.git-guard" && printf '%s' "$t_rb_gate" > "$1/.git-guard/pre-push.local" &&
    chmod +x "$1/.git-guard/pre-push.local"
}

# t_rb_push REPO LOG REFSPEC... — git push to origin through the real hooks.
t_rb_push() {
  _rp_repo="$1"; _rp_log="$2"; shift 2
  ( cd "$_rp_repo" && git push origin "$@" ) >"$_rp_log" 2>&1
}

# t_rb_remote_has REPO REF — succeed iff the bare remote holds REF.
t_rb_remote_has() { git --git-dir="$1.remote" rev-parse -q --verify "$2" >/dev/null 2>&1; }
# t_rb_remote_lacks REPO REF — succeed iff the bare remote does NOT hold REF.
t_rb_remote_lacks() { ! t_rb_remote_has "$1" "$2"; }
# t_rb_absent PATH — succeed iff nothing exists at PATH.
t_rb_absent() { [ ! -e "$1" ]; }

# Protects pushed-ref binding without paying one Git startup per absent provider.
# Detects a missing late Lefthook path or a return to per-file process launches.
# Needs Git with GIT_TRACE, a local bare remote and a POSIX shell.
# Breadcrumb: hooks/pre-push, git_guard_declared_gate and git_guard_pushed_precommit_config.
t_case_prepush_ref_binding() {
  t_begin "50 pre-push gates qualify the pushed ref, not the checkout"
  log="$(gg_tmp_log)"

  r="$(t_rb_repo)" || { t_fail "fixture repo"; return 0; }
  t_rb_gate_on "$r" || { t_fail "fixture gate"; gg_rmrepo "$r"; return 0; }
  bad_sha="$(git -C "$r" rev-parse bad)"
  main_sha="$(git -C "$r" rev-parse main)"

  # 1. Positive control: the gate runs and blocks when the pushed ref IS the
  #    checkout. Without this, every refusal below could be a broken fixture.
  git -C "$r" checkout -q bad
  t_rb_push "$r" "$log" bad; rc=$?
  t_expect_rc 1 "$rc" "control: pushing the checked-out failing branch is refused by the gate"
  grep -q 'rb-gate: BAD present' "$log"; t_assert $? "control: the repo gate itself produced that refusal"
  t_rb_remote_lacks "$r" refs/heads/bad; t_assert $? "control: the failing branch did not land"

  # 2. Negative control: pushing the checked-out clean branch still passes.
  git -C "$r" checkout -q main
  t_rb_commit "$r" notes.txt "second clean commit" || t_fail "fixture: second main commit"
  main_sha="$(git -C "$r" rev-parse main)"
  t_rb_push "$r" "$log" main; rc=$?
  t_expect_rc 0 "$rc" "control: pushing the checked-out clean branch passes"
  grep -q 'rb-gate: ran clean' "$log"; t_assert $? "control: the gate ran for that push"

  # 3. THE DANGEROUS DIRECTION: clean checkout, failing branch pushed. Before
  #    the fix the gate saw only the clean checkout and the branch landed.
  t_rb_push "$r" "$log" bad; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "a failing branch pushed from a clean checkout is refused (rc=$rc)"
  else t_fail "a failing branch pushed from a clean checkout PASSED (gate qualified the checkout)"; fi
  t_rb_remote_lacks "$r" refs/heads/bad; t_assert $? "the failing branch did not land"
  grep -q 'git-guard BLOCK' "$log"; t_assert $? "the refusal is git-guard's, and loud"
  grep -q "$bad_sha" "$log"; t_assert $? "the refusal names the pushed commit"
  grep -q "$main_sha" "$log"; t_assert $? "the refusal names the checked-out commit"
  grep -q 'git worktree add' "$log"; t_assert $? "the refusal names the supported route"

  # 4. The reported direction: failing checkout, clean branch pushed. The gate
  #    must not run against the checkout and blame it; git-guard says why.
  git -C "$r" checkout -q bad
  git -C "$r" branch -q good "$main_sha"
  t_rb_push "$r" "$log" good; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "a branch that is not the checkout is refused before the gates run (rc=$rc)"
  else t_fail "a branch that is not the checkout passed a gate run against another tree"; fi
  if grep -q 'rb-gate:' "$log"; then t_fail "the gate ran against the checkout for a different pushed commit"
  else t_ok "the gate did not run against the wrong tree"; fi
  grep -q "$bad_sha" "$log" && grep -q "$main_sha" "$log"; t_assert $? "that refusal names both commits"

  # 5. The supported route works: a worktree at the pushed commit pushes it.
  wt="$GG_T_TMPROOT/rb-wt.$$"
  git -C "$r" worktree add -q "$wt" good >/dev/null 2>&1 || t_fail "fixture: worktree add"
  t_rb_gate_on "$wt"
  ( cd "$wt" && git push origin good ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "pushing the branch from its own worktree passes"
  grep -q 'rb-gate: ran clean' "$log"; t_assert $? "and the gate ran against that commit"
  git -C "$r" worktree remove --force "$wt" >/dev/null 2>&1

  # 6. Deletes publish nothing: deleting a remote branch from any checkout passes.
  t_rb_push "$r" "$log" :good; rc=$?
  t_expect_rc 0 "$rc" "a delete-only push passes whatever is checked out"

  # 7. A tag of the checked-out commit is the checkout: it passes (gate runs).
  git -C "$r" checkout -q main
  # Plant a lightweight ref in the disposable repo. A developer's tag.gpgSign
  # may otherwise request an editor and signing key before the push even runs.
  git -C "$r" update-ref refs/tags/rb-tag "$(git -C "$r" rev-parse main)" "" ||
    t_fail "fixture: create lightweight tag on main"
  t_rb_push "$r" "$log" rb-tag; rc=$?
  t_expect_rc 0 "$rc" "a tag of the checked-out commit passes"

  # 8. An unchanged ref beside the checkout's branch is not an update.
  GIT_GUARD=0 git -C "$r" push -q origin "$main_sha:refs/heads/same" >/dev/null 2>&1
  git -C "$r" branch -q same "$main_sha"
  t_rb_commit "$r" third.txt "third clean commit" || t_fail "fixture: third main commit"
  t_rb_push "$r" "$log" main same; rc=$?
  t_expect_rc 0 "$rc" "an unchanged second ref beside the checkout's branch passes"

  # 9. GIT_GUARD_DOWNSTREAM_PRE_PUSH is the host's explicit hook. It replaces
  #    the repo's providers and receives the ref list, so it owns its binding
  #    and git-guard does not refuse for it (clarius's repo-gates binds itself).
  rm -rf "$r/.git-guard"
  printf '#!/bin/sh\ncat > "%s/rb-downstream-stdin"\n' "$GG_T_TMPROOT" > "$GG_T_TMPROOT/rb-downstream" &&
    chmod +x "$GG_T_TMPROOT/rb-downstream"
  git -C "$r" branch -q explicit "$bad_sha"
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$GG_T_TMPROOT/rb-downstream" git push origin explicit ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "GIT_GUARD_DOWNSTREAM_PRE_PUSH: the explicit host hook decides a non-checkout push"
  grep -q 'refs/heads/explicit' "$GG_T_TMPROOT/rb-downstream-stdin" 2>/dev/null
  t_assert $? "GIT_GUARD_DOWNSTREAM_PRE_PUSH: it receives the pushed ref list to bind its own checks"
  # 10. Negative control: with no worktree gate at all, a non-checkout ref
  #     passes exactly as before; there is nothing to misbind.
  trace="$GG_T_TMPROOT/rb-trace"
  if command -v cygpath >/dev/null 2>&1; then trace="$(cygpath -am "$trace")"; fi
  : > "$trace" || t_fail "fixture: reset provider trace"
  GIT_GUARD_ALLOW_MISSING_LEFTHOOK=0 GIT_TRACE="$trace" t_rb_push "$r" "$log" bad; rc=$?
  t_expect_rc 0 "$rc" "no worktree gate: pushing a branch that is not checked out is unaffected"
  # Count just the declaration lookups. Other gates also inspect the tree.
  probes="$(grep -c 'git ls-tree .*\.git-guard/pre-push\.local.*\.config/lefthook\.toml' "$trace")"
  singles="$(grep -c 'git cat-file -e .*:\.config/lefthook\.toml' "$trace")"
  if [ "$probes" = 1 ] && [ "$singles" = 0 ]; then
    t_ok "one tree query covers the full worktree provider list"
  else
    t_fail "expected one provider query (batches=$probes, last-path probes=$singles)"
  fi
  # The final name is significant even if the checkout has no provider.
  ( cd "$r" && git checkout -q -b nested && mkdir -p .config &&
    t_rb_commit "$r" .config/lefthook.toml "nested config" &&
    git checkout -q main ) || t_fail "fixture: nested Lefthook configuration"
  GIT_GUARD_ALLOW_MISSING_LEFTHOOK=0 t_rb_push "$r" "$log" nested; rc=$?
  t_expect_rc 1 "$rc" "a late provider name on the pushed branch blocks the push"
  grep -q 'the gate that commit declares' "$log"; t_assert $? "the binding check refused that update"
  t_rb_remote_lacks "$r" refs/heads/nested; t_assert $? "the nested branch did not land"
  gg_rmrepo "$r"; rm -rf "$r.remote"

  # 11. Selection read from the checkout: the pushed branch declares a gate the
  #     checkout does not have. Before the fix no gate ran and it landed.
  r="$(t_rb_repo)" || { t_fail "fixture repo (declared gate)"; rm -f "$log"; return 0; }
  ( cd "$r" && git checkout -q -b decl &&
    _blob="$(printf '#!/bin/sh\necho "rb-gate: declared gate refuses" >&2\nexit 9\n' | git hash-object -w --stdin)" &&
    git update-index --add --cacheinfo "100755,$_blob,.git-guard/pre-push.local" &&
    GIT_GUARD=0 git commit -q -m "declares a pre-push gate" >/dev/null 2>&1 &&
    git checkout -q main ) || t_fail "fixture: declared gate commit"
  decl_sha="$(git -C "$r" rev-parse decl)"
  t_rb_absent "$r/.git-guard/pre-push.local"; t_assert $? "fixture: the checkout itself has no gate"
  t_rb_push "$r" "$log" decl; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "a pushed branch that declares a gate the checkout lacks is refused (rc=$rc)"
  else t_fail "a pushed branch that declares a gate the checkout lacks PASSED with no gate run"; fi
  grep -q "$decl_sha" "$log"; t_assert $? "that refusal names the pushed commit"
  gg_rmrepo "$r"; rm -rf "$r.remote"

  # 12. A root lefthook config is a worktree gate too. A stub `lefthook` on PATH
  #     stands in for the binary: a real `lefthook run` may sync hook files into
  #     core.hooksPath, which here is this checkout's own hooks directory.
  r="$(t_rb_repo)" || { t_fail "fixture repo (lefthook)"; rm -f "$log"; return 0; }
  stub="$GG_T_TMPROOT/rb-lefthook-bin"
  mkdir -p "$stub" &&
    printf '#!/bin/sh\nif [ -e BAD ]; then echo "rb-lefthook: BAD present" >&2; exit 9; fi\necho "rb-lefthook: ran clean" >&2\n' > "$stub/lefthook" &&
    chmod +x "$stub/lefthook" || t_fail "fixture: lefthook stub"
  ( cd "$r" && printf 'pre-push:\n  commands: {}\n' > lefthook.yml &&
    git add lefthook.yml && GIT_GUARD=0 git commit -q -m "lefthook config" >/dev/null 2>&1 &&
    GIT_GUARD=0 git push -q origin main >/dev/null 2>&1 ) || t_fail "fixture: lefthook config commit"
  ( cd "$r" && PATH="$stub:$PATH" git push origin main ) >"$log" 2>&1; rc=$?
  t_expect_rc 0 "$rc" "lefthook control: the checked-out branch pushes and the stub ran"
  grep -q 'rb-lefthook: ran clean' "$log"; t_assert $? "lefthook control: the stub stood in for lefthook"
  ( cd "$r" && PATH="$stub:$PATH" git push origin bad ) >"$log" 2>&1; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "lefthook: a failing non-checkout branch is refused (rc=$rc)"
  else t_fail "lefthook: a failing non-checkout branch PASSED (lefthook qualified the checkout)"; fi
  t_rb_remote_lacks "$r" refs/heads/bad; t_assert $? "lefthook: the branch did not land"
  gg_rmrepo "$r"; rm -rf "$r.remote"
  rm -f "$log"
}
