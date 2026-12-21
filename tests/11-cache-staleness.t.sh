#!/bin/sh
# Category 11 — the ast-grep rule-cache staleness check must fail SAFE.
#
# Background. qa_gate.sh decides whether its validated rule cache is current by
# asking find for any source rule newer than the cache stamp:
#
#     "$QA_FIND" "$src" -name '*.yml' -newer "$stamp" -print 2>/dev/null
#
# uutils find — routinely first on PATH via a ~/bin coreutils shim — cannot
# evaluate that predicate combination ("the argument '--name <PATTERN>' cannot
# be used multiple times"). The call site discards stderr, so the failure is
# INVISIBLE: an errored query and a genuinely-fresh cache both produce empty
# output. Treating empty as "fresh" certifies a stale cache FOREVER, silently
# enforcing rules the caller never selected — the same fail-open shape as the
# `grep -e` PEM hole fixed in git-guard#10.
#
# The fix probes find's capability once and, when the probe fails, forces a
# rebuild instead of trusting the answer. Rebuilding unnecessarily costs ~30s
# once; wrongly skipping it has no symptom at all. Slow-but-correct beats
# fast-but-blind for a gate.
#
# These cases pin BOTH controls, because a discriminator that always returns
# "capable" would pass a positive-only test while restoring the bug.

# _find_probe FINDBIN — replicate qa_gate's capability probe. Echoes the number
# of matches; the probe treats exactly 1 as "capable".
_find_probe() {
  _t="$(mktemp -d)" || return 99
  : > "$_t/stamp"
  : > "$_t/probe.yml"
  touch -t 202001010000 "$_t/stamp" 2>/dev/null
  _n="$("$1" "$_t" -name '*.yml' -newer "$_t/stamp" -print 2>/dev/null | wc -l)"
  rm -rf "$_t"
  printf '%s' "$_n" | tr -d ' \t\n'
}

t_case_cache_staleness() {
  t_begin "11 rule-cache staleness check fails safe on an incapable find"

  # ---- POSITIVE control: a capable find must be recognised as capable -------
  # Without this, a probe hardwired to "incapable" would rebuild on every single
  # commit — correct, but a ~30s tax per commit that would get the gate disabled.
  if [ -x /usr/bin/find ]; then
    _got="$(_find_probe /usr/bin/find)"
    if [ "$_got" = "1" ]; then
      t_ok "positive control: GNU find is detected as capable"
    else
      t_fail "positive control: GNU find probe returned '$_got', expected 1 (would force a rebuild every commit)"
    fi
  else
    t_skip "positive control: /usr/bin/find absent"
  fi

  # ---- NEGATIVE control: an incapable find must NOT be trusted --------------
  # Stub a find that fails exactly the way uutils find does.
  _stub="$(mktemp -d)" || { t_fail "cannot mktemp"; return 0; }
  cat > "$_stub/find" <<'EOS'
#!/bin/sh
echo "error: the argument '--name <PATTERN>' cannot be used multiple times" >&2
exit 2
EOS
  chmod +x "$_stub/find"
  _got="$(_find_probe "$_stub/find")"
  if [ "$_got" = "1" ]; then
    t_fail "negative control: a FAILING find was reported capable — the cache would be certified fresh forever"
  else
    t_ok "negative control: failing find is not trusted (probe=$_got)"
  fi
  rm -rf "$_stub"

  # ---- the guard is actually WIRED to the staleness decision ----------------
  # The probe is worthless if the freshness branch ignores it. Assert the
  # capability flag gates the `-newer` query rather than sitting unused.
  _q="$GG_ROOT/hooks/common/qa_gate.sh"
  if grep -q 'QA_FIND_OK' "$_q" 2>/dev/null &&
     grep -q 'if \[ "\$QA_FIND_OK" = "1" \]; then' "$_q" 2>/dev/null; then
    t_ok "wiring: staleness query is guarded by the capability probe"
  else
    t_fail "wiring: qa_gate.sh runs the '-newer' freshness query without checking QA_FIND_OK"
  fi

  # ---- no unguarded fail-open freshness path remains ------------------------
  # The original bug in one line: `-newer` feeding a freshness decision with
  # stderr discarded and no capability check. Catch a reintroduction.
  if grep -n -- '-newer' "$_q" 2>/dev/null | grep -qv 'QA_FIND_OK\|^\s*#'; then
    # There IS a -newer line (expected); confirm the capability flag precedes it.
    _newer_line="$(grep -n -- '-newer "\$stamp"' "$_q" 2>/dev/null | head -1 | cut -d: -f1)"
    _flag_line="$(grep -n 'if \[ "\$QA_FIND_OK" = "1" \]; then' "$_q" 2>/dev/null | head -1 | cut -d: -f1)"
    if [ -n "$_newer_line" ] && [ -n "$_flag_line" ] && [ "$_flag_line" -lt "$_newer_line" ]; then
      t_ok "ordering: capability check precedes the staleness query"
    else
      t_fail "ordering: could not confirm the capability check precedes the '-newer' query (flag=$_flag_line newer=$_newer_line)"
    fi
  else
    # No '-newer' query at all means the freshness mechanism changed. Passing
    # here would let this case go green without checking anything; fail so the
    # case is rewritten against the new mechanism.
    t_fail "ordering: no '-newer' freshness query found in qa_gate.sh; update this case to the new staleness check"
  fi

  return 0
}

_cache_gate() (
  cd "$ci_repo" || exit 2
  GIT_GUARD_RULE_CACHE="$ci_cache" GIT_GUARD_RULES_DIR="$ci_src" \
    sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$1" 2>&1
)

# Protects: the Rust BLOCK rules on a shared cache hit and during cold starts.
# Detects: a stamped file in place of rust/, lost rules, a truncated config,
# or partial validation being accepted as a successful scan.
# Needs: real ast-grep, git and the isolated static-mut fixture in tests/lib.sh.
# Breadcrumb: hooks/common/qa_gate.sh qa_refresh_rule_cache and qa_astgrep_run.
t_case_cache_integrity() {
  t_begin "11 partial ast-grep caches never silence a BLOCK rule"
  if ! gg_has_astgrep; then t_skip "cache integrity requires ast-grep"; return 0; fi
  ci_repo="$(gg_mktemp_repo)" || { t_fail "cannot create cache fixture"; return; }
  ci_root="$(mktemp -d "$GG_T_TMPROOT/cache-integrity.XXXXXX")" || { t_fail "cannot create cache root"; return; }
  ci_src="$ci_root/rules"; ci_cache="$ci_root/cache"; ci_log="$ci_root/gate.log"
  ci_pointer="$ci_cache/.git-guard-generation"
  mkdir "$ci_cache"
  printf 'retain\n' > "$ci_cache/unrelated.txt"
  mkdir -p "$ci_src/rust/panics"
  cp "$GG_BUNDLED/rust/avoid-static-mut.yml" "$GG_BUNDLED/rust/no-glob-reexport.yml" "$ci_src/rust/"
  cp "$GG_BUNDLED/rust/panics/unsafe-with-panic.yml" "$ci_src/rust/panics/"
  gg_write_conf "$ci_repo" rust.fmt=off
  gg_fixture_static_mut "$ci_repo"
  (cd "$ci_repo" && git add src/bad.rs) || { t_fail "cannot stage static mut"; return; }

  _cache_gate "$ci_log" & ci_pid=$!
  _cache_gate "$ci_root/peer.log"; ci_peer=$?
  wait "$ci_pid"; ci_first=$?
  if [ "$ci_first:$ci_peer" = 1:1 ] && grep -q "rule 'avoid-static-mut'" "$ci_log" &&
     grep -q "rule 'avoid-static-mut'" "$ci_root/peer.log"; then
    t_ok "both concurrent cold scans enforce the staged rule"
  else t_fail "concurrent cold scans lost a BLOCK diagnostic"; fi

  for ci_fault in directory rule config; do
    ci_before="$(cat "$ci_pointer")" || { t_fail "missing cache pointer"; return; }
    ci_dir="$ci_cache/$ci_before"
    case "$ci_fault" in
      directory)
        mv "$ci_dir/rust" "$ci_root/saved-rust" || { t_fail "cannot seed directory fault"; return; }
        printf 'id: vec-push-in-loop\n' > "$ci_dir/rust"
        printf 'ruleDirs: []\n' > "$ci_dir/sgconfig.generated.yml" ;;
      rule) rm "$ci_dir/rust/avoid-static-mut.yml" || { t_fail "cannot seed missing rule"; return; } ;;
      config) printf 'ruleDirs: []\n' > "$ci_dir/sgconfig.generated.yml" ;;
    esac
    _cache_gate "$ci_log"; ci_rc=$?
    ci_after="$(cat "$ci_pointer")"
    if [ "$ci_rc" = 1 ] && grep -q "rule 'avoid-static-mut'" "$ci_log" &&
       [ "$ci_before" != "$ci_after" ] && [ -f "$ci_cache/$ci_after/rust/avoid-static-mut.yml" ]; then
      t_ok "stamped cache repaired and enforced after $ci_fault fault"
    else t_fail "missing BLOCK after $ci_fault fault (rc=$ci_rc)"; fi
  done
  printf 'fn main() {}\n' > "$ci_repo/src/bad.rs"
  (cd "$ci_repo" && git add src/bad.rs) || { t_fail "cannot stage clean source"; return; }
  _cache_gate "$ci_log"; ci_rc=$?
  if [ "$ci_rc" = 0 ] && ! grep -q 'revalidating' "$ci_log"; then
    t_ok "clean source passes on a warm cache"
  else t_fail "warm cache rebuilt or blocked clean code"; fi
  printf 'not: [valid\n' > "$ci_src/rust/avoid-static-mut.yml"
  touch -t 200001010000 "$ci_src/rust/avoid-static-mut.yml"
  _cache_gate "$ci_log"; ci_rc=$?
  if [ "$ci_rc" = 1 ] && grep -q 'avoid-static-mut.yml' "$ci_log" && [ "$(cat "$ci_pointer")" = "$ci_after" ]; then
    t_ok "older invalid rule blocks without certifying the other two"
  else t_fail "incomplete validation passed or remained stamped"; fi
  if [ "$(cat "$ci_cache/unrelated.txt")" = retain ]; then t_ok "unrelated files stay intact"
  else t_fail "cache refresh discarded unrelated files"; fi
  gg_rmrepo "$ci_repo"
}
