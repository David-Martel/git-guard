#!/bin/sh
# Category 29 — backlog hygiene limits (hooks/common/hygiene.sh).
#
# Protects: publishing existing local work for review and enforcing branch/PR limits.
# Detects: checkout counts blocking first pushes or masking genuine limit violations.
# Needs: Git and a local bare remote. The PR count uses a stub GitHub CLI.
# Breadcrumb: hooks/common/hygiene.sh, hyg_pre_push and hyg_post_checkout.
#
# Load-bearing assertions:
#   * Over hygiene.maxWorktrees, a first push from the linked worktree reaches
#     the remote and the warning names the config key and the drain command.
#   * With a simultaneous stale-branch overage, the branch limit still blocks.
#   * A commit and a push of an EXISTING branch in the same over-limit repo
#     succeed (a hook that blocked them would strand WIP).
#   * Delete pushes pass (draining IS deleting).
#   * Escape hatches: GIT_GUARD_HYGIENE=off|warn, GIT_GUARD=0.
#   * Infrastructure worktrees locked with an exempt reason prefix do not count.
#   * Stale-branch and open-PR dimensions block the same way; an unreachable or
#     failing `gh` skips the PR dimension quietly.
#   * post-checkout warns after `git worktree add` and never fails.
#   * drain: --dry-run changes nothing; --apply removes only clean, merged,
#     unlocked worktrees/branches, refuses dirty or locked ones, and bundles a
#     branch with unique commits instead of deleting it.
#   * drain retains an unmerged executable-mode change even when the blob is
#     identical, and verifies the full preserved tip in a cached bundle.
#   * drain never deletes a branch git itself treats as in use: checked out
#     in any worktree, or under an in-progress rebase, bisect or
#     rebase --update-refs (worktree list shows those as "detached"), also
#     when that starts between inspection and the delete at the same tip.
#   * drain refuses outright (exit non-zero, dry run too, nothing removed,
#     the path named) when the in-use scan cannot read <common>/worktrees
#     (a-r or a-x), a rebase state dir or file, or a linked worktree's HEAD;
#     positive control: the same merged branch drains with normal modes.
#   * when `git worktree list` itself fails (a broken GIT_CONFIG_* env), the
#     refusal also prints git's own error; positive control without it.
#   * `hygiene.sh defaults` sets global defaults only when unset.
#   * Multi-file squash merges (adds, modifies, deletes, spaces in filenames)
#     are judged content-equivalent in O(1) git invocations (<= 6 calls inside
#     hyg_integrated for 25 files); a single diverged file or a C-quoted
#     control-char filename refuses content-equivalence.
#   * `hygiene.sh report` runs `git worktree list` once (not 3 times) and
#     `git config` at most once while still reporting live, exempt, and stale
#     entries accurately.
# shellcheck shell=sh

# t_hyg_repo — a repo with one commit on main pushed to a bare origin, and
# hooks disabled for fixture setup (assertions run git-guard's hooks explicitly
# through core.hooksPath on the command line). Echoes the repo path.
t_hyg_repo() {
  _r="$(gg_mktemp_repo)" || return 1
  _o="$(mktemp -d "$GG_T_TMPROOT/origin.XXXXXX")" || return 1
  mkdir -p "$GG_T_TMPROOT/no-hooks"
  (
    git init -q --bare "$_o" || exit 1
    cd "$_r" || exit 1
    git config core.hooksPath "$GG_T_TMPROOT/no-hooks"
    git checkout -q -b main
    printf '# fixture\n' > README.md
    git add README.md
    git commit -q -m "initial" || exit 1
    git remote add origin "$_o"
    git push -q origin main 2>/dev/null || exit 1
    git remote set-head origin main >/dev/null 2>&1 || exit 1
    git config hygiene.drainMinAgeMinutes 0
  ) || return 1
  printf '%s' "$_r"
}

# t_hyg_gg REPO LOG CMD... — run a git command in REPO with git-guard's hooks
# from this checkout. Returns the command's exit code.
t_hyg_gg() {
  _r="$1"; _l="$2"; shift 2
  ( cd "$_r" && GIT_GUARD_RULES_DIR="$GG_BUNDLED" git -c core.hooksPath="$GG_ROOT/hooks" "$@" >"$_l" 2>&1 )
}

# t_hyg_branch REPO NAME — create branch NAME with one unique commit (stays on
# the current branch).
t_hyg_branch() {
  (
    cd "$1" || exit 1
    git checkout -q -b "$2" || exit 1
    printf '%s\n' "$2" > "$2.txt"
    git add "$2.txt" && git commit -q -m "add $2" || exit 1
    git checkout -q -
  )
}

# t_hyg_remote_has REPO BRANCH — true when origin has refs/heads/BRANCH.
t_hyg_remote_has() {
  [ -n "$(git -C "$1" ls-remote origin "refs/heads/$2" 2>/dev/null)" ]
}

# The machine's GLOBAL git config must not decide the outcome: once install.sh
# rolls hygiene.* keys out globally they would leak into every fixture. Pin an
# empty global config for the case and restore the caller's afterwards.
# t_hyg_sha256 FILE — portable sha256 (stock macOS has shasum, not sha256sum).
t_hyg_sha256() {
  if have sha256sum; then sha256sum "$1" | awk '{print $1}'
  else shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'
  fi
}

# Protects: custody of checkout files, branch tips and recovery bundles.
# Detects: drain continuing after Git refuses or partially removes a worktree.
# Needs: Git, sh and a SHA-256 tool. The refusal affects only a scratch repo.
# Breadcrumb: hooks/common/hygiene.sh, hyg_drain.
t_case_hygiene_partial_remove() {
  t_begin "29 worktree removal failure stops drain"
  hyg_had_gcg="${GIT_CONFIG_GLOBAL+x}"
  hyg_old_gcg="${GIT_CONFIG_GLOBAL-}"
  export GIT_CONFIG_GLOBAL="$GG_T_TMPROOT/partial-global"
  : > "$GIT_CONFIG_GLOBAL"
  t_hyg_partial_remove_body
  if [ -n "$hyg_had_gcg" ]; then GIT_CONFIG_GLOBAL="$hyg_old_gcg"; export GIT_CONFIG_GLOBAL
  else unset GIT_CONFIG_GLOBAL; fi
}

t_hyg_partial_remove_body() {
  real_git="$(command -v git)"
  shim="$GG_T_TMPROOT/partial-shim"
  mkdir -p "$shim"
  cat > "$shim/git" <<'EOF'
#!/bin/sh
if [ "$#" -eq 3 ] && [ "$1" = worktree ] && [ "$2" = remove ]; then
  case "$3" in
  */02-refusal)
    if [ "$PARTIAL_STAGE" = after ]; then
      git_dir="$("$PARTIAL_REAL_GIT" -C "$3" rev-parse --absolute-git-dir)" || exit 99
      mv "$git_dir" "$PARTIAL_REGISTRATION" || exit 99
    fi
    printf 'fixture worktree removal refused\n' >&2
    exit 31 ;;
  esac
fi
exec "$PARTIAL_REAL_GIT" "$@"
EOF
  chmod +x "$shim/git"
  for stage in before after; do
    repo="$(t_hyg_repo)" &&
      t_hyg_branch "$repo" candidate &&
      tip="$(git -C "$repo" rev-parse refs/heads/candidate)" &&
      git -C "$repo" cherry-pick --no-commit "$tip" &&
      git -C "$repo" commit -q -m 'squash candidate' &&
      git -C "$repo" push -q origin main &&
      git -C "$repo" branch stale &&
      git -C "$repo" worktree add -qb complete "$repo/../01-complete-$stage" &&
      fixture="$(mktemp -d "$GG_T_TMPROOT/partial-$stage.XXXXXX")" &&
      git -C "$repo" worktree add -q "$fixture/02-refusal" candidate &&
      git -C "$repo" worktree add -qb held "$fixture/03-held" &&
      git -C "$repo" config hygiene.preserveDir "$fixture/preserve" || {
        t_fail "could not create partial removal fixture ($stage)"; continue;
      }

    records="$fixture/removals"
    : > "$records"
    rc=0
    ( cd "$repo" && PATH="$shim:$PATH" PARTIAL_REAL_GIT="$real_git" PARTIAL_STAGE="$stage" \
        PARTIAL_REGISTRATION="$fixture/registration" GIT_GUARD_DRAIN_RECORDS="$records" \
        sh "$GG_ROOT/hooks/common/hygiene.sh" drain --apply > "$fixture/drain.log" 2>&1 ) || rc=$?
    t_expect_rc 1 "$rc" "drain stops after a worktree refusal ($stage)"
    grep -Fq 'fixture worktree removal refused' "$fixture/drain.log" &&
      grep -Fq '02-refusal' "$fixture/drain.log" &&
      t_ok "drain reports Git's refusal and names the affected worktree ($stage)" ||
      t_fail "drain omitted Git's refusal or checkout path ($stage)"
    [ "$(git -C "$repo" rev-parse -q --verify refs/heads/candidate)" = "$tip" ] &&
      [ -f "$fixture/02-refusal/candidate.txt" ] &&
      [ -d "$fixture/03-held" ] &&
      git -C "$repo" show-ref --verify --quiet refs/heads/stale &&
      t_ok "failed and subsequent candidates remain in custody ($stage)" ||
      t_fail "drain lost a checkout or deleted a held branch ($stage)"
    [ ! -d "$repo/../01-complete-$stage" ] &&
      grep -Fq "01-complete-$stage" "$records" &&
      ! grep -Eq '02-refusal|03-held' "$records" &&
      t_ok "drain records the completed removal only ($stage)" ||
      t_fail "drain did not distinguish completed removal from refusal ($stage)"
    if [ "$stage" = after ]; then
      [ -d "$fixture/registration" ] &&
        git -C "$repo" worktree list --porcelain > "$fixture/remaining" &&
        ! grep -Fq '02-refusal' "$fixture/remaining" &&
        t_ok "fixture reproduces deregistration with checkout files remaining" ||
        t_fail "fixture did not reproduce partial deregistration"
      grep -Fq 'checkout=present metadata=absent' "$fixture/drain.log" ||
        t_fail "drain did not report the partial removal state"
    else
      grep -Fq 'checkout=present metadata=present' "$fixture/drain.log" ||
        t_fail "drain did not report the intact checkout and metadata"
    fi
    bfile="$(find "$fixture/preserve" -type f -name '*.bundle' -print)"
    [ -f "$bfile" ] && [ -f "$bfile.sha256" ] &&
      [ "$(awk '{print $1}' "$bfile.sha256")" = "$(t_hyg_sha256 "$bfile")" ] &&
      git init -q --bare "$fixture/restored.git" &&
      git -C "$fixture/restored.git" fetch -q "$repo" refs/heads/main:refs/heads/main &&
      git -C "$fixture/restored.git" bundle unbundle "$bfile" >/dev/null &&
      [ "$(git -C "$fixture/restored.git" show "$tip:candidate.txt")" = candidate ] &&
      t_ok "preserved bundle restores the exact checkout content ($stage)" ||
      t_fail "missing or unrestorable exact-tip bundle ($stage)"
  done
}

# t_hyg_fc_repo — a hygiene repo with two commits on main and three branches
# at its tip: rb, checked out in linked worktree $wtp/fc-rb and stopped
# mid-rebase (so `worktree list` shows it detached); wh, checked out in
# linked worktree $wtp/fc-wh; and bystander, used by no worktree. All three
# are merged. Uses $wtp from t_hyg_body. Echoes the repo path.
t_hyg_fc_repo() {
  _fr="$(t_hyg_repo)" || return 1
  (
    cd "$_fr" || exit 1
    printf 'c1\n' > c1.txt && git add c1.txt && git commit -q -m c1 || exit 1
    git push -q origin main 2>/dev/null || exit 1
    git branch rb && git branch wh && git branch bystander || exit 1
    rm -rf "$wtp/fc-rb" "$wtp/fc-wh"
    git worktree add -q "$wtp/fc-rb" rb || exit 1
    git worktree add -q "$wtp/fc-wh" wh || exit 1
    # `--exec false` stops the rebase after its first pick: no editor needed.
    git -C "$wtp/fc-rb" rebase -q --exec false HEAD~1 >/dev/null 2>&1
    [ -d "$(git -C "$wtp/fc-rb" rev-parse --absolute-git-dir)/rebase-merge" ] || exit 1
  ) || return 1
  printf '%s' "$_fr"
}

# t_hyg_fail_closed KIND — deny the in-use scan one path, then assert that
# drain (dry run and --apply) exits non-zero, names that path and deletes
# nothing. KIND: parent-a-r | parent-a-x (<common>/worktrees), state-dir
# (a-x on the rebasing worktree's rebase-merge), head-name (a-r on its
# rebase-merge/head-name), wt-head (a-r on fc-wh's HEAD file).
t_hyg_fail_closed() {
  _fk="$1"; _fprobe=""
  _fcr="$(t_hyg_fc_repo)" || { t_fail "fixture fail-closed $_fk"; return 0; }
  _fcd="$(git -C "$_fcr" rev-parse --absolute-git-dir)"
  _fwd="$(git -C "$wtp/fc-wh" rev-parse --absolute-git-dir)"
  _frd="$(git -C "$wtp/fc-rb" rev-parse --absolute-git-dir)"
  case "$_fk" in
    parent-a-r) _fp="$_fcd/worktrees"; _fm=a-r ;;
    parent-a-x) _fp="$_fcd/worktrees"; _fm=a-x; _fprobe="fc-rb" ;;
    state-dir)  _fp="$_frd/rebase-merge"; _fm=a-x; _fprobe="head-name" ;;
    head-name)  _fp="$_frd/rebase-merge/head-name"; _fm=a-r ;;
    wt-head)    _fp="$_fwd/HEAD"; _fm=a-r ;;
  esac
  _frefs="$(git -C "$_fcr" for-each-ref --format='%(refname) %(objectname)' refs/heads/)"
  [ -e "$_fcd/worktrees/fc-rb" ] || { t_fail "fixture fail-closed $_fk: worktree id is not fc-rb"; gg_rmrepo "$_fcr"; return 0; }
  chmod "$_fm" "$_fp"
  # Confirm the denial took: this fixture must deny the scan, or it tests nothing.
  _fdenied=0
  case "$_fm" in
    a-r) if [ -d "$_fp" ]; then ls "$_fp" >/dev/null 2>&1 || _fdenied=1
         else cat "$_fp" >/dev/null 2>&1 || _fdenied=1; fi ;;
    a-x) [ -e "$_fp/$_fprobe" ] || _fdenied=1 ;;
  esac
  if [ "$_fdenied" = "0" ]; then
    chmod u+rwx "$_fp"
    t_skip "fail-closed $_fk: chmod $_fm did not deny access to $_fp"
    gg_rmrepo "$_fcr"; return 0
  fi
  for _fmode in --dry-run --apply; do
    ( cd "$_fcr" && sh "$hyg" drain "$_fmode" >"$log" 2>&1 ); _frc=$?
    if [ "$_frc" -ne 0 ]; then t_ok "fail-closed $_fk: drain $_fmode refuses (rc=$_frc)"
    else t_fail "fail-closed $_fk: drain $_fmode exited 0 with $_fp unreadable"; fi
    if grep -qF -- "$_fp" "$log"; then t_ok "fail-closed $_fk: drain $_fmode names the unreadable path"
    else t_fail "fail-closed $_fk: drain $_fmode does not name $_fp"; fi
  done
  chmod u+rwx "$_fp"
  if [ "$(git -C "$_fcr" for-each-ref --format='%(refname) %(objectname)' refs/heads/)" = "$_frefs" ]; then
    t_ok "fail-closed $_fk: no branch deleted or moved (rb, wh, bystander kept)"
  else
    t_fail "fail-closed $_fk: drain changed branches: $(git -C "$_fcr" branch --format='%(refname:short)' | tr '\n' ' ')"
  fi
  if [ -d "$wtp/fc-rb" ] && [ -d "$wtp/fc-wh" ]; then t_ok "fail-closed $_fk: no worktree removed"
  else t_fail "fail-closed $_fk: drain removed a worktree"; fi
  git -C "$wtp/fc-rb" rebase --abort >/dev/null 2>&1
  gg_rmrepo "$_fcr"
  return 0
}

# Protects: a clean non-ancestor worktree and its exact branch tip.
# Detects: drain treating a bundle from a shallow object store as recoverable.
# Needs: Git with shallow cloning and a local fixture with a squash-equivalent branch.
# Breadcrumb: hooks/common/hygiene.sh, hyg_preserve.
t_hyg_shallow_preservation_case() (
  mode=$1
  fixture=$(mktemp -d "$GG_T_TMPROOT/shallow-preserve.XXXXXX") || exit 1
  source=$(t_hyg_repo) || exit 1
  git -C "$source" commit -q --allow-empty -m older &&
    git -C "$source" commit -q --allow-empty -m shared &&
    t_hyg_branch "$source" candidate || exit 1
  tip=$(git -C "$source" rev-parse refs/heads/candidate) || exit 1
  git -C "$source" commit -q --allow-empty -m advance-main &&
    git -C "$source" cherry-pick "$tip" >/dev/null || exit 1

  repo="$fixture/repo"
  checkout="$fixture/worktree"
  preserve="$fixture/bundles"
  if [ "$mode" = shallow ]; then set -- --depth 3; else set --; fi
  git clone -q --no-local --no-single-branch -b main "$@" "$source" "$repo" &&
    git -C "$repo" config core.hooksPath "$GG_T_TMPROOT/no-hooks" &&
    git -C "$repo" config hygiene.drainMinAgeMinutes 0 &&
    git -C "$repo" config hygiene.preserveDir "$preserve" &&
    git -C "$repo" worktree add -q -b candidate "$checkout" origin/candidate || exit 1
  [ "$(git -C "$repo" rev-parse refs/heads/candidate)" = "$tip" ] || exit 1
  shallow=$(git -C "$repo" rev-parse --is-shallow-repository) || exit 1
  case "$mode:$shallow" in shallow:true|complete:false) : ;; *) exit 1 ;; esac
  ( cd "$repo" && sh "$GG_ROOT/hooks/common/hygiene.sh" drain --dry-run ) > "$fixture/plan" 2>&1 ||
    exit 1
  grep -Fq 'candidate, patch-equivalent' "$fixture/plan" || { cat "$fixture/plan" >&2; exit 1; }
  ( cd "$repo" && sh "$GG_ROOT/hooks/common/hygiene.sh" drain --apply ) > "$fixture/apply" 2>&1 ||
    exit 1

  if [ "$mode" = shallow ]; then
    grep -Fq 'shallow history' "$fixture/apply" && [ -d "$checkout" ] && [ ! -e "$preserve" ] &&
      [ "$(git -C "$repo" rev-parse refs/heads/candidate)" = "$tip" ] ||
      { cat "$fixture/apply" >&2; exit 1; }
  else
    [ ! -d "$checkout" ] && ! git -C "$repo" show-ref --verify --quiet refs/heads/candidate &&
      grep -Fq 'bundle:' "$fixture/apply" || { cat "$fixture/apply" >&2; exit 1; }
  fi
)

t_case_hygiene() {
  t_begin "29 backlog hygiene limits (new-branch push gate, warn, drain)"
  hyg_had_gcg="${GIT_CONFIG_GLOBAL+x}"
  hyg_old_gcg="${GIT_CONFIG_GLOBAL-}"
  GIT_CONFIG_GLOBAL="$GG_T_TMPROOT/hyg-empty-global"
  : > "$GIT_CONFIG_GLOBAL"
  export GIT_CONFIG_GLOBAL
  t_hyg_body
  t_hyg_shallow_preservation_case shallow \
    && t_ok "drain keeps the shallow checkout and exact ref without writing a bundle" \
    || t_fail "shallow bundle-dependent drain did not preserve custody"
  t_hyg_shallow_preservation_case complete \
    && t_ok "drain preserves and retires the same exact checkout from complete history" \
    || t_fail "complete-history positive control did not drain the equivalent checkout"
  if [ -n "$hyg_had_gcg" ]; then GIT_CONFIG_GLOBAL="$hyg_old_gcg"; export GIT_CONFIG_GLOBAL
  else unset GIT_CONFIG_GLOBAL; fi
}

t_hyg_body() {
  hyg="$GG_ROOT/hooks/common/hygiene.sh"
  [ -f "$hyg" ] || { t_fail "hooks/common/hygiene.sh missing"; return 0; }
  [ -x "$GG_ROOT/hooks/post-checkout" ] || t_fail "hooks/post-checkout missing or not executable"

  r="$(t_hyg_repo)" || { t_fail "could not build the hygiene fixture repo"; return 0; }
  log="$(gg_tmp_log)"
  wtp="$GG_T_TMPROOT/hyg-wt"
  mkdir -p "$wtp"

  # --- over the worktree limit -------------------------------------------
  git -C "$r" config hygiene.maxWorktrees 2
  git -C "$r" config hygiene.maxStaleBranches 0
  for n in 1 2 3; do
    git -C "$r" worktree add -q -b "w$n" "$wtp/w$n" >/dev/null 2>&1 || t_fail "worktree add w$n"
  done

  t_hyg_branch "$r" feat-new
  git -C "$wtp/w3" checkout -q feat-new || t_fail "checkout unpublished branch in linked worktree"
  t_hyg_gg "$wtp/w3" "$log" push origin feat-new; rc=$?
  t_expect_rc 0 "$rc" "first push from an existing linked worktree succeeds over hygiene.maxWorktrees"
  t_hyg_remote_has "$r" feat-new \
    && t_ok "the worktree branch reached the remote" || t_fail "the worktree branch did not reach the remote"
  grep -q "hygiene WARN: .*hygiene.maxWorktrees" "$log" && t_ok "warning names hygiene.maxWorktrees" \
    || t_fail "warning does not name hygiene.maxWorktrees"
  grep -q "git-guard hygiene drain --dry-run" "$log" && t_ok "warning names the drain command" \
    || t_fail "warning does not name the drain command"
  grep -q "w3" "$log" && t_ok "warning lists the worktrees to drain" \
    || t_fail "warning does not list the worktrees"
  git -C "$wtp/w3" checkout -q w3 || t_fail "restore the original worktree branch"

  git -C "$r" config hygiene.maxStaleBranches 1
  git -C "$r" branch stale-a
  git -C "$r" branch stale-b
  t_hyg_branch "$r" feat-warn
  ( cd "$r" && printf 'refs/heads/x %s refs/heads/x 0000000000000000000000000000000000000000\n' \
      "$(git rev-parse HEAD)" | sh "$hyg" pre-push origin "$(git remote get-url origin)" >"$log" 2>&1 ); hrc=$?
  t_expect_rc 77 "$hrc" "stale branches still refuse new remote branches with exit 77"
  grep -q "hygiene BLOCK: .*hygiene.maxStaleBranches" "$log" &&
    grep -q "hygiene WARN: .*hygiene.maxWorktrees" "$log" \
    && t_ok "mixed overages distinguish the blocker from the worktree warning" \
    || t_fail "mixed overages did not identify their separate severity"

  # Commits and existing-branch pushes are never blocked.
  printf 'more\n' >> "$r/README.md"
  git -C "$r" add README.md
  t_hyg_gg "$r" "$log" commit -q -m "existing-branch commit"; rc=$?
  t_expect_rc 0 "$rc" "commit on an existing branch is never blocked over the limit"
  grep -q "git-guard hygiene" "$log" && t_fail "commit printed a hygiene message" \
    || t_ok "commit is silent about hygiene"
  t_hyg_gg "$r" "$log" push origin main; rc=$?
  t_expect_rc 0 "$rc" "push of an existing branch is never blocked over the limit"
  grep -q "git-guard hygiene" "$log" && t_fail "existing-branch push printed a hygiene message" \
    || t_ok "existing-branch push is silent about hygiene"

  # The ref list still reaches the downstream pre-push gate after hygiene
  # buffered it.
  ds="$GG_T_TMPROOT/hyg-downstream"
  printf '#!/bin/sh\ncat > "%s.refs"\n' "$ds" > "$ds"; chmod +x "$ds"
  printf 'again\n' >> "$r/README.md"; git -C "$r" add README.md
  git -C "$r" commit -q -m "second existing-branch commit"
  ( cd "$r" && GIT_GUARD_DOWNSTREAM_PRE_PUSH="$ds" git -c core.hooksPath="$GG_ROOT/hooks" push origin main >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "push with a downstream pre-push gate succeeds"
  grep -q "refs/heads/main" "$ds.refs" 2>/dev/null && t_ok "downstream gate received the replayed ref list" \
    || t_fail "downstream gate did not receive the ref list"

  # First publish of the default branch to a new remote is not new work.
  o2="$(mktemp -d "$GG_T_TMPROOT/origin2.XXXXXX")"; git init -q --bare "$o2"
  git -C "$r" remote add second "$o2"
  t_hyg_gg "$r" "$log" push second main; rc=$?
  t_expect_rc 0 "$rc" "first publish of main to a new remote is never blocked"

  # Tags are not branches.
  git -C "$r" tag -a -m t v-hyg-1 >/dev/null 2>&1 || git -C "$r" tag v-hyg-1
  t_hyg_gg "$r" "$log" push origin v-hyg-1; rc=$?
  t_expect_rc 0 "$rc" "tag push is never blocked"

  # Escape hatches.
  ( cd "$r" && GIT_GUARD_HYGIENE=warn GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
      git -c core.hooksPath="$GG_ROOT/hooks" push origin feat-warn >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "GIT_GUARD_HYGIENE=warn lets the new branch through"
  grep -q "git-guard hygiene WARN" "$log" && t_ok "warn mode still prints the warning" \
    || t_fail "warn mode printed no warning"
  t_hyg_branch "$r" feat-off
  ( cd "$r" && GIT_GUARD_HYGIENE=off git -c core.hooksPath="$GG_ROOT/hooks" push origin feat-off >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "GIT_GUARD_HYGIENE=off lets the new branch through"
  t_hyg_branch "$r" feat-bypass
  ( cd "$r" && GIT_GUARD=0 git -c core.hooksPath="$GG_ROOT/hooks" push origin feat-bypass >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "GIT_GUARD=0 bypasses the hygiene gate"
  t_hyg_branch "$r" feat-cfg
  git -C "$r" config hygiene.mode off
  t_hyg_gg "$r" "$log" push origin feat-cfg; rc=$?
  t_expect_rc 0 "$rc" "hygiene.mode=off (git config) lets the new branch through"
  git -C "$r" config --unset hygiene.mode
  git -C "$r" config hygiene.maxStaleBranches 0
  git -C "$r" branch -d stale-a stale-b >/dev/null || t_fail "clear stale branch fixtures"

  # Delete pushes pass even over the limit.
  t_hyg_gg "$r" "$log" push origin --delete feat-off; rc=$?
  t_expect_rc 0 "$rc" "delete push is never blocked"

  # Exempt infrastructure locks are not counted (3 -> 2 counted == limit).
  git -C "$r" config hygiene.exemptLockPrefix "vigil.fleet-build/"
  git -C "$r" worktree lock --reason "vigil.fleet-build/pin" "$wtp/w3"
  t_hyg_branch "$r" feat-exempt
  t_hyg_gg "$r" "$log" push origin feat-exempt; rc=$?
  t_expect_rc 0 "$rc" "worktree locked with an exempt reason prefix is not counted"
  grep -q "hygiene.maxWorktrees" "$log" && t_fail "exempt worktree triggered a warning" \
    || t_ok "exempt worktree produced no worktree warning"
  git -C "$r" worktree unlock "$wtp/w3"
  git -C "$r" config --unset hygiene.exemptLockPrefix

  # Why: vigil-spark scripts/operator_build.py keeps one worktree per completed
  # build, locked "vigil.operator-build/v1 <commit> <attempt>", and
  # scripts/operator_build_prune.py retires it. It is tool-managed infrastructure
  # like an operator-release tree. Counting it put vigil-spark on asuspro13 at 4 of
  # 3 on 2026-10-30. The prefixes that
  # `defaults` seeds must exempt it; the control shows the same lock IS counted
  # without them, so the first assertion cannot pass vacuously.
  ob_home="$(mktemp -d "$GG_T_TMPROOT/hyg-ob-home.XXXXXX")"
  : > "$ob_home/.gitconfig"
  ( HOME="$ob_home" GIT_CONFIG_GLOBAL="$ob_home/.gitconfig" sh "$hyg" defaults >"$log" 2>&1 )
  git -C "$r" worktree lock --reason "vigil.operator-build/v1 0123abcd 20261029T020207Z-f8a6cb32" "$wtp/w3"
  t_hyg_branch "$r" feat-opbuild-ctl
  t_hyg_gg "$r" "$log" push origin feat-opbuild-ctl; rc=$?
  t_expect_rc 0 "$rc" "control: an unexempt operator-build worktree does not block publication"
  grep -q "hygiene WARN: .*hygiene.maxWorktrees" "$log" \
    && t_ok "control: without the seeded prefixes an operator-build worktree counts" \
    || t_fail "control: operator-build worktree was not counted without an exempt prefix"
  t_hyg_branch "$r" feat-opbuild
  ( GIT_CONFIG_GLOBAL="$ob_home/.gitconfig"; export GIT_CONFIG_GLOBAL; t_hyg_gg "$r" "$log" push origin feat-opbuild ); rc=$?
  t_expect_rc 0 "$rc" "operator-build worktree is not counted under the seeded default prefixes"
  grep -q "hygiene.maxWorktrees" "$log" && t_fail "seeded operator-build exemption still warned" \
    || t_ok "seeded exemption produced no worktree warning"
  git -C "$r" worktree unlock "$wtp/w3"
  rm -rf "$ob_home"

  # --- post-checkout warns after `git worktree add` ------------------------
  t_hyg_gg "$r" "$log" worktree add -q -b w4 "$wtp/w4"; rc=$?
  t_expect_rc 0 "$rc" "post-checkout never fails a worktree add"
  grep -q "git-guard hygiene WARN" "$log" && t_ok "post-checkout warns when worktrees exceed the limit" \
    || t_fail "post-checkout printed no warning over the limit"
  grep -q "blocks first pushes" "$log" && t_fail "post-checkout implied a worktree overage blocks pushing" \
    || t_ok "post-checkout identifies worktree-only overages as warnings"
  t_hyg_gg "$r" "$log" checkout -q main; rc=$?
  grep -q "git-guard hygiene" "$log" \
    && t_fail "post-checkout warned on an ordinary branch checkout (should be quiet)" \
    || t_ok "post-checkout is quiet on an ordinary checkout"

  # --- drain --------------------------------------------------------------
  # w1: clean + merged (tip == main's ancestor) -> removable.
  # w2: dirty -> refused.   w3: locked -> refused.   w4: clean + merged.
  # Age guard: with the default (1440 min) a worktree whose HEAD just moved is
  # kept, because it may be another agent's live checkout.
  git -C "$r" config --unset hygiene.drainMinAgeMinutes
  ( cd "$r" && sh "$hyg" drain --apply >"$log" 2>&1 )
  [ -d "$wtp/w1" ] && [ -d "$wtp/w4" ] && t_ok "drain keeps worktrees whose HEAD moved recently (default age guard)" \
    || t_fail "drain removed a freshly created worktree despite the age guard"
  grep -q "drainMinAgeMinutes" "$log" && t_ok "age-guard keep is explained" || t_fail "age-guard keep not explained"
  git -C "$r" config hygiene.drainMinAgeMinutes 0
  printf 'wip\n' > "$wtp/w2/wip.txt"
  git -C "$r" worktree lock --reason "agent busy" "$wtp/w3"
  ( cd "$r" && sh "$hyg" drain --dry-run >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "drain --dry-run exits 0"
  git -C "$r" rev-parse -q --verify refs/heads/w1 >/dev/null || t_fail "drain --dry-run deleted branch w1"
  [ -d "$wtp/w1" ] && [ -d "$wtp/w4" ] && t_ok "drain --dry-run removed nothing" \
    || t_fail "drain --dry-run removed a worktree"
  grep -q "w1" "$log" && t_ok "dry run lists the drainable worktree" || t_fail "dry run did not list w1"

  ( cd "$r" && sh "$hyg" drain --apply >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "drain --apply exits 0"
  [ ! -d "$wtp/w1" ] && t_ok "drain --apply removed the clean merged worktree" \
    || t_fail "drain --apply kept the clean merged worktree w1"
  git -C "$r" rev-parse -q --verify refs/heads/w1 >/dev/null \
    && t_fail "drain --apply kept the merged branch w1" \
    || t_ok "drain --apply deleted the merged branch w1"
  [ -f "$wtp/w2/wip.txt" ] && t_ok "drain --apply refused the dirty worktree" \
    || t_fail "drain --apply removed a DIRTY worktree"
  [ ! -d "$wtp/w4" ] && t_ok "drain --apply removed the second clean merged worktree (w4)" \
    || t_fail "drain --apply kept the clean merged worktree w4"
  [ -d "$wtp/w3" ] && t_ok "drain --apply refused the locked worktree" \
    || t_fail "drain --apply removed a LOCKED worktree"
  git -C "$r" worktree unlock "$wtp/w3"

  # Protects: custody of unique work after its upstream is deleted.
  # Detects: a native tr under Git Bash treating the slash as a path argument.
  # Needs: Git, sh and a SHA-256 tool; the PATH shim models native argument conversion.
  # Breadcrumb: hooks/common/hygiene.sh, hyg_preserve.
  unique_branch=fix/stable-rsa-pin
  t_hyg_branch "$r" gone-unique &&
    git -C "$r" branch -m gone-unique "$unique_branch" &&
    git -C "$r" push -q origin "$unique_branch" 2>/dev/null &&
    git -C "$r" branch -q --set-upstream-to="origin/$unique_branch" "$unique_branch" &&
    git -C "$r" push -q origin --delete "$unique_branch" 2>/dev/null &&
    git -C "$r" fetch -q --prune origin ||
    t_fail "could not build the slash-named unique branch fixture"
  unique_tip="$(git -C "$r" rev-parse "refs/heads/$unique_branch")"
  unique_short="$(git -C "$r" rev-parse --short "$unique_tip")"
  pres="$GG_T_TMPROOT/hyg-preserve"
  git -C "$r" config hygiene.preserveDir "$pres"
  shadow_bin="$GG_T_TMPROOT/hyg-shadow-bin"
  real_tr="$(command -v tr)"
  mkdir -p "$shadow_bin"
  cat > "$shadow_bin/tr" <<'EOF'
#!/bin/sh
if [ "$#" -eq 2 ] && [ "$1" = / ] && [ "$2" = - ]; then
  exec "$HYG_TEST_REAL_TR" 'C:/Program Files/Git/' -
fi
exec "$HYG_TEST_REAL_TR" "$@"
EOF
  chmod +x "$shadow_bin/tr"
  converted="$(printf '%s' "$unique_branch" | HYG_TEST_REAL_TR="$real_tr" "$shadow_bin/tr" / -)"
  [ "$converted" = "f-x----b-------p-n" ] && t_ok "native tr shim reproduces Git Bash path conversion" \
    || t_fail "native tr shim did not reproduce Git Bash path conversion"
  ( cd "$r" && PATH="$shadow_bin:$PATH" HYG_TEST_REAL_TR="$real_tr" sh "$hyg" drain --apply >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "drain preserves a unique branch with native tr on PATH"
  git -C "$r" rev-parse -q --verify "refs/heads/$unique_branch" >/dev/null \
    && t_ok "branch with unique commits is kept" || t_fail "branch with UNIQUE commits was deleted"
  bfile="$pres/$(basename "$r")/fix-stable-rsa-pin-$unique_short.bundle"
  if [ -f "$bfile" ] && git -C "$r" bundle verify "$bfile" >/dev/null 2>&1 &&
     git -C "$r" bundle list-heads "$bfile" | awk -v tip="$unique_tip" '$1 == tip { found = 1 } END { exit !found }'; then
    t_ok "slash-named branch has an exact-tip bundle with a portable slug"
  else t_fail "missing portable exact-tip bundle for the slash-named branch"; fi
  if [ -f "$bfile" ] && [ -f "$bfile.sha256" ] &&
     [ "$(awk '{print $1}' "$bfile.sha256")" = "$(t_hyg_sha256 "$bfile")" ]; then
    t_ok "bundle has a matching .sha256 sidecar"
  else t_fail "bundle .sha256 sidecar missing or wrong"; fi
  [ -z "$(git -C "$r" for-each-ref refs/git-guard-preserve)" ] \
    && t_ok "temporary preservation ref removed after bundling" \
    || t_fail "temporary preservation ref left behind"

  # --- preservation is fail-closed (squash/patch-equivalent work) ----------
  # pe-wt (in a worktree) and pe-br (upstream deleted on merge) are
  # cherry-picked onto main, so they are integrated by patch but NOT
  # ancestors: removal needs a verified bundle first.
  r3="$(t_hyg_repo)" || { t_fail "fixture r3"; return 0; }
  t_hyg_branch "$r3" pe-wt
  t_hyg_branch "$r3" pe-br
  (
    cd "$r3" || exit 1
    # Advance main first: replaying onto the SAME parent within one second
    # reproduces the identical commit (same tree, author, dates), which would
    # make the branch a plain ancestor and the test vacuous on a fast host.
    printf 'advance
' > advance.txt
    git add advance.txt && git commit -q -m "advance main" || exit 1
    git cherry-pick pe-wt pe-br >/dev/null 2>&1 || exit 1
    git push -q origin main pe-br 2>/dev/null || exit 1
    # Merged-and-deleted on GitHub: the upstream is gone after a prune.
    git branch -q --set-upstream-to=origin/pe-br pe-br || exit 1
    git push -q origin --delete pe-br 2>/dev/null || exit 1
    git fetch -q --prune origin || exit 1
    git worktree add -q "$wtp/pe-wt" pe-wt >/dev/null 2>&1 || exit 1
  ) || t_fail "could not build the patch-equivalent fixture"
  printf 'not a dir\n' > "$GG_T_TMPROOT/hyg-blocker"
  git -C "$r3" config hygiene.preserveDir "$GG_T_TMPROOT/hyg-blocker/sub"
  if git -C "$r3" merge-base --is-ancestor pe-wt main; then
    t_fail "fixture: pe-wt is an ancestor of main, so the bundle path is not exercised"
  else t_ok "fixture: pe-wt is patch-equivalent, not an ancestor"; fi
  ( cd "$r3" && sh "$hyg" drain --apply >"$log" 2>&1 )
  [ -d "$wtp/pe-wt" ] && t_ok "failed bundle: patch-equivalent worktree NOT removed" \
    || t_fail "worktree removed although its bundle could not be written"
  git -C "$r3" rev-parse -q --verify refs/heads/pe-wt >/dev/null \
    && t_ok "failed bundle: worktree branch NOT deleted" || t_fail "branch pe-wt deleted after a failed bundle"
  git -C "$r3" rev-parse -q --verify refs/heads/pe-br >/dev/null \
    && t_ok "failed bundle: stale branch NOT deleted" || t_fail "branch pe-br deleted after a failed bundle"
  grep -q "PRESERVE FAILED" "$log" && t_ok "failed bundle is reported" || t_fail "failed bundle not reported"
  pres3="$GG_T_TMPROOT/hyg-preserve3"
  git -C "$r3" config hygiene.preserveDir "$pres3"
  pe_tip="$(git -C "$r3" rev-parse pe-wt)"
  pe_short="$(git -C "$r3" rev-parse --short "$pe_tip")"
  pe_bundle="$pres3/$(basename "$r3")/pe-wt-$pe_short.bundle"
  # The Rust cleaner and drain must exclude one another from verification
  # through deletion. Exercise both deletion paths with a real busy directory.
  retention_lock="$(dirname "$pe_bundle")/.git-guard-retention.lock"
  mkdir -p "$retention_lock" || t_fail "fixture: cannot lock preservation"
  ( cd "$r3" && sh "$hyg" drain --apply >"$log" 2>&1 )
  if [ -d "$wtp/pe-wt" ] && [ ! -e "$pe_bundle" ] &&
     git -C "$r3" rev-parse -q --verify refs/heads/pe-br >/dev/null &&
     grep -q 'PRESERVE FAILED' "$log"; then
    t_ok "retention lock keeps both the worktree and stale branch"
  else t_fail "drain used a bundle while retention owned the folder"; fi
  rmdir "$retention_lock" || t_fail "drain stole the retention lock"
  # A valid unrelated bundle and matching checksum at the expected filename
  # do not protect the branch tip. The replacement must actually carry it.
  if mkdir -p "$(dirname "$pe_bundle")" && git -C "$r3" bundle create "$pe_bundle" main &&
     git -C "$r3" bundle verify -q "$pe_bundle" >/dev/null 2>&1; then
    printf '%s  %s\n' "$(t_hyg_sha256 "$pe_bundle")" "$(basename "$pe_bundle")" > "$pe_bundle.sha256"
  else
    t_fail "fixture: cannot seed the valid wrong-tip bundle"
  fi
  ( cd "$r3" && sh "$hyg" drain --apply >"$log" 2>&1 )
  [ ! -d "$wtp/pe-wt" ] && ! git -C "$r3" rev-parse -q --verify refs/heads/pe-br >/dev/null \
    && t_ok "with a writable preserve dir the patch-equivalent work is drained" \
    || t_fail "patch-equivalent work not drained once preservation can succeed"
  [ ! -e "$retention_lock" ] || t_fail "drain left the retention lock behind"
  if git -C "$r3" bundle list-heads "$pe_bundle" | awk -v tip="$pe_tip" '$1 == tip { found = 1 } END { exit !found }'; then
    t_ok "wrong-tip cache replaced with a bundle advertising the exact drained tip"
  else
    t_fail "patch-equivalent work drained without preserving its exact tip"
  fi
  [ "$(ls "$pres3"/*/pe-*.bundle 2>/dev/null | wc -l | tr -d ' ')" = "2" ] \
    && t_ok "both patch-equivalent tips were bundled before deletion" \
    || t_fail "expected 2 bundles for pe-wt and pe-br"
  gg_rmrepo "$r3"

  # Matching blob IDs do not establish a squash merge. Git tracks a file's
  # executable bit even on hosts where the working file mode is ignored.
  mode_r="$(t_hyg_repo)" || { t_fail "fixture mode-only"; return 0; }
  if (
    cd "$mode_r" || exit 1
    git config core.fileMode false && git checkout -q -b mode-only &&
      git update-index --chmod=+x README.md &&
      git commit -q -m "make README executable" && git checkout -q main &&
      git worktree add -q "$wtp/mode-only" mode-only &&
      [ "$(git rev-parse main:README.md)" = "$(git rev-parse mode-only:README.md)" ] &&
      git cherry origin/main mode-only | grep -q '^+' &&
      git diff --summary main mode-only | grep -q 'mode change 100644 => 100755'
  ); then
    ( cd "$mode_r" && sh "$hyg" drain --dry-run >"$log" 2>&1 ); rc=$?
    t_expect_rc 0 "$rc" "unmerged mode-only dry run exits 0"
    if grep 'mode-only' "$log" | grep -q 'commits not on'; then
      t_ok "drain retains an unmerged mode-only worktree"
    else
      t_fail "unmerged executable mode was judged integrated"
    fi
  else
    t_fail "fixture: expected equal blobs and a unique 100644 to 100755 change"
  fi
  gg_rmrepo "$mode_r"

  # --- review findings: detached worktrees, quoted names, ancestor -d ------
  r4="$(t_hyg_repo)" || { t_fail "fixture r4"; return 0; }
  git -C "$r4" config hygiene.preserveDir "$GG_T_TMPROOT/hyg-preserve4"
  # A clean detached worktree at an ancestor of the base drains (an empty
  # branch field used to shift the record and keep it forever).
  git -C "$r4" worktree add -q --detach "$wtp/det" main >/dev/null 2>&1
  # A branch whose only change is a non-ASCII, glob-like file name is NOT on
  # main: it must never be judged content-equivalent (quoted pathspec).
  (
    cd "$r4" || exit 1
    git checkout -q -b sq || exit 1
    printf 'cv\n' > "$(printf 'r\303\251sum\303\251[1].md')"
    git add -A && git commit -q -m "non-ascii file" || exit 1
    git checkout -q main
    git push -q origin sq 2>/dev/null || exit 1
    git branch -q --set-upstream-to=origin/sq sq || exit 1
    git push -q origin --delete sq 2>/dev/null || exit 1
    git fetch -q --prune origin || exit 1
  ) || t_fail "could not build the r4 fixture"
  # An ancestor of origin/main that is NOT merged into the (behind) local HEAD:
  # `branch -d` refuses, and the exact-tip delete must succeed with no bundle.
  (
    cd "$r4" || exit 1
    git checkout -q -b anc || exit 1
    printf 'a\n' > anc.txt && git add anc.txt && git commit -q -m "anc" || exit 1
    git checkout -q main
    git push -q origin anc:main 2>/dev/null || exit 1
    git fetch -q origin || exit 1
  ) || t_fail "could not build the ancestor fixture"
  ( cd "$r4" && sh "$hyg" drain --apply >"$log" 2>&1 )
  [ ! -d "$wtp/det" ] && t_ok "clean detached worktree at an ancestor is drained" \
    || t_fail "detached worktree was not drained"
  git -C "$r4" rev-parse -q --verify refs/heads/sq >/dev/null \
    && t_ok "unmerged non-ASCII/glob-named change is kept" || t_fail "unmerged non-ASCII branch was DELETED"
  if grep "content-equivalent" "$log" | grep -q "branch sq "; then
    t_fail "non-ASCII change judged content-equivalent"
  else t_ok "non-ASCII change not judged content-equivalent"; fi
  git -C "$r4" rev-parse -q --verify refs/heads/anc >/dev/null \
    && t_fail "ancestor branch kept although merged into origin/main" || t_ok "ancestor branch deleted although -d refused"
  ls "$GG_T_TMPROOT/hyg-preserve4"/*/anc-*.bundle >/dev/null 2>&1 \
    && t_fail "ancestor branch got a (full-history) bundle" || t_ok "ancestor branch needed no bundle"
  gg_rmrepo "$r4"

  # --- a signal ends drain: no removals after TERM, temp dir cleaned -------
  # (TERM, not INT: a background job in a non-interactive shell ignores INT.)
  r5="$(t_hyg_repo)" || { t_fail "fixture r5"; return 0; }
  git -C "$r5" worktree add -q --detach "$wtp/sig" main >/dev/null 2>&1
  tdir="$GG_T_TMPROOT/hyg-tmp5"; mkdir -p "$tdir"
  ( cd "$r5" && TMPDIR="$tdir" GIT_GUARD_HYGIENE_TEST_PAUSE=3 exec sh "$hyg" drain --apply >"$log" 2>&1 ) &
  dpid=$!
  sleep 1
  kill -TERM "$dpid" 2>/dev/null
  wait "$dpid"; rc=$?
  [ "$rc" -ne 0 ] && t_ok "TERM during drain exits non-zero (rc=$rc)" || t_fail "TERM during drain exited 0"
  [ -d "$wtp/sig" ] && t_ok "nothing removed after TERM" || t_fail "drain kept removing after TERM"
  [ -z "$(ls -A "$tdir" 2>/dev/null)" ] && t_ok "temp dir removed on TERM" || t_fail "temp dir left behind after TERM"
  gg_rmrepo "$r5"

  # --- exact-tip guards: a ref that moves after inspection is kept ---------
  r6="$(t_hyg_repo)" || { t_fail "fixture r6"; return 0; }
  (
    cd "$r6" || exit 1
    git branch mv                      # at C0, merged
    printf 'c1\n' > c1.txt && git add c1.txt && git commit -q -m c1 || exit 1
    git push -q origin main 2>/dev/null || exit 1
    git worktree add -q --detach "$wtp/mvwt" HEAD~1 >/dev/null 2>&1 || exit 1
  ) || t_fail "could not build the r6 fixture"
  c1="$(git -C "$r6" rev-parse main)"
  # Branch moves to another MERGED commit (C1) between inspection and delete:
  # `branch -d` would still delete it; the compare-and-delete must not.
  git -C "$r6" worktree lock --reason "hold" "$wtp/mvwt"
  ( cd "$r6" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=delete \
      GIT_GUARD_HYGIENE_TEST_HOOK="git branch -f mv $c1" \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  [ "$(git -C "$r6" rev-parse -q --verify refs/heads/mv)" = "$c1" ] \
    && t_ok "branch moved after inspection is kept (exact-tip delete)" \
    || t_fail "branch that MOVED after inspection was deleted"
  git -C "$r6" worktree unlock "$wtp/mvwt"
  # Worktree HEAD moves between inspection and removal: keep it.
  ( cd "$r6" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=remove \
      GIT_GUARD_HYGIENE_TEST_HOOK="git -C '$wtp/mvwt' checkout -q --detach $c1" \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  [ -d "$wtp/mvwt" ] && t_ok "worktree whose HEAD changed after inspection is kept" \
    || t_fail "worktree removed although its HEAD changed after inspection"
  grep -q "changed since inspection" "$log" && t_ok "changed worktree keep is explained" \
    || t_fail "changed worktree keep not explained"
  gg_rmrepo "$r6"

  # --- custody can change without a tip movement --------------------------
  r7="$(t_hyg_repo)" || { t_fail "fixture r7"; return 0; }
  git -C "$r7" branch late-checkout
  reviewed="$(git -C "$r7" rev-parse HEAD)"
  ( cd "$r7" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=delete \
      GIT_GUARD_HYGIENE_TEST_HOOK='git checkout -q late-checkout' \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  [ "$(git -C "$r7" rev-parse -q --verify refs/heads/late-checkout)" = "$reviewed" ] \
    && t_ok "same-tip branch checked out after inspection is retained" \
    || t_fail "drain deleted the newly checked-out same-tip branch"
  git -C "$r7" checkout -q main
  git -C "$r7" branch late-linked
  ( cd "$r7" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=delete \
      GIT_GUARD_HYGIENE_TEST_HOOK="git worktree add -q '$wtp/late-linked' late-linked" \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  [ "$(git -C "$r7" rev-parse -q --verify refs/heads/late-linked)" = "$reviewed" ] \
    && t_ok "same-tip branch newly registered in another worktree is retained" \
    || t_fail "drain deleted a branch newly registered in another worktree"
  git -C "$r7" worktree lock --reason 'active custody' "$wtp/late-linked"
  git -C "$r7" branch ignored-payload
  git -C "$r7" worktree add -q "$wtp/late-ignored" ignored-payload
  printf '*.cache\n' >> "$(git -C "$r7" rev-parse --absolute-git-dir)/info/exclude"
  ( cd "$r7" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=remove \
      GIT_GUARD_HYGIENE_TEST_HOOK="printf 'owned ignored bytes\\n' > '$wtp/late-ignored/new.cache'" \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  [ -f "$wtp/late-ignored/new.cache" ] && \
      [ "$(cat "$wtp/late-ignored/new.cache")" = 'owned ignored bytes' ] \
    && t_ok "ignored work appearing after inspection retains the worktree and bytes" \
    || t_fail "drain removed ignored work that appeared after inspection"
  git -C "$r7" worktree unlock "$wtp/late-linked"
  gg_rmrepo "$r7"

  # An unavailable/erroring final registration scan must never permit deletion.
  r8="$(t_hyg_repo)" || { t_fail "fixture r8"; return 0; }
  git -C "$r8" branch scan-failure
  reviewed="$(git -C "$r8" rev-parse HEAD)"
  scanbin="$GG_T_TMPROOT/scan-error-bin"; mkdir -p "$scanbin"
  realgrep="$(command -v grep)"
  printf '#!/bin/sh\ncase "$1" in -Fqx) exit 2 ;; esac\nexec "%s" "$@"\n' "$realgrep" > "$scanbin/grep"
  chmod +x "$scanbin/grep"
  ( cd "$r8" && PATH="$scanbin:$PATH" sh "$hyg" drain --apply >"$log" 2>&1 )
  [ "$(git -C "$r8" rev-parse -q --verify refs/heads/scan-failure)" = "$reviewed" ] \
    && t_ok "failed final checkout scan retains the reviewed branch" \
    || t_fail "final checkout scan failure allowed branch deletion"
  gg_rmrepo "$r8"

  # --- a branch under rebase or bisect is in use --------------------------
  # `git worktree list` prints such a worktree as "detached", so a scan of its
  # `branch` lines misses it. git's own `branch -d` (branch_checked_out) reads
  # rebase-merge/head-name, rebase-apply/head-name, rebase-merge/update-refs
  # and BISECT_START and refuses; drain must also keep these branches, both in
  # the inventory and at the delete, including when the rebase starts after
  # inspection at the same tip.
  r9="$(t_hyg_repo)" || { t_fail "fixture r9"; return 0; }
  (
    cd "$r9" || exit 1
    for c in c1 c2 c3; do
      printf '%s\n' "$c" > "$c.txt" && git add "$c.txt" && git commit -q -m "$c" || exit 1
    done
    git push -q origin main 2>/dev/null || exit 1
    git branch rebasing && git branch bisecting && git branch upd-top && git branch upd-mid HEAD~1 || exit 1
    git worktree add -q "$wtp/rebasing" rebasing || exit 1
    git worktree add -q "$wtp/bisecting" bisecting || exit 1
    git worktree add -q "$wtp/upd-top" upd-top || exit 1
    # `--exec false` stops the rebase after its first pick: no editor needed.
    git -C "$wtp/rebasing" rebase -q --exec false HEAD~1 >/dev/null 2>&1
    git -C "$wtp/bisecting" bisect start >/dev/null 2>&1 &&
      git -C "$wtp/bisecting" bisect bad >/dev/null 2>&1 &&
      git -C "$wtp/bisecting" bisect good HEAD~3 >/dev/null 2>&1 || exit 1
    exit 0
  ) || t_fail "could not build the r9 fixture"
  r9_tip="$(git -C "$r9" rev-parse main)"
  r9_mid="$(git -C "$r9" rev-parse main~1)"
  # rebase --update-refs (git 2.38+) is optional: older git has no such state.
  r9_upd=0
  if git -C "$wtp/upd-top" rebase -q --update-refs --exec false HEAD~2 >/dev/null 2>&1 ||
     [ -f "$(git -C "$wtp/upd-top" rev-parse --absolute-git-dir)/rebase-merge/update-refs" ]; then
    r9_upd=1
  fi
  # Oracle: git itself treats each as in use. If `branch -d` deleted one, the
  # fixture is not testing what it claims.
  for b in rebasing bisecting; do
    git -C "$r9" branch -d "$b" >/dev/null 2>&1 && t_fail "fixture: git branch -d deleted $b (not in use)"
  done
  if [ "$r9_upd" = "1" ]; then
    git -C "$r9" branch -d upd-mid >/dev/null 2>&1 && t_fail "fixture: git branch -d deleted upd-mid (not in use)"
  fi
  ( cd "$r9" && sh "$hyg" report >"$log" 2>&1 )
  if grep -Eq '^    (rebasing|bisecting)  \(' "$log"; then
    t_fail "branch under rebase/bisect counted as a stale branch"
  else t_ok "branch under rebase/bisect is not counted as stale"; fi
  ( cd "$r9" && sh "$hyg" drain --apply >"$log" 2>&1 )
  [ "$(git -C "$r9" rev-parse -q --verify refs/heads/rebasing)" = "$r9_tip" ] \
    && t_ok "branch under an in-progress rebase in a worktree is retained" \
    || t_fail "drain deleted a branch that a worktree is rebasing"
  [ "$(git -C "$r9" rev-parse -q --verify refs/heads/bisecting)" = "$r9_tip" ] \
    && t_ok "branch under an in-progress bisect in a worktree is retained" \
    || t_fail "drain deleted a branch that a worktree is bisecting"
  if [ "$r9_upd" = "1" ]; then
    [ "$(git -C "$r9" rev-parse -q --verify refs/heads/upd-mid)" = "$r9_mid" ] \
      && t_ok "branch listed in a rebase --update-refs is retained" \
      || t_fail "drain deleted a branch that rebase --update-refs will rewrite"
  else
    t_skip "git $(git --version | awk '{print $3}') has no rebase --update-refs"
  fi
  # Same tip, rebase started between inspection and delete (the delete hook).
  # The hook runs at every delete pause, so it is one-shot: it acts only while
  # the late-rebase worktree does not exist yet.
  git -C "$r9" branch late-rebase
  ( cd "$r9" && GIT_GUARD_HYGIENE_TEST_PAUSE_AT=delete \
      GIT_GUARD_HYGIENE_TEST_HOOK="[ -e '$wtp/late-rebase' ] || { git worktree add -q '$wtp/late-rebase' late-rebase && git -C '$wtp/late-rebase' rebase -q --exec false HEAD~1; }" \
      sh "$hyg" drain --apply >"$log" 2>&1 )
  r9_lgd="$(git -C "$wtp/late-rebase" rev-parse --absolute-git-dir 2>/dev/null)"
  if [ -n "$r9_lgd" ] && [ -d "$r9_lgd/rebase-merge" ]; then
    [ "$(git -C "$r9" rev-parse -q --verify refs/heads/late-rebase)" = "$r9_tip" ] \
      && t_ok "same-tip branch whose rebase started after inspection is retained" \
      || t_fail "drain deleted a same-tip branch whose rebase started after inspection"
  else
    t_fail "fixture: the delete hook did not leave late-rebase mid-rebase"
  fi
  for w in rebasing late-rebase upd-top; do git -C "$wtp/$w" rebase --abort >/dev/null 2>&1; done
  git -C "$wtp/bisecting" bisect reset >/dev/null 2>&1
  gg_rmrepo "$r9"

  # A rebase state file that exists but cannot be read (here a directory in
  # place of head-name) makes the in-use scan fail, and a failed scan must
  # keep the branch. Positive control: once the bad state is gone, the same
  # drain deletes the branch, so the scan failure is what kept it.
  r10="$(t_hyg_repo)" || { t_fail "fixture r10"; return 0; }
  git -C "$r10" branch scan-unreadable
  reviewed="$(git -C "$r10" rev-parse HEAD)"
  git -C "$r10" worktree add -q --detach "$wtp/badstate" main >/dev/null 2>&1
  r10_gd="$(git -C "$wtp/badstate" rev-parse --absolute-git-dir 2>/dev/null)"
  if [ -n "$r10_gd" ] && mkdir -p "$r10_gd/rebase-merge/head-name" &&
     ! sed -n p "$r10_gd/rebase-merge/head-name" >/dev/null 2>&1; then
    ( cd "$r10" && sh "$hyg" drain --apply >"$log" 2>&1 )
    [ "$(git -C "$r10" rev-parse -q --verify refs/heads/scan-unreadable)" = "$reviewed" ] \
      && t_ok "unreadable rebase state in a worktree retains the reviewed branch" \
      || t_fail "an unreadable rebase state file allowed branch deletion"
    rm -rf "$r10_gd/rebase-merge"
    ( cd "$r10" && sh "$hyg" drain --apply >"$log" 2>&1 )
    git -C "$r10" rev-parse -q --verify refs/heads/scan-unreadable >/dev/null \
      && t_fail "positive control: branch still kept once the rebase state was removed" \
      || t_ok "positive control: the same branch is deleted once the state is readable"
  else
    t_skip "this sed reads a directory without error; cannot fake an unreadable state file"
  fi
  gg_rmrepo "$r10"

  # --- an in-use scan that cannot see everything refuses the whole drain ---
  # When <common>/worktrees cannot be listed (a-r) or searched (a-x), or a
  # linked worktree's HEAD or rebase state cannot be read or searched, the
  # scan cannot know which branches are in use. drain must then treat every
  # branch as in use: delete nothing, exit non-zero and name the path, in a
  # dry run too (review of #60 at 322fa11).
  # Each fixture has a linked worktree mid-rebase on rb (merged, so drainable
  # by tip) and a merged bystander no worktree uses. Root ignores mode bits,
  # so these fixtures cannot deny it a read.
  if [ "$(id -u)" = "0" ]; then
    t_skip "running as root: chmod cannot deny a read, so the unreadable-scan fixtures cannot be built"
  else
    for fc in parent-a-r parent-a-x state-dir head-name wt-head; do
      t_hyg_fail_closed "$fc"
    done
    # Positive control: same fixture, normal modes, no worktree using rb.
    r12="$(t_hyg_fc_repo)" || { t_fail "fixture r12"; return 0; }
    git -C "$wtp/fc-rb" rebase --abort >/dev/null 2>&1
    git -C "$r12" worktree remove "$wtp/fc-rb" >/dev/null 2>&1
    ( cd "$r12" && sh "$hyg" drain --apply >"$log" 2>&1 ); rc=$?
    t_expect_rc 0 "$rc" "positive control: drain --apply exits 0 with every git dir readable"
    if git -C "$r12" rev-parse -q --verify refs/heads/rb >/dev/null; then
      t_fail "positive control: merged rb kept although no worktree uses it"
    else t_ok "positive control: merged rb is deleted once no worktree uses it"; fi
    gg_rmrepo "$r12"
  fi

  # --- a failing `git worktree list` shows git's own error ------------------
  # On dtm-p1gen9 (2026-11-22) a dry run in PC-AI refused with only "git
  # worktree list failed" and advice to restore permissions. The real cause
  # was an agent shell with GIT_CONFIG_COUNT set but GIT_CONFIG_VALUE_0
  # missing, which makes every git command exit 128. The refusal must still
  # delete nothing, and must now carry git's message so the cause is visible.
  r13="$(t_hyg_repo)" || { t_fail "fixture r13"; return 0; }
  git -C "$r13" branch gone-merged
  ( unset GIT_CONFIG_VALUE_0
    cd "$r13" && GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.gguardprobe sh "$hyg" drain --apply >"$log" 2>&1 ); rc=$?
  [ "$rc" -ne 0 ] && t_ok "broken GIT_CONFIG env: drain exits non-zero (rc=$rc)" || t_fail "broken GIT_CONFIG env: drain exited 0"
  if grep -q 'git: .*GIT_CONFIG_VALUE_0' "$log"; then
    t_ok "broken GIT_CONFIG env: the refusal shows git's error"
  else
    t_fail "broken GIT_CONFIG env: git's error is missing from the refusal"; head -c 2000 "$log" >&2
  fi
  git -C "$r13" rev-parse -q --verify refs/heads/gone-merged >/dev/null \
    && t_ok "broken GIT_CONFIG env: nothing removed" || t_fail "broken GIT_CONFIG env: a branch was removed"
  # Positive control: the same repo drains once the environment is sound.
  ( cd "$r13" && sh "$hyg" drain --apply >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "positive control: drain --apply exits 0 without the broken env"
  git -C "$r13" rev-parse -q --verify refs/heads/gone-merged >/dev/null \
    && t_fail "positive control: merged gone-merged kept with a sound env" || t_ok "positive control: merged gone-merged is deleted with a sound env"
  gg_rmrepo "$r13"

  # --- stale-branch dimension --------------------------------------------
  r2="$(t_hyg_repo)" || { t_fail "fixture r2"; return 0; }
  git -C "$r2" config hygiene.maxWorktrees 0
  git -C "$r2" config hygiene.maxStaleBranches 1
  git -C "$r2" branch merged-a
  git -C "$r2" branch merged-b
  t_hyg_branch "$r2" feat-two
  t_hyg_gg "$r2" "$log" push origin feat-two; rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "new-branch push refused over hygiene.maxStaleBranches (rc=$rc)"
  else t_fail "new-branch push NOT refused over the stale-branch limit"; fi
  grep -q "hygiene.maxStaleBranches" "$log" && t_ok "refusal names hygiene.maxStaleBranches" \
    || t_fail "refusal does not name hygiene.maxStaleBranches"
  ( cd "$r2" && sh "$hyg" drain --apply >/dev/null 2>&1 )
  t_hyg_gg "$r2" "$log" push origin feat-two; rc=$?
  t_expect_rc 0 "$rc" "after drain the same new-branch push succeeds (negative control)"

  # --- open-PR dimension (stubbed gh) --------------------------------------
  stub="$GG_T_TMPROOT/fake-gh"
  printf '#!/bin/sh\necho 9\n' > "$stub"; chmod +x "$stub"
  git -C "$r2" config hygiene.maxOpenPRs 5
  zero=0000000000000000000000000000000000000000
  tip="$(git -C "$r2" rev-parse HEAD)"
  printf 'refs/heads/pr-x %s refs/heads/pr-x %s\n' "$tip" "$zero" > "$GG_T_TMPROOT/refs-new"
  ( cd "$r2" && GIT_GUARD_HYGIENE_GH="$stub" sh "$GG_ROOT/hooks/pre-push" origin git@github.com:o/r.git \
      <"$GG_T_TMPROOT/refs-new" >"$log" 2>&1 ); rc=$?
  if [ "$rc" -ne 0 ]; then t_ok "new-branch push refused over hygiene.maxOpenPRs (rc=$rc)"
  else t_fail "new-branch push NOT refused over the open-PR limit"; fi
  grep -q "hygiene.maxOpenPRs" "$log" && t_ok "refusal names hygiene.maxOpenPRs" \
    || t_fail "refusal does not name hygiene.maxOpenPRs"
  printf '#!/bin/sh\nexit 1\n' > "$stub"
  ( cd "$r2" && GIT_GUARD_HYGIENE_GH="$stub" sh "$GG_ROOT/hooks/pre-push" origin git@github.com:o/r.git \
      <"$GG_T_TMPROOT/refs-new" >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "a failing/offline gh skips the PR dimension quietly"

  # --- global defaults: only when unset ------------------------------------
  fh="$(mktemp -d "$GG_T_TMPROOT/hyg-home.XXXXXX")"
  printf '[hygiene]\n\tmaxWorktrees = 7\n' > "$fh/.gitconfig"
  ( HOME="$fh" GIT_CONFIG_GLOBAL="$fh/.gitconfig" sh "$hyg" defaults >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "hygiene.sh defaults exits 0"
  gget() { HOME="$fh" GIT_CONFIG_GLOBAL="$fh/.gitconfig" git config --global --get "$1"; }
  [ "$(gget hygiene.maxWorktrees)" = "7" ] && t_ok "defaults keeps an existing hygiene.maxWorktrees" \
    || t_fail "defaults overwrote hygiene.maxWorktrees (got $(gget hygiene.maxWorktrees))"
  [ "$(gget hygiene.maxStaleBranches)" = "5" ] && t_ok "defaults sets hygiene.maxStaleBranches=5" \
    || t_fail "hygiene.maxStaleBranches not defaulted (got $(gget hygiene.maxStaleBranches))"
  [ "$(gget fetch.prune)" = "true" ] && t_ok "defaults sets fetch.prune=true" || t_fail "fetch.prune not set"
  [ -z "$(gget fetch.pruneTags)" ] && t_ok "defaults leaves fetch.pruneTags alone (local-only tags survive)" \
    || t_fail "defaults set fetch.pruneTags"
  HOME="$fh" GIT_CONFIG_GLOBAL="$fh/.gitconfig" git config --global --get-all hygiene.exemptLockPrefix \
    | grep -qx "vigil.fleet-build/" && t_ok "defaults seeds the infrastructure lock prefixes" \
    || t_fail "defaults did not seed hygiene.exemptLockPrefix"
  HOME="$fh" GIT_CONFIG_GLOBAL="$fh/.gitconfig" git config --global --get-all hygiene.exemptLockPrefix \
    | grep -qx "vigil.operator-build/" && t_ok "defaults seeds the operator-build lock prefix" \
    || t_fail "defaults did not seed vigil.operator-build/"
  [ -z "$(gget gc.worktreePruneExpire)" ] && t_ok "defaults leaves gc.worktreePruneExpire alone" \
    || t_fail "defaults changed gc.worktreePruneExpire"

  # --- O(1) squash integration and report fork-count guards ----------------
  # Protects: O(1) git invocations in hyg_integrated and single worktree-list /
  # config reads in hyg_report (the old 2*N per-file ls-tree loop spawned 50+
  # git processes on a 25-file squash merge, and report ran worktree list 3x).
  # Breadcrumb: hooks/common/hygiene.sh, hyg_integrated, hyg_measure, hyg_report.
  r14="$(t_hyg_repo)" || { t_fail "fixture r14"; return 0; }
  (
    cd "$r14" || exit 1
    printf 'base-mod\n' > keep-mod.txt
    printf 'to-delete\n' > del-me.txt
    git add keep-mod.txt del-me.txt && git commit -q -m "seed base files" || exit 1
    git push -q origin main 2>/dev/null || exit 1

    # 25-file 2-commit branch (adds, modifies, deletes, spaces in filenames).
    # Two commits ensure `git cherry` sees '+' and cannot shortcut as
    # patch-equivalent, forcing the squash content-equivalent path.
    git checkout -q -b sq25 || exit 1
    mkdir -p "dir with space"
    printf 'modified on branch\n' > keep-mod.txt
    git rm -q del-me.txt || exit 1
    printf 'spaced content\n' > "dir with space/file name.txt"
    i=1
    while [ "$i" -le 10 ]; do
      printf 'part1-%s\n' "$i" > "batch1_$i.txt"
      i=$((i + 1))
    done
    git add -A && git commit -q -m "sq25 part 1" || exit 1
    i=1
    while [ "$i" -le 12 ]; do
      printf 'part2-%s\n' "$i" > "batch2_$i.txt"
      i=$((i + 1))
    done
    git add -A && git commit -q -m "sq25 part 2" || exit 1

    # Advance main with an unrelated commit, then squash-merge sq25 onto main.
    git checkout -q main || exit 1
    printf 'unrelated\n' > main-only.txt
    git add main-only.txt && git commit -q -m "unrelated main commit" || exit 1
    git merge -q --squash sq25 >/dev/null 2>&1 && git commit -q -m "squash sq25" || exit 1
    git push -q origin main sq25 2>/dev/null || exit 1
    git branch -q --set-upstream-to=origin/sq25 sq25 || exit 1
    git push -q origin --delete sq25 2>/dev/null || exit 1
    git fetch -q --prune origin || exit 1
  ) || t_fail "could not build the r14 25-file squash fixture"
  if git -C "$r14" merge-base --is-ancestor sq25 origin/main; then
    t_fail "fixture r14: sq25 is an ancestor of origin/main"
  elif ! git -C "$r14" cherry origin/main sq25 | grep -q '^+'; then
    t_fail "fixture r14: sq25 is patch-equivalent (squash path would not run)"
  else
    t_ok "fixture r14: sq25 is a 25-file 2-commit squash merge (neither ancestor nor patch-equivalent)"
  fi

  git_shim="$GG_T_TMPROOT/hyg-git-shim"
  git_log="$GG_T_TMPROOT/hyg-git-calls.log"
  real_git="$(command -v git)"
  mkdir -p "$git_shim"
  cat > "$git_shim/git" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$HYG_TEST_GIT_LOG"
exec "$HYG_TEST_REAL_GIT" "$@"
EOF
  chmod +x "$git_shim/git"

  : > "$git_log"
  ( cd "$r14" && PATH="$git_shim:$PATH" HYG_TEST_REAL_GIT="$real_git" HYG_TEST_GIT_LOG="$git_log" \
      sh "$hyg" drain --dry-run >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "25-file squash drain --dry-run exits 0"
  if grep -q 'would remove branch sq25  (content-equivalent)' "$log"; then
    t_ok "25-file squash branch (adds, modifies, deletes, spaces) judged content-equivalent"
  else
    t_fail "25-file squash branch not judged content-equivalent ($(grep 'sq25' "$log" || true))"
  fi
  integ_calls="$(grep -Ec '(^| )(merge-base|cherry|diff-tree|ls-tree|diff)( |$)' "$git_log" || true)"
  ls_tree_calls="$(grep -Ec '(^| )ls-tree( |$)' "$git_log" || true)"
  if [ "$integ_calls" -le 6 ] && [ "$ls_tree_calls" -eq 0 ]; then
    t_ok "hyg_integrated ran in O(1) git calls for 25 files (calls=$integ_calls, ls-tree=$ls_tree_calls)"
  else
    t_fail "hyg_integrated did not run in O(1) git calls (calls=$integ_calls, ls-tree=$ls_tree_calls, want <=6 and 0)"
  fi

  # Negative control 1: diverge 1 of the 25 files on main -> must NOT be integrated.
  (
    cd "$r14" || exit 1
    printf 'diverged byte\n' > batch2_12.txt
    git add batch2_12.txt && git commit -q -m "diverge 1 file" || exit 1
    git push -q origin main 2>/dev/null || exit 1
  ) || t_fail "could not diverge 1 file in r14"
  ( cd "$r14" && sh "$hyg" drain --dry-run >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "diverged 25-file drain --dry-run exits 0"
  if grep 'branch sq25 ' "$log" | grep -q 'unique commits' && ! grep 'branch sq25 ' "$log" | grep -q 'content-equivalent'; then
    t_ok "negative control: diverging 1 of 25 files refuses content-equivalence"
  else
    t_fail "negative control: 1 diverged file still judged integrated ($(grep 'sq25' "$log" || true))"
  fi

  # Negative control 2: C-quoted control-char filename (tab) built via plumbing
  # so it runs identically on Linux and Windows NTFS. Even when branch and base
  # hold the exact same blob at the C-quoted path, integration stays unproven.
  (
    cd "$r14" || exit 1
    mb_sha="$(git rev-parse HEAD)"
    tab_ch="$(printf '\t')"
    b_ctrl="$(printf 'ctrl-data\n' | git hash-object -w --stdin)"
    b_norm="$(printf 'norm-data\n' | git hash-object -w --stdin)"
    t_c1="$({ git ls-tree "$mb_sha"; printf '100644 blob %s%shas%stab.txt\n' "$b_ctrl" "$tab_ch" "$tab_ch"; } | git mktree)"
    c_c1="$(printf 'add tab path\n' | git commit-tree "$t_c1" -p "$mb_sha")"
    t_c2="$({ git ls-tree "$t_c1"; printf '100644 blob %s%sctrl-peer.txt\n' "$b_norm" "$tab_ch"; } | git mktree)"
    c_c2="$(printf 'add peer path\n' | git commit-tree "$t_c2" -p "$c_c1")"
    git update-ref refs/heads/sq-ctrl "$c_c2" || exit 1
    # Advance origin/main with a single commit carrying the identical tree t_c2
    # plus one extra file so sq-ctrl is neither ancestor nor patch-equivalent.
    b_extra="$(printf 'extra\n' | git hash-object -w --stdin)"
    t_main="$({ git ls-tree "$t_c2"; printf '100644 blob %s%sctrl-main.txt\n' "$b_extra" "$tab_ch"; } | git mktree)"
    c_main="$(printf 'squash ctrl onto main\n' | git commit-tree "$t_main" -p "$mb_sha")"
    git update-ref refs/remotes/origin/main "$c_main" || exit 1
    git push -q origin sq-ctrl 2>/dev/null || exit 1
    git branch -q --set-upstream-to=origin/sq-ctrl sq-ctrl || exit 1
    git push -q origin --delete sq-ctrl 2>/dev/null || exit 1
    git fetch -q --prune origin || exit 1
    # Re-pin origin/main to c_main (fetch above pulled origin's older main).
    git update-ref refs/remotes/origin/main "$c_main" || exit 1
  ) || t_fail "could not build C-quoted control-char fixture in r14"
  ( cd "$r14" && sh "$hyg" drain --dry-run >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "C-quoted control-char drain --dry-run exits 0"
  if grep 'branch sq-ctrl ' "$log" | grep -q 'unique commits' && ! grep 'branch sq-ctrl ' "$log" | grep -q 'content-equivalent'; then
    t_ok "negative control: C-quoted control-char filename refuses content-equivalence"
  else
    t_fail "negative control: C-quoted control-char filename judged integrated ($(grep 'sq-ctrl' "$log" || true))"
  fi

  # Report fork-count assertion: `git worktree list` runs once (old code: 3x)
  # and `git config` at most once (old code: 8+), with live, exempt, and stale
  # items still reported accurately.
  r15="$(t_hyg_repo)" || { t_fail "fixture r15"; return 0; }
  git -C "$r15" config hygiene.exemptLockPrefix "vigil.fleet-build/"
  git -C "$r15" worktree add -q -b rep-live "$wtp/rep-live" >/dev/null 2>&1 || t_fail "worktree add rep-live"
  git -C "$r15" worktree add -q -b rep-exempt "$wtp/rep-exempt" >/dev/null 2>&1 || t_fail "worktree add rep-exempt"
  git -C "$r15" worktree lock --reason "vigil.fleet-build/pin" "$wtp/rep-exempt"
  git -C "$r15" branch rep-stale
  : > "$git_log"
  ( cd "$r15" && PATH="$git_shim:$PATH" HYG_TEST_REAL_GIT="$real_git" HYG_TEST_GIT_LOG="$git_log" \
      sh "$hyg" report >"$log" 2>&1 ); rc=$?
  t_expect_rc 0 "$rc" "hygiene report exits 0 under git fork-counter shim"
  wt_list_calls="$(grep -c '^worktree list ' "$git_log" || true)"
  cfg_calls="$(grep -c '^config ' "$git_log" || true)"
  if [ "$wt_list_calls" -eq 1 ]; then
    t_ok "hygiene report invokes git worktree list exactly once (got $wt_list_calls)"
  else
    t_fail "hygiene report invoked git worktree list $wt_list_calls times (want 1)"
  fi
  if [ "$cfg_calls" -le 1 ]; then
    t_ok "hygiene report invokes git config at most once (got $cfg_calls)"
  else
    t_fail "hygiene report invoked git config $cfg_calls times (want <= 1)"
  fi
  if grep -q 'rep-live' "$log" && grep -q '\[exempt\].*rep-exempt' "$log" && grep -q 'rep-stale' "$log"; then
    t_ok "hygiene report still lists live, exempt, and stale items accurately"
  else
    t_fail "hygiene report missed live, exempt, or stale items"
  fi
  git -C "$r15" worktree unlock "$wtp/rep-exempt"
  gg_rmrepo "$r14"; gg_rmrepo "$r15"

  rm -f "$log"
  gg_rmrepo "$r"; gg_rmrepo "$r2"
}
