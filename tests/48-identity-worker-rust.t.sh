#!/bin/sh
# Category 48 — standalone zero-dependency Rust identity worker
# (tools/git-guard-identity-worker) unit/integration qualification, side-by-side
# differential parity against hooks/common/identity_worker.py, and live
# hooks/common/identity.sh integration via GIT_GUARD_IDENTITY_WORKER_BIN.
#
# Behaviour protected: the Rust process supervisor builds cleanly offline
# (--locked), passes its unit and black-box containment tests, matches the
# Python worker's CLI/exit-code/output/deadline/limit contract, runs
# hooks/common/identity.sh verify without invoking uv or Python, fails
# closed when GIT_GUARD_IDENTITY_WORKER_BIN points to a missing binary,
# and is validated directly by install.sh's qa_verify_materialized_tree gate
# (admitting Rust-only hosts without uv/Python and refusing promotion when
# the selected Rust worker fails --check-runtime even when Python is present).
#
# Breadcrumb: tools/git-guard-identity-worker/src/main.rs, hooks/common/identity.sh, install.sh
# shellcheck shell=sh

gg_iwr_native_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -aw "$1"
  else
    printf '%s' "$1"
  fi
}

t_case_identity_worker_rust() {
  t_begin "48 standalone Rust identity worker + differential parity"
  if ! command -v cargo >/dev/null 2>&1 || ! command -v rustc >/dev/null 2>&1; then
    t_skip "Rust identity worker: cargo/rustc unavailable"
    return
  fi

  gg_iwr_crate="$GG_ROOT/tools/git-guard-identity-worker"
  gg_iwr_manifest="$gg_iwr_crate/Cargo.toml"
  if [ ! -f "$gg_iwr_manifest" ]; then
    t_fail "Rust identity worker crate missing: $gg_iwr_manifest"
    return
  fi

  gg_iwr_target="$GG_T_TMPROOT/identity-worker-target"
  mkdir -p "$gg_iwr_target" || { t_fail "cannot allocate identity worker target dir"; return; }
  gg_iwr_manifest_native="$(gg_iwr_native_path "$gg_iwr_manifest")"
  gg_iwr_target_native="$(gg_iwr_native_path "$gg_iwr_target")"
  gg_iwr_log="$GG_T_TMPROOT/identity-worker-rust.log"

  if command -v rustfmt >/dev/null 2>&1 && cargo fmt --version >/dev/null 2>&1; then
    if cargo fmt --manifest-path "$gg_iwr_manifest_native" -- --check >"$gg_iwr_log" 2>&1; then
      t_ok "Rust identity worker formatting is clean"
    else
      t_fail "Rust identity worker formatting failed"
      cat "$gg_iwr_log" >&2
    fi
  else
    t_skip "Rust identity worker: rustfmt/cargo-fmt unavailable"
  fi

  if CARGO_TARGET_DIR="$gg_iwr_target_native" cargo test \
       --manifest-path "$gg_iwr_manifest_native" --locked >"$gg_iwr_log" 2>&1; then
    t_ok "Rust identity worker unit and containment tests pass (--locked)"
  else
    t_fail "Rust identity worker cargo test --locked failed"
    cat "$gg_iwr_log" >&2
    return
  fi

  if CARGO_TARGET_DIR="$gg_iwr_target_native" cargo build \
       --manifest-path "$gg_iwr_manifest_native" --locked >"$gg_iwr_log" 2>&1; then
    t_ok "Rust identity worker binary builds cleanly (--locked)"
  else
    t_fail "Rust identity worker cargo build --locked failed"
    cat "$gg_iwr_log" >&2
    return
  fi

  gg_iwr_bin="$gg_iwr_target/debug/git-guard-identity-worker"
  if gg_is_windows; then gg_iwr_bin="$gg_iwr_bin.exe"; fi
  if [ -f "$gg_iwr_bin" ] && [ -x "$gg_iwr_bin" ]; then
    t_ok "compiled Rust identity worker binary is executable"
  else
    t_fail "compiled Rust identity worker binary missing at $gg_iwr_bin"
    return
  fi

  # --- Side-by-side differential parity against hooks/common/identity_worker.py ---
  gg_iwr_lab="$(mktemp -d "$GG_T_TMPROOT/gg-iwr-diff.XXXXXX")" || { t_fail "diff lab dir"; return; }
  if command -v uv >/dev/null 2>&1; then
    gg_iwr_pyreq='>=3.10'
    case "$(uname -s 2>/dev/null || :)" in Darwin) gg_iwr_pyreq='>=3.13' ;; esac
    gg_iwr_py_worker="$(gg_iwr_native_path "$GG_ROOT/hooks/common/identity_worker.py")"
    gg_iwr_py_exe="$(uv run --offline --no-project --no-config --no-python-downloads \
      --python "$gg_iwr_pyreq" python -I -S -B -c 'import sys; print(sys.executable)' 2>/dev/null | tr -d '\r')"
    if [ -n "$gg_iwr_py_exe" ]; then
      # 1. --check-runtime parity
      "$gg_iwr_bin" --check-runtime >"$gg_iwr_lab/rt-rs.out" 2>"$gg_iwr_lab/rt-rs.err"
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --check-runtime >"$gg_iwr_lab/rt-py.out" 2>"$gg_iwr_lab/rt-py.err"
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 0 ] && [ "$gg_iwr_rc_py" -eq 0 ]; then
        t_ok "differential parity: --check-runtime exits 0 on both Rust and Python"
      else
        t_fail "differential parity: --check-runtime mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi

      # 2. Normal exit 0 + identical stdout/stderr capture
      gg_iwr_rs_out="$(gg_iwr_native_path "$gg_iwr_lab/ok-rs.out")"
      gg_iwr_rs_err="$(gg_iwr_native_path "$gg_iwr_lab/ok-rs.err")"
      gg_iwr_py_out="$(gg_iwr_native_path "$gg_iwr_lab/ok-py.out")"
      gg_iwr_py_err="$(gg_iwr_native_path "$gg_iwr_lab/ok-py.err")"
      gg_iwr_ok_code='import os; os.write(1, b"hello-parity\n"); os.write(2, b"warn-parity\n")'
      "$gg_iwr_bin" --timeout-seconds 5 --output "$gg_iwr_rs_out" --error "$gg_iwr_rs_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c "$gg_iwr_ok_code" 2>"$gg_iwr_lab/ok-rs.sup"
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --timeout-seconds 5 --output "$gg_iwr_py_out" --error "$gg_iwr_py_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c "$gg_iwr_ok_code" 2>"$gg_iwr_lab/ok-py.sup"
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 0 ] && [ "$gg_iwr_rc_py" -eq 0 ] &&
         cmp -s "$gg_iwr_lab/ok-rs.out" "$gg_iwr_lab/ok-py.out" &&
         cmp -s "$gg_iwr_lab/ok-rs.err" "$gg_iwr_lab/ok-py.err"; then
        t_ok "differential parity: normal exit 0 and stdout/stderr bytes match identically"
      else
        t_fail "differential parity: normal run mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi

      # 3. Non-zero child exit code propagation (exit 7)
      gg_iwr_rs_out="$(gg_iwr_native_path "$gg_iwr_lab/nz-rs.out")"
      gg_iwr_rs_err="$(gg_iwr_native_path "$gg_iwr_lab/nz-rs.err")"
      gg_iwr_py_out="$(gg_iwr_native_path "$gg_iwr_lab/nz-py.out")"
      gg_iwr_py_err="$(gg_iwr_native_path "$gg_iwr_lab/nz-py.err")"
      gg_iwr_nz_code='import os, sys; os.write(1, b"partial-row\n"); sys.exit(7)'
      "$gg_iwr_bin" --timeout-seconds 5 --output "$gg_iwr_rs_out" --error "$gg_iwr_rs_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c "$gg_iwr_nz_code" 2>"$gg_iwr_lab/nz-rs.sup"
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --timeout-seconds 5 --output "$gg_iwr_py_out" --error "$gg_iwr_py_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c "$gg_iwr_nz_code" 2>"$gg_iwr_lab/nz-py.sup"
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 7 ] && [ "$gg_iwr_rc_py" -eq 7 ] &&
         cmp -s "$gg_iwr_lab/nz-rs.out" "$gg_iwr_lab/nz-py.out"; then
        t_ok "differential parity: non-zero exit code (7) and output match"
      else
        t_fail "differential parity: non-zero exit mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi

      # 4. Timeout exit 124 + deadline diagnostic
      gg_iwr_rs_out="$(gg_iwr_native_path "$gg_iwr_lab/to-rs.out")"
      gg_iwr_rs_err="$(gg_iwr_native_path "$gg_iwr_lab/to-rs.err")"
      gg_iwr_py_out="$(gg_iwr_native_path "$gg_iwr_lab/to-py.out")"
      gg_iwr_py_err="$(gg_iwr_native_path "$gg_iwr_lab/to-py.err")"
      "$gg_iwr_bin" --timeout-seconds 1 --output "$gg_iwr_rs_out" --error "$gg_iwr_rs_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c 'import time; time.sleep(30)' 2>"$gg_iwr_lab/to-rs.sup"
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --timeout-seconds 1 --output "$gg_iwr_py_out" --error "$gg_iwr_py_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c 'import time; time.sleep(30)' 2>"$gg_iwr_lab/to-py.sup"
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 124 ] && [ "$gg_iwr_rc_py" -eq 124 ] &&
         grep -q 'deadline exceeded' "$gg_iwr_lab/to-rs.sup" &&
         grep -q 'deadline exceeded' "$gg_iwr_lab/to-py.sup"; then
        t_ok "differential parity: timeout exits 124 with matching deadline diagnostic"
      else
        t_fail "differential parity: timeout mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi

      # 5. Output cap (> 1 MiB) exit 125
      gg_iwr_rs_out="$(gg_iwr_native_path "$gg_iwr_lab/ov-rs.out")"
      gg_iwr_rs_err="$(gg_iwr_native_path "$gg_iwr_lab/ov-rs.err")"
      gg_iwr_py_out="$(gg_iwr_native_path "$gg_iwr_lab/ov-py.out")"
      gg_iwr_py_err="$(gg_iwr_native_path "$gg_iwr_lab/ov-py.err")"
      "$gg_iwr_bin" --timeout-seconds 5 --output "$gg_iwr_rs_out" --error "$gg_iwr_rs_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c 'import os; os.write(1, b"x" * 1048577)' 2>"$gg_iwr_lab/ov-rs.sup"
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --timeout-seconds 5 --output "$gg_iwr_py_out" --error "$gg_iwr_py_err" -- \
        "$gg_iwr_py_exe" -I -S -B -c 'import os; os.write(1, b"x" * 1048577)' 2>"$gg_iwr_lab/ov-py.sup"
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 125 ] && [ "$gg_iwr_rc_py" -eq 125 ] &&
         grep -q 'exceeded 1 MiB' "$gg_iwr_lab/ov-rs.sup" &&
         grep -q 'exceeded 1 MiB' "$gg_iwr_lab/ov-py.sup"; then
        t_ok "differential parity: >1 MiB output exits 125 with matching diagnostic"
      else
        t_fail "differential parity: >1 MiB mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi

      # 6. Invalid argument exit 2
      "$gg_iwr_bin" --timeout-seconds 0 --output "$gg_iwr_rs_out" --error "$gg_iwr_rs_err" -- \
        "$gg_iwr_py_exe" -c 'pass' >/dev/null 2>&1
      gg_iwr_rc_rs=$?
      uv run --offline --no-project --no-config --no-python-downloads \
        --python "$gg_iwr_pyreq" python -I -S -B "$gg_iwr_py_worker" \
        --timeout-seconds 0 --output "$gg_iwr_py_out" --error "$gg_iwr_py_err" -- \
        "$gg_iwr_py_exe" -c 'pass' >/dev/null 2>&1
      gg_iwr_rc_py=$?
      if [ "$gg_iwr_rc_rs" -eq 2 ] && [ "$gg_iwr_rc_py" -eq 2 ]; then
        t_ok "differential parity: invalid --timeout-seconds 0 exits 2 on both"
      else
        t_fail "differential parity: invalid arg mismatch (rust=$gg_iwr_rc_rs, py=$gg_iwr_rc_py)"
      fi
    else
      t_skip "differential parity: offline Python runtime unavailable via uv"
    fi
  else
    t_skip "differential parity: uv unavailable"
  fi

  # --- Real hooks/common/identity.sh verification via GIT_GUARD_IDENTITY_WORKER_BIN ---
  if gg_id_ready; then
    gg_iwr_idlab="$gg_iwr_lab/id"
    mkdir -p "$gg_iwr_idlab/trip"
    gg_iwr_marker="$gg_iwr_idlab/interpreter-calls"
    : > "$gg_iwr_marker"
    for gg_iwr_tw in uv python python3 py; do
      printf '#!/bin/sh\nprintf "%%s %%s\\n" "%s" "$*" >> "%s"\nexit 97\n' \
        "$gg_iwr_tw" "$gg_iwr_marker" > "$gg_iwr_idlab/trip/$gg_iwr_tw"
      chmod +x "$gg_iwr_idlab/trip/$gg_iwr_tw"
    done

    gg_id_lab "$gg_iwr_idlab" || { t_fail "build identity lab for Rust worker"; rm -rf "$gg_iwr_lab"; return; }
    gg_iwr_repo="$(gg_mktemp_repo)" || { t_fail "repo for Rust worker verify"; rm -rf "$gg_iwr_lab"; return; }
    gg_id_commit "$gg_iwr_repo" "$gg_iwr_idlab/keys/claude@testhost" claude "feat: verified by rust worker"
    gg_iwr_clean="$(git -C "$gg_iwr_repo" rev-parse HEAD)"
    gg_id_commit "$gg_iwr_repo" "$gg_iwr_idlab/keys/claude@testhost" codex "feat: mismatched trailer"

    (cd "$gg_iwr_repo" && PATH="$gg_iwr_idlab/trip:$PATH" \
      GIT_GUARD_IDENTITY_WORKER_BIN="$gg_iwr_bin" \
      sh "$GG_ROOT/hooks/common/identity.sh" verify \
        --allowed-signers "$gg_iwr_idlab/allowed_signers" "$gg_iwr_clean" \
        >"$gg_iwr_idlab/clean.out" 2>&1)
    t_expect_rc 0 "$?" "identity.sh verify via GIT_GUARD_IDENTITY_WORKER_BIN passes clean commit"
    if [ -s "$gg_iwr_marker" ]; then
      t_fail "identity.sh via Rust worker invoked an interpreter ($(head -n 1 "$gg_iwr_marker"))"
    else
      t_ok "identity.sh via Rust worker ran with zero uv/Python invocations"
    fi

    (cd "$gg_iwr_repo" && PATH="$gg_iwr_idlab/trip:$PATH" \
      GIT_GUARD_IDENTITY_WORKER_BIN="$gg_iwr_bin" \
      sh "$GG_ROOT/hooks/common/identity.sh" verify \
        --allowed-signers "$gg_iwr_idlab/allowed_signers" "$gg_iwr_clean..HEAD" \
        >"$gg_iwr_idlab/mis.out" 2>&1)
    t_expect_rc 1 "$?" "identity.sh verify via GIT_GUARD_IDENTITY_WORKER_BIN detects mismatched trailer"
    grep -q "signed by 'claude' but Agent trailer is 'codex'" "$gg_iwr_idlab/mis.out"
    t_assert "$?" "identity.sh via Rust worker reports exact mismatch details"

    # Fail-closed positive control: missing explicit GIT_GUARD_IDENTITY_WORKER_BIN must exit 3.
    (cd "$gg_iwr_repo" && \
      GIT_GUARD_IDENTITY_WORKER_BIN="/nonexistent/git-guard-identity-worker" \
      sh "$GG_ROOT/hooks/common/identity.sh" verify \
        --allowed-signers "$gg_iwr_idlab/allowed_signers" "$gg_iwr_clean" \
        >"$gg_iwr_idlab/missing.out" 2>&1)
    t_expect_rc 3 "$?" "missing explicit GIT_GUARD_IDENTITY_WORKER_BIN fails closed (exit 3)"
    grep -q 'GIT_GUARD_IDENTITY_WORKER_BIN' "$gg_iwr_idlab/missing.out"
    t_assert "$?" "missing explicit GIT_GUARD_IDENTITY_WORKER_BIN names the offending variable"

    gg_rmrepo "$gg_iwr_repo"
  else
    gg_id_skip_or_fail "identity.sh Rust worker integration"
  fi

  # --- install.sh qa_verify_materialized_tree promotion-gate controls ---
  gg_iwr_inst="$gg_iwr_lab/inst"
  gg_iwr_tree="$gg_iwr_inst/tree"
  gg_iwr_fakehome="$gg_iwr_inst/home"
  mkdir -p "$gg_iwr_tree/hooks/common" "$gg_iwr_inst/trip" "$gg_iwr_fakehome"
  printf '#!/bin/sh\nexit 0\n' > "$gg_iwr_tree/hooks/pre-commit"
  chmod +x "$gg_iwr_tree/hooks/pre-commit"
  printf '#!/bin/sh\nexit 0\n' > "$gg_iwr_tree/hooks/common/qa_gate.sh"
  cp "$GG_ROOT/hooks/common/identity.sh" "$gg_iwr_tree/hooks/common/identity.sh"
  cp "$GG_ROOT/hooks/common/identity_worker.py" "$gg_iwr_tree/hooks/common/identity_worker.py"

  gg_iwr_inst_marker="$gg_iwr_inst/interpreter-calls"
  : > "$gg_iwr_inst_marker"
  for gg_iwr_tw in uv python python3 py; do
    printf '#!/bin/sh\nprintf "%%s %%s\\n" "%s" "$*" >> "%s"\nexit 97\n' \
      "$gg_iwr_tw" "$gg_iwr_inst_marker" > "$gg_iwr_inst/trip/$gg_iwr_tw"
    chmod +x "$gg_iwr_inst/trip/$gg_iwr_tw"
  done

  gg_iwr_gate="$gg_iwr_inst/gate.sh"
  {
    printf '#!/bin/sh\nset -u\n'
    sed -n '/^vnc_dead_state() {$/,/^}$/p; /^vnc_alive() {$/,/^}$/p; /^verify_native_containment() {$/,/^}$/p; /^qa_verify_materialized_tree() {$/,/^}$/p' \
      "$GG_ROOT/install.sh"
    printf 'qa_verify_materialized_tree "$1"\n'
  } > "$gg_iwr_gate"

  gg_iwr_wname="git-guard-identity-worker"
  gg_iwr_broken_bin="$gg_iwr_inst/broken-worker"
  if gg_is_windows; then
    gg_iwr_wname="git-guard-identity-worker.exe"
    gg_iwr_broken_bin="$gg_iwr_broken_bin.exe"
  fi
  gg_iwr_broken_src="$gg_iwr_inst/broken_worker.rs"
  printf 'fn main() { std::process::exit(1); }\n' > "$gg_iwr_broken_src"
  if rustc --edition=2021 -o "$(gg_iwr_native_path "$gg_iwr_broken_bin")" \
       "$(gg_iwr_native_path "$gg_iwr_broken_src")" >"$gg_iwr_inst/broken-build.log" 2>&1; then
    t_ok "compiled failing Rust worker control binary"
  else
    t_fail "failed to compile failing Rust worker control binary"
    cat "$gg_iwr_inst/broken-build.log" >&2
    rm -rf "$gg_iwr_lab"
    return
  fi

  # Control 1: Rust-only host via explicit GIT_GUARD_IDENTITY_WORKER_BIN passes without uv/Python.
  : > "$gg_iwr_inst_marker"
  ( PATH="$gg_iwr_inst/trip:$PATH" HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="$gg_iwr_bin" \
    sh "$gg_iwr_gate" "$gg_iwr_tree" >"$gg_iwr_inst/explicit-ok.out" 2>&1 )
  t_expect_rc 0 "$?" "install gate: valid GIT_GUARD_IDENTITY_WORKER_BIN passes on Rust-only host"
  if [ -s "$gg_iwr_inst_marker" ]; then
    t_fail "install gate: explicit Rust worker invoked an interpreter ($(head -n 1 "$gg_iwr_inst_marker"))"
  else
    t_ok "install gate: explicit Rust worker ran with zero uv/Python invocations"
  fi

  # Control 2: Broken explicit GIT_GUARD_IDENTITY_WORKER_BIN fails closed even with real Python/uv.
  ( HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="$gg_iwr_broken_bin" \
    sh "$gg_iwr_gate" "$gg_iwr_tree" >"$gg_iwr_inst/explicit-broken.out" 2>&1 )
  t_expect_rc 2 "$?" "install gate: broken GIT_GUARD_IDENTITY_WORKER_BIN fails closed (rc 2)"
  grep -q 'VERIFY FAILED' "$gg_iwr_inst/explicit-broken.out"
  t_assert "$?" "install gate: broken GIT_GUARD_IDENTITY_WORKER_BIN reports VERIFY FAILED"

  # Control 3: Missing explicit GIT_GUARD_IDENTITY_WORKER_BIN fails closed even with real Python/uv.
  ( HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="/nonexistent/$gg_iwr_wname" \
    sh "$gg_iwr_gate" "$gg_iwr_tree" >"$gg_iwr_inst/explicit-missing.out" 2>&1 )
  t_expect_rc 2 "$?" "install gate: missing GIT_GUARD_IDENTITY_WORKER_BIN fails closed (rc 2)"
  grep -q 'GIT_GUARD_IDENTITY_WORKER_BIN' "$gg_iwr_inst/explicit-missing.out"
  t_assert "$?" "install gate: missing GIT_GUARD_IDENTITY_WORKER_BIN names the variable"

  # Controls 4-7: Auto-discovered Rust worker (candidate tree & deployed $HOME/.local/share/git-guard/bin).
  # On Windows this exercises the unmodified identity.sh directly; on POSIX we strip the
  # gg_native_runner() marker in a copy so the non-native worker selection path is covered too.
  gg_iwr_auto_tree="$gg_iwr_tree"
  if ! gg_is_windows; then
    gg_iwr_auto_tree="$gg_iwr_inst/worker-only-tree"
    mkdir -p "$gg_iwr_auto_tree/hooks/common"
    cp "$gg_iwr_tree/hooks/pre-commit" "$gg_iwr_auto_tree/hooks/pre-commit"
    cp "$gg_iwr_tree/hooks/common/qa_gate.sh" "$gg_iwr_auto_tree/hooks/common/qa_gate.sh"
    cp "$gg_iwr_tree/hooks/common/identity_worker.py" "$gg_iwr_auto_tree/hooks/common/identity_worker.py"
    sed 's/gg_native_runner()/gg_native_disabled()/g' \
      "$gg_iwr_tree/hooks/common/identity.sh" > "$gg_iwr_auto_tree/hooks/common/identity.sh"
  fi

  # Control 4: Candidate-tree release Rust worker passes on Rust-only host (zero uv/Python).
  gg_iwr_cand_dir="$gg_iwr_auto_tree/tools/git-guard-identity-worker/target/release"
  mkdir -p "$gg_iwr_cand_dir"
  cp "$gg_iwr_bin" "$gg_iwr_cand_dir/$gg_iwr_wname"
  chmod +x "$gg_iwr_cand_dir/$gg_iwr_wname"
  : > "$gg_iwr_inst_marker"
  ( PATH="$gg_iwr_inst/trip:$PATH" HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="" \
    sh "$gg_iwr_gate" "$gg_iwr_auto_tree" >"$gg_iwr_inst/cand-ok.out" 2>&1 )
  t_expect_rc 0 "$?" "install gate: candidate-tree Rust worker passes on Rust-only host"
  if [ -s "$gg_iwr_inst_marker" ]; then
    t_fail "install gate: candidate-tree Rust worker invoked an interpreter ($(head -n 1 "$gg_iwr_inst_marker"))"
  else
    t_ok "install gate: candidate-tree Rust worker ran with zero uv/Python invocations"
  fi

  # Control 5: Broken candidate-tree Rust worker fails closed even when real uv/Python are available.
  cp "$gg_iwr_broken_bin" "$gg_iwr_cand_dir/$gg_iwr_wname"
  chmod +x "$gg_iwr_cand_dir/$gg_iwr_wname"
  ( HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="" \
    sh "$gg_iwr_gate" "$gg_iwr_auto_tree" >"$gg_iwr_inst/cand-broken.out" 2>&1 )
  t_expect_rc 2 "$?" "install gate: broken candidate-tree Rust worker fails closed (rc 2)"
  grep -q 'VERIFY FAILED' "$gg_iwr_inst/cand-broken.out"
  t_assert "$?" "install gate: broken candidate-tree Rust worker refuses promotion without Python fallback"
  rm -f "$gg_iwr_cand_dir/$gg_iwr_wname"

  # Control 6: Deployed $HOME/.local/share/git-guard/bin Rust worker passes on Rust-only host.
  gg_iwr_dep_dir="$gg_iwr_fakehome/.local/share/git-guard/bin"
  mkdir -p "$gg_iwr_dep_dir"
  cp "$gg_iwr_bin" "$gg_iwr_dep_dir/$gg_iwr_wname"
  chmod +x "$gg_iwr_dep_dir/$gg_iwr_wname"
  : > "$gg_iwr_inst_marker"
  ( PATH="$gg_iwr_inst/trip:$PATH" HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="" \
    sh "$gg_iwr_gate" "$gg_iwr_auto_tree" >"$gg_iwr_inst/dep-ok.out" 2>&1 )
  t_expect_rc 0 "$?" "install gate: deployed Rust worker passes on Rust-only host"
  if [ -s "$gg_iwr_inst_marker" ]; then
    t_fail "install gate: deployed Rust worker invoked an interpreter ($(head -n 1 "$gg_iwr_inst_marker"))"
  else
    t_ok "install gate: deployed Rust worker ran with zero uv/Python invocations"
  fi

  # Control 7: Broken deployed Rust worker fails closed even when real uv/Python are available.
  cp "$gg_iwr_broken_bin" "$gg_iwr_dep_dir/$gg_iwr_wname"
  chmod +x "$gg_iwr_dep_dir/$gg_iwr_wname"
  ( HOME="$gg_iwr_fakehome" USERPROFILE="$gg_iwr_fakehome" \
    GIT_GUARD_IDENTITY_WORKER_MODE="" GIT_GUARD_IDENTITY_WORKER_BIN="" \
    sh "$gg_iwr_gate" "$gg_iwr_auto_tree" >"$gg_iwr_inst/dep-broken.out" 2>&1 )
  t_expect_rc 2 "$?" "install gate: broken deployed Rust worker fails closed (rc 2)"
  grep -q 'VERIFY FAILED' "$gg_iwr_inst/dep-broken.out"
  t_assert "$?" "install gate: broken deployed Rust worker refuses promotion without Python fallback"

  rm -rf "$gg_iwr_lab"
}
