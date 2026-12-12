#!/bin/sh
# Category 45 — the pre-push secret scan is bounded by what the destination
# already holds, also when the push names the destination by URL or through a
# remote whose pushurl is another spelling of its fetch URL.
#
# Why: on 2026-12-04 a push of a new branch to a remote with an ssh pushurl
# beside its https fetch URL (and a push by URL) matched no remote, so nothing
# but the reported old values was excluded. A new branch reports none, so the
# scan walked the newest 500 commits of history; one merge commit took 1.7 to
# 8.8 s, so such a push took 15 to 60+ minutes where a named push of the same
# two commits took 3.2 s. The fix maps the destination URL to the remote that
# fetches it after normalising the URL (scheme/SSH equivalence only for
# well-known single-namespace forges with git@ SSH userinfo, same-scheme
# host and scheme case for unauthenticated URLs elsewhere, and empty-authority
# file:/// local paths without encoding). Only unambiguous tracking namespaces
# can bound the scan.
#
# What must not change: every commit the destination may not hold is still
# scanned. A URL that only resembles a remote's (another owner, a longer name,
# a look-alike host, a userinfo trick, another port, a trailing "/.git"
# segment, an authority-bearing file:// URL, or non-forge SSH/SCP across
# schemes or users) must NOT match, and a destination no remote fetches still
# scans its history, now with a warning that says why. Test 40 keeps the
# cross-remote and foreign-pushurl controls.
#
# Commits are written with plumbing so no hook runs while building fixtures;
# the fake secret is assembled at run time by gg_fixture_fake_secret.
# shellcheck shell=sh

# t_ss_commit REPO PARENT FILE CONTENT-FILE MSG — commit FILE (bytes of
# CONTENT-FILE) on top of PARENT's tree (none for a root commit) without
# running any hook. Echoes the sha.
t_ss_commit() {
  ( cd "$1" || exit 1
    _blob="$(git hash-object -w "$4")" || exit 1
    if [ -n "$2" ]; then
      _tree="$( { git ls-tree "$2" | grep -v "	$3\$"; printf '100644 blob %s\t%s\n' "$_blob" "$3"; } | git mktree)" || exit 1
      printf '%s\n' "$5" | git commit-tree -p "$2" "$_tree"
    else
      _tree="$(printf '100644 blob %s\t%s\n' "$_blob" "$3" | git mktree)" || exit 1
      printf '%s\n' "$5" | git commit-tree "$_tree"
    fi )
}

# t_ss_check MSG TEST... — run a test command, record ok/FAIL under MSG.
t_ss_check() {
  _msg="$1"; shift
  if "$@"; then t_ok "$_msg"; else t_fail "$_msg"; fi
}
t_ss_not() { ! "$@" >/dev/null 2>&1; }
# t_ss_got N — the last t_ss_scan passed and handed the scanner exactly N commits.
t_ss_got() { [ "$t_ss_rc" = 0 ] && [ "$t_ss_count" = "$1" ]; }

# t_ss_scan REMOTE-ARG DEST-URL TIP [OLD] — run a copy of the real hook whose
# secret scanner only records its arguments, as git would for a push of TIP
# to refs/heads/feat (a new ref unless OLD is given). Sets t_ss_rc and
# t_ss_count (commits handed to the scanner; 0 when it was not called).
t_ss_scan() {
  rm -f "$t_ss_stub/scanned"
  printf 'refs/heads/feat %s refs/heads/feat %s\n' "$3" "${4:-$t_ss_zero}" > "$t_ss_stub/refs"
  ( cd "$t_ss_repo" && GG_SS_STUB="$t_ss_stub" sh "$t_ss_stub/hooks/pre-push" "$1" "$2" < "$t_ss_stub/refs" ) \
    > "$t_ss_stub/output" 2>&1
  t_ss_rc=$?
  t_ss_count=0
  if [ -f "$t_ss_stub/scanned" ]; then
    t_ss_count=$(( $(grep -c . "$t_ss_stub/scanned") - 1 ))   # minus --commits
  fi
}

t_case_prepush_scan_scope() {
  # Protects: a fast, still complete pushed-range secret scan for URL pushes and twin pushurls.
  # Detects: an unnecessary history walk for a safe tracking namespace, a look-alike URL
  #   or overlapping tracking refs being trusted, a lost warning, and a secret in a new commit passing.
  # Needs: local Git and the isolated scanner recorder; no network (remote hosts are never contacted).
  # Breadcrumb: hooks/pre-push git_guard_url_key, git_guard_destination_remotes, git_guard_scan_pushed.
  t_begin "45 pre-push: secret scan bounded by the destination's remote, URL and pushurl pushes"
  t_ss_dir="$(mktemp -d "$GG_T_TMPROOT/prepush45.XXXXXX")" || { t_fail "mktemp"; return 1; }
  t_ss_repo="$(gg_mktemp_repo)" || { t_fail "fixture repo could not be created"; return 1; }
  t_ss_zero=0000000000000000000000000000000000000000
  r="$t_ss_repo"; log="$t_ss_dir/push.log"

  # --- fixture: five published commits, then one new commit per branch -----
  git init -q --bare "$r.remote" || { t_fail "bare remote"; return 1; }
  base=""
  for i in 1 2 3 4 5; do
    printf 'line %s\n' "$i" > "$t_ss_dir/c.txt"
    base="$(t_ss_commit "$r" "$base" history.txt "$t_ss_dir/c.txt" "history $i")" || { t_fail "history commit $i"; return 1; }
  done
  (
    cd "$r" || exit 1
    git update-ref refs/heads/main "$base" &&
      git symbolic-ref HEAD refs/heads/main &&
      git remote add origin "$r.remote" &&
      git config core.hooksPath "$GG_ROOT/hooks" &&
      git push -q origin main >/dev/null 2>&1 &&
      git fetch -q origin
  ) || { t_fail "fixture: publish main to origin"; return 1; }
  fetch_url="$(git -C "$r" remote get-url origin)"
  printf 'clean\n' > "$t_ss_dir/clean.txt"
  clean="$(t_ss_commit "$r" "$base" clean.txt "$t_ss_dir/clean.txt" "one new clean commit")"
  mkdir -p "$t_ss_dir/leak"; gg_fixture_fake_secret "$t_ss_dir/leak"
  leak="$(t_ss_commit "$r" "$base" leak.js "$t_ss_dir/leak/leak.js" "new commit, made where no hook ran")"
  t_ss_check "fixture: origin/main tracks the five published commits" \
    [ "$(git -C "$r" rev-list --count refs/remotes/origin/main)" = 5 ]

  # Hosted forge, non-forge SSH/web, and local/file remotes that are never
  # contacted: their tracking refs are written directly, as a fetch would leave.
  (
    cd "$r" &&
      git remote add hub "https://GitHub.Com/Owner/Repo.git" &&
      git update-ref refs/remotes/hub/main "$base" &&
      git remote add lab "https://gitlab.com/Group/Sub/Repo.git" &&
      git update-ref refs/remotes/lab/main "$base" &&
      git remote add bb "https://bitbucket.org/Team/Repo.git" &&
      git update-ref refs/remotes/bb/main "$base" &&
      git remote add owner_only "https://github.com/Owner.git" &&
      git update-ref refs/remotes/owner_only/main "$base" &&
      git remote add srv_scp "git@myserver.example:team/repo.git" &&
      git update-ref refs/remotes/srv_scp/main "$base" &&
      git remote add srv_alice "alice@myserver.example:repo.git" &&
      git update-ref refs/remotes/srv_alice/main "$base" &&
      git remote add srv_ssh_alice "ssh://alice@myserver.example/srv/repo.git" &&
      git update-ref refs/remotes/srv_ssh_alice/main "$base" &&
      git remote add srv_web "https://web.example/team/repo.git" &&
      git update-ref refs/remotes/srv_web/main "$base" &&
      MSYS_NO_PATHCONV=1 git remote add posix_local "/abs/repo.git" &&
      git update-ref refs/remotes/posix_local/main "$base" &&
      MSYS_NO_PATHCONV=1 git remote add unc_local "//abs/repo.git" &&
      git update-ref refs/remotes/unc_local/main "$base" &&
      git remote add rel_localhost "localhost/abs/repo.git" &&
      git update-ref refs/remotes/rel_localhost/main "$base" &&
      git remote add win_drive "C:/repo" &&
      git update-ref refs/remotes/win_drive/main "$base" &&
      git remote add file_win_drive "file://C:/other" &&
      git update-ref refs/remotes/file_win_drive/main "$base"
  ) || { t_fail "fixture: test remotes"; return 1; }

  # Scanner recorder: the real hook, a stub scanner.
  t_ss_stub="$t_ss_dir/stub"
  mkdir -p "$t_ss_stub/hooks/common" &&
    cp "$GG_ROOT/hooks/pre-push" "$t_ss_stub/hooks/pre-push" &&
    cp "$GG_ROOT/VERSION" "$t_ss_stub/VERSION" || { t_fail "fixture: stub hook"; return 1; }
  cat > "$t_ss_stub/hooks/common/secret_scan.sh" <<'SH'
#!/bin/sh
printf '%s\n' "$@" > "$GG_SS_STUB/scanned"
SH
  expect_new="$(git -C "$r" rev-list "$clean" --not "$base")"

  # --- the destination is a remote's fetch URL: scan only the new commit ----
  t_ss_scan "$fetch_url" "$fetch_url" "$clean"
  t_expect_rc 0 "$t_ss_rc" "URL push to origin's fetch URL: clean new branch passes"
  t_ss_check "URL push to origin's fetch URL: scans only the 1 new commit (scanned $t_ss_count)" \
    [ "$t_ss_count" = 1 ]
  t_ss_check "URL push to origin's fetch URL: the scanned commit is the new one" \
    grep -qx "$expect_new" "$t_ss_stub/scanned"
  t_ss_check "URL push to a known remote: no unknown-history warning" \
    t_ss_not grep -q 'no configured remote fetches' "$t_ss_stub/output"

  # The same repository under the other spellings it is fetched and pushed by.
  for dest in "$fetch_url/" \
              "git@github.com:Owner/Repo.git" \
              "git@GITHUB.COM:Owner/Repo" \
              "ssh://git@github.com/Owner/Repo" \
              "git+ssh://git@github.com/Owner/Repo.git" \
              "ssh+git://git@github.com/Owner/Repo.git" \
              "https://user@github.com/Owner/Repo/" \
              "HTTPS://GITHUB.COM/Owner/Repo.git" \
              "http://github.com/Owner/Repo.git" \
              "git://github.com/Owner/Repo.git" \
              "git@gitlab.com:Group/Sub/Repo.git" \
              "ssh://git@gitlab.com/Group/Sub/Repo" \
              "git@bitbucket.org:Team/Repo.git" \
              "ssh://git@bitbucket.org/Team/Repo" \
              "HTTPS://WEB.EXAMPLE/team/repo.git" \
              "git@myserver.example:team/repo.git" \
              "alice@myserver.example:repo.git" \
              "file:///abs/repo.git" \
              "file:///abs/repo.git/" \
              "file://C:/other"; do
    t_ss_scan "$dest" "$dest" "$clean"
    t_ss_check "URL push to '$dest': scans only the 1 new commit (scanned $t_ss_count)" \
      t_ss_got 1
  done

  # --- a remote whose pushurl is another spelling of its fetch URL ----------
  git -C "$r" config remote.hub.pushurl "git@github.com:Owner/Repo.git"
  t_ss_scan hub "git@github.com:Owner/Repo.git" "$clean"
  t_ss_check "hub with an ssh pushurl twin: scans only the 1 new commit (scanned $t_ss_count)" \
    t_ss_got 1
  git -C "$r" config remote.origin.pushurl "$fetch_url/"
  t_ss_scan origin "$fetch_url/" "$clean"
  t_ss_check "origin with a pushurl twin: scans only the 1 new commit (scanned $t_ss_count)" \
    t_ss_got 1
  git -C "$r" config --unset remote.origin.pushurl

  # A pushurl to ANOTHER repository bounds nothing: the history is scanned.
  git -C "$r" config remote.hub.pushurl "https://github.com/Owner/Fork.git"
  t_ss_scan hub "https://github.com/Owner/Fork.git" "$clean"
  t_ss_check "hub with a pushurl to a fork: scans all 6 commits (scanned $t_ss_count)" \
    t_ss_got 6
  git -C "$r" config --unset remote.hub.pushurl

  # Non-forge SSH remote with an ssh:// pushurl must NOT borrow SCP history.
  git -C "$r" config remote.srv_scp.pushurl "ssh://git@myserver.example/team/repo.git"
  t_ss_scan srv_scp "ssh://git@myserver.example/team/repo.git" "$clean"
  t_ss_check "non-forge SCP remote with ssh:// pushurl: scans all 6 commits (scanned $t_ss_count)" \
    t_ss_got 6
  git -C "$r" config --unset remote.srv_scp.pushurl

  # --- look-alike destinations must not borrow any remote's history ---------
  for dest in "https://github.com/Other/Repo" \
              "https://github.com/Owner/Repo2" \
              "https://github.com/owner/repo" \
              "https://github.com.evil.example/Owner/Repo" \
              "https://github.com@evil.example/Owner/Repo" \
              "https://evil.example?@github.com/Owner/Repo" \
              "https://evil.example#@github.com/Owner/Repo" \
              'https://evil.example\@github.com/Owner/Repo' \
              "ssh://git@github.com:2222/Owner/Repo" \
              "git@github.com:/Owner/Repo" \
              "alice@github.com:Owner/Repo.git" \
              "ssh://alice@github.com/Owner/Repo" \
              "github.com:Owner/Repo.git" \
              "persistent-https::github.com/Owner/Repo" \
              "https://github.com/Owner/.git" \
              "https://github.com/Owner/.git/" \
              "git@github.com:Owner/.git" \
              "https://github.com/Owner/Repo/.git" \
              "https://github.com/Owner/Repo/.git/" \
              "git@github.com:Owner/Repo/.git" \
              "ssh://git@myserver.example/team/repo.git" \
              "https://myserver.example/team/repo.git" \
              "bob@myserver.example:repo.git" \
              "ssh://bob@myserver.example/repo.git" \
              "ssh://bob@myserver.example/srv/repo.git" \
              "http://web.example/team/repo.git" \
              "https://web.example/team/repo" \
              "https://web.example/team/repo.git/" \
              "https://user@web.example/team/repo.git" \
              "git@web.example:team/repo.git" \
              "ssh://git@web.example/team/repo.git" \
              "file://localhost/abs/repo.git" \
              "file:////abs/repo.git" \
              "file://C:/repo" \
              "C:/other" \
              "$fetch_url.git"; do
    t_ss_scan "$dest" "$dest" "$clean"
    t_ss_check "look-alike '$dest': scans all 6 commits (scanned $t_ss_count)" \
      t_ss_got 6
  done

  # Encoding is exact-match only. These fictitious locations are never contacted.
  encoded_url='file:///fixture/label%58.git'
  encoded_path='/fixture/label%58.git'
  (
    cd "$r" &&
      git config remote.fixture_encoded.url "$encoded_url" &&
      git config remote.fixture_encoded.fetch '+refs/heads/*:refs/remotes/fixture_encoded/*' &&
      git update-ref refs/remotes/fixture_encoded/main "$base"
  ) || { t_fail "encoded destination fixture"; return 1; }
  t_ss_scan "$encoded_path" "$encoded_path" "$clean"
  t_ss_check "encoded destination: different spelling preserves the full scan" t_ss_got 6
  t_ss_check "encoded destination: recorder sees the published fixture tip" \
    grep -qx "$base" "$t_ss_stub/scanned"
  t_ss_scan "$encoded_url" "$encoded_url" "$clean"
  t_ss_check "encoded destination: exact match scans just the new commit" t_ss_got 1
  t_ss_check "encoded destination: recorder sees the new commit" \
    grep -qx "$expect_new" "$t_ss_stub/scanned"
  git -C "$r" config remote.fixture_encoded.url "$encoded_path" || return 1
  t_ss_scan "$encoded_url" "$encoded_url" "$clean"
  t_ss_check "encoded destination: reverse comparison also preserves the full scan" t_ss_got 6
  git -C "$r" config --remove-section remote.fixture_encoded || return 1

  # Inert commits and the scanner recorder exercise tracking ownership without
  # any transfer. A branch-shaped child ref is ambiguous in both namespaces.
  (
    cd "$r" &&
      git config remote.fixture_parent.url "https://parent.invalid/project.git" &&
      git config remote.fixture_parent.fetch '+refs/heads/*:refs/remotes/fixture_parent/*' &&
      git config remote.fixture_parent/child.url "https://child.invalid/project.git" &&
      git config remote.fixture_parent/child.fetch '+refs/heads/*:refs/remotes/fixture_parent/child/*' &&
      git update-ref refs/remotes/fixture_parent/child/main "$base"
  ) || { t_fail "nested tracking fixture"; return 1; }
  t_ss_scan "https://parent.invalid/project.git" "https://parent.invalid/project.git" "$clean"
  t_ss_check "nested tracking: URL selection retains every ambiguous commit" t_ss_got 6
  t_ss_check "nested tracking: warning identifies unverified tracking history" \
    grep -Fq "configured tracking refs cannot establish the destination's history" "$t_ss_stub/output"
  t_ss_scan fixture_parent/child "https://child.invalid/project.git" "$clean"
  t_ss_check "nested tracking: named child also retains every ambiguous commit" t_ss_got 6
  if ! (
    git -C "$r" update-ref -d refs/remotes/fixture_parent/child/main "$base" &&
      git -C "$r" config --remove-section remote.fixture_parent/child &&
      git -C "$r" config --remove-section remote.fixture_parent
  ); then
    t_fail "remove nested tracking fixture"
    return 1
  fi

  if ! (
    git -C "$r" config remote.fixture_custom.url "https://custom.invalid/project.git" &&
      git -C "$r" config remote.fixture_custom.fetch '+refs/heads/*:refs/remotes/hub/*'
  ); then
    t_fail "custom tracking fixture"
    return 1
  fi
  t_ss_scan hub "https://GitHub.Com/Owner/Repo.git" "$clean"
  t_ss_check "custom tracking: another fetch refspec prevents history exclusion" t_ss_got 6
  git -C "$r" config --remove-section remote.fixture_custom || { t_fail "remove custom tracking fixture"; return 1; }

  # --- no remote fetches the destination: scan the history and say why -----
  t_ss_scan "$t_ss_dir/nowhere.git" "$t_ss_dir/nowhere.git" "$clean"
  t_ss_check "unknown destination: scans all 6 commits (scanned $t_ss_count)" \
    t_ss_got 6
  t_ss_check "unknown destination: warns with the reason" \
    grep -q 'no configured remote fetches this destination, so its history is unknown here' "$t_ss_stub/output"
  t_ss_check "unknown destination: the warning gives the commit count" \
    grep -q "scanning 6 commit(s) not in the old value(s) it reported" "$t_ss_stub/output"
  # The hook receives the raw destination, including possible credentials. The
  # stub never contacts it. Keep the count without emitting either placeholder.
  dest='https://git-guard-test-userinfo@unknown.invalid/repo?auth=git-guard-test-query'
  t_ss_scan "$dest" "$dest" "$clean"
  t_ss_check "unknown destination with userinfo: scans all commits and reports their count" \
    t_ss_got 6
  t_ss_check "unknown destination with userinfo: the warning retains the count" \
    grep -q "scanning 6 commit(s)" "$t_ss_stub/output"
  t_ss_check "unknown destination with userinfo: diagnostic omits raw URL credentials" \
    t_ss_not grep -Eq 'git-guard-test-userinfo|git-guard-test-query' "$t_ss_stub/output"
  # An update whose old value this clone has is bounded by it: no warning.
  t_ss_scan "$t_ss_dir/nowhere.git" "$t_ss_dir/nowhere.git" "$clean" "$base"
  t_ss_check "unknown destination, known old value: scans the 1 new commit (scanned $t_ss_count)" \
    t_ss_got 1
  t_ss_check "unknown destination, known old value: no warning" \
    t_ss_not grep -q 'no configured remote fetches' "$t_ss_stub/output"

  # --- real pushes: a secret in the new commit is still BLOCKED -------------
  ( cd "$r" && git push "$fetch_url" "$leak:refs/heads/leaky" >"$log" 2>&1 ); rc=$?
  t_ss_check "URL push of a new branch with a secret in its new commit is BLOCKED (rc=$rc)" [ "$rc" -ne 0 ]
  t_ss_check "URL push: the block names the new commit" grep -q "$leak" "$log"
  t_ss_check "URL push: nothing reached the remote" \
    t_ss_not git -C "$r.remote" rev-parse -q --verify refs/heads/leaky

  git -C "$r" config remote.origin.pushurl "$fetch_url/"
  ( cd "$r" && git push origin "$leak:refs/heads/leaky" >"$log" 2>&1 ); rc=$?
  git -C "$r" config --unset remote.origin.pushurl
  t_ss_check "pushurl-twin push of a new branch with a secret is BLOCKED (rc=$rc)" [ "$rc" -ne 0 ]
  t_ss_check "pushurl-twin push: the block names the new commit" grep -q "$leak" "$log"
  t_ss_check "pushurl-twin push: nothing reached the remote" \
    t_ss_not git -C "$r.remote" rev-parse -q --verify refs/heads/leaky

  git init -q --bare "$t_ss_dir/empty.git"
  ( cd "$r" && git push "$t_ss_dir/empty.git" "$leak:refs/heads/leaky" >"$log" 2>&1 ); rc=$?
  t_ss_check "push to a destination no remote fetches, secret in the new commit: BLOCKED (rc=$rc)" [ "$rc" -ne 0 ]
  t_ss_check "unknown-destination push: the block names the new commit" grep -q "$leak" "$log"
  t_ss_check "unknown-destination push: nothing reached the destination" \
    t_ss_not git -C "$t_ss_dir/empty.git" rev-parse -q --verify refs/heads/leaky

  # Authority-bearing file:// remote must NOT suppress scanning an unrelated
  # relative local path of the same suffix when pushing an older secret commit.
  clean_after_leak="$(t_ss_commit "$r" "$leak" clean2.txt "$t_ss_dir/clean.txt" "clean commit atop secret")"
  (
    cd "$r" &&
      git remote add file_localhost_leak "file://localhost/leak-target/repo.git" &&
      git update-ref refs/remotes/file_localhost_leak/main "$leak" &&
      mkdir -p "$r/localhost/leak-target" &&
      git init -q --bare "$r/localhost/leak-target/repo.git"
  ) || { t_fail "fixture: file:// authority collision push"; return 1; }
  ( cd "$r" && git push "localhost/leak-target/repo.git" "$clean_after_leak:refs/heads/leaky" >"$log" 2>&1 ); rc=$?
  t_ss_check "authority-bearing file:// remote does NOT skip scanning secret in relative local push (rc=$rc)" [ "$rc" -ne 0 ]
  t_ss_check "file:// collision guard: block names the older secret commit" grep -q "$leak" "$log"
  t_ss_check "file:// collision guard: nothing reached the relative bare repo" \
    t_ss_not git -C "$r/localhost/leak-target/repo.git" rev-parse -q --verify refs/heads/leaky
  rm -rf "$r/localhost"

  rm -rf "$r.remote" "$t_ss_dir"; gg_rmrepo "$r"
}
