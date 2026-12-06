#!/bin/sh
# Category 46 — on audit-only platforms the reserved-path scan lists what Git
# can see instead of walking the disk, and still catches everything that can
# reach a commit.
#
# Behaviour protected: under MSYS/Git Bash/Cygwin (forced here with MSYSTEM),
# nul-cleanup.sh runs no find walk; it makes one `git ls-files --cached
# --others --exclude-standard` listing and dispatches the reserved paths in it.
# Every BLOCK the walk produces it produces too, and it adds none: a tracked
# nonempty reserved file, a reserved directory with tracked content, and an
# unmerged reserved path (once) block; a tracked reserved path that is missing
# on disk, lies past a symlinked directory, or names a nested repository does
# not. Untracked visible paths are still reported. Ignored output is not
# visited at all. A listing that fails falls back to the walk, with a warning.
#
# Why: on dtm-p1gen9 the walk took 20 s of every commit in a 339k-entry
# checkout whose ignored logs/ held 275k entries, and on these platforms it
# can only warn about ignored paths. The listing takes under a second there.
#
# What a failure means: a reserved path that can be committed is no longer
# caught (or a harmless one now blocks), or the walk came back.
# shellcheck shell=sh

# Run nul-cleanup in audit-only mode; extra VAR=value words go before sh.
gg_vis_run() {
  gg_vis_dir=$1; gg_vis_log=$2; shift 2
  (cd "$gg_vis_dir" && env MSYSTEM=MINGW64 NUKENUL_MANDATORY=1 "$@" sh "$GG_ROOT/hooks/common/nul-cleanup.sh" >"$gg_vis_log" 2>&1)
}

# The lines that decide a commit: preserved or failed paths that block. The
# "(untracked or ignored; warning only)" form, WOULD_REMOVE, PRESERVED_SCOPE
# and WARN_ lines never block.
gg_vis_blocking() {
  grep -E '^(PRESERVED|ERROR)_[A-Z_]+: ' "$1" | grep -v '^PRESERVED_SCOPE: ' | LC_ALL=C sort
}

t_case_reserved_path_visible() {
  t_begin "46 reserved paths: audit-only scan lists Git-visible paths, blocks exactly like the walk"
  r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
  gg_vis_tmp="$(mktemp -d "$GG_T_TMPROOT/visible.XXXXXX")" || { t_fail "cannot allocate scratch"; return; }
  printf 'build/\n' > "$r/.gitignore"

  # Visible on every platform: untracked candidates, a reserved directory found
  # through the file below it, a nested repository, a worktree container, and
  # lookalikes that only the coarse pathspec matches.
  mkdir -p "$r/a" "$r/Con.d" "$r/config" "$r/worktrees/x"
  : > "$r/a/nul"
  printf 'notes\n' > "$r/Con.d/notes.txt"
  printf 'x\n' > "$r/config/settings.txt"
  : > "$r/console.log"
  : > "$r/worktrees/x/nul"
  git init -q "$r/sub"
  : > "$r/sub/nul"
  # Ignored output: a candidate the walk reports and 100 ordinary entries the
  # listing must never visit.
  mkdir -p "$r/build/out"
  : > "$r/build/out/PRN"
  gg_vis_i=0
  while [ "$gg_vis_i" -lt 100 ]; do : > "$r/build/out/f$gg_vis_i.o"; gg_vis_i=$((gg_vis_i + 1)); done

  # A failing rustc keeps these walks on the POSIX find scan (the Windows
  # walk) and skips a native compile per run; the tracked section below also
  # compares against the native inventory once.
  mkdir -p "$gg_vis_tmp/bin"
  printf '#!/bin/sh\nexit 7\n' > "$gg_vis_tmp/bin/rustc"
  chmod +x "$gg_vis_tmp/bin/rustc"
  gg_vis_run "$r" "$gg_vis_tmp/visible.log"; gg_vis_rc=$?
  gg_vis_run "$r" "$gg_vis_tmp/walk.log" GIT_GUARD_NUL_SCAN=walk PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_walk_rc=$?
  t_expect_rc 0 "$gg_vis_rc" "untracked-only fixture does not block"
  t_expect_rc "$gg_vis_walk_rc" "$gg_vis_rc" "listing and walk exit alike on untracked content"
  # Candidates are compared with the walk; the scope line is checked on the
  # listing only, since the native inventory (tracked section) prints none.
  gg_vis_missing=
  for gg_vis_line in \
    "WOULD_REMOVE_ZERO_BYTE (audit-only on this platform): $r/a/nul" \
    "PRESERVED_NONREGULAR (untracked or ignored; warning only): $r/Con.d"; do
    grep -qxF "$gg_vis_line" "$gg_vis_tmp/visible.log" || gg_vis_missing="$gg_vis_missing [$gg_vis_line]"
    grep -qxF "$gg_vis_line" "$gg_vis_tmp/walk.log" || gg_vis_missing="$gg_vis_missing [walk: $gg_vis_line]"
  done
  grep -qxF "PRESERVED_SCOPE: $r/worktrees" "$gg_vis_tmp/visible.log" || gg_vis_missing="$gg_vis_missing [worktrees scope]"
  if [ -z "$gg_vis_missing" ]; then
    t_ok "visible candidate and reserved directory reported like the walk; worktree container reported as a scope"
  else t_fail "expected report lines missing:$gg_vis_missing"; fi
  if grep -qF "$r/sub/nul" "$gg_vis_tmp/visible.log" || grep -qF "$r/worktrees/x" "$gg_vis_tmp/visible.log" ||
    grep -qF "$r/config" "$gg_vis_tmp/visible.log" || grep -qF "$r/console.log" "$gg_vis_tmp/visible.log"; then
    t_fail "a path inside a preserved scope, or a lookalike, was dispatched"
  else t_ok "nothing inside a preserved scope and no lookalike dispatched"; fi
  # Positive control: the walk does see the ignored candidate, the listing
  # does not visit ignored output at all.
  if grep -qxF "WOULD_REMOVE_ZERO_BYTE (audit-only on this platform): $r/build/out/PRN" "$gg_vis_tmp/walk.log" &&
    ! grep -qF "$r/build" "$gg_vis_tmp/visible.log"; then
    t_ok "ignored output: reported by the walk, never visited by the listing"
  else t_fail "ignored output handling differs from expectation (walk must report it, listing must not)"; fi

  # Work count: no find at all, and exactly one listing of untracked paths.
  (cd "$r" && MSYSTEM=MINGW64 sh -x "$GG_ROOT/hooks/common/nul-cleanup.sh" >"$gg_vis_tmp/trace.log" 2>&1)
  gg_vis_finds="$(grep -cE '^\+ (/usr/bin/find|find) ' "$gg_vis_tmp/trace.log" || true)"
  gg_vis_lists="$(grep -cE '^\+ git ls-files .*--others' "$gg_vis_tmp/trace.log" || true)"
  if [ "$gg_vis_finds" = 0 ] && [ "$gg_vis_lists" = 1 ]; then
    t_ok "audit-only scan: 0 find walks, 1 git listing"
  else t_fail "audit-only scan walked the disk (finds=$gg_vis_finds listings=$gg_vis_lists; want 0 and 1)"; fi

  # A listing that fails must fall back to the walk, loudly, with the same result.
  gg_vis_real_git="$(command -v git)"
  cat > "$gg_vis_tmp/bin/git" <<GG_VIS_GIT
#!/bin/sh
case " \$* " in *" --others "*) echo 'injected listing failure' >&2; exit 128 ;; esac
exec "$gg_vis_real_git" "\$@"
GG_VIS_GIT
  chmod +x "$gg_vis_tmp/bin/git"
  gg_vis_run "$r" "$gg_vis_tmp/fallback.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_fb_rc=$?
  # INVENTORY_* lines are the native inventory's own timing and differ per run.
  grep -v '^WARN_VISIBLE_INVENTORY:\|^injected listing failure\|^INVENTORY_' "$gg_vis_tmp/fallback.log" | LC_ALL=C sort > "$gg_vis_tmp/fallback.sorted"
  grep -v '^INVENTORY_' "$gg_vis_tmp/walk.log" | LC_ALL=C sort > "$gg_vis_tmp/walk.sorted"
  if [ "$gg_vis_fb_rc" = "$gg_vis_walk_rc" ] && grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/fallback.log" &&
    cmp -s "$gg_vis_tmp/fallback.sorted" "$gg_vis_tmp/walk.sorted"; then
    t_ok "failed listing falls back to the walk with a warning and the walk's output"
  else
    t_fail "failed listing did not fall back cleanly (rc=$gg_vis_fb_rc)"
    diff "$gg_vis_tmp/walk.sorted" "$gg_vis_tmp/fallback.sorted" >&2
  fi

  # A listing that exits 0 after printing a warning (e.g. git ls-files skipping
  # an unreadable directory under --others) must NOT mark inventory complete; it
  # must fall back to the walk with WARN_VISIBLE_INVENTORY.
  cat > "$gg_vis_tmp/bin/git" <<GG_VIS_GIT_WARN
#!/bin/sh
case " \$* " in *" --others "*) echo "warning: could not open directory 'locked/': Permission denied" >&2 ;; esac
exec "$gg_vis_real_git" "\$@"
GG_VIS_GIT_WARN
  chmod +x "$gg_vis_tmp/bin/git"
  gg_vis_run "$r" "$gg_vis_tmp/warn-fallback.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_wfb_rc=$?
  grep -v "^WARN_VISIBLE_INVENTORY:\|^warning: could not open directory\|^INVENTORY_" "$gg_vis_tmp/warn-fallback.log" | LC_ALL=C sort > "$gg_vis_tmp/warn-fallback.sorted"
  if [ "$gg_vis_wfb_rc" = "$gg_vis_walk_rc" ] && grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/warn-fallback.log" &&
    cmp -s "$gg_vis_tmp/warn-fallback.sorted" "$gg_vis_tmp/walk.sorted"; then
    t_ok "zero-exit listing warning falls back to the walk instead of marking inventory complete"
  else
    t_fail "zero-exit listing warning did not fall back cleanly (rc=$gg_vis_wfb_rc)"
    diff "$gg_vis_tmp/walk.sorted" "$gg_vis_tmp/warn-fallback.sorted" >&2
  fi
  rm -f "$gg_vis_tmp/bin/git"

  # Inaccessible tracked metadata on the regular Git-visible inventory path:
  # `$null` is indexable on Windows too. When `stat` reports Permission denied
  # (not ENOENT) for a tracked reserved path, --visible-candidates must refuse
  # to collapse inaccessible metadata into missing and must trigger fallback;
  # when the same path is genuinely missing on disk, the fast path succeeds.
  r_meta="$(gg_mktemp_repo)" || { t_fail "cannot create metadata fixture repository"; gg_rmrepo "$r"; rm -rf "$gg_vis_tmp"; return; }
  mkdir -p "$r_meta/locked"
  # shellcheck disable=SC2016  # $null is a literal reserved filename
  printf 'data\n' > "$r_meta/locked/\$null"
  # shellcheck disable=SC2016  # $null is a literal reserved filename
  git -C "$r_meta" add 'locked/$null'
  # shellcheck disable=SC2016  # $null is a literal reserved filename
  rm -f "$r_meta/locked/\$null"
  # Positive control: genuinely missing tracked reserved path stays on fast path.
  gg_vis_run "$r_meta" "$gg_vis_tmp/meta-missing.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_mm_rc=$?
  if [ "$gg_vis_mm_rc" = 0 ] && ! grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/meta-missing.log"; then
    t_ok "genuinely missing tracked \$null stays on fast Git-visible path without fallback"
  else
    t_fail "genuinely missing tracked \$null triggered unexpected failure or fallback (rc=$gg_vis_mm_rc)"
  fi
  # Negative test: stat reports Permission denied (inaccessible metadata).
  gg_vis_real_stat="$(command -v stat)"
  cat > "$gg_vis_tmp/bin/stat" <<GG_VIS_STAT
#!/bin/sh
for gg_vis_a do
  case "\$gg_vis_a" in */locked/'\$null')
    printf "stat: cannot stat '%s': Permission denied\n" "\$gg_vis_a" >&2
    exit 1 ;;
  esac
done
exec "$gg_vis_real_stat" "\$@"
GG_VIS_STAT
  chmod +x "$gg_vis_tmp/bin/stat"
  gg_vis_run "$r_meta" "$gg_vis_tmp/meta-denied.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_md_rc=$?
  rm -f "$gg_vis_tmp/bin/stat"
  if grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/meta-denied.log"; then
    t_ok "inaccessible tracked metadata (Permission denied) triggers fallback instead of silent skip"
  else
    t_fail "inaccessible tracked metadata was silently skipped without fallback (rc=$gg_vis_md_rc)"
  fi
  gg_rmrepo "$r_meta"

  # Tracked content needs `git add` of reserved names, which Git for Windows
  # refuses; these cases run on Linux/WSL (and in both CI Linux jobs).
  if gg_is_windows; then
    t_skip "tracked reserved-path cases need Linux/WSL (Git for Windows cannot index reserved names)"
    gg_rmrepo "$r"; rm -rf "$gg_vis_tmp"
    return
  fi
  mkdir -p "$r/docs" "$r/lib/aux" "$r/gone" "$r/real" "$r/linked" "$r/COM1"
  printf 'keep\n' > "$r/docs/con.txt"
  printf 'int x;\n' > "$r/lib/aux/mod.c"
  printf 'old\n' > "$r/gone/nul.txt"
  printf 'data\n' > "$r/linked/nul"
  git -C "$r" add -f docs/con.txt lib/aux/mod.c gone/nul.txt linked/nul
  # Missing on disk but still in the index (deleted, not staged).
  rm -f "$r/gone/nul.txt"
  # The parent became a symlink to a directory holding the same name: the walk
  # never descends through it, so neither may the listing.
  rm -rf "$r/linked"
  printf 'data\n' > "$r/real/nul"
  ln -s real "$r/linked"
  # A gitlink named like a device: a nested repository the walk prunes. The
  # gitlink target need not exist; the index records only its id.
  printf 'gitdir: elsewhere\n' > "$r/COM1/.git"
  git -C "$r" update-index --add --cacheinfo "160000,1111111111111111111111111111111111111111,COM1"
  # An untracked nested repository with a reserved name, holding a candidate.
  git init -q "$r/aux"
  : > "$r/aux/nul"
  # An unmerged reserved path: listed once per stage, reported once.
  printf 'ours\n' > "$r/aux.md"
  gg_vis_blob="$(git -C "$r" hash-object -w "$r/aux.md")"
  printf '100644 %s 1\taux.md\n100644 %s 2\taux.md\n100644 %s 3\taux.md\n' "$gg_vis_blob" "$gg_vis_blob" "$gg_vis_blob" |
    git -C "$r" update-index --index-info

  gg_vis_run "$r" "$gg_vis_tmp/visible.log"; gg_vis_rc=$?
  gg_vis_run "$r" "$gg_vis_tmp/walk.log" GIT_GUARD_NUL_SCAN=walk; gg_vis_walk_rc=$?
  t_expect_rc 1 "$gg_vis_rc" "tracked reserved content blocks under the listing"
  t_expect_rc "$gg_vis_walk_rc" "$gg_vis_rc" "listing and walk exit alike on tracked content"
  # The walk has two implementations (native Rust where rustc exists, POSIX
  # find otherwise); a failing rustc forces the POSIX one, as on Windows.
  printf '#!/bin/sh\nexit 7\n' > "$gg_vis_tmp/bin/rustc"
  chmod +x "$gg_vis_tmp/bin/rustc"
  rm -f "$gg_vis_tmp/bin/git"
  gg_vis_run "$r" "$gg_vis_tmp/find.log" GIT_GUARD_NUL_SCAN=walk PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_find_rc=$?
  t_expect_rc "$gg_vis_find_rc" "$gg_vis_rc" "listing and POSIX find walk exit alike on tracked content"
  gg_vis_blocking "$gg_vis_tmp/visible.log" > "$gg_vis_tmp/visible.blocking"
  gg_vis_blocking "$gg_vis_tmp/walk.log" > "$gg_vis_tmp/walk.blocking"
  gg_vis_blocking "$gg_vis_tmp/find.log" > "$gg_vis_tmp/find.blocking"
  if cmp -s "$gg_vis_tmp/visible.blocking" "$gg_vis_tmp/walk.blocking" &&
    cmp -s "$gg_vis_tmp/visible.blocking" "$gg_vis_tmp/find.blocking"; then
    t_ok "blocking lines identical to both walks ($(wc -l < "$gg_vis_tmp/visible.blocking" | tr -d ' ') lines)"
  else
    t_fail "blocking lines differ from a walk"
    diff "$gg_vis_tmp/walk.blocking" "$gg_vis_tmp/visible.blocking" >&2
    diff "$gg_vis_tmp/find.blocking" "$gg_vis_tmp/visible.blocking" >&2
  fi
  if grep -qxF "PRESERVED_NONEMPTY: $r/docs/con.txt" "$gg_vis_tmp/visible.blocking" &&
    grep -qxF "PRESERVED_NONREGULAR: $r/lib/aux" "$gg_vis_tmp/visible.blocking" &&
    [ "$(grep -cxF "PRESERVED_NONEMPTY: $r/aux.md" "$gg_vis_tmp/visible.blocking")" = 1 ]; then
    t_ok "tracked file, reserved directory and unmerged path (once) block"
  else t_fail "a tracked reserved path was missed or reported twice"; fi
  if grep -qF -e "$r/gone" -e "$r/linked" -e "$r/real" -e "$r/COM1" -e "$r/aux/" "$gg_vis_tmp/visible.blocking"; then
    t_fail "a path the walk never blocks on (missing, past a symlink, or a nested repository) blocked"
  else t_ok "missing, symlinked-parent and gitlink reserved paths do not block"; fi
  if grep -qxF "PRESERVED_SCOPE: $r/COM1" "$gg_vis_tmp/visible.log" && grep -qxF "PRESERVED_SCOPE: $r/aux" "$gg_vis_tmp/visible.log" &&
    ! grep -qF "$r/aux/nul" "$gg_vis_tmp/visible.log"; then
    t_ok "reserved-named gitlink and nested repository reported as PRESERVED_SCOPE, contents untouched"
  else t_fail "reserved-named gitlink or nested repository not treated as a preserved scope"; fi
  if ! grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/visible.log"; then
    t_ok "normal readable tracked fixture stays on fast Git-visible path (no fallback)"
  else t_fail "normal readable tracked fixture fell back unexpectedly"; fi

  # Inaccessible directory on the REGULAR Git-visible inventory path (non-root
  # POSIX): chmod 000, chmod 400 (git ls-files exits 0 with empty stderr!), and
  # ignored+force-added chmod 000/100 (git ls-files skips ignored dir with empty
  # stderr!). Every one must fail closed like the physical walk (exit 1 via
  # WARN_VISIBLE_INVENTORY -> walk -> --index-reserved -> ERROR_WORKER).
  if [ "$(id -u)" != 0 ]; then
    r_lock="$(gg_mktemp_repo)" || { t_fail "cannot create locked fixture repository"; gg_rmrepo "$r"; rm -rf "$gg_vis_tmp"; return; }
    mkdir -p "$r_lock/locked"
    printf 'secret\n' > "$r_lock/locked/nul.txt"
    git -C "$r_lock" add locked/nul.txt

    # 1. chmod 000 on non-ignored directory holding tracked reserved file.
    chmod 000 "$r_lock/locked"
    gg_vis_run "$r_lock" "$gg_vis_tmp/lock000.vis.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_l000_rc=$?
    gg_vis_run "$r_lock" "$gg_vis_tmp/lock000.walk.log" GIT_GUARD_NUL_SCAN=walk PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_l000_wrc=$?
    chmod 755 "$r_lock/locked"
    if [ "$gg_vis_l000_rc" = 1 ] && [ "$gg_vis_l000_rc" = "$gg_vis_l000_wrc" ] &&
      grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/lock000.vis.log" &&
      grep -qxF 'STAGED_RESERVED: locked/nul.txt' "$gg_vis_tmp/lock000.vis.log" &&
      grep -q '^ERROR_WORKER:' "$gg_vis_tmp/lock000.vis.log"; then
      t_ok "regular Git-visible path with chmod 000 locked/nul.txt fails closed like the walk (rc=1)"
    else
      t_fail "chmod 000 locked/nul.txt failed open or skipped fallback (vis_rc=$gg_vis_l000_rc walk_rc=$gg_vis_l000_wrc)"
      cat "$gg_vis_tmp/lock000.vis.log" >&2
    fi

    # 2. chmod 400 (readable, not searchable): git ls-files exits 0 with EMPTY
    # stderr, so --visible-candidates itself must detect the inaccessible dir
    # and fall back to the walk, matching its blocking output and exit status.
    chmod 400 "$r_lock/locked"
    gg_vis_run "$r_lock" "$gg_vis_tmp/lock400.vis.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_l400_rc=$?
    gg_vis_run "$r_lock" "$gg_vis_tmp/lock400.walk.log" GIT_GUARD_NUL_SCAN=walk PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_l400_wrc=$?
    chmod 755 "$r_lock/locked"
    gg_vis_blocking "$gg_vis_tmp/lock400.vis.log" > "$gg_vis_tmp/lock400.vis.blocking"
    gg_vis_blocking "$gg_vis_tmp/lock400.walk.log" > "$gg_vis_tmp/lock400.walk.blocking"
    if [ "$gg_vis_l400_rc" = 1 ] && [ "$gg_vis_l400_rc" = "$gg_vis_l400_wrc" ] &&
      grep -q '^INACCESSIBLE_DIR:' "$gg_vis_tmp/lock400.vis.log" &&
      grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/lock400.vis.log" &&
      [ -s "$gg_vis_tmp/lock400.vis.blocking" ] &&
      cmp -s "$gg_vis_tmp/lock400.vis.blocking" "$gg_vis_tmp/lock400.walk.blocking"; then
      t_ok "regular Git-visible path with chmod 400 locked/nul.txt fails closed like the walk (rc=1)"
    else
      t_fail "chmod 400 locked/nul.txt failed open or skipped fallback (vis_rc=$gg_vis_l400_rc walk_rc=$gg_vis_l400_wrc)"
      cat "$gg_vis_tmp/lock400.vis.log" >&2
    fi

    # 3. Ignored directory with force-added tracked reserved file + chmod 000
    # and chmod 100: git ls-files --others skips the ignored dir with ZERO
    # stderr, so --visible-candidates must catch both unsearchable and unreadable.
    printf 'ignored_locked/\n' > "$r_lock/.gitignore"
    mkdir -p "$r_lock/ignored_locked"
    printf 'secret\n' > "$r_lock/ignored_locked/nul.txt"
    git -C "$r_lock" rm -q -f locked/nul.txt
    git -C "$r_lock" add -f ignored_locked/nul.txt
    for gg_vis_mode in 000 100; do
      chmod "$gg_vis_mode" "$r_lock/ignored_locked"
      gg_vis_run "$r_lock" "$gg_vis_tmp/ign${gg_vis_mode}.vis.log" PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_im_rc=$?
      gg_vis_run "$r_lock" "$gg_vis_tmp/ign${gg_vis_mode}.walk.log" GIT_GUARD_NUL_SCAN=walk PATH="$gg_vis_tmp/bin:$PATH"; gg_vis_im_wrc=$?
      chmod 755 "$r_lock/ignored_locked"
      if [ "$gg_vis_im_rc" = 1 ] && [ "$gg_vis_im_rc" = "$gg_vis_im_wrc" ] &&
        grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/ign${gg_vis_mode}.vis.log" &&
        grep -qxF 'STAGED_RESERVED: ignored_locked/nul.txt' "$gg_vis_tmp/ign${gg_vis_mode}.vis.log" &&
        grep -q '^ERROR_WORKER:' "$gg_vis_tmp/ign${gg_vis_mode}.vis.log"; then
        t_ok "ignored+tracked chmod $gg_vis_mode ignored_locked/nul.txt fails closed like the walk (rc=1)"
      else
        t_fail "ignored+tracked chmod $gg_vis_mode failed open or skipped fallback (vis_rc=$gg_vis_im_rc walk_rc=$gg_vis_im_wrc)"
        cat "$gg_vis_tmp/ign${gg_vis_mode}.vis.log" >&2
      fi
    done

    # 4. Positive control: once readable and file genuinely deleted on disk,
    # the fast Git-visible path succeeds with 0 find walks and no fallback.
    rm -f "$r_lock/ignored_locked/nul.txt"
    (cd "$r_lock" && MSYSTEM=MINGW64 PATH="$gg_vis_tmp/bin:$PATH" sh -x "$GG_ROOT/hooks/common/nul-cleanup.sh" >"$gg_vis_tmp/lock-ctrl.trace" 2>&1); gg_vis_ctrl_rc=$?
    gg_vis_ctrl_finds="$(grep -cE '^\+ (/usr/bin/find|find) ' "$gg_vis_tmp/lock-ctrl.trace" || true)"
    if [ "$gg_vis_ctrl_rc" = 0 ] && [ "$gg_vis_ctrl_finds" = 0 ] &&
      ! grep -q '^WARN_VISIBLE_INVENTORY:' "$gg_vis_tmp/lock-ctrl.trace"; then
      t_ok "positive control: readable dir with genuinely missing tracked nul.txt stays on fast path (0 finds, rc=0)"
    else
      t_fail "positive control fell back or failed (rc=$gg_vis_ctrl_rc finds=$gg_vis_ctrl_finds)"
    fi
    gg_rmrepo "$r_lock"
  else
    t_skip "chmod 000/400/100 inaccessible-directory cases need a non-root user"
  fi
  gg_rmrepo "$r"
  rm -rf "$gg_vis_tmp"
}
