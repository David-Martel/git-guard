#!/bin/sh
# Category 18 — install.sh must VERIFY a materialized tree before it is ever
# promoted to a version dir or made reachable via `current`.
#
# The incident this closes: on 2026-09-25 the currently-`current` version
# directory was deleted out from under an active `current` symlink by a manual
# (non-CLI) host operation, leaving `~/.git-hooks` (global core.hooksPath)
# DANGLING for ~10 minutes — git silently ran NO hooks anywhere on the host in
# that window. That specific mistake was a manual `rm -rf`, not a bug in
# install.sh's own materialize-then-flip logic, but the fix requested (and
# implemented) is defense in depth regardless of proximate cause:
# install.sh must never promote a broken/incomplete tree, whether "broken"
# comes from a bad tag, a damaged archive, or a corrupted on-disk copy of an
# already-materialized version.
#
# Uses a SEPARATE, throwaway `git worktree` as the "source checkout" (same
# pattern as tests/16-versioned-install.t.sh) so this never mutates the
# worktree tests/run.sh itself runs from. Fully hermetic: HOME, the store, and
# the hooks-link all live under GG_T_TMPROOT.
# shellcheck shell=sh

t_case_install_verify_before_flip() {
  t_begin "18 install verify-before-flip: a broken tag/tree is never promoted"

  if ! have tar; then t_skip "tar absent — cannot exercise git archive | tar -x"; return 0; fi

  src="$(mktemp -d "$GG_T_TMPROOT/gg-src18.XXXXXX")"
  rmdir "$src"  # git worktree add requires the target not already exist
  if ! git -C "$GG_ROOT" worktree add -q --detach "$src" HEAD >/dev/null 2>&1; then
    t_fail "could not create a throwaway worktree of git-guard itself"
    return 1
  fi

  fake_home="$(mktemp -d "$GG_T_TMPROOT/fakehome18.XXXXXX")"
  store="$fake_home/.local/share/git-guard"
  hookslink="$fake_home/.git-hooks"

  # --- Case A: a good tag installs and verifies cleanly (positive control) ---
  tag_good="gg-verify-good-$$"
  git -C "$src" -c tag.gpgsign=false -c tag.forceSignAnnotated=false tag "$tag_good" HEAD

  ( HOME="$fake_home" sh "$src/install.sh" --to "$tag_good" --store "$store" --hooks-link "$hookslink" ) \
    >"$GG_T_TMPROOT/install-good.out" 2>&1
  t_expect_rc 0 "$?" "install --to $tag_good (unmodified, good) exits 0"

  [ "$(readlink "$store/current" 2>/dev/null)" = "$store/$tag_good" ] \
    && t_ok "current points at the good version after a clean install" \
    || t_fail "current does not point at $store/$tag_good"

  # Protects automated pushers from unannounced blocking changes in install.sh.
  # Detects missing, repeated, misrouted and failed notices without a live bus.
  # Needs a shared tag namespace with the source worktree and the stub below.
  notice_store="$fake_home/notice"
  mkdir -p "$notice_store/current/hooks/common" "$fake_home/stubs"
  : >"$notice_store/current/hooks/pre-push"
  : >"$notice_store/current/hooks/common/secret_scan.sh"
  cat >"$fake_home/stubs/agent-bus" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" >"$HOME/notice.argv"
if [ -e "$HOME/reject-notice" ]; then exit 1; fi
exit 0
STUB
  chmod +x "$fake_home/stubs/agent-bus" || { t_fail "cannot install stub"; return 1; }
  notice_install() (
    HOME="$fake_home" PATH="$fake_home/stubs:$PATH"
    export HOME PATH
    [ "$(command -v agent-bus)" = "$fake_home/stubs/agent-bus" ] || exit 3
    sh "$GG_ROOT/install.sh" --store "$notice_store" --to "$tag_good" "$@"
  )
  notice_install --announce-only fixture --to "missing-$$" >"$fake_home/missing" 2>&1
  t_expect_rc 2 "$?" "a missing tag cannot be announced"
  notice_install --announce-only '--flag' >"$fake_home/invalid" 2>&1
  t_expect_rc 2 "$?" "an option cannot be a sender"
  notice_install --dry-run --announce-only fixture >"$fake_home/conflict" 2>&1
  t_expect_rc 2 "$?" "dry run cannot send"
  notice_install --dry-run >"$fake_home/preview" 2>&1
  t_expect_rc 0 "$?" "preview an upgrade across multiple blocking changes"
  grep -Fq 'tests/50-prepush-ref-binding.t.sh' "$fake_home/preview" &&
    grep -Fq 'tests/49-private-values.t.sh' "$fake_home/preview" &&
    [ ! -e "$fake_home/notice.argv" ] && [ ! -e "$notice_store/$tag_good" ] &&
    t_ok "preview names both tests without sending or installing" ||
    t_fail "preview omitted blocking rules or had side effects"
  : >"$fake_home/reject-notice"
  notice_install --announce-only fixture >"$fake_home/send-failed" 2>&1
  t_expect_rc 2 "$?" "failed delivery is actionable"
  rm -f "$fake_home/reject-notice"
  expected_oid="$(git -C "$src" rev-parse "refs/tags/$tag_good^{commit}")"
  grep -Fq "git-guard $tag_good at $expected_oid." "$fake_home/notice.argv" &&
    tr '\n' ' ' <"$fake_home/notice.argv" |
      grep -Fq -- '--from-agent fixture --to-agent all --thread-id machine-hygiene --topic status --tag repo:git-guard --body ' &&
    grep -Fq 'tests/50-prepush-ref-binding.t.sh' "$fake_home/notice.argv" &&
    grep -Fq 'tests/49-private-values.t.sh' "$fake_home/notice.argv" &&
    t_ok "both rules reach the rollout thread" || t_fail "bad rollout notice"
  cp "$GG_ROOT/hooks/common/secret_scan.sh" "$notice_store/current/hooks/common/"
  notice_install --announce-only fixture >"$fake_home/send" 2>&1
  t_expect_rc 0 "$?" "announce an added push rule"
  grep -Fq 'tests/50-prepush-ref-binding.t.sh' "$fake_home/notice.argv" &&
    ! grep -Fq 'tests/49-private-values.t.sh' "$fake_home/notice.argv" &&
    [ ! -e "$notice_store/$tag_good" ] &&
    t_ok "announce only the new gate and leave the store alone" ||
    t_fail "notice repeated existing rules or installed the tag"
  cp "$GG_ROOT/hooks/pre-push" "$notice_store/current/hooks/"
  rm -f "$fake_home/notice.argv"
  notice_install --announce-only fixture >"$fake_home/unchanged" 2>&1
  t_expect_rc 0 "$?" "unchanged gates need no announcement"
  [ ! -e "$fake_home/notice.argv" ] && t_ok "no repeat for existing gates" ||
    t_fail "repeated a previous rollout notice"

  # --- Case B: a tag whose committed hooks/pre-commit is NOT executable ---
  # git preserves the exec bit through the tree, so `git archive` faithfully
  # reproduces a non-executable pre-commit -- this is what a corrupted/
  # mis-authored release looks like from install.sh's point of view.
  # MSYS treats a shebang script as executable independently of chmod on NTFS.
  # Exercise a genuinely absent required hook there, retaining Linux mode coverage.
  case "$(uname -s)" in
    MINGW*|MSYS*|CYGWIN*)
      corruption_description="missing pre-commit"
      windows_mode=true
      t_skip "Windows executable-bit corruption is NOT_TESTED; missing-hook rejection is exercised"
      rm "$src/hooks/pre-commit"
      ;;
    *)
      corruption_description="non-executable pre-commit"
      windows_mode=false
      chmod -x "$src/hooks/pre-commit"
      ;;
  esac
  git -C "$src" add hooks/pre-commit
  # --no-verify: this is a test-harness-internal commit into a THROWAWAY
  # git-guard source worktree, not a real change to be judged by git-guard's
  # own gate. Without it, on a host where git-guard is already globally
  # installed (core.hooksPath set ambient-wide), this commit runs through
  # the REAL installed hooks instead of being isolated -- and on 2026-09-25
  # that silently swallowed the deliberate corruption below (the commit was
  # QA-BLOCKED, so HEAD never advanced, and the test ended up re-testing the
  # exec-bit case instead of the sh syntax case it claims to).
  git -C "$src" -c user.email=test@example.com -c user.name=test commit -q --no-verify -m "test: strip exec bit (simulated corruption)" \
    || { t_fail "harness setup: could not land the exec-bit-strip commit in the throwaway worktree"; return 1; }
  tag_noexec="gg-verify-noexec-$$"
  git -C "$src" -c tag.gpgsign=false -c tag.forceSignAnnotated=false tag "$tag_noexec" HEAD

  ( HOME="$fake_home" sh "$src/install.sh" --to "$tag_noexec" --store "$store" --hooks-link "$hookslink" ) \
    >"$GG_T_TMPROOT/install-noexec.out" 2>&1
  noexec_rc=$?
  [ "$noexec_rc" != 0 ] \
    && t_ok "install --to $tag_noexec ($corruption_description) is REFUSED (rc=$noexec_rc)" \
    || t_fail "install --to $tag_noexec should have failed verification but exited 0"

  grep -q "VERIFY FAILED" "$GG_T_TMPROOT/install-noexec.out" \
    && t_ok "refusal names VERIFY FAILED, not a generic error" \
    || t_fail "refusal output does not mention VERIFY FAILED: $(cat "$GG_T_TMPROOT/install-noexec.out")"

  [ ! -e "$store/$tag_noexec" ] \
    && t_ok "the broken version dir was never created under the store" \
    || t_fail "$store/$tag_noexec exists despite failed verification"

  [ "$(readlink "$store/current" 2>/dev/null)" = "$store/$tag_good" ] \
    && t_ok "current is UNTOUCHED after a failed verification (still the last-good version)" \
    || t_fail "current changed after a failed verification: $(readlink "$store/current" 2>/dev/null)"

  # Restore the actual original bytes and mode for the next case.
  git -C "$src" show "$tag_good:hooks/pre-commit" > "$src/hooks/pre-commit"
  chmod +x "$src/hooks/pre-commit"

  # --- Case C: a tag whose committed hooks/common/qa_gate.sh has bad sh syntax ---
  printf 'if [ true\n' >> "$src/hooks/common/qa_gate.sh"  # unterminated [ -- guaranteed sh -n failure
  git -C "$src" add hooks/common/qa_gate.sh hooks/pre-commit
  git -C "$src" -c user.email=test@example.com -c user.name=test commit -q --no-verify -m "test: inject sh syntax error (simulated corruption)" \
    || { t_fail "harness setup: could not land the sh-syntax-error commit in the throwaway worktree"; return 1; }
  tag_badsyntax="gg-verify-badsyntax-$$"
  git -C "$src" -c tag.gpgsign=false -c tag.forceSignAnnotated=false tag "$tag_badsyntax" HEAD

  ( HOME="$fake_home" sh "$src/install.sh" --to "$tag_badsyntax" --store "$store" --hooks-link "$hookslink" ) \
    >"$GG_T_TMPROOT/install-badsyntax.out" 2>&1
  badsyntax_rc=$?
  [ "$badsyntax_rc" != 0 ] \
    && t_ok "install --to $tag_badsyntax (qa_gate.sh sh -n failure) is REFUSED (rc=$badsyntax_rc)" \
    || t_fail "install --to $tag_badsyntax should have failed verification but exited 0"

  [ ! -e "$store/$tag_badsyntax" ] \
    && t_ok "the syntax-broken version dir was never created under the store" \
    || t_fail "$store/$tag_badsyntax exists despite failed verification"

  [ "$(readlink "$store/current" 2>/dev/null)" = "$store/$tag_good" ] \
    && t_ok "current is STILL the last-good version after the second failed verification" \
    || t_fail "current changed after the second failed verification: $(readlink "$store/current" 2>/dev/null)"

  # --- Case D: an already-materialized version dir is corrupted ON DISK
  # after materialization (disk error / manual tampering), commit marker
  # still matches -- the idempotent fast path must re-verify, not just trust
  # the marker forever.
  if [ "$windows_mode" = true ]; then
    rm "$store/$tag_good/hooks/pre-commit"
  else
    chmod -x "$store/$tag_good/hooks/pre-commit"
  fi
  ( HOME="$fake_home" sh "$src/install.sh" --to "$tag_good" --store "$store" --hooks-link "$hookslink" ) \
    >"$GG_T_TMPROOT/install-fastpath-corrupt.out" 2>&1
  fastpath_rc=$?
  [ "$fastpath_rc" != 0 ] \
    && t_ok "re-running install --to $tag_good after on-disk corruption is REFUSED (rc=$fastpath_rc), not silently accepted via the commit-marker fast path" \
    || t_fail "install --to $tag_good should have re-verified and failed, but exited 0"
  git -C "$src" show "$tag_good:hooks/pre-commit" > "$store/$tag_good/hooks/pre-commit"
  chmod +x "$store/$tag_good/hooks/pre-commit"  # restore for cleanup hygiene

  git -C "$GG_ROOT" worktree remove --force "$src" >/dev/null 2>&1
  # Why: a linked worktree shares refs with the real checkout, so these throwaway
  # tags would otherwise accumulate in the git-guard repo itself (found 2026-09-28:
  # ten leaked gg-verify-*/gg-doctor-* tags from earlier runs).
  for gg_leak_tag in "$tag_good" "$tag_noexec" "$tag_badsyntax"; do
    git -C "$GG_ROOT" tag -d "$gg_leak_tag" >/dev/null 2>&1 || true
  done
  git -C "$GG_ROOT" worktree prune -v >/dev/null 2>&1
}
