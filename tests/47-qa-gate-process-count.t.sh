#!/bin/sh
# Category 47 — the QA gate does the same checks with far fewer processes.
#
# Behaviour protected:
#   - A quiet docs-only commit starts no scanner, date, grep, wc, touch or Python: the
#     extension filters run in the shell, the find capability probe runs only
#     when the ast-grep cache needs it, and the size check is one find.
#   - Staged JSON (and YAML) files are parsed by ONE interpreter per format,
#     and the invalid ones are still named and still block.
#   - `qa_gate.sh --get-prefix mandate.` answers without a subshell per key.
#   - mandate_scan.sh probes timeout(1) once per run, not once per route.
#   - The shell extension filter selects exactly what `grep -E` selects,
#     including names with spaces, upper-case extensions and suffix lookalikes.
#
# Why: on dtm-p1gen9 (Windows, Git Bash) every process start costs 20-50 ms
# idle and much more under load; the gate measured 37 s on a loaded host,
# mostly in small processes. Counting starts, like category 46 counting walks,
# fails on the old code without depending on how busy the host is.
#
# What a failure means: a per-file or per-lookup process came back, or a
# filter now selects different files than the gate's EREs.
# shellcheck shell=sh

# gg_pc_shims DIR LOG TOOL... — put a logging wrapper for each TOOL in DIR.
# Each start appends "TOOL" (plus the arguments, for timeout) to LOG.
gg_pc_shims() {
  gg_pc_dir=$1; gg_pc_log=$2; shift 2
  mkdir -p "$gg_pc_dir"
  for gg_pc_tool do
    gg_pc_real="$(command -v "$gg_pc_tool" 2>/dev/null)" || continue
    case "$gg_pc_real" in /*|[A-Za-z]:*) : ;; *) continue ;; esac
    if [ "$gg_pc_tool" = timeout ]; then
      gg_pc_args='"$*"'
    else
      gg_pc_args=''
    fi
    cat > "$gg_pc_dir/$gg_pc_tool" <<GG_PC_SHIM
#!/bin/sh
printf '%s %s\n' "$gg_pc_tool" $gg_pc_args >> "$gg_pc_log"
exec "$gg_pc_real" "\$@"
GG_PC_SHIM
    chmod +x "$gg_pc_dir/$gg_pc_tool"
  done
}

gg_pc_count() { grep -c "^$2 " "$1" 2>/dev/null || true; }

t_case_qa_gate_process_count() {
  t_begin "47 QA gate: same checks, fewer processes (counted, not timed)"
  gg_pc_tmp="$(mktemp -d "$GG_T_TMPROOT/pcount.XXXXXX")" || { t_fail "cannot allocate scratch"; return; }
  gg_pc_log="$gg_pc_tmp/starts.log"
  gg_pc_shims "$gg_pc_tmp/bin" "$gg_pc_log" grep wc touch python python3 timeout

  # ---- the shell filter selects exactly what grep -E selects ----------------
  # A string-level check over every ERE the gate passes to qa_staged_match,
  # plus EREs that must fall back to grep. Pure strings, so it runs everywhere,
  # including names no filesystem here could hold.
  gg_pc_lib="$gg_pc_tmp/staged_match.sh"
  awk '/^qa_ere_suffixes\(\) \{/,/^}/ { print } /^qa_staged_match\(\) \{/,/^}/ { print }' \
    "$GG_ROOT/hooks/common/qa_gate.sh" > "$gg_pc_lib"
  sed -n "s/.*qa_staged_match '\([^']*\)'.*/\1/p" "$GG_ROOT/hooks/common/qa_gate.sh" | LC_ALL=C sort -u > "$gg_pc_tmp/eres"
  gg_pc_names='a.py
a.PY
b.py"
c.rs"
d.py".bak
dir.py/inner.txt
x.pyc
.py
sp ace.json
a.json.bak
UPPER.JSON
c.yaml
d.yml
e.YML
f.ps1
g.psm1
h.psd1
i.sh
j.bash
k.cs
l.tsx
m.ts
n.jsx
o.js
p.c
q.hpp
r
s.
t.py.
[x].rs
*.json
a\b.py
x$.sh'
  if (
    # shellcheck disable=SC1090  # extracted from qa_gate.sh at run time
    . "$gg_pc_lib" || exit 9
    QA_STAGED="$gg_pc_names"
    gg_pc_bad=0
    gg_pc_fast=0
    while IFS= read -r gg_pc_ere; do
      qa_ere_suffixes "$gg_pc_ere" && gg_pc_fast=$((gg_pc_fast + 1))
      gg_pc_expected="$(printf '%s\n' "$QA_STAGED" | grep -E "$gg_pc_ere")"
      QA_MATCH=stale
      qa_staged_match "$gg_pc_ere" capture > "$gg_pc_tmp/unexpected"
      [ "$QA_MATCH" = "$gg_pc_expected" ] && [ ! -s "$gg_pc_tmp/unexpected" ] ||
        { printf '  in-process filter differs for %s\n' "$gg_pc_ere" >&2; gg_pc_bad=1; }
      [ "$(qa_staged_match "$gg_pc_ere")" = "$(printf '%s\n' "$QA_STAGED" | grep -E "$gg_pc_ere")" ] ||
        { printf '  differs for ERE %s\n' "$gg_pc_ere" >&2; gg_pc_bad=1; }
    done < "$gg_pc_tmp/eres"
    # Every ERE the gate uses must take the shell path, or this compared grep
    # with grep.
    [ "$gg_pc_fast" -ge 5 ] && [ "$gg_pc_fast" = "$(wc -l < "$gg_pc_tmp/eres" | tr -d ' ')" ] || exit 8
    for gg_pc_ere in 'README' '\.p[y]$' '\.(py|)$' 'x\$' '\.(py)$'; do
      [ "$(qa_staged_match "$gg_pc_ere")" = "$(printf '%s\n' "$QA_STAGED" | grep -E "$gg_pc_ere")" ] ||
        { printf '  differs for ERE %s\n' "$gg_pc_ere" >&2; gg_pc_bad=1; }
    done
    exit "$gg_pc_bad"
  ); then
    t_ok "shell extension filter equals grep -E for every gate ERE ($(wc -l < "$gg_pc_tmp/eres" | tr -d ' ')) and fallback EREs"
  else t_fail "shell extension filter differs from grep -E, or a gate ERE did not take the shell path"; fi

  # A stale list can send another language's files to the next check. Exercise
  # both fallbacks, plus caller state before and after a small direct match.
  if (
    # shellcheck disable=SC1090
    . "$gg_pc_lib" || exit 1
    QA_STAGED="$gg_pc_names"
    set -f; IFS=:
    qa_staged_match '\.cs$' capture
    [ "$QA_MATCH" = k.cs ] && [ "$IFS" = : ] || exit 2
    case $- in *f*) : ;; *) exit 3 ;; esac
    set +f
    qa_staged_match '\.nohits$' capture
    [ -z "$QA_MATCH" ] || exit 4
    case $- in *f*) exit 5 ;; esac
    qa_staged_match '^sp ace' capture
    [ "$QA_MATCH" = 'sp ace.json' ] || exit 6
    QA_STAGED="$(awk 'BEGIN {for (i=1;i<=1500;i++) print i " file.rs"}')"
    qa_staged_match '\.rs$' capture
    [ "$QA_MATCH" = "$QA_STAGED" ] || exit 7
    QA_STAGED=''
    qa_staged_match '\.rs$' capture
    [ -z "$QA_MATCH" ]
  ) > "$gg_pc_tmp/unexpected" && [ ! -s "$gg_pc_tmp/unexpected" ]; then
    t_ok "in-process filters reset, preserve shell state and handle regexes and long lists"
  else t_fail "in-process filter leaked state, output or stale paths"; fi

  # ---- bare alternation outside parentheses must refuse fast suffix path -----
  # EREs like `\.py|sh$` mean `(\.py)|(sh$)`, NOT `\.(py|sh)$`. The suffix
  # parser must refuse bare top-level alternation so qa_staged_match falls back
  # to grep -E and produces identical output; valid grouped `\.(py|sh)$` stays
  # on the zero-grep fast path.
  : > "$gg_pc_log"
  gg_pc_real_grep="$(command -v grep)"
  if (
    # shellcheck disable=SC1090  # extracted from qa_gate.sh at run time
    . "$gg_pc_lib" || exit 9
    QA_STAGED="$gg_pc_names"
    gg_pc_bad=0
    for gg_pc_ere in '\.py|sh$' '\.py|sh"?$' '\.py$|foo' '\.py|(sh)$' '\.(py)|sh$' '\.(py)|(sh)$' 'foo|\.(py|sh)$'; do
      if qa_ere_suffixes "$gg_pc_ere"; then
        printf '  qa_ere_suffixes wrongly accepted bare alternation ERE: %s\n' "$gg_pc_ere" >&2
        gg_pc_bad=1
      fi
      gg_pc_got="$(PATH="$gg_pc_tmp/bin:$PATH" qa_staged_match "$gg_pc_ere")"
      gg_pc_exp="$(printf '%s\n' "$QA_STAGED" | "$gg_pc_real_grep" -E "$gg_pc_ere" || true)"
      if [ "$gg_pc_got" != "$gg_pc_exp" ]; then
        printf '  bare alternation output differs from grep -E for %s\n' "$gg_pc_ere" >&2
        gg_pc_bad=1
      fi
    done
    gg_pc_bare_greps="$("$gg_pc_real_grep" -c '^grep ' "$gg_pc_log" 2>/dev/null || true)"
    [ "$gg_pc_bare_greps" -eq 7 ] || {
      printf '  expected 7 fallback grep calls for bare alternation EREs, got %s\n' "$gg_pc_bare_greps" >&2
      gg_pc_bad=1
    }
    # Positive control: valid grouped alternation stays on the zero-grep fast path.
    : > "$gg_pc_log"
    if ! qa_ere_suffixes '\.(py|sh)$'; then
      printf '  qa_ere_suffixes wrongly rejected valid grouped ERE\n' >&2
      gg_pc_bad=1
    fi
    gg_pc_got="$(PATH="$gg_pc_tmp/bin:$PATH" qa_staged_match '\.(py|sh)$')"
    gg_pc_exp="$(printf '%s\n' "$QA_STAGED" | "$gg_pc_real_grep" -E '\.(py|sh)$' || true)"
    [ "$gg_pc_got" = "$gg_pc_exp" ] || {
      printf '  valid grouped ERE output differs from grep -E\n' >&2
      gg_pc_bad=1
    }
    gg_pc_fast_greps="$("$gg_pc_real_grep" -c '^grep ' "$gg_pc_log" 2>/dev/null || true)"
    [ "$gg_pc_fast_greps" -eq 0 ] || {
      printf '  expected 0 grep calls for valid grouped ERE, got %s\n' "$gg_pc_fast_greps" >&2
      gg_pc_bad=1
    }
    exit "$gg_pc_bad"
  ); then
    t_ok "bare top-level alternation refuses fast suffix path (7 grep fallbacks, exact grep -E match); grouped form uses 0 greps"
  else
    t_fail "bare top-level alternation was not refused or differed from grep -E"
  fi

  # ---- docs-only commit ---------------------------------------------------
  # QA_SKIP_NUL=1 as hooks/pre-commit passes it: nul-cleanup runs before the
  # gate there and is counted by categories 22, 26 and 46, not here.
  r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
  printf '# notes\n' > "$r/README.md"
  git -C "$r" add README.md
  # Exercise qa_astgrep_run even on hosts without either CLI. Model an
  # unrelated sg and an unavailable fallback, then check the debug output.
  gg_pc_shims "$gg_pc_tmp/probe" "$gg_pc_log" date
  for gg_pc_cli in sg ast-grep; do
    cat > "$gg_pc_tmp/probe/$gg_pc_cli" <<GG_PC_PROBE
#!/bin/sh
printf '%s %s\n' "$gg_pc_cli" "\$*" >> "$gg_pc_log"
exit 1
GG_PC_PROBE
    chmod +x "$gg_pc_tmp/probe/$gg_pc_cli"
  done
  gg_pc_path="$gg_pc_tmp/probe:$gg_pc_tmp/bin:$PATH"
  : > "$gg_pc_log"
  (cd "$r" && PATH="$gg_pc_path" QA_DEBUG=0 GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
    QA_SKIP_NUL=1 sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$gg_pc_tmp/docs.out" 2>&1); gg_pc_rc=$?
  t_expect_rc 0 "$gg_pc_rc" "docs-only commit passes"
  # touch is the find capability probe's own step (`touch -t`), wc the per-file
  # size check. mktemp is not counted: other checks may need a scratch dir.
  if [ -f "$gg_pc_log" ] && [ ! -s "$gg_pc_log" ]; then
    t_ok "docs-only commit: no scanner, date, grep, wc, touch, timeout or Python"
  else
    t_fail "docs-only commit should leave an empty process log"
    sort "$gg_pc_log" | uniq -c >&2
  fi
  printf 'const value = 1;\n' > "$r/main.js"
  git -C "$r" add main.js
  : > "$gg_pc_log"
  (cd "$r" && PATH="$gg_pc_path" QA_DEBUG=1 GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
    QA_SKIP_NUL=1 sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$gg_pc_tmp/debug.out" 2>&1); gg_pc_rc=$?
  if [ "$gg_pc_rc" = 0 ] && grep -qx 'sg --version' "$gg_pc_log" &&
    grep -qx 'ast-grep --version' "$gg_pc_log" && [ "$(gg_pc_count "$gg_pc_log" date)" = 2 ] &&
    grep -q 'ast-grep CLI absent' "$gg_pc_tmp/debug.out" &&
    grep -q 'total [0-9]*s, result=PASS' "$gg_pc_tmp/debug.out"; then
    t_ok "debug source commit probes both scanner names and times the gate"
  else
    t_fail "debug source commit lost scanner discovery or timing"
    cat "$gg_pc_log" "$gg_pc_tmp/debug.out" >&2
  fi
  printf 'astgrep=off\n' > "$r/.qa-gate.conf"
  : > "$gg_pc_log"
  (cd "$r" && PATH="$gg_pc_path" QA_DEBUG=0 GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
    QA_SKIP_NUL=1 sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$gg_pc_tmp/off.out" 2>&1); gg_pc_rc=$?
  if [ "$gg_pc_rc" = 0 ] && [ -f "$gg_pc_log" ] && ! grep -Eq '^(sg|ast-grep|date) ' "$gg_pc_log"; then
    t_ok "disabled scanner skips discovery for staged source"
  else
    t_fail "disabled scanner still probed or quiet timing started"
    cat "$gg_pc_log" "$gg_pc_tmp/off.out" >&2
  fi
  gg_rmrepo "$r"

  # ---- JSON: one interpreter, every invalid file named ----------------------
  # Awkward names: a space, an upper-case extension and suffix lookalikes. Only
  # names ending in exactly ".json" are JSON to the gate (case-sensitive ERE).
  r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
  mkdir -p "$r/conf.json.d"
  printf '{"a": 1}\n' > "$r/good.json"
  printf '{"a": 1,}\n' > "$r/bad one.json"
  printf '{"b": 2}\n' > "$r/also good.json"
  printf '[1, 2\n' > "$r/conf.json.d/broken.json"
  printf 'not json\n' > "$r/UPPER.JSON"
  printf 'not json\n' > "$r/notes.json.bak"
  printf 'not json\n' > "$r/conf.json.d/readme.txt"
  printf 'not json\n' > "$r/x.jsonx"
  git -C "$r" add .
  : > "$gg_pc_log"
  (cd "$r" && PATH="$gg_pc_tmp/bin:$PATH" GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
    QA_SKIP_NUL=1 sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$gg_pc_tmp/json.out" 2>&1); gg_pc_rc=$?
  if ! gg_has_python; then
    t_skip "JSON batch: python absent (JSON validation self-skips)"
  else
    t_expect_rc 1 "$gg_pc_rc" "invalid staged JSON still blocks"
    gg_pc_named="$(sed -n 's/^git-guard QA BLOCKED: invalid JSON: \(.*\)\. Your changes.*/\1/p' "$gg_pc_tmp/json.out" | LC_ALL=C sort)"
    gg_pc_expect="$(git -C "$r" diff --cached --name-only -z | tr '\000' '\n' | LC_ALL=C grep -E '\.json$' |
      while IFS= read -r f; do "$(gg_python)" -c 'import json,sys; json.loads(open(sys.argv[1],"rb").read())' "$r/$f" >/dev/null 2>&1 || printf '%s\n' "$f"; done |
      LC_ALL=C sort)"
    if [ -n "$gg_pc_named" ] && [ "$gg_pc_named" = "$gg_pc_expect" ]; then
      t_ok "exactly the invalid *.json files are named (grep -E selection, per-file parse)"
    else
      t_fail "named files differ from grep -E selection + per-file parse"
      printf 'named:\n%s\nexpected:\n%s\n' "$gg_pc_named" "$gg_pc_expect" >&2
    fi
    gg_pc_py=$(( $(gg_pc_count "$gg_pc_log" python) + $(gg_pc_count "$gg_pc_log" python3) ))
    if [ "$gg_pc_py" = 1 ]; then
      t_ok "four staged JSON files parsed by one interpreter"
    else t_fail "JSON validation started $gg_pc_py interpreters for four files (want 1)"; fi
  fi
  gg_rmrepo "$r"

  # ---- YAML (validate.yaml=block): one interpreter, the import probe folded in
  if gg_has_python && gg_has_pyyaml; then
    r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
    printf 'validate.yaml=block\n' > "$r/.qa-gate.conf"
    printf 'a: 1\n' > "$r/good.yml"
    printf 'a:\n  b: 1\n   c: 2\n' > "$r/bad.yaml"
    printf 'k: [1, 2]\n' > "$r/list.yml"
    git -C "$r" add .
    : > "$gg_pc_log"
    (cd "$r" && PATH="$gg_pc_tmp/bin:$PATH" GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
      QA_SKIP_NUL=1 sh "$GG_ROOT/hooks/common/qa_gate.sh" >"$gg_pc_tmp/yaml.out" 2>&1); gg_pc_rc=$?
    gg_pc_py=$(( $(gg_pc_count "$gg_pc_log" python) + $(gg_pc_count "$gg_pc_log" python3) ))
    if [ "$gg_pc_rc" = 1 ] && grep -q 'invalid YAML: bad.yaml\.' "$gg_pc_tmp/yaml.out" &&
      ! grep -q 'invalid YAML: good.yml\|invalid YAML: list.yml' "$gg_pc_tmp/yaml.out" && [ "$gg_pc_py" = 1 ]; then
      t_ok "three YAML files: the invalid one blocks, one interpreter in all"
    else t_fail "YAML batch wrong (rc=$gg_pc_rc, interpreters=$gg_pc_py; want 1 and 1)"; fi
    gg_rmrepo "$r"
  else
    t_skip "YAML batch: python+pyyaml required"
  fi

  # ---- --get-prefix: no subshell per key ------------------------------------
  # Subshell forks are not processes a PATH shim can see; bash's $BASHPID tells
  # them apart. 22 mandate keys used to mean 22 forks. PS4 comes from a
  # BASH_ENV file: bash ignores an inherited PS4 when it runs as root (the CI
  # container), and the trace then matched nothing, so at least one counted
  # process is required (the main shell) or the count proves nothing.
  if have bash; then
    r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
    # shellcheck disable=SC2016  # $BASHPID is expanded by the traced bash
    printf '%s\n' 'PS4='"'"'+$BASHPID '"'" > "$gg_pc_tmp/ps4.bash"
    (cd "$r" && BASH_ENV="$gg_pc_tmp/ps4.bash" GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
      bash -x "$GG_ROOT/hooks/common/qa_gate.sh" --get-prefix mandate. >"$gg_pc_tmp/prefix.out" 2>"$gg_pc_tmp/prefix.trace")
    gg_pc_keys="$(grep -c '^mandate\.' "$gg_pc_tmp/prefix.out")"
    gg_pc_forks="$(sed -n 's/^+*\([0-9][0-9]*\) .*/\1/p' "$gg_pc_tmp/prefix.trace" | sort -u | wc -l | tr -d ' ')"
    if [ "$gg_pc_keys" -ge 20 ] && [ "$gg_pc_forks" -ge 1 ] && [ "$gg_pc_forks" -le 8 ]; then
      t_ok "--get-prefix mandate.: $gg_pc_keys keys answered from $gg_pc_forks shell processes"
    else t_fail "--get-prefix mandate.: $gg_pc_keys keys, $gg_pc_forks shell processes (want >=20 keys, 1-8 processes)"; fi
    gg_rmrepo "$r"
  else
    t_skip "--get-prefix fork count needs bash (for \$BASHPID)"
  fi

  # ---- mandate_scan.sh: one timeout(1) probe per run -------------------------
  if gg_has_python && have timeout; then
    r="$(gg_mktemp_repo)" || { t_fail "cannot create fixture repository"; return; }
    printf 'x = 1\n' > "$r/mod.py"
    git -C "$r" add mod.py
    : > "$gg_pc_log"
    (cd "$r" && PATH="$gg_pc_tmp/bin:$PATH" GIT_GUARD_RULES_DIR="$GG_BUNDLED" \
      sh "$GG_ROOT/hooks/common/mandate_scan.sh" --staged >"$gg_pc_tmp/mandate.out" 2>&1); gg_pc_rc=$?
    gg_pc_probes="$(grep -c '^timeout -k 1 5 sh -c :' "$gg_pc_log" || true)"
    if [ "$gg_pc_rc" = 0 ] && [ "$gg_pc_probes" = 1 ]; then
      t_ok "mandate scan of staged Python: one timeout(1) probe"
    else t_fail "mandate scan: rc=$gg_pc_rc, $gg_pc_probes timeout probes (want 0 and 1)"; fi
    gg_rmrepo "$r"
  else
    t_skip "mandate probe count needs python and timeout(1)"
  fi
  rm -rf "$gg_pc_tmp"
}
