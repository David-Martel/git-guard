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
trap 'rm -rf "$fp_tmp"' EXIT
trap 'rm -rf "$fp_tmp"; exit 130' INT
trap 'rm -rf "$fp_tmp"; exit 143' TERM

if ! git -c core.quotePath=false -c diff.interHunkContext=0 diff --cached -U0 \
     --no-color --no-ext-diff --no-textconv --diff-filter=ACMRT \
     --src-prefix=a/ --dst-prefix=b/ > "$fp_tmp/diff" 2> "$fp_tmp/diff.err"; then
  printf 'fleet_policy.sh: git diff --cached failed: %s\n' "$(head -n 3 "$fp_tmp/diff.err" | tr '\n' ' ')" >&2
  exit 2
fi

[ -s "$fp_tmp/diff" ] || exit 0

FP_PY_MODE="$fp_py_mode" FP_VIGIL_MODE="$fp_vigil_mode" FP_WF_CHANGED="$fp_tmp/wf_changed" awk '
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

  function is_workflow_yaml(p) {
    if (p ~ /^\.github\/workflows\/[^\/]+\.(yml|yaml)$/) return 1
    if (p ~ /^\.github\/actions\/.*\/action\.(yml|yaml)$/) return 1
    return 0
  }

  function is_py_config(p) {
    if (p ~ /(^|\/)(pyproject\.toml|setup\.cfg|setup\.py|ruff\.toml|\.ruff\.toml|mypy\.ini|\.mypy\.ini|\.python-version)$/) return 1
    return is_workflow_yaml(p)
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
    wf_changed_path = ENVIRON["FP_WF_CHANGED"]
    blocked = 0
    warned = 0
    cur = ""
    hdr = 0
    lineno = 0
  }

  { sub(/\r$/, "") }

  /^diff --git / { cur = ""; hdr = 1; is_sym = 0; lineno = 0; next }

  hdr && /^new file mode 120000$/ { is_sym = 1; next }

  hdr && /^\+\+\+ / {
    t = substr($0, 5)
    sub(/\t$/, "", t)
    t = unq(t)
    if (is_sym || t == "/dev/null") { cur = ""; next }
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

  hdr == 0 && cur != "" && substr($0, 1, 1) == "+" {
    text = substr($0, 2)
    cur_line = lineno
    lineno++

    if (py_mode != "off" && !is_vendored(cur) && is_workflow_yaml(cur)) {
      printf "%s\t%d\n", cur, cur_line >> wf_changed_path
    }

    if (has_exemption(text)) next

    trimmed = text
    sub(/^[[:space:]]+/, "", trimmed)
    sub(/[[:space:]]+$/, "", trimmed)
    if (trimmed == "") next

    # 1. Python >=3.14 minimum version policy (config & workflow files only)
    if (py_mode != "off" && !is_vendored(cur) && is_py_config(cur)) {
      if (substr(trimmed, 1, 1) != "#") {
        if (cur ~ /(^|\/)\.python-version$/) {
          if (trimmed ~ /^(2\.[0-9]+|3\.([0-9]|1[0-2]))(\.[0-9]+)?$/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "pins Python <=3.12 (" trimmed "); fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          }
        } else if (cur ~ /(^|\/)setup\.cfg$/) {
          cfg_line = text
          sub(/[[:space:]]+#.*$/, "", cfg_line)
          if (cfg_line ~ /^[[:space:]]*python_requires[[:space:]]*=[[:space:]]*["\047]?[^#]*(>=|==|~=|<=|>)[[:space:]]*(2\.[0-9]+|3\.([0-9]|1[0-2]))([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "declares Python <=3.12 floor in setup.cfg; fleet minimum is >=3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          }
        } else {
          if (text ~ /(requires[-_]python|python_requires)[[:space:]]*=[[:space:]]*["\047][^"\047]*(>=|==|~=|<=|>)[[:space:]]*(2\.[0-9]+|3\.([0-9]|1[0-2]))([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "declares Python <=3.12 floor; fleet minimum is >=3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)")
          } else if (text ~ /target-version[[:space:]]*=[[:space:]]*["\047]py(2[0-9]?|3([0-9]|1[0-2]))["\047]/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "sets Ruff target-version <=py312; fleet minimum is py314 (add `# SAFETY: <reason>` for explicit compatibility lanes)")
          } else if (text ~ /python_version[[:space:]]*=[[:space:]]*["\047]?(2\.[0-9]+|3\.([0-9]|1[0-2]))([^0-9]|$)/) {
            emit(py_mode, "policy.python_min_version", cur, cur_line,
                 "sets type-checker python_version <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit lanes)")
          } else if (is_workflow_yaml(cur) &&
                     text ~ /(python[-_]version|PYTHON_VERSION)[[:space:]]*:[[:space:]]*(\[[^]]*)?["\047]?(2\.[0-9]+|3\.([0-9]|1[0-2]))([^0-9]|$)/) {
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

# Pass 2: Inspect staged YAML context for multiline workflow python-version lists
# and block scalars while attributing findings strictly to changed lines.
if [ "$fp_py_mode" != "off" ] && [ -s "$fp_tmp/wf_changed" ]; then
  awk -F '	' '!seen[$1]++ { print $1 }' "$fp_tmp/wf_changed" > "$fp_tmp/wf_files" 2> "$fp_tmp/awk.err"
  fp_rc=$?
  if [ "$fp_rc" -ne 0 ]; then
    printf 'fleet_policy.sh: awk workflow list failed (rc=%d): %s\n' "$fp_rc" "$(head -n 3 "$fp_tmp/awk.err" | tr '\n' ' ')" >&2
    exit 2
  fi

  while IFS= read -r fp_wf; do
    [ -n "$fp_wf" ] || continue
    if ! git show ":$fp_wf" > "$fp_tmp/wf_blob" 2> "$fp_tmp/show.err"; then
      printf 'fleet_policy.sh: git show ":%s" failed: %s\n' "$fp_wf" "$(head -n 3 "$fp_tmp/show.err" | tr '\n' ' ')" >&2
      exit 2
    fi
    FP_PY_MODE="$fp_py_mode" FP_WF_FILE="$fp_wf" awk '
      function has_exemption(line) {
        return (index(line, "SAFETY:") > 0 || index(line, "historical:") > 0 || index(line, "HISTORICAL:") > 0)
      }
      function indent_of(s) {
        match(s, /^[[:space:]]*/)
        return RLENGTH
      }
      BEGIN {
        py_mode = ENVIRON["FP_PY_MODE"]
        wf_file = ENVIRON["FP_WF_FILE"]
        in_pyver = 0
        block_kind = ""
        key_ind = 0
      }
      FNR == NR {
        sub(/\r$/, "")
        t = index($0, "\t")
        if (t > 0 && substr($0, 1, t - 1) == wf_file) {
          changed[substr($0, t + 1) + 0] = 1
        }
        next
      }
      {
        sub(/\r$/, "")
        raw = $0
        trimmed = raw
        sub(/^[[:space:]]+/, "", trimmed)
        sub(/[[:space:]]+$/, "", trimmed)
        if (trimmed == "" || substr(trimmed, 1, 1) == "#") next

        ind = indent_of(raw)
        if (in_pyver) {
          if (block_kind == "list") {
            if (ind < key_ind || (ind == key_ind && trimmed !~ /^-[[:space:]]/)) {
              in_pyver = 0
            }
          } else if (block_kind == "scalar") {
            if (ind <= key_ind) {
              in_pyver = 0
            }
          }
        }

        if (in_pyver) {
          val = trimmed
          sub(/[[:space:]]+#.*$/, "", val)
          if (block_kind == "flow") {
            close_pos = index(val, "]")
            if (close_pos > 0) {
              seg = substr(val, 1, close_pos - 1)
              in_pyver = 0
            } else {
              seg = val
            }
            if ((FNR in changed) && !has_exemption(raw)) {
              n_items = split(seg, flow_items, ",")
              for (fi = 1; fi <= n_items; fi++) {
                item = flow_items[fi]
                sub(/^[[:space:]]+/, "", item)
                sub(/[[:space:]]+$/, "", item)
                if (item ~ /^["\047]?(2\.[0-9]+|3\.([0-9]|1[0-2]))(\.[0-9]+)?["\047]?$/) {
                  printf "%s\t%s\t%s\t%d\t%s\n", py_mode, "policy.python_min_version", wf_file, FNR,
                         "workflow multiline python-version array pins Python <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)"
                  break
                }
              }
            }
          } else if ((FNR in changed) && !has_exemption(raw)) {
            if (block_kind == "list") {
              if (val ~ /^-[[:space:]]+["\047]?(2\.[0-9]+|3\.([0-9]|1[0-2]))(\.[0-9]+)?["\047]?$/) {
                printf "%s\t%s\t%s\t%d\t%s\n", py_mode, "policy.python_min_version", wf_file, FNR,
                       "workflow multiline python-version list pins Python <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)"
              }
            } else {
              if (val ~ /^["\047]?(2\.[0-9]+|3\.([0-9]|1[0-2]))(\.[0-9]+)?["\047]?$/) {
                printf "%s\t%s\t%s\t%d\t%s\n", py_mode, "policy.python_min_version", wf_file, FNR,
                       "workflow multiline python-version block pins Python <=3.12; fleet minimum is 3.14 (add `# SAFETY: <reason>` for explicit ROS/sealed lanes)"
              }
            }
          }
          next
        }

        if (raw ~ /^[[:space:]]*(-[[:space:]]+)?(python[-_]version|PYTHON_VERSION)[[:space:]]*:[[:space:]]*\[/) {
          after = raw
          sub(/^[^[]*\[/, "", after)
          sub(/[[:space:]]+#.*$/, "", after)
          if (index(after, "]") == 0 && !has_exemption(raw)) {
            in_pyver = 1
            block_kind = "flow"
            key_ind = (match(raw, /^[[:space:]]*-[[:space:]]+/) ? RLENGTH : ind)
          }
        } else if (raw ~ /^[[:space:]]*(-[[:space:]]+)?(python[-_]version|PYTHON_VERSION)[[:space:]]*:[[:space:]]*[>|][-+]?[0-9]?[[:space:]]*(#.*)?$/) {
          if (!has_exemption(raw)) {
            in_pyver = 1
            block_kind = "scalar"
            key_ind = (match(raw, /^[[:space:]]*-[[:space:]]+/) ? RLENGTH : ind)
          }
        } else if (raw ~ /^[[:space:]]*(-[[:space:]]+)?(python[-_]version|PYTHON_VERSION)[[:space:]]*:[[:space:]]*(#.*)?$/) {
          if (!has_exemption(raw)) {
            in_pyver = 1
            block_kind = "list"
            key_ind = (match(raw, /^[[:space:]]*-[[:space:]]+/) ? RLENGTH : ind)
          }
        }
      }
    ' "$fp_tmp/wf_changed" "$fp_tmp/wf_blob" >> "$fp_tmp/findings" 2> "$fp_tmp/awk.err"
    fp_rc=$?
    if [ "$fp_rc" -ne 0 ]; then
      printf 'fleet_policy.sh: awk workflow context failed (rc=%d): %s\n' "$fp_rc" "$(head -n 3 "$fp_tmp/awk.err" | tr '\n' ' ')" >&2
      exit 2
    fi
  done < "$fp_tmp/wf_files"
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
