#!/bin/sh
#
# git-guard test harness — shared helpers (POSIX sh, shellcheck-clean).
#
# Sourced by tests/run.sh and every tests/*.t.sh case. Provides:
#   * result accounting (pass/fail/skip counters + an ASSERT/SKIP API),
#   * hermetic temp-repo creation with automatic cleanup,
#   * tool/platform capability probes (so a case self-SKIPs with a reason
#     instead of failing when ast-grep/shellcheck/ruff/pyyaml/docker is absent),
#   * runtime fixture generators (NEVER commit a planted secret / invalid file
#     into this repo — git-guard's own gate would block the test commit; we
#     synthesize fixtures inside the throwaway temp repos at run time).
#
# Resolution: GG_ROOT is exported by run.sh (the git-guard checkout root). The
# whole suite runs with GIT_GUARD_RULES_DIR pinned to the bundled rules-examples
# so the machine-local private overlay (qa-gate.conf.local) cannot leak in.

# --- result accounting -------------------------------------------------------
GG_T_PASS=0
GG_T_FAIL=0
GG_T_SKIP=0

t_begin() { printf '\n=== %s ===\n' "$1" >&2; }

# t_ok   MSG     — record a passed assertion.
t_ok()   { GG_T_PASS=$((GG_T_PASS + 1)); printf '  [ok]   %s\n' "$1" >&2; }
# t_fail MSG     — record a failed assertion (does not abort the suite).
t_fail() { GG_T_FAIL=$((GG_T_FAIL + 1)); printf '  [FAIL] %s\n' "$1" >&2; }
# t_skip MSG     — record a skip-with-reason.
t_skip() { GG_T_SKIP=$((GG_T_SKIP + 1)); printf '  [skip] %s\n' "$1" >&2; }

# t_expect_rc EXPECTED ACTUAL MSG — assert two exit codes match.
t_expect_rc() {
  if [ "$1" = "$2" ]; then t_ok "$3 (rc=$2)"; else t_fail "$3 (expected rc=$1, got rc=$2)"; fi
}

# t_assert COND_RC MSG — COND_RC is the exit status of a prior test command.
t_assert() { if [ "$1" = "0" ]; then t_ok "$2"; else t_fail "$2"; fi }

# --- capability probes -------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

gg_find() {
  if [ -x /usr/bin/find ]; then /usr/bin/find "$@"
  elif have gfind; then gfind "$@"
  else find "$@"
  fi
}

# True only when `sg`/`ast-grep` on PATH is GENUINELY ast-grep (not util-linux
# set-group, which shadows it on Linux/WSL and makes the structural scan no-op).
gg_has_astgrep() {
  if have sg && sg --version 2>/dev/null | grep -qi 'ast-grep'; then return 0; fi
  have ast-grep && ast-grep --version 2>/dev/null | grep -qi 'ast-grep'
}
gg_has_shellcheck() { have shellcheck; }
gg_has_ruff()       { have ruff; }
gg_has_python()     { have python || have python3; }
gg_python() { if have python; then echo python; else echo python3; fi; }
gg_has_pyyaml()     { "$(gg_python)" -c "import yaml" >/dev/null 2>&1; }
gg_has_docker()     { have docker && docker info >/dev/null 2>&1; }

# gg_python_exe — absolute path of an interpreter binary that starts with a
# restricted PATH. Why: sys.executable can be a relocated copy of python.exe
# that finds its pythonXY.dll only through PATH (dtm-p1gen7 keeps such copies
# in ~/bin and ~/.local/bin), or a version-manager shim; forwarding either into
# a minimal PATH makes the interpreter fail to start (rc 127) and the
# restricted-PATH cases fail for a reason unrelated to the hook. The base
# installation's own binary carries its runtime beside it.
gg_python_exe() {
  "$(gg_python)" -I -c 'import os, sys
v = "%d.%d" % sys.version_info[:2]
cands = [os.path.join(sys.base_prefix, "python.exe"),
         os.path.join(sys.base_prefix, "bin", "python" + v),
         os.path.join(sys.base_prefix, "bin", "python3"),
         getattr(sys, "_base_executable", ""), sys.executable]
print(next(p for p in cands if p and os.path.isfile(p)))'
}

# gg_git_path DIR — DIR's work-tree root in the form Git itself prints. Why:
# fixtures hold MSYS paths (/tmp/...) while native Git for Windows reports
# C:/Users/.../Temp/..., so any assertion that greps a hook's or a report's
# path must compare against Git's form to mean the same thing on every host.
gg_git_path() { git -C "$1" rev-parse --show-toplevel; }

# Are we on native Windows (Git-Bash/MSYS/Cygwin)? Reserved-name (NUL) files
# cannot be created there, so the NUL-cleanup case skips on Windows.
gg_is_windows() {
  case "$(uname -s 2>/dev/null || echo)" in MINGW*|MSYS*|CYGWIN*|Windows_NT) return 0 ;; *) return 1 ;; esac
}

# gg_native_symlinks — on Windows, export MSYS with winsymlinks:nativestrict
# when a native symlink to a missing target can be made here, so fixture
# `ln -s` calls create real (and, where intended, dangling) links. Keeps every
# other MSYS option. No-op elsewhere, and when the probe fails.
gg_native_symlinks() {
  gg_is_windows || return 0
  _gns_opts="$(printf '%s\n' "${MSYS:-}" | awk '{ for (i=1; i<=NF; i++) if ($i !~ /^winsymlinks(:|$)/) printf "%s ", $i }')"
  _gns_dir="$(mktemp -d "${GG_T_TMPROOT:-/tmp}/gg-symlink-probe.XXXXXX")" || return 0
  if MSYS="${_gns_opts}winsymlinks:nativestrict" ln -s "$_gns_dir/missing" "$_gns_dir/link" 2>/dev/null &&
     [ -L "$_gns_dir/link" ]; then
    MSYS="${_gns_opts}winsymlinks:nativestrict"; export MSYS
  fi
  rm -rf "$_gns_dir"
  return 0
}

# --- hermetic temp repo ------------------------------------------------------
# gg_mktemp_repo — create an isolated git repo in a fresh temp dir, echo its
# path. The caller is responsible for `gg_rmrepo` (or relies on the suite-level
# trap that cleans GG_T_TMPROOT). A clean git identity + gpgsign off so the
# gate's internal scratch commits never prompt or fail.
gg_mktemp_repo() {
  d="$(mktemp -d "${GG_T_TMPROOT:-/tmp}/gg.XXXXXX")" || return 1
  # Neutralise the user's GLOBAL gitignore. Without this a machine-local
  # core.excludesFile silently decides what a fixture can stage: on dtm-p1gen7
  # ~/.config/git/ignore lists `.env`, so a `.env` fixture was never added to
  # the index and the secret-scan case "passed" by scanning nothing. Same class
  # of leak as run.sh pinning GIT_GUARD_RULES_DIR — the suite must assert on the
  # tool, not on whoever's dotfiles happen to be installed.
  ge="${GG_T_TMPROOT:-/tmp}/gg-empty-excludes"
  : > "$ge" 2>/dev/null || ge=""
  (
    cd "$d" || exit 1
    git init -q
    git config user.email tester@git-guard.local
    git config user.name  git-guard-tester
    git config commit.gpgsign false
    git config core.autocrlf false
    [ -n "$ge" ] && git config core.excludesFile "$ge"
    exit 0
  ) || return 1
  printf '%s' "$d"
}

gg_rmrepo() { [ -n "${1:-}" ] && rm -rf "$1" 2>/dev/null; return 0; }

gg_tmp_log() { mktemp "${GG_T_TMPROOT:-/tmp}/gg.log.XXXXXX"; }

# Run the QA gate directly inside a prepared repo (staged files already added).
# Echoes nothing; returns the gate's exit code (0 = pass/all-warn, 1 = blocked).
gg_run_gate() {
  ( cd "$1" && GIT_GUARD_RULES_DIR="$GG_BUNDLED" sh "$GG_ROOT/hooks/common/qa_gate.sh" >/dev/null 2>&1 )
}

# Same, but capture stderr to a file ($2) for message assertions.
gg_run_gate_log() {
  ( cd "$1" && GIT_GUARD_RULES_DIR="$GG_BUNDLED" sh "$GG_ROOT/hooks/common/qa_gate.sh" >/dev/null 2>"$2" )
}

# --- runtime fixture generators (assembled, never committed to THIS repo) ----
# A static-mut Rust file that trips the BLOCK trio rule avoid-static-mut.
gg_fixture_static_mut() {
  mkdir -p "$1/src"
  printf 'static mut COUNTER: u32 = 0;\nfn main() { unsafe { COUNTER += 1; } }\n' > "$1/src/bad.rs"
}
# A glob-reexport Rust file (no-glob-reexport trio rule).
gg_fixture_glob_reexport() {
  mkdir -p "$1/src"
  printf 'mod inner { pub fn a() {} }\npub use inner::*;\n' > "$1/src/lib.rs"
}
# An unsafe block containing a panic-family call (unsafe-with-panic trio rule).
gg_fixture_unsafe_panic() {
  mkdir -p "$1/src"
  printf 'fn main() {\n    unsafe {\n        let p: *const i32 = std::ptr::null();\n        if p.is_null() { panic!("boom"); }\n    }\n}\n' > "$1/src/up.rs"
}
# A plausible-but-FAKE secret line. Assembled from fragments so this very script
# does not trip secret_scan when it is itself committed into git-guard.
gg_fixture_fake_secret() {
  pfx="AKIA"; body="EXAMPLEFAKEKEY42"   # pragma: allowlist secret
  printf 'const KEY = "%s%s";\n' "$pfx" "$body" > "$1/leak.js"   # pragma: allowlist secret
}
# Invalid JSON.
gg_fixture_bad_json()  { printf '{ "a": 1, }\n' > "$1/broken.json"; }
# Valid JSON.
gg_fixture_good_json() { printf '{ "a": 1 }\n' > "$1/ok.json"; }
# Invalid YAML (a tab-indented mapping under a key — a YAML syntax error).
gg_fixture_bad_yaml()  { printf 'a:\n  b: 1\n   c: 2\n' > "$1/broken.yml"; }
