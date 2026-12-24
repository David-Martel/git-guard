#!/bin/sh
#
# git-guard tests — fleet policy gate (Python >=3.14 floor + retired vigil-*
# URL guard) and C/C++ clang-format gate.
#
# Protects: hooks/common/fleet_policy.sh and qa_check_cpp / qa_check_fleet_policy
# in hooks/common/qa_gate.sh.
#
# Every negative-control fixture is synthesized inside throwaway temp repos at
# run time so no legacy floor or retired URL is committed to this repository.

t_case_fleet_policy() {
  t_begin "45-fleet-policy: Python >=3.14 floor, retired vigil-* URLs, and C/C++ formatting"

  _fp_org="vigil-""paradigm"
  _fp_old_repo="David-Martel/vigil-""utils"
  _fp_old_pyclarius="David-Martel/pyclarius-""vigil"

  # 1. Python <=3.12 requires-python blocks by default; >=3.14 passes
  r="$(gg_mktemp_repo)"
  printf '[project]\nname = "demo"\nrequires-python = ">=3.12"\n' > "$r/pyproject.toml"
  ( cd "$r" && git add pyproject.toml ) >/dev/null 2>&1
  _out="$(cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" 2>&1)"; _rc=$?
  t_expect_rc 1 "$_rc" "requires-python >=3.12 blocks by default"
  printf '%s\n' "$_out" | grep -q 'policy\.python_min_version'
  t_assert $? "diagnostic names policy.python_min_version"

  printf '[project]\nname = "demo"\nrequires-python = ">=3.7"\n' > "$r/pyproject.toml"
  ( cd "$r" && git add pyproject.toml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "requires-python >=3.7 blocks by default"

  printf '[project]\nname = "demo"\nrequires-python = ">=3.14"\n' > "$r/pyproject.toml"
  ( cd "$r" && git add pyproject.toml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "requires-python >=3.14 passes"

  # 2. Inline # SAFETY: exemption allows explicit compatibility lanes (e.g. ROS 2 Jazzy)
  printf '[project]\nname = "demo"\nrequires-python = ">=3.12"  # SAFETY: ROS 2 Jazzy cp312\n' > "$r/pyproject.toml"
  ( cd "$r" && git add pyproject.toml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "requires-python >=3.12 with # SAFETY: passes"

  # 3. Workflow python-version <=3.12 blocks; 3.14 passes; Ruff py310 blocks; .python-version 3.12 blocks
  mkdir -p "$r/.github/workflows"
  printf 'name: ci\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/setup-python@v5\n        with:\n          python-version: "3.11"\n' > "$r/.github/workflows/ci.yml"
  ( cd "$r" && git add .github/workflows/ci.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "workflow python-version 3.11 blocks"

  printf 'name: ci\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/setup-python@v5\n        with:\n          python-version: "3.14"\n' > "$r/.github/workflows/ci.yml"
  ( cd "$r" && git add .github/workflows/ci.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "workflow python-version 3.14 passes"

  printf '[tool.ruff]\ntarget-version = "py310"\n' > "$r/ruff.toml"
  ( cd "$r" && git add ruff.toml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "ruff target-version py310 blocks"

  printf '[tool.ruff]\ntarget-version = "py314"\n' > "$r/ruff.toml"
  printf '3.12.7\n' > "$r/.python-version"
  ( cd "$r" && git add ruff.toml .python-version ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" ".python-version 3.12.7 blocks"

  printf '3.14\n' > "$r/.python-version"
  ( cd "$r" && git add .python-version ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" ".python-version 3.14 passes"

  # 3b. Unquoted setup.cfg python_requires and >3.11 operator block; >=3.14 passes
  printf '[metadata]\nname = demo\n\n[options]\npython_requires = >=3.12\n' > "$r/setup.cfg"
  ( cd "$r" && git add setup.cfg ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "unquoted setup.cfg python_requires = >=3.12 blocks"

  printf '[metadata]\nname = demo\n\n[options]\npython_requires = >3.11\n' > "$r/setup.cfg"
  ( cd "$r" && git add setup.cfg ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "unquoted setup.cfg python_requires = >3.11 blocks"

  printf '[metadata]\nname = demo\n\n[options]\npython_requires = >=3.14\n' > "$r/setup.cfg"
  ( cd "$r" && git add setup.cfg ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "unquoted setup.cfg python_requires = >=3.14 passes"

  # 3c. Multiline YAML workflow python-version lists & block scalars (changed-line only)
  printf 'name: matrix\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version:\n          - "3.12"\n          - "3.14"\n    steps:\n      - run: echo ok\n' > "$r/.github/workflows/matrix.yml"
  ( cd "$r" && git add .github/workflows/matrix.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "multiline workflow python-version list with 3.12 blocks"

  printf 'name: block\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: actions/setup-python@v5\n        with:\n          python-version: |\n            3.12\n            3.14\n' > "$r/.github/workflows/matrix.yml"
  ( cd "$r" && git add .github/workflows/matrix.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "multiline workflow python-version block scalar with 3.12 blocks"

  printf 'name: flow\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version: [\n          "3.14",\n          "3.12"\n        ]\n    steps:\n      - run: echo ok\n' > "$r/.github/workflows/matrix.yml"
  ( cd "$r" && git add .github/workflows/matrix.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "multiline workflow python-version flow array with 3.12 blocks"

  printf 'name: flow\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version: [\n          "3.14",\n          "3.15"\n        ]\n    steps:\n      - run: echo ok\n' > "$r/.github/workflows/matrix.yml"
  ( cd "$r" && git add .github/workflows/matrix.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "multiline workflow python-version flow array with 3.14/3.15 passes"

  printf 'name: matrix\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version:\n          - "3.14"\n          - "3.15"\n    steps:\n      - run: echo ok\n' > "$r/.github/workflows/matrix.yml"
  ( cd "$r" && git add .github/workflows/matrix.yml ) >/dev/null 2>&1
  ( cd "$r" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "multiline workflow python-version list with 3.14/3.15 passes"

  # 4. Untouched historical Python 3.12 debt does NOT block edits to unrelated lines
  r2="$(gg_mktemp_repo)" || { t_fail "cannot create legacy fixture"; return 1; }
  printf '[project]\nname = "legacy"\nrequires-python = ">=3.12"\ndescription = "old"\n' > "$r2/pyproject.toml"
  mkdir -p "$r2/.github/workflows"
  printf 'name: matrix\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version:\n          - "3.12"\n    steps:\n      - run: echo ok\n' > "$r2/.github/workflows/ci.yml"
  git -C "$r2" add pyproject.toml .github/workflows/ci.yml && _fp_seed_history "$r2" || {
    t_fail "cannot establish historical Python files"; return 1
  }
  printf '[project]\nname = "legacy"\nrequires-python = ">=3.12"\ndescription = "updated"\n' > "$r2/pyproject.toml"
  printf 'name: matrix\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version:\n          - "3.12"\n          - "3.14"\n    steps:\n      - run: echo ok\n' > "$r2/.github/workflows/ci.yml"
  git -C "$r2" add pyproject.toml .github/workflows/ci.yml &&
    test "$(git -C "$r2" diff --cached --name-only --diff-filter=M -- pyproject.toml)" = pyproject.toml &&
    test "$(git -C "$r2" diff --cached --name-only --diff-filter=M -- .github/workflows/ci.yml)" = .github/workflows/ci.yml || {
      t_fail "expected modifications to both historical files"; return 1
    }
  ( cd "$r2" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "untouched historical requires-python and workflow list 3.12 do not block unrelated edits"

  # Adding - "3.11" under an EXISTING untouched python-version: header MUST block
  printf 'name: matrix\non: [push]\njobs:\n  test:\n    runs-on: ubuntu-latest\n    strategy:\n      matrix:\n        python-version:\n          - "3.12"\n          - "3.11"\n    steps:\n      - run: echo ok\n' > "$r2/.github/workflows/ci.yml"
  git -C "$r2" add .github/workflows/ci.yml || { t_fail "cannot stage new matrix pin"; return 1; }
  _out="$(cd "$r2" && sh "$GG_ROOT/hooks/common/qa_gate.sh" 2>&1)"; _rc=$?
  t_expect_rc 1 "$_rc" "adding 3.11 under untouched multiline python-version header blocks"
  printf '%s\n' "$_out" | grep -Fq 'qa-gate BLOCK: .github/workflows/ci.yml:10 [policy.python_min_version]'
  t_assert $? "policy identifies the newly added matrix entry"

  # 5. Retired vigil-paradigm/ and renamed David-Martel/vigil-* URLs block; sentinel-* passes
  r3="$(gg_mktemp_repo)"
  printf 'See https://github.com/%s/repo for details.\n' "$_fp_org" > "$r3/README.md"
  ( cd "$r3" && git add README.md ) >/dev/null 2>&1
  _out="$(cd "$r3" && sh "$GG_ROOT/hooks/common/qa_gate.sh" 2>&1)"; _rc=$?
  t_expect_rc 1 "$_rc" "retired vigil-paradigm/ reference blocks"
  printf '%s\n' "$_out" | grep -q 'policy\.retired_vigil_ref'
  t_assert $? "diagnostic names policy.retired_vigil_ref"

  printf 'See https://github.com/%s/blob/main/README.md\n' "$_fp_old_repo" > "$r3/README.md"
  ( cd "$r3" && git add README.md ) >/dev/null 2>&1
  ( cd "$r3" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "renamed David-Martel/vigil-* URL blocks"

  printf 'See https://github.com/%s/blob/main/README.md\n' "$_fp_old_pyclarius" > "$r3/README.md"
  ( cd "$r3" && git add README.md ) >/dev/null 2>&1
  ( cd "$r3" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 1 "$?" "renamed pyclarius-vigil URL blocks"

  printf 'See https://github.com/David-Martel/sentinel-utils/blob/main/README.md\n' > "$r3/README.md"
  ( cd "$r3" && git add README.md ) >/dev/null 2>&1
  ( cd "$r3" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "sentinel-utils URL passes"

  # 6. Historical inline tag and historical/test paths are exempt; non-renamed repos pass
  printf 'Legacy link: https://github.com/%s/blob/main/README.md  # historical: pre-rebrand\n' "$_fp_old_repo" > "$r3/README.md"
  printf 'Still active: https://github.com/David-Martel/vigil-system/blob/main/README.md\n' >> "$r3/README.md"
  mkdir -p "$r3/docs/evidence" "$r3/tests"
  printf 'Audit record: https://github.com/%s/pull/1\n' "$_fp_old_repo" > "$r3/docs/evidence/audit.md"
  printf '# Fixture: https://github.com/%s/pull/2\n' "$_fp_old_repo" > "$r3/tests/test_sample.py"
  ( cd "$r3" && git add README.md docs/evidence/audit.md tests/test_sample.py ) >/dev/null 2>&1
  ( cd "$r3" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
  t_expect_rc 0 "$?" "# historical:, non-renamed repos, docs/evidence/, and tests/ pass"

  # 7. Per-repo .qa-gate.conf warn/off overrides work
  r4="$(gg_mktemp_repo)"
  printf 'policy.python_min_version=warn\npolicy.retired_vigil_ref=off\n' > "$r4/.qa-gate.conf"
  printf '[project]\nrequires-python = ">=3.12"\n' > "$r4/pyproject.toml"
  printf 'https://github.com/%s/blob/main/README.md\n' "$_fp_old_repo" > "$r4/README.md"
  ( cd "$r4" && git add .qa-gate.conf pyproject.toml README.md ) >/dev/null 2>&1
  _out="$(cd "$r4" && sh "$GG_ROOT/hooks/common/qa_gate.sh" 2>&1)"; _rc=$?
  t_expect_rc 0 "$_rc" "warn/off overrides allow commit without blocking"
  printf '%s\n' "$_out" | grep -q 'qa-gate WARN:'
  t_assert $? "warn mode prints non-blocking warning"

  # 7b. Typechange (T): replacing a tracked symlink with a regular file is checked
  r4b="$(gg_mktemp_repo)" || { t_fail "cannot create typechange fixture"; return 1; }
  _sym_oid="$(printf 'other.toml' | git -C "$r4b" hash-object -w --stdin)" &&
    git -C "$r4b" update-index --add --cacheinfo 120000 "$_sym_oid" pyproject.toml &&
    _fp_seed_history "$r4b" || { t_fail "cannot establish historical symlink"; return 1; }
  printf '[project]\nname = "demo"\nrequires-python = ">=3.12"\n' > "$r4b/pyproject.toml"
  # With core.symlinks=false, git add can retain the old link mode.
  _file_oid="$(git -C "$r4b" hash-object -w -- pyproject.toml)" &&
    git -C "$r4b" update-index --cacheinfo 100644 "$_file_oid" pyproject.toml &&
    test "$(git -C "$r4b" diff --cached --name-only --diff-filter=T)" = pyproject.toml || {
      t_fail "expected a staged symlink-to-file typechange"; return 1
    }
  _out="$(cd "$r4b" && sh "$GG_ROOT/hooks/common/qa_gate.sh" 2>&1)"; _rc=$?
  t_expect_rc 1 "$_rc" "typechange symlink->regular file with Python <=3.12 blocks"
  printf '%s\n' "$_out" | grep -Fq 'qa-gate BLOCK: pyproject.toml:3 [policy.python_min_version]'
  t_assert $? "policy identifies the floor in the replacement file"

  # 8. C/C++ clang-format gate (warns by default, blocks under cpp.clang_format=block; checks staged index content)
  if have clang-format; then
    r5="$(gg_mktemp_repo)"
    printf 'cpp.clang_format=block\n' > "$r5/.qa-gate.conf"
    printf 'int   main(  void ){return 0;}\n' > "$r5/main.c"
    ( cd "$r5" && git add .qa-gate.conf main.c ) >/dev/null 2>&1
    ( cd "$r5" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
    t_expect_rc 1 "$?" "cpp.clang_format=block rejects unformatted C file"

    # Unstaged formatting fix must NOT mask unformatted staged content
    clang-format -i "$r5/main.c"
    ( cd "$r5" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
    t_expect_rc 1 "$?" "cpp.clang_format=block still rejects unformatted staged C even when worktree is formatted"

    ( cd "$r5" && git add main.c ) >/dev/null 2>&1
    ( cd "$r5" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
    t_expect_rc 0 "$?" "cpp.clang_format=block accepts formatted C file"

    # Unstaged unformatted edits must NOT fail a cleanly formatted staged C file
    printf 'int   main(  void ){return   1;}\n' > "$r5/main.c"
    ( cd "$r5" && sh "$GG_ROOT/hooks/common/qa_gate.sh" ) >/dev/null 2>&1
    t_expect_rc 0 "$?" "cpp.clang_format=block accepts formatted staged C despite unformatted worktree edits"
  else
    t_skip "clang-format absent; skipped C/C++ formatting assertion"
  fi
}

# Create the history under test, including data today's policy must reject.
# Only create an unborn fixture HEAD. A rejected or incomplete seed would
# turn the changed-line and typechange probes into new-file tests.
_fp_seed_history() (
  cd "$1" || exit 1
  tree=$(git write-tree) &&
    commit=$(git commit-tree "$tree" -m "historical fixture") &&
    git update-ref HEAD "$commit" "" &&
    test "$(git rev-parse --verify 'HEAD^{tree}')" = "$tree"
)
