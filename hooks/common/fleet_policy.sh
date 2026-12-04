#!/bin/sh
#
# git-guard fleet policy gate — changed-line enforcement for fleet standards.
#
# Enforces two high-signal, account-wide policies on ADDED/MODIFIED lines of
# the Git index only (never touches the working tree; never bricks commits over
# untouched historical debt):
#
#   1. policy.python_min_version (block|warn|off, default block):
#      Blocks newly introduced Python <=3.12 floors/pins in pyproject.toml,
#      setup.cfg, setup.py, ruff.toml, mypy.ini, .python-version, and GitHub
#      Actions workflows/actions. Use `# SAFETY: <reason>` on the line for
#      explicitly justified lanes (e.g. ROS 2 Jazzy cp312 or sealed replay), or
#      override per-repo in `.qa-gate.conf`.
#
#   2. policy.retired_vigil_ref (block|warn|off, default block):
#      Blocks newly introduced references to the retired `vigil-paradigm/` org
#      or stale renamed `David-Martel/vigil-*` / `pyclarius-vigil` GitHub URLs
#      in active non-test, non-historical files. Use `# SAFETY: <reason>` or
#      `# historical: <reason>` for intentional archival citations.
#
# Pure POSIX sh + awk (zero Python dependency; works on Windows Git Bash, WSL,
# and Linux). Invoked by hooks/common/qa_gate.sh.
#
# Exit codes:
#   0  PASSED (or warn-only findings printed to stderr)
#   1  BLOCKED (one or more blocking findings printed to stderr)
#   2  TOOL ERROR (git diff failed or invalid arguments; fail closed)

set -u

fp_py_mode="block"
fp_vigil_mode="block"
fp_repo_root=""

while [ "$#" -gt 0 ]; do
  case "$1" in
    --python-min-version)
      [ "$#" -ge 2 ] || { printf '%s\n' "fleet_policy.sh: missing value for --python-min-version" >&2; exit 2; }
      fp_py_mode="$2"; shift 2 ;;
    --retired-vigil-ref)
      [ "$#" -ge 2 ] || { printf '%s\n' "fleet_policy.sh: missing value for --retired-vigil-ref" >&2; exit 2; }
      fp_vigil_mode="$2"; shift 2 ;;
    --repo-root)
      [ "$#" -ge 2 ] || { printf '%s\n' "fleet_policy.sh: missing value for --repo-root" >&2; exit 2; }
      fp_repo_root="$2"; shift 2 ;;
    *)
      printf 'fleet_policy.sh: unknown argument: %s\n' "$1" >&2
      exit 2 ;;
  esac
done

for fp_m in "$fp_py_mode" "$fp_vigil_mode"; do
  case "$fp_m" in
    off|warn|block) : ;;
    *) printf 'fleet_policy.sh: invalid mode "%s" (expected off|warn|block)\n' "$fp_m" >&2; exit 2 ;;
  esac
done

[ "$fp_py_mode" = "off" ] && [ "$fp_vigil_mode" = "off" ] && exit 0

if [ -n "$fp_repo_root" ]; then
  cd "$fp_repo_root" || { printf 'fleet_policy.sh: cannot cd to %s\n' "$fp_repo_root" >&2; exit 2; }
fi

fp_tmp="$(mktemp -d "${TMPDIR:-/tmp}/gg-fleet-policy.XXXXXX")" || {
  printf '%s\n' "fleet_policy.sh: cannot create temp directory" >&2
  exit 2
}
trap 'rm -rf "$fp_tmp"' EXIT INT TERM

if ! git -c core.quotePath=false -c diff.interHunkContext=0 diff --cached -U0 \
     --no-color --no-ext-diff --no-textconv --diff-filter=ACMR \
     --src-prefix=a/ --dst-prefix=b/ > "$fp_tmp/diff" 2> "$fp_tmp/diff.err"; then
  printf 'fleet_policy.sh: git diff --cached failed: %s\n' "$(head -n 3 "$fp_tmp/diff.err" | tr '\n' ' ')" >&2
  exit 2
fi

[ -s "$fp_tmp/diff" ] || exit 0

FP_PY_MODE="$fp_py_mode" FP_VIGIL_MODE="$fp_vigil_mode" awk '
  function unq(s,   out, i, c, n, o) {
    if (substr(s, 1, 1) != "\"" || substr(s, length(s), 1) != "\"") return s
    s = substr(s, 2, length(s) - 2)
    out = ""
    for (i = 1; i <= length(s); i++) {
      c = substr(s, i, 1)
      if (c == "\\" && i < length(s)) {
        n = substr(s, i + 1, 1)
        if (n == "n") { out = out "\n"; i++; continue }
        if (n == "t") { out = out "\t"; i++; continue }
        if (n == "r") { out = out "\r"; i++; continue }
        if (n == "\"" || n == "\\") { out = out n; i++; continue }
        o = substr(s, i + 1, 3)
        if (o ~ /^[0-7][0-7][0-7]$/) {
          out = out sprintf("%c", (substr(o,1,1) * 64) + (substr(o,2,1) * 8) + substr(o,3,1))
          i += 3
          continue
        }
      }
      out = out c
    }
    return out
  }

  function is_vendored(p) {
    return (p ~ /(^|\/)(vendor|_vendor|third_party|node_modules|\.venv|site-packages)\// || p ~ /(^|\/)external[^\/]*\//)
  }

  function is_py_config(p) {
    if (p ~ /(^|\/)(pyproject\.toml|setup\.cfg|setup\.py|ruff\.toml|\.ruff\.toml|mypy\.ini|\.mypy\.ini|\.python-version)$/) return 1
    if (p ~ /^\.github\/workflows\/[^\/]+\.(yml|yaml)$/) return 1
    if (p ~ /^\.github\/actions\/.*\/action\.(yml|yaml)$/) return 1
    return 0
  }

  function is_vigil_exempt(p) {
    if (is_vendored(p)) return 1
    if (p ~ /(^|\/)(tests?|docs\/evidence|docs\/audit|docs\/history|context|archive|preserve)\//) return 1
    if (p ~ /(^|\/)test_[^\/]*\.py$/ || p ~ /_test\.py$/ || p ~ /\.t\.sh$/) return 1
    if (p ~ /(^|\/)CHANGELOG/ || p ~ /REVIEW[^\/]*\.json$/) return 1
    if (p == "hooks/common/fleet_policy.sh" || p == "docs/QA_TOOLING.md" || p == "docs/RULES.md") return 1
    return 0
  }

  function has_exemption(line) {
    return (index(line, "SAFETY:") > 0 || index(line, "historical:") > 0 || index(line, "HISTORICAL:") > 0)
  }

  function emit(sev, rule, file, lineno, msg) {
    if (sev == "block") blocked++
    else warned++
    printf "%s\t%s\t%s\t%d\t%s\n", sev, rule, file, lineno, msg
  }

  BEGIN {
    py_mode = ENVIRON["FP_PY_MODE"]
    vigil_mode = ENVIRON["FP_VIGIL_MODE"]
    blocked = 0
    warned = 0
    cur = ""
    hdr = 0
    lineno = 0
  }

  { sub(/\r$/, "") }

  /^diff --git / { cur = ""; hdr = 1; lineno = 0; next }

  hdr && /^\+\+\+ / {
    t = substr($0, 5)
    sub(/\t$/, "", t)
    t = unq(t)
    if (t == "/dev/null") { cur = ""; next }
    cur = (substr(t, 1, 2) == "b/") ? substr(t, 3) : t
    next
  }

  /^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ {
    hdr = 0
    if (cur == "") next
    h = $0
    sub(/^@@ -[0-9]+(,[0-9]+)? \+/, "", h)
    sub(/ @@.*/, "", h)
    c = index(h, ",")
    lineno = (c ? substr(h, 1, c - 1) : h) + 0
    next
  }

  hdr == 0 && cur != "" && substr($0, 1, 1) == "+" && substr($0, 1, 3) != "+++" {
    text = substr($0, 2)
    cur_line = lineno
    lineno++

    if (has_exemption(text)) next

    trimmed = text
    sub(/^[[:space:]]+/, "", trimmed)
    sub(/[[:space:]]+$/, "", trimmed)
    if (trimmed == "") next

    # 1. Python >=3.14 minimum version policy (config & workflow files only)
    if (py_mode != "off" && !is_vendored(cur) && is_py_config(cur)) {
      if (substr(trimmed, 1, 1) != "#") {
        if (cur ~ /(^|\/)\.python-version$/) {
          if (trimmed ~ /^3\.(8|9|10|11|12)(\.[0-9]+)?$/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "pins Python <=3.12 (" trimmed "); fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          }
        } else {
          if (text ~ /(requires[-_]python|python_requires)[[:space:]]*=[[:space:]]*["\047][^"\047]*(>=|==|~=|<=)[[:space:]]*3\.(8|9|10|11|12)([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "declares Python <=3.12 floor; fleet minimum is >=3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          } else if (text ~ /target-version[[:space:]]*=[[:space:]]*["\047]py3(8|9|10|11|12)["\047]/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "sets Ruff target-version <=py312; fleet minimum is py314 (add `# SAFETY: <reason>` for explicit compatibility lanes)")
          } else if (text ~ /python_version[[:space:]]*=[[:space:]]*["\047]?3\.(8|9|10|11|12)([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "sets type-checker python_version <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit lanes)")
          } else if (cur ~ /^\.github\/(workflows|actions)\// &&
                     text ~ /(python-version|PYTHON_VERSION)[[:space:]]*:[[:space:]]*(\[[^]]*)?["\047]?3\.(8|9|10|11|12)([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "workflow pins Python <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          }
        }
      }
    }

    # 2. Retired vigil-paradigm org and renamed David-Martel/vigil-* GitHub URLs
    if (vigil_mode != "off" && !is_vigil_exempt(cur)) {
      ll = tolower(text)
      if (ll ~ /(^|[^a-z0-9._-])vigil-paradigm\//) {
        emit(vigil_mode, "policy.retired_vigil_ref", cur, cur_line,
             "references retired org vigil-paradigm/; use David-Martel/sentinel-* (or add `# historical: <reason>`)")
      } else if (ll ~ /(github\.com\/|git@github\.com:)david-martel\/(vigil-(utils|spark|oto|eko|audio|server|ar|friction|reed-sensors|ultrasound|dc-demo)|pyclarius-vigil)(\.git)?([^a-z0-9._-]|$)/) {
        emit(vigil_mode, "policy.retired_vigil_ref", cur, cur_line,
             "references renamed David-Martel/vigil-* repo URL; use sentinel-* / pyclarius-sentinel (or add `# historical: <reason>`)")
      }
    }
  }
' "$fp_tmp/diff" > "$fp_tmp/findings" 2> "$fp_tmp/awk.err"
fp_rc=$?
if [ "$fp_rc" -ne 0 ]; then
  printf 'fleet_policy.sh: awk failed (rc=%d): %s\n' "$fp_rc" "$(head -n 3 "$fp_tmp/awk.err" | tr '\n' ' ')" >&2
  exit 2
fi

[ -s "$fp_tmp/findings" ] || exit 0

fp_has_block=0
while IFS='	' read -r fp_sev fp_rule fp_file fp_line fp_msg; do
  if [ "$fp_sev" = "block" ]; then
    fp_has_block=1
    printf 'qa-gate BLOCK: %s:%s [%s] %s\n' "$fp_file" "$fp_line" "$fp_rule" "$fp_msg" >&2
  else
    printf 'qa-gate WARN: %s:%s [%s] %s (non-blocking)\n' "$fp_file" "$fp_line" "$fp_rule" "$fp_msg" >&2
  fi
done < "$fp_tmp/findings"

[ "$fp_has_block" = "0" ] && exit 0 || exit 1
