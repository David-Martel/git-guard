#!/bin/sh
#
# git-guard comprehensive validation suite — runner.
#
# Invoked by `git-guard test` (bin/git-guard) and by CI (.github/workflows/qa.yml,
# both the docker and native jobs). Runs every tests/*.t.sh category in a
# hermetic temp dir, each in its own throwaway git repo, with automatic cleanup.
#
# Design:
#   * Pure POSIX sh, shellcheck-clean (CI shellchecks tests/*.sh).
#   * The WHOLE suite pins GIT_GUARD_RULES_DIR to the bundled rules-examples so a
#     machine-local private overlay (gitignored qa-gate.conf.local) can never
#     leak into the assertions — the public default is what gets validated.
#   * Each category self-SKIPs (with a reason) when a required tool or platform
#     is absent (ast-grep / shellcheck / ruff / pyyaml / docker / Windows-vs-NUL),
#     so the suite stays green across native / WSL / Docker / CI.
#   * Exit 0 iff zero assertions FAILED (skips do not fail the suite).
#
# Usage:  sh tests/run.sh [CASE...]   (CASE = a t_case_* name without the prefix)

set -u

# Git Bash: run Git Bash's own POSIX tools, not native Windows coreutils that a
# PATH may list first. A native mktemp returns a `C:/...` temp root whose drive
# colon splits every PATH the cases build from it (rc 127 on 2026-10-28). The
# helper exports GIT_GUARD_POSIX_PATH_SET, so an install.sh run by a case keeps
# the case's stub tools first. Located with parameter expansion only; a native
# `C:\...\run.sh` path separates with `\`.
case "$0" in *[/\\]*) gg_self_dir=${0%[/\\]*} ;; *) gg_self_dir=. ;; esac
# shellcheck source=tools/posix-tool-path.sh disable=SC1091
. "$gg_self_dir/../tools/posix-tool-path.sh"
gg_posix_tool_path

# --- locate the git-guard root (this file is at <root>/tests/run.sh) ---
GG_TESTS_DIR="$(cd "$(dirname "$0")" && pwd)"
GG_ROOT="$(cd "$GG_TESTS_DIR/.." && pwd)"
GG_BUNDLED="$GG_ROOT/rules-examples"
export GG_ROOT GG_BUNDLED

# Pin the rules dir to the bundled examples for the entire suite (overrides any
# machine-local overlay). Tests that want a private dir set their own.
export GIT_GUARD_RULES_DIR="$GG_BUNDLED"

# Defend against a stale inherited PYTHONHOME that breaks `python` (and would
# make the gate's JSON/YAML validation misfire). Harmless when already unset.
export PYTHONHOME=

# Neutralise inherited agent markers. prepare-commit-msg attributes commits from
# CLAUDECODE / CLAUDE_CODE_ENTRYPOINT (Claude Code) and CODEX_THREAD_ID (Codex),
# and every shell those tools spawn exports them. Running the suite from inside
# an agent session would otherwise attribute every "human" fixture commit and
# pass on CI while failing locally (or vice versa). Cases that need an agent set
# the marker per invocation. Empty, not unset: `env -u` is not POSIX, and the
# hook treats an empty marker as absent.
export CLAUDECODE='' CLAUDE_CODE_ENTRYPOINT='' CODEX_THREAD_ID='' GIT_GUARD_AGENT=''

# Neutralise an inherited per-agent signing identity (git-guard identity env).
# GIT_CONFIG_COUNT is COMMAND scope, so it beats every fixture repo's local
# `commit.gpgsign false`: an agent shell running the suite would otherwise sign
# each fixture commit with the agent's real key. The identity knobs are emptied
# so the hooks see their defaults. (KEY_n/VALUE_n are inert without COUNT.)
unset GIT_CONFIG_COUNT
export GIT_GUARD_IDENTITY='' GIT_GUARD_ALLOWED_SIGNERS='' GIT_GUARD_IDENTITY_KEYDIR='' GIT_GUARD_HOST=''
export GIT_GUARD_IDENTITY_WORKER_BIN='' GIT_GUARD_IDENTITY_WORKER_MODE=''
# Fixture reports must never inventory the operator's preservation folder.
export GIT_GUARD_PRESERVE_BIN=''

# Per-suite temp root, cleaned on exit (covers any repo a case forgot to remove).
GG_T_TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/git-guard-tests.XXXXXX")"
export GG_T_TMPROOT
# Every case builds PATH and GIT_CEILING_DIRECTORIES lists from this root, so a
# colon or backslash in it would fail dozens of cases with rc 127 rather than
# once here. Stop with the cause instead.
case "$GG_T_TMPROOT" in
  ''|*:*|*\\*)
    printf 'git-guard tests: temp root is not a POSIX path: %s\n' "$GG_T_TMPROOT" >&2
    printf '  mktemp is %s; put the shell'\''s POSIX tools first on PATH.\n' "$(command -v mktemp)" >&2
    [ -z "$GG_T_TMPROOT" ] || rm -rf "$GG_T_TMPROOT"
    exit 1 ;;
esac

# Isolate the validated rule cache for the suite. Pinning GIT_GUARD_RULES_DIR
# above is only half the job: the cache qa_gate builds from it is MACHINE-GLOBAL
# (hooks/common/qa-rules/), so without this the suite rebuilt the live cache from
# rules-examples and left it that way. The next real commit in ANY repo on the
# machine then ran the bundled rules instead of the user's own overlay.
#
# On 2026-08-15 that shipped a stale destructive autofix into a real commit and
# corrupted a source file. Running the tests must not change what the next commit
# checks — so the cache goes in the per-suite temp root and dies with it.
export GIT_GUARD_RULE_CACHE="$GG_T_TMPROOT/qa-rules"
# Same principle for the per-host private-values list secret_scan.sh reads from
# ~/.config/git-guard (or gitGuard.privateValuesFile): point every case at a
# file that does not exist, so a fleet host's real list never decides a result.
# tests/49-private-values.t.sh passes its own fixture lists explicitly.
export GIT_GUARD_PRIVATE_VALUES_FILE="$GG_T_TMPROOT/no-private-values"
# Likewise a host's own gitGuard.privateShapes=block must not fail unrelated
# cases. tests/53-private-shapes-block.t.sh sets the mode for each scan.
export GIT_GUARD_PRIVATE_SHAPES=warn
# shellcheck disable=SC2064  # expand GG_T_TMPROOT now (trap fires after vars may change)
trap "rm -rf \"$GG_T_TMPROOT\"" EXIT
# INT and TERM must EXIT, which runs the EXIT trap above. They used to share the cleanup trap,
# and a POSIX sh trap that returns resumes the script: an interrupted run deleted its temp root
# and carried on, every later case failing in a missing directory (reproduced 2026-10-16: the
# suite was still running 3 s after SIGTERM, root gone). That is how the 2026-10-03 run below
# reached the real .git/config. dash skips the EXIT trap when a signal kills it, so the exits
# here are also what makes cleanup run at all on Ctrl-C.
trap 'exit 130' INT
trap 'exit 143' TERM

# Run every case from INSIDE the temp root, with git discovery fenced at it.
# A case whose `r="$(gg_mktemp_repo)"` came back empty (for example after the
# temp root was removed by an interrupted run) then reaches `git -C "" config`
# or `cd "" && git config`, which act on the CURRENT directory. From the
# git-guard checkout that wrote fixture settings (core.hooksPath, a
# gitGuard.downstreamPostCommit path) into the developer's real .git/config
# (observed 2026-10-03 after a timeout-killed run). Fenced here, git fails with
# "not a git repository" instead.
cd "$GG_T_TMPROOT" || exit 1
GIT_CEILING_DIRECTORIES="$GG_T_TMPROOT${GIT_CEILING_DIRECTORIES:+:$GIT_CEILING_DIRECTORIES}"
export GIT_CEILING_DIRECTORIES

# --- load helpers + every case file ---
# shellcheck source=tests/lib.sh disable=SC1091
. "$GG_TESTS_DIR/lib.sh"

# Git Bash: make `ln -s` create real symlinks for the fixtures (#145). By
# default MSYS deep-copies the target instead, so a link to a missing target
# (the dangling sync.exclude and config fixtures) cannot be made at all and a
# link to a directory becomes a copy. Only when this host can create one
# (Developer Mode or the symlink privilege), so a host that cannot keeps
# today's behaviour. Other MSYS options are kept; earlier winsymlinks modes
# are replaced, as install.sh does.
gg_native_symlinks

for cf in "$GG_TESTS_DIR"/*.t.sh; do
  # The inventory reads this same glob. Refuse a pipe or directory before
  # it can stall the reader or make the loaded and inventoried sets differ.
  if [ ! -f "$cf" ]; then
    printf '  [FAIL] expected a regular test file at %s\n' "$cf" >&2
    exit 1
  fi
  # shellcheck disable=SC1090
  . "$cf"
done

printf 'git-guard validation suite\n' >&2
printf '  root:    %s\n' "$GG_ROOT" >&2
printf '  rules:   %s (bundled examples, overlay-proof)\n' "$GG_BUNDLED" >&2
printf '  caps:    ast-grep=%s shellcheck=%s ruff=%s python=%s pyyaml=%s docker=%s\n' \
  "$(gg_has_astgrep && echo y || echo n)" \
  "$(gg_has_shellcheck && echo y || echo n)" \
  "$(gg_has_ruff && echo y || echo n)" \
  "$(gg_has_python && echo y || echo n)" \
  "$(gg_has_pyyaml && echo y || echo n)" \
  "$(gg_has_docker && echo y || echo n)" >&2

# --- the ordered case list ---
GG_CASES="
t_case_blockers
t_case_structured_data_encoding
t_case_warn
t_case_autofix
t_case_precommit
t_case_precommit_staged_names
t_case_prepush
t_case_backends
t_case_rule_integrity
t_case_rule_behaviour
t_case_vendor_glob_paths
t_case_vendor_glob_gate
t_case_panic_set
t_case_silent_failures
t_case_quality_mandate
t_case_mandate_crlf
t_case_quality_mandate_utf8
t_case_attribution
t_case_attribution_claude
t_case_attribution_known_agents
t_case_identity_cli
t_case_identity_verify
t_case_identity_hooks
t_case_identity_worker
t_case_identity_worker_rust
t_case_native_no_interpreter
t_case_native_staged_mandate
t_case_secret_scan
t_case_cache_staleness
t_case_cache_integrity
t_case_powershell
t_case_python_scope
t_case_python_worktree_env
t_case_python_crlf
t_case_downstream_chaining
t_case_downstream_missing_provider
t_case_postcommit_config
t_case_config_malformed
t_case_versioned_install
t_case_version_pinning
t_case_install_verify_before_flip
t_case_install_native_links
t_case_install_native_config_acl
t_case_doctor_hooks_resolution
t_case_doctor_timeout_prereq
t_case_doctor_coverage
t_case_prepush_content_and_bare
t_case_prepush_delete_only
t_case_prepush_scan_scope
t_case_prepush_ref_binding
t_case_install_rotates_legacy_hooks
t_case_precommit_provider_old_git
t_case_lfs_prepush
t_case_fleet_versions
t_case_reserved_path_safety
t_case_reserved_path_inventory
t_case_reserved_path_nested_scope
t_case_reserved_path_visible
t_case_preserve_exemption
t_case_gate_controls
t_case_qa_gate_process_count
t_case_hygiene
t_case_hygiene_partial_remove
t_case_hygiene_awk_paths
t_case_sync
t_case_sync_remove
t_case_windows_ssh_adapter
t_case_windows_ssh_adapter_install
t_case_precommit_provider
t_case_prepush_provider_git_env
t_case_prepush_provider_git_env_fail_closed
t_case_precommit_submodules
t_case_posix_tool_path
t_case_secret_scan_diff_parsing
t_case_private_values
t_case_private_values_shapes
t_case_private_shapes_block
t_case_heredoc_pipe_window
t_case_workflow_fork_guard
t_case_prepush_cache
t_case_workflow_push_concurrency
t_case_fleet_policy
t_case_registration
"

# --- ORPHAN GUARD: every defined case must be listed above -------------------
# The list is hand-ordered on purpose (cheap structural cases first), but that
# makes adding a tests/*.t.sh file a TWO-step operation: the loop above sources
# it, yet it never runs until its function name is added here. Both halves look
# fine in isolation, and the suite still prints a green total — it just silently
# tests less than it appears to.
#
# Observed 2026-08-15: tests/11-cache-staleness.t.sh and tests/12-powershell.t.sh
# were sourced and skipped for a full run, which reported an unchanged "91 passed"
# while 9 new assertions never executed. A suite that quietly shrinks is the same
# failure shape the suite exists to catch, so make the omission loud.
# Check all files in one process. Sourcing a second definition replaces
# the first silently, and running one name twice inflates the pass total.
# Check even filtered runs before dispatching any selector.
gg_check_cases() {
  gg_inventory_names=$1
  shift
  GG_INVENTORY_NAMES="$gg_inventory_names" awk '
    BEGIN {
      n = split(ENVIRON["GG_INVENTORY_NAMES"], names, /[[:space:]]+/)
      for (i = 1; i <= n; i++) {
        name = names[i]
        if (name == "") continue
        if (listed[name]++) {
          print "[FAIL] duplicate registration in GG_CASES: " name
          bad = 1
        }
      }
    }
    /^[[:space:]]*t_case_[A-Za-z0-9_]+[[:space:]]*\([[:space:]]*\)/ {
      name = $0
      sub(/^[[:space:]]*/, "", name)
      sub(/[[:space:]]*\(.*/, "", name)
      here = FILENAME ":" FNR
      if (name in defined) {
        print "[FAIL] duplicate definition of " name " at " defined[name] " and " here
        bad = 1
      }
      defined[name] = here
      if (!(name in listed)) {
        print "[FAIL] " name " defined at " here " but NOT in GG_CASES in tests/run.sh"
        bad = 1
      }
    }
    END {
      for (name in listed) if (!(name in defined)) {
        print "[FAIL] missing test function: " name
        bad = 1
      }
      if (bad) exit 1
    }
  ' "$@" >&2
}
if ! gg_check_cases "$GG_CASES" "$GG_TESTS_DIR"/*.t.sh; then
  printf '%s\n' '  [FAIL] test inventory check failed before dispatch' >&2
  exit 1
fi

# Optional filtering: `git-guard test blockers warn` runs only those.
run_one() {
  fn="$1"
  if command -v "$fn" >/dev/null 2>&1; then
    "$fn"
  else
    printf '  [FAIL] missing test function: %s\n' "$fn" >&2
    GG_T_FAIL=$((GG_T_FAIL + 1))
  fi
}

if [ "$#" -gt 0 ]; then
  for sel in "$@"; do run_one "t_case_${sel}"; done
else
  # shellcheck disable=SC2086  # intentional word-split of the fixed case list
  for fn in $GG_CASES; do run_one "$fn"; done
fi

printf '\n========================================\n' >&2
printf 'git-guard tests: %d passed, %d failed, %d skipped\n' "$GG_T_PASS" "$GG_T_FAIL" "$GG_T_SKIP" >&2
printf '========================================\n' >&2

[ "$GG_T_FAIL" -eq 0 ] || exit 1
exit 0
