#!/bin/sh
#
# git-guard installer — IDEMPOTENT, REVERSIBLE, cross-platform (Git-Bash / WSL /
# Linux / macOS).
#
# DEFAULT MODE (since PR-4): installs a VERSIONED, IMMUTABLE release.
#   `git archive <tag>` materializes the tagged tree into
#   ~/.local/share/git-guard/<tag>/ (never mutated once written), an atomic
#   symlink-swap points ~/.local/share/git-guard/current -> that version dir,
#   and ~/.git-hooks (and the docs symlinks) point at `current`. A `git-guard
#   update --to <tag>` later just re-runs this and flips `current` — every
#   consuming repo's hooks change in one atomic rename, never a half-installed
#   state, and a `git checkout`/branch switch in the git-guard WORKING CHECKOUT
#   has no effect on any installed hooks (that is the bug this closes: hooks
#   used to be a live symlink into the checkout).
#
# LEGACY MODE (--dev-symlink, opt-in only): the pre-PR-4 behavior — symlink
# ~/.git-hooks straight at THIS checkout's hooks/ directory, so hook behavior
# tracks whatever is checked out live. Only for git-guard's OWN development
# loop (iterating on hooks/qa_gate.sh and wanting immediate effect without a
# tag+install round-trip). Never use this on a host whose repos you don't want
# to silently re-hook on every `git checkout`/`git pull` in this working tree.
#
# What `--to <tag>` does (re-running is safe — it converges, never duplicates):
#   1. Verify <tag> exists in THIS checkout's history; resolve its commit.
#   2. Materialize (git archive | tar -x) into a temp dir, then atomically
#      `mv` it into ~/.local/share/git-guard/<tag>/ (skipped if that version
#      dir already exists with a matching commit marker; refuses to clobber a
#      mismatched one).
#   3. Carry forward the persistent local rules overlay
#      (~/.local/share/git-guard/qa-gate.conf.local, if present) into the
#      newly materialized version's hooks/common/qa-gate.conf.local, so a
#      `--rules-dir` overlay survives every future `update`.
#   4. Atomically swap ~/.local/share/git-guard/current -> the version dir
#      (temp symlink + `mv -T`, which is an atomic rename over the existing
#      `current` symlink — see flip_current() for why plain `mv` is NOT safe
#      here without -T).
#   5. Symlink ~/.git-hooks -> ~/.local/share/git-guard/current/hooks (only
#      needs doing once; idempotent thereafter since `current`'s TARGET moves,
#      not the ~/.git-hooks symlink itself).
#   6. git config --global core.hooksPath ~/.git-hooks (account-wide).
#   7. Symlink ~/.agents/QA_TOOLING.md, ~/.agents/GIT_COMMIT_SAFETY.md ->
#      ~/.local/share/git-guard/current/docs/*  (originals backed up once).
#   7b. Set recommended GLOBAL git config keys that are still unset
#      (fetch.prune, worktree.guessRemote, rerere.enabled, hygiene.maxWorktrees,
#      hygiene.maxStaleBranches, hygiene.exemptLockPrefix); --no-git-defaults
#      skips. --uninstall leaves these keys in place.
#   8. With --rules-dir DIR: write `rules_dir=DIR` into the PERSISTENT overlay
#      (~/.local/share/git-guard/qa-gate.conf.local) AND copy it into the
#      just-materialized version dir immediately, so it takes effect now
#      (not just on the next update).
#
# With no --to and no --dev-symlink, the default is `--to v$(cat VERSION)` —
# i.e. "install the version this checkout itself declares", which must exist
# as a tag reachable from this checkout.
#
# Usage:
#   ./install.sh [--to <tag>] [--store <dir>] [--rules-dir <abs-path>]
#                [--hooks-link <path>] [--no-git-defaults] [--dry-run | --announce-only <agent>]
#   ./install.sh --dev-symlink [--rules-dir <abs-path>] [--hooks-link <path>] [--dry-run]
#   ./install.sh --uninstall            # restore the pre-git-guard backup
#   ./install.sh --status               # delegate to: bin/git-guard status
#
# SAFETY: this MUTATES the live machine's global git hooks. It is intentionally
# NOT run by bootstrap automatically on first clone — invoke it deliberately.
# The real->symlink swap of ~/.git-hooks is the one sensitive step; the backup
# makes it fully reversible (--uninstall).

set -u

# Git Bash: run Git Bash's own POSIX tools, not native Windows coreutils that a
# PATH may list first (their mv has no -T, which flip_current needs). Located
# with parameter expansion only, since dirname may itself be a shadowing tool.
# PowerShell callers pass a native `C:\...\install.sh`, so `\` separates too.
case "$0" in *[/\\]*) gg_self_dir=${0%[/\\]*} ;; *) gg_self_dir=. ;; esac
# shellcheck source=tools/posix-tool-path.sh disable=SC1091
. "$gg_self_dir/tools/posix-tool-path.sh"
gg_posix_tool_path

GG_ROOT="$(cd "$(dirname "$0")" && pwd)"
GG_HOOKS="$GG_ROOT/hooks"
GG_DOCS="$GG_ROOT/docs"
HOME_HOOKS="${GIT_GUARD_HOOKS_LINK:-$HOME/.git-hooks}"
AGENTS_DIR="$HOME/.agents"
STORE_ROOT="${GIT_GUARD_STORE:-$HOME/.local/share/git-guard}"
DRY=0
UNINSTALL=0
DEV_SYMLINK=0
RULES_DIR=""
TO_TAG=""
ANNOUNCE_ONLY=""
WINDOWS_NATIVE_LINKS=0
WINDOWS_LINK_TRANSACTION=""
GIT_DEFAULTS=1

while [ $# -gt 0 ]; do
  case "$1" in
    --to) TO_TAG="${2:-}"; shift 2 ;;
    --store) STORE_ROOT="${2:-}"; shift 2 ;;
    --rules-dir) RULES_DIR="${2:-}"; shift 2 ;;
    --hooks-link) HOME_HOOKS="${2:-}"; shift 2 ;;
    --dev-symlink) DEV_SYMLINK=1; shift ;;
    --dry-run) DRY=1; shift ;;
    --announce-only)
      case "${2:-}" in ''|-*|*[!A-Za-z0-9_.-]*) echo 'expected an agent id' >&2; exit 2 ;; esac
      ANNOUNCE_ONLY="$2"; shift 2 ;;
    --no-git-defaults) GIT_DEFAULTS=0; shift ;;
    --uninstall) UNINSTALL=1; shift ;;
    --status) exec sh "$GG_ROOT/bin/git-guard" status ;;
    -h|--help) sed -n '2,60p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "git-guard install: unknown arg '$1'" >&2; exit 2 ;;
  esac
done

if [ -n "$ANNOUNCE_ONLY" ]; then
  case "$TO_TAG" in ''|-*|*[!A-Za-z0-9_.-]*) echo 'announcement requires --to <release-tag>' >&2; exit 2 ;; esac
  if [ "$DRY$UNINSTALL$DEV_SYMLINK" != 000 ]; then
    echo 'use --announce-only separately from dry-run, uninstall or dev mode' >&2
    exit 2
  fi
fi

run() { if [ "$DRY" = "1" ]; then echo "  DRY: $*"; else eval "$*"; fi }
ln_symlink() {  # $1 target, $2 linkname — portable, idempotent
  tgt="$1"; lnk="$2"
  if [ -L "$lnk" ] && [ "$(readlink "$lnk" 2>/dev/null)" = "$tgt" ]; then
    echo "  ok (already linked): $lnk -> $tgt"; return 0
  fi
  if ! run "ln -sfn \"$tgt\" \"$lnk\""; then
    [ "$WINDOWS_NATIVE_LINKS" = "0" ] || native_link_error "$lnk"
    return 2
  fi
  if [ "$DRY" = "0" ] && [ "$WINDOWS_NATIVE_LINKS" = "1" ] && [ ! -L "$lnk" ]; then
    native_link_error "$lnk"
    return 2
  fi
  echo "  linked: $lnk -> $tgt"
}

# vnc_dead_state STATE: 0 when a process state letter means terminated. Z is a zombie
# (exited, not yet reaped: under a container PID 1 that does not reap orphans, a
# grandchild timeout killed stays Z); X is EXIT_DEAD, the instant while its parent reaps
# it (x on older kernels). R, S, D and the rest are alive, and so is an empty state that
# could not be read (fail closed). Counting Z, and then X, as a survivor refused a
# working timeout (autopilot review of #119; vigil-utils #1503/#1505 found X).
vnc_dead_state() {
  case "$1" in Z|X|x) return 0 ;; *) return 1 ;; esac
}

# vnc_alive PID: 0 when PID is a process that is still running. kill -0 also succeeds for
# a zombie, so the state from /proc/PID/stat (else ps) decides.
vnc_alive() {
  kill -0 "$1" 2>/dev/null || return 1
  if [ -r "/proc/$1/stat" ]; then
    vnc_state="$(sed 's/.*) //' "/proc/$1/stat" 2>/dev/null | cut -c1)"
  else
    vnc_state="$(ps -o stat= -p "$1" 2>/dev/null | tr -d ' ' | cut -c1)"
  fi
  ! vnc_dead_state "$vnc_state"
}

# verify_native_containment: timeout(1) accepts -k and, at the deadline, stops a child
# AND its descendant (the process group), as identity.sh gg_verify_native relies on.
verify_native_containment() {
  timeout -k 1 5 true >/dev/null 2>&1 || return 1
  vnc_dir="$(mktemp -d "${TMPDIR:-/tmp}/gg-vnc.XXXXXX")" || return 1
  # shellcheck disable=SC2016  # the $! and $1 belong to the generated script
  printf '#!/bin/sh\nsleep 60 &\necho $! > "$1/gc"\nsleep 60\n' > "$vnc_dir/tree"
  chmod +x "$vnc_dir/tree"
  timeout -k 1 1 "$vnc_dir/tree" "$vnc_dir" </dev/null >/dev/null 2>&1
  vnc_rc=$?
  sleep 1
  vnc_gc="$(cat "$vnc_dir/gc" 2>/dev/null || :)"
  vnc_ok=1
  [ "$vnc_rc" -eq 124 ] || [ "$vnc_rc" -eq 137 ] || vnc_ok=0
  if [ -z "$vnc_gc" ]; then vnc_ok=0
  elif vnc_alive "$vnc_gc"; then kill "$vnc_gc" 2>/dev/null; vnc_ok=0
  fi
  rm -rf "$vnc_dir"
  [ "$vnc_ok" = 1 ]
}

native_link_error() {
  echo "git-guard install: native Windows symlink required at '$1'; refusing a copied file/directory." >&2
  echo "  Enable Windows Developer Mode or grant native symlink privileges, then retry." >&2
}

# Where a real (non-link) $1 is moved aside: <path>.pre-git-guard-backup, or,
# when that already holds an earlier original, <path>.pre-git-guard-backup.<UTC
# timestamp>. A backup is never overwritten or deleted. Why: a stale real
# ~/.git-hooks next to an existing backup used to be left in place (or refused
# on Windows), so the host kept running a legacy pre-push (Carbon, 2026-11-05).
backup_dest() {
  bd="$1.pre-git-guard-backup"
  if [ -e "$bd" ] || [ -L "$bd" ]; then
    bd_stamp="$(date -u +%Y%m%dT%H%M%SZ)"
    bd="$1.pre-git-guard-backup.$bd_stamp"
    bd_n=1
    while [ -e "$bd" ] || [ -L "$bd" ]; do
      bd="$1.pre-git-guard-backup.$bd_stamp.$bd_n"
      bd_n=$((bd_n + 1))
    done
  fi
  printf '%s' "$bd"
}

backup_once() {  # $1 path [$2 destination] -> move a real $1 aside (see backup_dest)
  p="$1"; bk="${2:-}"
  if [ -e "$p" ] && [ ! -L "$p" ]; then
    [ -n "$bk" ] || bk="$(backup_dest "$p")"
    run "mv \"$p\" \"$bk\"" && echo "  backed up: $p -> $bk"
  fi
}
HOOKS_BACKUP_DEST=""

# Snapshot only the four links/files this installer may replace. Native links
# are copied before promotion so rollback needs atomic renames, not fresh
# symlink privileges after a failure. Original hook directories use the existing
# backup_once move rather than an unbounded recursive copy.
snapshot_windows_link() {
  snapshot_path="$1"; snapshot_key="$2"
  if [ -L "$snapshot_path" ]; then
    cp -P "$snapshot_path" "$WINDOWS_LINK_TRANSACTION/$snapshot_key" || return 2
  elif [ -f "$snapshot_path" ]; then
    cp -p "$snapshot_path" "$WINDOWS_LINK_TRANSACTION/$snapshot_key" || return 2
  elif [ -d "$snapshot_path" ] && [ "$snapshot_key" = "hooks" ]; then
    # The marker records where backup_once will move the directory, so a
    # rollback moves that exact copy back, timestamped or not.
    HOOKS_BACKUP_DEST="$(backup_dest "$snapshot_path")"
    printf '%s\n' "$HOOKS_BACKUP_DEST" > "$WINDOWS_LINK_TRANSACTION/$snapshot_key.directory" || return 2
  elif [ -e "$snapshot_path" ]; then
    echo "git-guard install: refusing to replace unexpected non-link directory/type at '$snapshot_path'." >&2
    return 2
  else
    : > "$WINDOWS_LINK_TRANSACTION/$snapshot_key.absent"
  fi
}

begin_windows_link_transaction() {
  [ "$WINDOWS_NATIVE_LINKS" = "1" ] && [ "$DRY" = "0" ] || return 0
  mkdir -p "$STORE_ROOT" || return 2
  WINDOWS_LINK_TRANSACTION="$(mktemp -d "$STORE_ROOT/.install-rollback.XXXXXX")" || return 2
  snapshot_windows_link "$STORE_ROOT/current" current \
    && snapshot_windows_link "$HOME_HOOKS" hooks \
    && snapshot_windows_link "$AGENTS_DIR/QA_TOOLING.md" qa \
    && snapshot_windows_link "$AGENTS_DIR/GIT_COMMIT_SAFETY.md" safety \
    || { echo "git-guard install: could not preserve original links; current/config are untouched." >&2; return 2; }
  trap rollback_windows_links 0
}

restore_windows_link() {
  restore_path="$1"; restore_key="$2"
  if [ -L "$WINDOWS_LINK_TRANSACTION/$restore_key" ] || [ -f "$WINDOWS_LINK_TRANSACTION/$restore_key" ]; then
    mv -T "$WINDOWS_LINK_TRANSACTION/$restore_key" "$restore_path" || return 2
  elif [ -f "$WINDOWS_LINK_TRANSACTION/$restore_key.directory" ]; then
    restore_backup="$(cat "$WINDOWS_LINK_TRANSACTION/$restore_key.directory")" || return 2
    [ -n "$restore_backup" ] || restore_backup="$restore_path.pre-git-guard-backup"
    [ ! -L "$restore_path" ] || rm -f "$restore_path" || return 2
    if [ ! -e "$restore_path" ]; then
      mv "$restore_backup" "$restore_path" || return 2
    fi
  elif [ -f "$WINDOWS_LINK_TRANSACTION/$restore_key.absent" ]; then
    if [ -L "$restore_path" ] || [ -f "$restore_path" ]; then
      rm -f "$restore_path" || return 2
    elif [ -e "$restore_path" ]; then
      echo "git-guard install: unexpected rollback destination preserved at '$restore_path'." >&2
      return 2
    fi
  fi
}

rollback_windows_links() {
  trap - 0
  [ -n "$WINDOWS_LINK_TRANSACTION" ] || return 0
  rollback_failed=0
  restore_windows_link "$STORE_ROOT/current" current || rollback_failed=1
  restore_windows_link "$HOME_HOOKS" hooks || rollback_failed=1
  restore_windows_link "$AGENTS_DIR/QA_TOOLING.md" qa || rollback_failed=1
  restore_windows_link "$AGENTS_DIR/GIT_COMMIT_SAFETY.md" safety || rollback_failed=1
  if [ "$rollback_failed" = "1" ]; then
    echo "git-guard install: rollback incomplete; original snapshots retained at $WINDOWS_LINK_TRANSACTION." >&2
  else
    echo "git-guard install: restored original current/hooks/docs after installation failure." >&2
    finish_windows_link_transaction
  fi
}

finish_windows_link_transaction() {
  [ -n "$WINDOWS_LINK_TRANSACTION" ] || return 0
  finished_transaction="$WINDOWS_LINK_TRANSACTION"
  WINDOWS_LINK_TRANSACTION=""
  trap - 0
  # Only these installer-created, non-recursive snapshots/markers are removed.
  rm -f "${finished_transaction:?}"/* && rmdir "$finished_transaction" \
    || echo "git-guard install: completed transaction snapshots retained at $finished_transaction." >&2
  return 0
}

publish_windows_hooks_config() {
  # Match Git's documented --global destination choice, including an explicit
  # GIT_CONFIG_GLOBAL and the XDG-only case. An included read origin is not
  # necessarily the global file to which Git writes.
  config_destination="${GIT_CONFIG_GLOBAL-$HOME/.gitconfig}"
  if [ "${GIT_CONFIG_GLOBAL+x}" != x ] && [ ! -e "$config_destination" ]; then
    xdg_destination="${XDG_CONFIG_HOME:-$HOME/.config}/git/config"
    [ ! -f "$xdg_destination" ] || config_destination="$xdg_destination"
  fi
  [ -n "$config_destination" ] || { echo 'git-guard install: empty global config destination.' >&2; return 2; }
  if ! command -v pwsh >/dev/null 2>&1 || ! command -v cygpath >/dev/null 2>&1; then
    echo 'git-guard install: PowerShell7 and cygpath required to preserve Windows config security.' >&2
    return 2
  fi
  config_git="$(command -v git)"
  [ ! -f "$config_git.exe" ] || config_git="$config_git.exe"
  config_git="$(cygpath -am "$config_git")" || return 2
  config_destination="$(cygpath -am "$config_destination")" || return 2
  config_hooks="$(cygpath -am "$HOME_HOOKS")" || return 2
  if [ "$DRY" = "1" ]; then
    echo "  DRY: publish core.hooksPath with preserved Windows config security"
    return 0
  fi
  set -- -NoLogo -NoProfile -NonInteractive -File "$GG_ROOT/tools/windows/set-hooks-config.ps1" \
    -GitExecutable "$config_git" -ConfigPath "$config_destination" -HooksPath "$config_hooks"
  if [ "$GIT_DEFAULTS" = "1" ] && [ -f "$GG_HOOKS/common/hygiene.sh" ]; then
    config_defaults="$(cygpath -am "$GG_HOOKS/common/hygiene.sh")" || return 2
    config_shell="$(cygpath -am /usr/bin/sh.exe)" || return 2
    set -- "$@" -DefaultsScript "$config_defaults" -GitShell "$config_shell"
  fi
  pwsh "$@"
}

if [ "$UNINSTALL" = "1" ]; then
  echo "git-guard uninstall"
  # Remove our symlink, restore the backup if present.
  if [ -L "$HOME_HOOKS" ]; then run "rm -f \"$HOME_HOOKS\""; echo "  removed symlink: $HOME_HOOKS"; fi
  if [ -e "${HOME_HOOKS}.pre-git-guard-backup" ]; then
    run "mv \"${HOME_HOOKS}.pre-git-guard-backup\" \"$HOME_HOOKS\""; echo "  restored: $HOME_HOOKS"
  fi
  for d in QA_TOOLING.md GIT_COMMIT_SAFETY.md; do
    if [ -L "$AGENTS_DIR/$d" ]; then run "rm -f \"$AGENTS_DIR/$d\""; fi
    if [ -e "$AGENTS_DIR/$d.pre-git-guard-backup" ]; then run "mv \"$AGENTS_DIR/$d.pre-git-guard-backup\" \"$AGENTS_DIR/$d\""; fi
  done
  echo "  NOTE: core.hooksPath left as-is ($(git config --global core.hooksPath 2>/dev/null || echo unset)); reset manually if desired."
  echo "  NOTE: materialized versions under $STORE_ROOT are left in place; remove that directory manually if you want a full teardown."
  echo "uninstall complete."
  exit 0
fi

# MSYS defaults to copying a symlink target. That cannot implement the atomic
# version switch, and native Windows consumers must be able to follow our links.
# Require native creation in child tools, preserving unrelated MSYS options.
# nativestrict fails when privileges/filesystem support are unavailable instead
# of silently installing copies. POSIX hosts retain their existing behavior.
case "$(uname -s 2>/dev/null || echo)" in
  MINGW*|MSYS*)
    WINDOWS_NATIVE_LINKS=1
    msys_options="$(printf '%s\n' "${MSYS:-}" | awk '{ for (i=1; i<=NF; i++) if ($i !~ /^winsymlinks(:|$)/) printf "%s ", $i }')"
    MSYS="${msys_options}winsymlinks:nativestrict"
    export MSYS
    ;;
esac

echo "git-guard install (root: $GG_ROOT)"
[ "$DRY" = "1" ] && echo "  (dry run — no changes will be made)"

# ------------------------------------------------------------------------
# Materialize + atomically point ~/.git-hooks at a VERSIONED, IMMUTABLE copy
# (default). --dev-symlink opts back into the pre-PR-4 live-checkout symlink.
# ------------------------------------------------------------------------
# qa_verify_materialized_tree — the ONE gate between "files got extracted" and
# "this tree is trustworthy enough to ever become `current`". Runs against a
# tree BEFORE it is moved into place (materialize_version's tmp_dir) and again
# against an already-materialized $ver_dir on the idempotent fast path, so a
# tree that was corrupted or truncated AFTER materialization (disk error,
# manual tampering) is also caught rather than trusted forever once the commit
# marker matches. $1 = tree root to check. Prints specifics to stderr and
# returns 2 on the first failure; the caller must leave `current` untouched.
qa_verify_materialized_tree() {
  t="$1"
  if [ ! -e "$t/hooks/pre-commit" ]; then
    echo "git-guard install: VERIFY FAILED — $t/hooks/pre-commit is missing." >&2
    return 2
  fi
  if [ ! -x "$t/hooks/pre-commit" ]; then
    echo "git-guard install: VERIFY FAILED — $t/hooks/pre-commit exists but is not executable." >&2
    return 2
  fi
  if ! sh -n "$t/hooks/pre-commit" 2>/tmp/gg-verify-err.$$; then
    echo "git-guard install: VERIFY FAILED — $t/hooks/pre-commit does not parse as sh:" >&2
    cat /tmp/gg-verify-err.$$ >&2; rm -f /tmp/gg-verify-err.$$
    return 2
  fi
  rm -f /tmp/gg-verify-err.$$
  # A candidate using bounded attestation must prove the exact runtime and actual
  # OS containment that hooks/common/identity.sh will select before promotion.
  # Old releases have no such prerequisite. Selection mirrors identity.sh
  # (gg_verify_rows + gg_resolve_rust_worker):
  #   1. Explicit GIT_GUARD_IDENTITY_WORKER_BIN (when mode != python) -> Rust worker.
  #   2. POSIX with gg_native_runner() -> verify_native_containment (no Python/uv).
  #   3. Windows (or worker-only release):
  #      a. Auto-discovered Rust worker (candidate release build, $HOME or
  #         $USERPROFILE .local/share/git-guard/bin) when mode != python ->
  #         validate THAT binary with --check-runtime (fail closed, no Python fallback).
  #      b. Otherwise -> validate identity_worker.py via offline uv + Python.
  identity_sh="$t/hooks/common/identity.sh"
  identity_has_rust=0
  identity_has_native=0
  identity_is_windows=0
  if [ -f "$identity_sh" ]; then
    if grep -q 'gg_resolve_rust_worker()' "$identity_sh"; then identity_has_rust=1; fi
    if grep -q 'gg_native_runner()' "$identity_sh"; then identity_has_native=1; fi
  fi
  case "$(uname -s 2>/dev/null || :)" in
    MINGW*|MSYS*|CYGWIN*|Windows_NT) identity_is_windows=1 ;;
  esac
  if [ "$identity_has_rust" = 1 ] &&
     [ -n "${GIT_GUARD_IDENTITY_WORKER_BIN:-}" ] &&
     [ "${GIT_GUARD_IDENTITY_WORKER_MODE:-}" != "python" ]; then
    if [ ! -f "$GIT_GUARD_IDENTITY_WORKER_BIN" ] || [ ! -x "$GIT_GUARD_IDENTITY_WORKER_BIN" ]; then
      echo "git-guard install: VERIFY FAILED — GIT_GUARD_IDENTITY_WORKER_BIN '$GIT_GUARD_IDENTITY_WORKER_BIN' is missing or not executable; current is untouched." >&2
      return 2
    fi
    if ! "$GIT_GUARD_IDENTITY_WORKER_BIN" --check-runtime; then
      echo "git-guard install: VERIFY FAILED — selected Rust identity worker '$GIT_GUARD_IDENTITY_WORKER_BIN' failed --check-runtime; current is untouched." >&2
      return 2
    fi
  elif [ "$identity_has_native" = 1 ] && [ "$identity_is_windows" = 0 ]; then
    if ! verify_native_containment; then
      echo 'git-guard install: VERIFY FAILED — timeout(1) with -k that stops a whole process tree is required for signature verification; current is untouched.' >&2
      return 2
    fi
  elif [ -f "$identity_sh" ] &&
       { [ "$identity_has_rust" = 1 ] || grep -q 'identity_worker.py' "$identity_sh"; }; then
    identity_rust_worker=""
    if [ "$identity_has_rust" = 1 ] && [ "${GIT_GUARD_IDENTITY_WORKER_MODE:-}" != "python" ]; then
      identity_rust_name="git-guard-identity-worker"
      if [ "$identity_is_windows" = 1 ]; then identity_rust_name="git-guard-identity-worker.exe"; fi
      identity_rust_cand="$t/tools/git-guard-identity-worker/target/release/$identity_rust_name"
      if [ -f "$identity_rust_cand" ] && [ -x "$identity_rust_cand" ]; then
        identity_rust_worker="$identity_rust_cand"
      fi
      if [ -z "$identity_rust_worker" ] && [ -n "${HOME:-}" ]; then
        identity_rust_cand="$HOME/.local/share/git-guard/bin/$identity_rust_name"
        if [ -f "$identity_rust_cand" ] && [ -x "$identity_rust_cand" ]; then
          identity_rust_worker="$identity_rust_cand"
        fi
      fi
      if [ -z "$identity_rust_worker" ] && [ -n "${USERPROFILE:-}" ]; then
        identity_up="$USERPROFILE"
        if command -v cygpath >/dev/null 2>&1; then
          identity_up="$(cygpath -u "$identity_up" 2>/dev/null || printf '%s' "$identity_up")"
        fi
        identity_rust_cand="$identity_up/.local/share/git-guard/bin/$identity_rust_name"
        if [ -f "$identity_rust_cand" ] && [ -x "$identity_rust_cand" ]; then
          identity_rust_worker="$identity_rust_cand"
        fi
      fi
    fi
    if [ -n "$identity_rust_worker" ]; then
      if ! "$identity_rust_worker" --check-runtime; then
        echo "git-guard install: VERIFY FAILED — selected Rust identity worker '$identity_rust_worker' failed --check-runtime; current is untouched." >&2
        return 2
      fi
    elif grep -q 'identity_worker.py' "$identity_sh"; then
      identity_worker="$t/hooks/common/identity_worker.py"
      if [ ! -f "$identity_worker" ] || ! command -v uv >/dev/null 2>&1; then
        echo 'git-guard install: VERIFY FAILED — identity_worker.py, uv and existing Python are required; current is untouched.' >&2
        return 2
      fi
      if command -v cygpath >/dev/null 2>&1; then identity_worker="$(cygpath -aw "$identity_worker")"; fi
      identity_python_request='>=3.10'
      case "$(uname -s 2>/dev/null || :)" in Darwin) identity_python_request='>=3.13' ;; esac
      if ! uv run --offline --no-project --no-config --no-python-downloads \
           --python "$identity_python_request" python -I -S -B "$identity_worker" --check-runtime; then
        echo 'git-guard install: VERIFY FAILED — offline signature containment runtime unavailable; current is untouched.' >&2
        return 2
      fi
    else
      echo 'git-guard install: VERIFY FAILED — no usable identity worker runtime found; current is untouched.' >&2
      return 2
    fi
  fi
  if [ ! -e "$t/hooks/common/qa_gate.sh" ]; then
    echo "git-guard install: VERIFY FAILED — $t/hooks/common/qa_gate.sh is missing." >&2
    return 2
  fi
  if ! sh -n "$t/hooks/common/qa_gate.sh" 2>/tmp/gg-verify-err.$$; then
    echo "git-guard install: VERIFY FAILED — $t/hooks/common/qa_gate.sh does not parse as sh:" >&2
    cat /tmp/gg-verify-err.$$ >&2; rm -f /tmp/gg-verify-err.$$
    return 2
  fi
  rm -f /tmp/gg-verify-err.$$
  # qa_gate.sh sources its interpreter rule; a release that does must carry it.
  if grep -q 'qa_python.sh' "$t/hooks/common/qa_gate.sh" 2>/dev/null; then
    if [ ! -f "$t/hooks/common/qa_python.sh" ] || ! sh -n "$t/hooks/common/qa_python.sh"; then
      echo 'git-guard install: VERIFY FAILED — qa_gate.sh needs hooks/common/qa_python.sh, which is missing or malformed.' >&2
      return 2
    fi
  fi
  # qa_gate.sh invokes fleet_policy.sh; a release that does must carry it.
  if grep -q 'fleet_policy.sh' "$t/hooks/common/qa_gate.sh" 2>/dev/null; then
    if [ ! -f "$t/hooks/common/fleet_policy.sh" ] || ! sh -n "$t/hooks/common/fleet_policy.sh"; then
      echo 'git-guard install: VERIFY FAILED — qa_gate.sh needs hooks/common/fleet_policy.sh, which is missing or malformed.' >&2
      return 2
    fi
  fi
  # Old releases have no framework dispatcher. A release that references it
  # must carry the helper before current can be changed, including re-use of
  # an existing materialized version directory.
  if grep -q 'precommit-provider.sh' "$t/hooks/pre-commit" "$t/hooks/pre-push" 2>/dev/null; then
    if [ ! -f "$t/hooks/common/precommit-provider.sh" ] ||
       ! sh -n "$t/hooks/common/precommit-provider.sh"; then
      echo 'git-guard install: VERIFY FAILED — referenced pre-commit provider is missing or malformed.' >&2
      return 2
    fi
  fi
  return 0
}

materialize_version() {  # $1 = tag, $2 = pinned commit; echoes the version dir on success
  tag="$1"
  ver_dir="$STORE_ROOT/$tag"
  commit="$2"

  if [ -d "$ver_dir" ]; then
    if [ -f "$ver_dir/.git-guard-commit" ] && [ "$(cat "$ver_dir/.git-guard-commit" 2>/dev/null)" = "$commit" ]; then
      if ! qa_verify_materialized_tree "$ver_dir"; then
        echo "git-guard install: $ver_dir matches tag '$tag' by commit marker but FAILED verification (see above) — the tree may be corrupted on disk. NOT touching \`current\`. Remove $ver_dir manually and re-run to re-materialize." >&2
        return 2
      fi
      echo "  ok (already materialized, verified): $ver_dir @ ${commit}" >&2
      printf '%s' "$ver_dir"; return 0
    fi
    echo "git-guard install: $ver_dir already exists but its commit marker does not match tag '$tag' (expected $commit). Refusing to overwrite a materialized version — remove $ver_dir manually if you intend to re-materialize it." >&2
    return 2
  fi

  if [ "$DRY" = "1" ]; then
    echo "  DRY: git archive $tag (commit $commit) -> $ver_dir" >&2
    printf '%s' "$ver_dir"; return 0
  fi

  tmp_dir="$(mktemp -d "$STORE_ROOT/.materializing.XXXXXX")" || { echo "git-guard install: mktemp failed under $STORE_ROOT" >&2; return 2; }
  if ! (git -C "$GG_ROOT" archive "$commit" | (cd "$tmp_dir" && tar -xf -)); then
    echo "git-guard install: 'git archive $tag | tar -x' failed" >&2
    rm -rf "$tmp_dir"; return 2
  fi
  printf '%s' "$commit" > "$tmp_dir/.git-guard-commit"

  # Carry the persistent private-rules overlay forward into the freshly
  # materialized tree BEFORE it becomes reachable as a version dir, so a
  # concurrent reader of $ver_dir never sees it half-populated.
  if [ -f "$STORE_ROOT/qa-gate.conf.local" ]; then
    cp "$STORE_ROOT/qa-gate.conf.local" "$tmp_dir/hooks/common/qa-gate.conf.local"
    echo "  carried forward overlay: $STORE_ROOT/qa-gate.conf.local" >&2
  fi

  # VERIFY BEFORE PROMOTING. This is the fix for the 2026-09-25 dangling-
  # `current` incident: a version dir must never become reachable (let alone
  # become the atomic-flip target) unless it has already been proven to
  # contain a working, executable, syntactically-valid hook chain. On
  # failure, the broken tree stays in $tmp_dir (a `.materializing.*` name, so
  # it is obviously not a real version and safe to leave for inspection or
  # sweep away) and `current`/$ver_dir are never touched.
  if ! qa_verify_materialized_tree "$tmp_dir"; then
    echo "git-guard install: refusing to promote $tmp_dir to $ver_dir — verification failed (see above). \`current\` is UNTOUCHED. Broken tree left at $tmp_dir for inspection; remove it manually once done." >&2
    return 2
  fi

  mv "$tmp_dir" "$ver_dir" || { echo "git-guard install: could not move materialized tree into place" >&2; rm -rf "$tmp_dir"; return 2; }
  echo "  materialized: $ver_dir (tag=$tag commit=$commit)" >&2
  printf '%s' "$ver_dir"
}

# Compare capabilities, not version numbers. An operator may skip releases,
# roll back, or have a missing baseline. Never execute the candidate hooks.
notice_rule() {
  if [ -f "$STORE_ROOT/current/$1" ] && grep -Fq "$2" "$STORE_ROOT/current/$1"; then
    return 0
  fi
  if git -C "$GG_ROOT" grep --no-textconv -Fq -e "$2" "$notice_oid" -- "$1"; then
    notice_rules="$notice_rules BLOCK $3 ($4)."
  elif [ "$?" != 1 ]; then
    echo "git-guard install: cannot inspect $1 at $notice_oid" >&2
    return 2
  fi
}

rollout_notice() {
  notice_rules=''
  notice_rule hooks/common/secret_scan.sh 'gg_pv_file=' \
    'per-host private values on added lines' tests/49-private-values.t.sh || return 2
  notice_rule hooks/pre-push 'git_guard_require_pushed_head()' \
    'provider-gated pushes must match HEAD' tests/50-prepush-ref-binding.t.sh || return 2
  [ -n "$notice_rules" ] || return 0
  notice="git-guard $TO_TAG at $notice_oid.$notice_rules Test automated pushers against a local bare remote before rollout."
  printf '%s\n' "$notice" >&2
  [ -n "$ANNOUNCE_ONLY" ] || return 0
  timeout 15s agent-bus send --from-agent "$ANNOUNCE_ONLY" --to-agent all \
    --thread-id machine-hygiene --topic status --tag repo:git-guard --body "$notice" ||
    { echo 'git-guard install: rollout notice failed. Check timeout and agent-bus before deploying.' >&2; return 2; }
}

flip_current() {  # $1 = version dir to point `current` at
  ver_dir="$1"
  cur="$STORE_ROOT/current"
  if [ "$DRY" = "1" ]; then echo "  DRY: atomically swap $cur -> $ver_dir"; return 0; fi
  tmp_link="$STORE_ROOT/.current.tmp.$$"
  rm -f "$tmp_link"
  ln -s "$ver_dir" "$tmp_link" || {
    [ "$WINDOWS_NATIVE_LINKS" = "0" ] || native_link_error "$tmp_link"
    echo "git-guard install: could not create temp symlink for atomic swap" >&2; return 2;
  }
  if [ "$WINDOWS_NATIVE_LINKS" = "1" ] && [ ! -L "$tmp_link" ]; then
    native_link_error "$tmp_link"
    return 2
  fi
  if mv --version >/dev/null 2>&1; then
    # GNU mv: -T is REQUIRED. Without it, `mv tmp_link current` STATs THROUGH
    # an existing `current` symlink-to-directory and would move tmp_link
    # *inside* the version dir `current` already points to, instead of
    # atomically replacing the `current` symlink itself. `-T` forces "treat
    # DEST as a normal file/symlink, never as a directory to descend into",
    # which is exactly the atomic symlink-swap semantics this needs: no
    # hook invocation, anywhere, ever sees `current` half-updated.
    mv -T "$tmp_link" "$cur" || { rm -f "$tmp_link"; echo "git-guard install: atomic current-swap failed" >&2; return 2; }
  else
    # Non-GNU mv (macOS/BSD have no -T). rename(2) is still atomic at the
    # syscall level; the gap is entirely in mv's own directory pre-check. A
    # plain remove+relink is NOT atomic (a window exists with no `current` at
    # all) but is the best available fallback outside GNU coreutils.
    rm -f "$cur"
    ln -s "$ver_dir" "$cur" || { rm -f "$tmp_link"; return 2; }
    rm -f "$tmp_link"
  fi
  echo "  current -> $ver_dir (atomic swap)"
}

if [ "$DEV_SYMLINK" = "1" ]; then
  echo "  mode: --dev-symlink (LEGACY, live checkout — see header comment)"
  qa_verify_materialized_tree "$GG_ROOT" || exit 2
  begin_windows_link_transaction || exit 2
  backup_once "$HOME_HOOKS" "$HOOKS_BACKUP_DEST"
  ln_symlink "$GG_HOOKS" "$HOME_HOOKS" || { if [ "$WINDOWS_NATIVE_LINKS" = "1" ]; then exit 2; fi; }
  DOCS_SRC="$GG_DOCS"
  RULES_LOCAL_TARGET="$GG_HOOKS/common/qa-gate.conf.local"
else
  # Versioned install/update needs a real git checkout at $GG_ROOT to resolve
  # tags and `git archive` from. $GG_ROOT is whatever directory this install.sh
  # lives in — and that is ALSO true when this script is invoked from an
  # already-INSTALLED, materialized release (e.g.
  # ~/.local/share/git-guard/v0.2.0/install.sh, or via
  # `~/.local/share/git-guard/current/bin/git-guard update --to <tag>`, which
  # delegates here). An archive has no `.git` at all, so `git -C "$GG_ROOT"
  # rev-parse` would otherwise fail with a generic, confusing git error. Catch
  # it here with a specific, actionable message instead — this is the #1
  # support question a versioned install produces (item 3 of the PR-4 audit).
  if ! git -C "$GG_ROOT" rev-parse --git-dir >/dev/null 2>&1; then
    echo "git-guard install: '$GG_ROOT' is not a git checkout (no .git found)." >&2
    echo "  You are running install.sh/update from an INSTALLED, ARCHIVED release" >&2
    echo "  (materialized by a prior 'git-guard install' — it has no git history to" >&2
    echo "  resolve tags from). Run install/update from an actual git-guard CLONE:" >&2
    echo "    cd ~/dev/repos/git-guard && git fetch --tags && sh install.sh --to <tag>" >&2
    echo "    cd ~/dev/repos/git-guard && sh bin/git-guard update --to <tag>" >&2
    exit 2
  fi
  [ -n "$TO_TAG" ] || TO_TAG="v$(cat "$GG_ROOT/VERSION" 2>/dev/null || echo '0.0.0')"
  echo "  mode: versioned install (--to $TO_TAG)"
  # Resolve once. Even a same-named branch or a moving tag cannot change
  # which commit is archived, written to the store marker and announced.
  notice_oid="$(git -C "$GG_ROOT" rev-parse -q --verify "refs/tags/${TO_TAG}^{commit}")" ||
    { echo "git-guard install: tag '$TO_TAG' not found in $GG_ROOT" >&2; exit 2; }
  if [ -n "$ANNOUNCE_ONLY" ] || [ "$DRY" = 1 ]; then
    rollout_notice || exit 2
    if [ -n "$ANNOUNCE_ONLY" ]; then exit 0; fi
  fi
  run "mkdir -p \"$STORE_ROOT\""
  if [ "$DRY" = "1" ]; then
    VER_DIR="$STORE_ROOT/$TO_TAG"
  else
    VER_DIR="$(materialize_version "$TO_TAG" "$notice_oid")" || exit 2
    rollout_notice || exit 2
  fi
  begin_windows_link_transaction || exit 2
  flip_current "$VER_DIR" || exit 2
  # A real ~/.git-hooks (a pre-git-guard or legacy copy) must be moved aside:
  # `ln -sfn` would otherwise plant the link INSIDE it and leave it in use.
  backup_once "$HOME_HOOKS" "$HOOKS_BACKUP_DEST"
  ln_symlink "$STORE_ROOT/current/hooks" "$HOME_HOOKS" || { if [ "$WINDOWS_NATIVE_LINKS" = "1" ]; then exit 2; fi; }
  DOCS_SRC="$STORE_ROOT/current/docs"
  RULES_LOCAL_TARGET="$STORE_ROOT/current/hooks/common/qa-gate.conf.local"
fi

# Point git's global hooksPath at it (both modes).
if [ "$WINDOWS_NATIVE_LINKS" = "0" ]; then
  run "git config --global core.hooksPath \"$HOME_HOOKS\"" && echo "  core.hooksPath = $HOME_HOOKS"
fi

# Docs symlinks (originals backed up once).
run "mkdir -p \"$AGENTS_DIR\""
for d in QA_TOOLING.md GIT_COMMIT_SAFETY.md; do
  backup_once "$AGENTS_DIR/$d"
  ln_symlink "$DOCS_SRC/$d" "$AGENTS_DIR/$d" || { if [ "$WINDOWS_NATIVE_LINKS" = "1" ]; then exit 2; fi; }
done

# On Windows, configuration is published only after every native link succeeds.
# A late hooks/docs failure restores the previous current/link snapshots.
if [ "$WINDOWS_NATIVE_LINKS" = "1" ]; then
  publish_windows_hooks_config || exit 2
  echo "  core.hooksPath = $HOME_HOOKS"
  finish_windows_link_transaction || exit 2
fi

# Recommended global git defaults (fetch pruning, rerere, hygiene.* limits).
# Only keys that are UNSET are written, so an operator's choice always wins;
# --no-git-defaults skips the step. See docs/QA_TOOLING.md §12.
if [ "$GIT_DEFAULTS" = "1" ] && [ -f "$GG_HOOKS/common/hygiene.sh" ] && \
    { [ "$WINDOWS_NATIVE_LINKS" = "0" ] || [ "$DRY" = "1" ]; }; then
  echo "  global git defaults (unset keys only):"
  if [ "$DRY" = "1" ]; then
    sh "$GG_HOOKS/common/hygiene.sh" defaults --dry-run
  else
    sh "$GG_HOOKS/common/hygiene.sh" defaults
  fi
fi

# Optional private-rules overlay.
#   --dev-symlink: written straight into the live checkout's gitignored
#     qa-gate.conf.local, exactly as before PR-4.
#   versioned mode: written into the PERSISTENT, version-independent overlay
#     (so `update --to <new-tag>` carries it forward automatically — see
#     materialize_version) AND copied into the just-installed version now, so
#     it takes effect immediately rather than on the next update.
if [ -n "$RULES_DIR" ]; then
  if [ -d "$RULES_DIR" ]; then
    if [ "$DEV_SYMLINK" = "1" ]; then
      LOCAL_CONF="$RULES_LOCAL_TARGET"
      if [ "$DRY" = "1" ]; then
        echo "  DRY: write rules_dir=$RULES_DIR -> $LOCAL_CONF"
      else
        printf '# git-guard machine-local overlay (gitignored). Written by install.sh.\nrules_dir=%s\n' "$RULES_DIR" > "$LOCAL_CONF"
        echo "  overlay: rules_dir=$RULES_DIR -> $LOCAL_CONF"
      fi
    else
      PERSIST_CONF="$STORE_ROOT/qa-gate.conf.local"
      if [ "$DRY" = "1" ]; then
        echo "  DRY: write rules_dir=$RULES_DIR -> $PERSIST_CONF (persistent overlay, carried across updates)"
        echo "  DRY: copy $PERSIST_CONF -> $RULES_LOCAL_TARGET (take effect now)"
      else
        printf '# git-guard machine-local overlay (persistent across `update --to`). Written by install.sh.\nrules_dir=%s\n' "$RULES_DIR" > "$PERSIST_CONF"
        cp "$PERSIST_CONF" "$RULES_LOCAL_TARGET"
        echo "  overlay: rules_dir=$RULES_DIR -> $PERSIST_CONF (+ copied into $TO_TAG now)"
      fi
    fi
  else
    echo "  WARN: --rules-dir '$RULES_DIR' is not a directory; skipping overlay (will use bundled examples)." >&2
  fi
fi

echo ""
echo "install complete. Verify with:  sh \"$GG_ROOT/bin/git-guard\" status && sh \"$GG_ROOT/bin/git-guard\" verify"
