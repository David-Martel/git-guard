#!/bin/sh
# Category 51 — a push to main must not cancel the previous main commit's workflow run.
#
# Why: qa.yml ran on push to main with `concurrency.group` keyed by `github.ref` and
# `cancel-in-progress: true`. Each merge cancelled the previous main commit's still-running
# self-test, its required check read cancelled, the merge autopilot's main-health breaker saw
# main as red, and it held every pending PR. Precedent: PC-AI #585. The fix keys the group by
# PR number or commit SHA and cancels only on pull_request. A ref-keyed group is also refused
# when cancel-in-progress is already conditional, because a newer pending run still replaces
# an older pending one in the same group.
# Protects: the required self-test jobs of .github/workflows/qa.yml on main.
# Detects: a workflow that triggers on push and whose top-level `concurrency:` has a group
#   naming github.ref or github.head_ref, or a cancel-in-progress that is not the
#   pull_request-only expression.
# Needs: awk only; no network, runner or PyYAML, so the category cannot skip itself green.
# Breadcrumb: .github/workflows/qa.yml (concurrency); docs/QA_TOOLING.md, "Push runs are
#   keyed by commit (category 51)".
#
# Controls: the checker must pass the real workflows and fail one fixture per rule, so it
# cannot pass vacuously.
# shellcheck shell=sh

wpc_check() {
  # wpc_check DIR — exit 0 if no push workflow under DIR can cancel a main run; print each breach.
  _wpc_rc=0
  for _wpc_f in "$1"/*.yml "$1"/*.yaml; do
    [ -f "$_wpc_f" ] || continue
    awk '
      /^on:/ { inon = 1; inconc = 0; if ($0 ~ /push/) push = 1; next }
      /^concurrency:/ { inconc = 1; inon = 0; next }
      /^[^ \t#]/ { inon = 0; inconc = 0 }
      inon && /^  push:/ { push = 1 }
      inconc && /^[ \t]+group:/ { group = $0 }
      inconc && /^[ \t]+cancel-in-progress:/ { cancel = $0 }
      END {
        if (!push || (group == "" && cancel == "")) exit 0
        bad = 0
        if (group ~ /github\.(ref|head_ref)([^_[:alnum:]]|$)/) {
          printf "%s: group is keyed by ref, so main pushes share one group\n", FILENAME; bad = 1
        }
        if (cancel !~ /github\.event_name == \047pull_request\047/) {
          printf "%s: cancel-in-progress is not limited to pull_request runs\n", FILENAME; bad = 1
        }
        exit bad
      }' "$_wpc_f" || _wpc_rc=1
  done
  return "$_wpc_rc"
}

wpc_fixture() {
  mkdir -p "$1" && printf '%s\n' "$2" > "$1/qa.yml"
}

t_case_workflow_push_concurrency() {
  t_begin "workflow push concurrency (51)"
  _wpc_tmp="$(mktemp -d "${GG_T_TMPROOT:-/tmp}/gg.wpc.XXXXXX")" || { t_fail "mktemp"; return 0; }

  _wpc_out="$(wpc_check "$GG_ROOT/.github/workflows" 2>&1)"
  t_assert "$?" "no push workflow in .github/workflows can cancel a main run ${_wpc_out}"

  # shellcheck disable=SC2016  # literal ${{ }} expressions in the YAML fixture
  wpc_fixture "$_wpc_tmp/refkey" 'on:
  push:
    branches: [main]
concurrency:
  group: qa-${{ github.workflow }}-${{ github.ref }}
  cancel-in-progress: true'
  _wpc_out="$(wpc_check "$_wpc_tmp/refkey" 2>&1)"
  t_expect_rc 1 "$?" "control: a ref-keyed group with unconditional cancel is refused"
  case "$_wpc_out" in
    *"keyed by ref"*"not limited"*) t_ok "control: the ref-keyed fixture names both breaches" ;;
    *) t_fail "control: the ref-keyed fixture lacks the expected diagnostics: $_wpc_out" ;;
  esac

  # shellcheck disable=SC2016  # literal ${{ }} expressions in the YAML fixture
  wpc_fixture "$_wpc_tmp/pendingreplace" 'on:
  push:
    branches: [main]
concurrency:
  group: qa-${{ github.ref }}
  cancel-in-progress: ${{ github.event_name == '"'"'pull_request'"'"' }}'
  wpc_check "$_wpc_tmp/pendingreplace" >/dev/null 2>&1
  t_expect_rc 1 "$?" "control: a ref-keyed group is refused even when cancel is pull_request-only"

  # shellcheck disable=SC2016  # literal ${{ }} expressions in the YAML fixture
  wpc_fixture "$_wpc_tmp/cancelall" 'on: [push, pull_request]
concurrency:
  group: qa-${{ github.event.pull_request.number || github.sha }}
  cancel-in-progress: true'
  wpc_check "$_wpc_tmp/cancelall" >/dev/null 2>&1
  t_expect_rc 1 "$?" "control: a SHA-keyed group with unconditional cancel is refused"

  # shellcheck disable=SC2016  # literal ${{ }} expressions in the YAML fixture
  wpc_fixture "$_wpc_tmp/fixed" 'on:
  push:
    branches: [main]
  pull_request:
concurrency:
  group: qa-${{ github.workflow }}-${{ github.event.pull_request.number || github.sha }}
  cancel-in-progress: ${{ github.event_name == '"'"'pull_request'"'"' }}'
  wpc_check "$_wpc_tmp/fixed" >/dev/null 2>&1
  t_expect_rc 0 "$?" "control: the SHA-keyed, pull_request-only form is accepted"

  # shellcheck disable=SC2016  # literal ${{ }} expressions in the YAML fixture
  wpc_fixture "$_wpc_tmp/pronly" 'on:
  pull_request:
concurrency:
  group: qa-${{ github.ref }}
  cancel-in-progress: true'
  wpc_check "$_wpc_tmp/pronly" >/dev/null 2>&1
  t_expect_rc 0 "$?" "control: a pull_request-only workflow never runs on main and is out of scope"

  rm -rf "$_wpc_tmp"
}
