#!/bin/sh
#
# git-guard QA gate — broad, LANGUAGE-GATED, CONFIGURABLE, BLOCKING-on-real-errors
# quality layer for the account-wide global pre-commit (subsystem A).
#
# Invoked (as a SUBPROCESS) from ~/.git-hooks/pre-commit AFTER nul-cleanup and
# secret-scan, BEFORE the lefthook dispatch tail. Also callable from the
# codex-security hook so LOCAL core.hooksPath-override repos get the same QA.
#
# DESIGN POLICY (the anti-brick rule):
#   A check may BLOCK only if (a) the tool is present, AND (b) the repo is
#   actually configured for it OR the check is near-zero-false-positive, AND
#   (c) it is fast. Otherwise it WARNs. This keeps ~40 naked WIP repos working
#   while still hard-failing real, fast, configured errors. Per-repo config
#   (.qa-gate.conf in repo root, or .git-guard/qa-gate.conf) OVERRIDES the
#   global defaults and is the documented escape hatch (incl. PII repos).
#
# DEBUG: QA_DEBUG=1 git commit ...  -> verbose per-check timing + raw output.
#
# Exit 0 = clean / all-warn. Exit 1 = a BLOCK-level check failed.
#
# Full reference + schema + troubleshooting: ~/.agents/QA_TOOLING.md

set -u

# ----------------------------------------------------------------------------
# Locations
# ----------------------------------------------------------------------------
# `-P` (physical) is load-bearing under the versioned install (git-guard PR-4):
# this script is normally reached through ~/.git-hooks -> .../current -> a
# version dir, and `current` can be re-pointed by a concurrent `update --to`
# at any moment. Resolving physically ONCE, here, means every path derived
# from QA_SELF_DIR below (QA_GLOBAL_CONF, QA_RULES_BUNDLED, the rule cache)
# stays pinned to whichever version this invocation actually started from,
# even if `current` moves a microsecond later. The caller (hooks/pre-commit)
# does the same for its own dispatch; this is defense in depth for direct
# invocation (tests, docs, a repo's own codex-security hook).
QA_SELF_DIR="$(cd "$(dirname "$0")" && pwd -P)"
QA_GLOBAL_CONF="$QA_SELF_DIR/qa-gate.conf"
# Ast-grep rules directory — DECOUPLED for severability (git-guard ships
# standalone). Resolution order (first hit wins), finalized after config load:
#   1. $GIT_GUARD_RULES_DIR (env)         — explicit override, highest priority
#   2. conf key `rules_dir` (global/repo) — set by the local installer
#   3. bundled rules-examples/            — the shareable default (public repo)
# On THIS machine the installer writes `rules_dir=<HOME>/.claude/rules` into the
# deployed qa-gate.conf, so the full private corpus overlays the bundled set
# (OVERRIDE, not merge). qa_refresh_rule_cache validates whatever dir is chosen,
# so pointing at the larger private corpus still yields the same clean cache.
# Bundled-default fallback (resolved relative to this script so it survives a
# symlinked deploy: this file is at <git-guard>/hooks/common/, so the bundled
# rules-examples/ is two levels up at the git-guard root; the installer also
# writes an absolute rules_dir, which takes precedence over this).
QA_RULES_BUNDLED="$QA_SELF_DIR/../../rules-examples"
QA_RULES_DIR=""   # finalized below, after the conf files are parsed
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null || echo '')"
if [ -z "$REPO_ROOT" ]; then
  # Config queries still answer in a BARE repository: hooks/pre-push lets
  # preserve/* custody pushes through from one, and preserve.sh asks for
  # `preserve_exemption`. Everything else needs a worktree; nothing to do.
  case "${1:-}" in --get|--get-prefix) : ;; *) exit 0 ;; esac
  [ "$(git rev-parse --is-bare-repository 2>/dev/null)" = true ] || exit 0
fi

# Per-repo override search (first hit wins).
QA_REPO_CONF=""
# `--get-prefix PREFIX --repo-conf FILE`: the repo layer comes from FILE instead
# of the working tree. mandate_scan.py exports FILE from the commit or index it
# is scanning (git-guard #72 review), so policy and code come from one snapshot;
# an empty FILE means that snapshot has no repo conf. The global defaults and
# the machine overlay (qa-gate.conf.local) still load as below.
QA_REPO_CONF_EXPLICIT=0
if [ "${1:-}" = "--get-prefix" ] && [ "${3:-}" = "--repo-conf" ]; then
  QA_REPO_CONF_EXPLICIT=1
  QA_REPO_CONF="${4:-}"
  if [ -n "$QA_REPO_CONF" ] && [ ! -f "$QA_REPO_CONF" ]; then
    printf 'qa_gate.sh: --repo-conf %s is not a file\n' "$QA_REPO_CONF" >&2
    exit 1
  fi
fi
if [ "$QA_REPO_CONF_EXPLICIT" = "0" ] && [ -n "$REPO_ROOT" ]; then
  for cand in "$REPO_ROOT/.qa-gate.conf" "$REPO_ROOT/.git-guard/qa-gate.conf"; do
    if [ -f "$cand" ]; then QA_REPO_CONF="$cand"; break; fi
  done
elif [ "$QA_REPO_CONF_EXPLICIT" = "0" ]; then
  # Bare repository: the repo layer is the conf committed at HEAD (same
  # search order), so a repo's opt-out still applies without a worktree.
  for cand in .qa-gate.conf .git-guard/qa-gate.conf; do
    if [ "$(git cat-file -t "HEAD:$cand" 2>/dev/null)" = blob ]; then
      QA_REPO_CONF="$(mktemp "${TMPDIR:-/tmp}/git-guard-bare-conf.XXXXXX")" || exit 1
      trap 'rm -f "$QA_REPO_CONF"' EXIT
      git cat-file blob "HEAD:$cand" > "$QA_REPO_CONF" || exit 1
      break
    fi
  done
fi

QA_FAILED=0        # set to 1 by any block-level failure
QA_CFG_MALFORMED=0 # set to 1 by qa_cfg_malformed; forces qa_main to refuse
                   # unconditionally, since qa.enabled/staged-file short-circuits
                   # below would otherwise read state from the config that just
                   # failed to parse.
QA_DEBUG="${QA_DEBUG:-0}"
# A literal carriage return. `$'\r'` is not POSIX sh, and command substitution
# keeps a CR (it strips only trailing newlines). Used to strip CRLF artefacts:
# .qa-gate.conf files saved with Windows line endings, and output from native
# Windows interpreters whose text-mode stdout writes "\r\n" (issue #52).
QA_CR="$(printf '\r')"

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
qa_dbg()  { [ "$QA_DEBUG" = "1" ] && printf 'qa-gate[debug] %s\n' "$*" >&2 || true; }
qa_warn() { printf 'qa-gate WARN: %s\n' "$*" >&2; }
qa_info() { [ "$QA_DEBUG" = "1" ] && printf 'qa-gate: %s\n' "$*" >&2 || true; }
qa_block() {
  # $1 = human message. Emits the un-missable failed-commit feedback.
  QA_FAILED=1
  printf '%s\n' "git-guard QA BLOCKED: $1 Your changes are STAGED but UNCOMMITTED — do NOT 'git reset --hard' (it permanently destroys git-add'ed work). Fix the issue, re-stage, re-commit. Verify: git log -1 --pretty='%h %G? %s'" >&2
}

qa_cfg_malformed() {
  # $1=file $2=lineno $3=raw-line(post leading-strip) $4=reason.
  #
  # Config parsing used to be fail-OPEN: a line that did not match `key=value`
  # was silently `continue`d, so a per-repo override could be completely inert
  # with zero output anywhere. That is exactly what happened to vigil-friction's
  # `.qa-gate.conf` — 4 lines written as `key   value` (no `=`) never took
  # effect, and nothing said so. Fail-CLOSED instead: name the exact file:line
  # and refuse the commit, same as any other QA_BLOCKED finding.
  QA_FAILED=1
  QA_CFG_MALFORMED=1
  printf '%s\n' \
    "git-guard QA BLOCKED: malformed config line ${1}:${2} (${4})." \
    "  >> ${3}" \
    "Expected: 'key=value', one per line ('#' starts a comment; '#' as the" \
    "first non-space character or a blank line is skipped). Fix or remove the" \
    "line. Your changes are STAGED but UNCOMMITTED — do NOT 'git reset --hard'" \
    "(it permanently destroys git-add'ed work). Verify: git log -1 --pretty='%h %G? %s'" >&2
}

# ----------------------------------------------------------------------------
# The FULL, canonical config-key schema. Keep in sync with docs/QA_TOOLING.md
# §5 AND every `qa_cfg <key>` / `qa_cfg_v <key>` call site in this file
# (grep: qa_cfg_\?v\? [A-Za-z0-9_.]*).
# `powershell.astgrep` is the one entry never read via qa_cfg — it is
# deliberately INERT (ast-grep has no PowerShell grammar; see qa-gate.conf's
# note) but stays a RECOGNIZED key so an existing repo conf that sets it does
# not start erroring under the check below. Space-separated, dotted form (the
# form a human writes in a .qa-gate.conf), checked before the dots->underscores
# transform.
# ----------------------------------------------------------------------------
QA_KNOWN_KEYS="qa.enabled nul_cleanup astgrep astgrep_panics astgrep_autofix rust.fmt rust.clippy python.ruff_check python.ruff_format python.mypy python.basedpyright shell.shellcheck csharp.format cpp.clang_format powershell.astgrep powershell.psscriptanalyzer validate.json validate.yaml largefile largefile_kb rules_dir preserve_exemption policy.python_min_version policy.retired_vigil_ref"
# Quality-mandate keys (hooks/common/mandate_scan.py RULES; docs/QA_TOOLING.md
# "Quality mandate"). Read by mandate_scan.sh through `--get-prefix mandate.`,
# never via qa_cfg here. Rule ids are underscore-only: the loader evals
# `qacfg_<key>`, and a hyphen is not legal in a shell variable name.
# tests/32-quality-mandate.t.sh asserts this list, the RULES table and the
# defaults in qa-gate.conf name the same keys.
QA_KNOWN_KEYS="$QA_KNOWN_KEYS mandate.enabled mandate.vendored mandate.pydantic_v1 mandate.pydantic_v1_ambiguous mandate.bare_except mandate.blind_except mandate.except_pass mandate.except_continue mandate.except_sentinel mandate.broad_suppress mandate.no_any mandate.raise_from mandate.bare_exception_raise mandate.raise_without_message mandate.unchecked_subprocess mandate.suppression_code mandate.suppression_reason mandate.str_enum_param mandate.literal_enum mandate.magic_number mandate.python_syntax mandate.rust_panic"
qa_cfg_key_known() {
  case " $QA_KNOWN_KEYS " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}
qa_cfg_unknown_key() {
  # $1=file $2=lineno $3=raw-line $4=the unrecognized dotted key.
  #
  # A key that does not exist used to be silently accepted (eval'd into a
  # qacfg_* variable nobody ever reads) — indistinguishable from a recognized
  # key that happens to be off. That is the OTHER half of the vigil-friction
  # defect (V30): its `python.pyright` line had no key git-guard recognizes at
  # all (the real key is `python.basedpyright`), so even a syntactically
  # correct `python.pyright=warn` would still have done nothing. Fail-CLOSED,
  # same as a syntactically malformed line, and name every valid key so the
  # fix is one glance away.
  QA_FAILED=1
  QA_CFG_MALFORMED=1
  # shellcheck disable=SC2086  # intentional word-split: QA_KNOWN_KEYS is a
  # deliberately space-separated list, one key per resulting line for sort.
  qa_sorted_keys="$(printf '%s\n' $QA_KNOWN_KEYS | sort | tr '\n' ' ')"
  printf '%s\n' \
    "git-guard QA BLOCKED: unknown config key at ${1}:${2}: '${4}'." \
    "  >> ${3}" \
    "This key does not exist (a typo is otherwise indistinguishable from a" \
    "deliberately-off setting, so this engine refuses rather than guess)." \
    "Valid keys:" \
    "  ${qa_sorted_keys}" \
    "Your changes are STAGED but UNCOMMITTED — do NOT 'git reset --hard'." \
    "Verify: git log -1 --pretty='%h %G? %s'" >&2
}

# ----------------------------------------------------------------------------
# Config — parsed ONCE into shell variables (dots->underscores). Avoids spawning
# sed on every lookup (the docs-only hot-path killer on Windows Git-Bash, where
# each subprocess is ~100-250ms). Global file first, repo file second so repo
# values overwrite. Values are sanitized (only the documented vocab survives).
# ----------------------------------------------------------------------------
# Pure-builtin parser: NO per-line subprocess spawns (printf/tr/sed per line was
# the docs-only hot-path killer — ~66 spawns × ~60ms ≈ 4s on Windows Git-Bash).
# Uses only shell parameter expansion + case.
# Whitespace trimming uses IFS word-splitting via `read` itself: by setting
# IFS to space+tab on the read, the key/value land already trimmed of leading
# whitespace; we then strip trailing with parameter expansion. Zero subshells.
qa_load_cfg_file() {
  f="$1"
  [ -f "$f" ] || return 0
  qa_cfg_lineno=0
  while IFS= read -r line || [ -n "$line" ]; do
    qa_cfg_lineno=$((qa_cfg_lineno + 1))
    # CRLF conf file: drop the CR explicitly instead of relying on the
    # [:space:] trims below happening to include it (issue #52).
    line="${line%"$QA_CR"}"
    # leading-whitespace strip (builtin, bounded loop)
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      *=*) : ;;
      *) qa_cfg_malformed "$f" "$qa_cfg_lineno" "$line" "no '=' — expected key=value"; continue ;;
    esac
    k="${line%%=*}"; v="${line#*=}"
    v="${v%%#*}"                                   # drop inline comment
    # trailing-whitespace strip on key and value (builtin)
    k="${k%"${k##*[![:space:]]}"}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    case "$k" in
      '') qa_cfg_malformed "$f" "$qa_cfg_lineno" "$line" "empty key before '='"; continue ;;
    esac
    if ! qa_cfg_key_known "$k"; then
      qa_cfg_unknown_key "$f" "$qa_cfg_lineno" "$line" "$k"
      continue
    fi
    # dots -> underscores (builtin)
    nk=""
    while case "$k" in *.*) true ;; *) false ;; esac; do nk="${nk}${k%%.*}_"; k="${k#*.}"; done
    k="${nk}${k}"
    # Allow safe value vocab: on/off/warn/block/digits + path chars `/` and `:`
    # so `rules_dir=/abs/path` (POSIX) and `rules_dir=C:/path` (Windows forward-
    # slash) take effect. Backslash, space, quotes, `$`, backtick and `;` stay
    # excluded — the value is placed via eval in a double-quoted context, and
    # those would allow injection. Windows paths must use forward slashes. This
    # is also load-bearing for #3 above: a stray trailing token after a valid
    # key=value (e.g. `key=value garbage`) is caught here because the space
    # survives the inline-comment strip but fails the vocab.
    case "$v" in
      *[!a-zA-Z0-9_,.:/-]*)
        qa_cfg_malformed "$f" "$qa_cfg_lineno" "$line" "value has characters outside [A-Za-z0-9_,.:/-]"
        continue ;;
    esac
    eval "qacfg_${k}=\"\$v\""
  done < "$f"
}
qa_load_cfg_file "$QA_GLOBAL_CONF"
# Machine-local overlay (gitignored) written by install.sh — keeps the committed
# qa-gate.conf public-safe while this machine sets `rules_dir`, softens checks,
# etc. Loaded AFTER the committed defaults (overrides them), BEFORE the repo conf
# (which still wins). A config FILE, not an env var (inspectable + versionable).
qa_load_cfg_file "${QA_GLOBAL_CONF}.local"
[ -n "$QA_REPO_CONF" ] && qa_load_cfg_file "$QA_REPO_CONF"

# qa_cfg_v KEY DEFAULT — set QA_V to the resolved value in THIS shell. Use as
# `qa_cfg_v key default; mode="$QA_V"`. `mode="$(qa_cfg ...)"` forks a subshell
# per lookup, about 20-50 ms each under Git Bash and far more on a loaded host;
# this does not. Pure builtin expansion — zero spawns.
qa_cfg_v() {
  _qcv_k="$1"; _qcv_nk=""
  while case "$_qcv_k" in *.*) true ;; *) false ;; esac; do _qcv_nk="${_qcv_nk}${_qcv_k%%.*}_"; _qcv_k="${_qcv_k#*.}"; done
  eval "QA_V=\"\${qacfg_${_qcv_nk}${_qcv_k}:-}\""
  [ -n "$QA_V" ] || QA_V="$2"
}
qa_cfg() {
  # $1 = dotted key, $2 = default. Prints the value (for --get and callers that
  # need a string); in-process callers use qa_cfg_v and skip the subshell.
  qa_cfg_v "$1" "$2"
  printf '%s' "$QA_V"
}

# Config query for sibling hooks (hooks/common/preserve.sh reads
# `preserve_exemption`): `qa_gate.sh --get KEY DEFAULT` prints the resolved
# value with the gate's own precedence and exits. A malformed config or an
# unknown key exits 1, so the caller fails closed.
if [ "${1:-}" = "--get" ]; then
  [ "$QA_CFG_MALFORMED" = "0" ] && qa_cfg_key_known "${2:-}" || exit 1
  qa_cfg "$2" "${3:-}"
  exit 0
fi
# `qa_gate.sh --get-prefix PREFIX [--repo-conf FILE]` prints `key=value` for
# every known key that starts with PREFIX (empty value = set nowhere), one per
# line, in one config parse. hooks/common/mandate_scan.py reads its `mandate.*`
# keys this way, per snapshot (see QA_REPO_CONF above). Malformed config exits 1.
if [ "${1:-}" = "--get-prefix" ]; then
  [ "$QA_CFG_MALFORMED" = "0" ] && [ -n "${2:-}" ] || exit 1
  # One lookup per key without a subshell: mandate_scan.py asks for 22 keys
  # on every commit that stages Python, which cost 1-2 s of forks on Windows.
  for qa_prefix_key in $QA_KNOWN_KEYS; do
    case "$qa_prefix_key" in
      "$2"*)
        qa_cfg_v "$qa_prefix_key" ""
        printf '%s=%s\n' "$qa_prefix_key" "$QA_V" ;;
    esac
  done
  exit 0
fi

# Restricted structural checks require explicit caller authority; ambient
# QA_ONLY_CHECKS never changes an ordinary hook's full gate.
QA_SELECTED_CHECKS=""
if [ "$#" -gt 0 ]; then
  if [ "$1" != "--only" ] || [ "$#" -lt 2 ]; then
    printf 'usage: qa_gate.sh [--only largefile] | --get KEY DEFAULT\n' >&2
    exit 1
  fi
  shift
  for qa_selected in "$@"; do
    case "$qa_selected" in
      largefile) : ;;
      *) qa_block "unknown restricted check '$qa_selected'."; exit 1 ;;
    esac
  done
  QA_SELECTED_CHECKS="$*"
fi

# Finalize the rules dir now that conf is loaded (env > conf `rules_dir` >
# bundled default). Kept allocation-light: a single qa_cfg lookup.
if [ -n "${GIT_GUARD_RULES_DIR:-}" ]; then
  QA_RULES_DIR="$GIT_GUARD_RULES_DIR"
else
  qa_cfg_v rules_dir "$QA_RULES_BUNDLED"; QA_RULES_DIR="$QA_V"
fi
qa_dbg "rules dir resolved to: $QA_RULES_DIR"

# ----------------------------------------------------------------------------
# Staged-file list — captured ONCE at startup; every filter greps the cached
# variable (no repeated `git diff` spawns).
# ----------------------------------------------------------------------------
# Include type changes: a symlink replaced by source needs the language gates.
# Read with -z: NUL ends a name and a newline inside one becomes \002, so the cached list is
# exactly one name per line. A name with a newline cannot be carried in that list; it is set
# aside in QA_STAGED_NL and qa_check_staged_names refuses or reports it (same-class sweep of
# the git-guard #121 review).
QA_STAGED_RAW="$(git -c core.quotePath=false diff --cached --name-only -z --diff-filter=ACMRT 2>/dev/null | tr '\000\012' '\012\002')"
# Split only when a name actually carried a newline (\002): otherwise the two
# filters below return QA_STAGED_RAW and nothing, for four forks per commit.
QA_STX="$(printf '\002')"
case "$QA_STAGED_RAW" in
  *"$QA_STX"*)
    QA_STAGED="$(printf '%s\n' "$QA_STAGED_RAW" | LC_ALL=C grep -v "$QA_STX" || true)"
    QA_STAGED_NL="$(printf '%s\n' "$QA_STAGED_RAW" | LC_ALL=C grep "$QA_STX" || true)" ;;
  *)
    QA_STAGED="$QA_STAGED_RAW"
    QA_STAGED_NL="" ;;
esac
qa_staged_all() { printf '%s' "$QA_STAGED"; }
# Every gate gets its files as "$@" split on newlines only, with globbing off: the default
# IFS also split on spaces and tabs, so `src/my bad.rs` reached ast-grep as two missing
# paths and a BLOCK-trio violation in it was committed. Use as:
#   qa_ifs_lines; set -- $files; qa_ifs_restore
qa_ifs_lines() { qa_ifs_saved="$IFS"; IFS='
'; set -f; }
qa_ifs_restore() { set +f; IFS="$qa_ifs_saved"; }
qa_check_staged_names() {
  [ -n "$QA_STAGED_NL" ] || return 0
  qa_ifs_lines
  for f in $QA_STAGED_NL; do
    shown="$(printf '%s' "$f" | awk '{ gsub(/\002/, "\\n"); print }')"
    case "$f" in
      *.rs|*.cs|*.ps1|*.psm1|*.psd1|*.py|*.ts|*.tsx|*.js|*.jsx|*.sh|*.bash|*.json|*.yml|*.yaml)
        qa_block "staged name '$shown' contains a newline, which the QA gate cannot pass to its checks, so they could not run on it; rename the file." ;;
      *) qa_warn "staged name '$shown' contains a newline; the QA gate did not check it (no gate reads this file type)." ;;
    esac
  done
  qa_ifs_restore
}
# qa_ere_suffixes ERE — when ERE is a plain extension test, `\.ext$`,
# `\.(ext|ext...)$` or either with `"?` before the `$` (extensions of letters
# and digits only), set QA_ERE_SUFFIXES to the literal suffixes it matches, one
# per line (".ext", plus `.ext"` for the `"?` form), and return 0. Any other
# ERE (including bare top-level alternation outside parentheses) returns 1 and
# is left to grep.
qa_ere_suffixes() {
  _qes="$1"
  case "$_qes" in '\.'*'$') : ;; *) return 1 ;; esac
  _qes="${_qes#'\.'}"; _qes="${_qes%'$'}"
  _qes_quote=0
  case "$_qes" in *'"?') _qes_quote=1; _qes="${_qes%'"?'}" ;; esac
  _qes_grouped=0
  case "$_qes" in
    '('*')') _qes_grouped=1; _qes="${_qes#'('}"; _qes="${_qes%')'}" ;;
    *'|'*) return 1 ;;
  esac
  _qes_list=""
  while :; do
    _qes_ext="${_qes%%|*}"
    case "$_qes_ext" in ''|*[!A-Za-z0-9]*) return 1 ;; esac
    _qes_list="$_qes_list.$_qes_ext
"
    [ "$_qes_quote" = 0 ] || _qes_list="$_qes_list.$_qes_ext\"
"
    case "$_qes" in
      *'|'*) [ "$_qes_grouped" = 1 ] || return 1; _qes="${_qes#*|}" ;;
      *) break ;;
    esac
  done
  QA_ERE_SUFFIXES="$_qes_list"
}
qa_staged_match() {
  # Capture ordinary lists in this shell. Stream large selections through
  # the original stdout path to bound the cost of repeated concatenation.
  QA_MATCH=""
  [ -n "$QA_STAGED" ] || return 0
  if [ "${2:-}" = capture ] && [ "${#QA_STAGED}" -gt 8192 ]; then
    QA_MATCH="$(qa_staged_match "$1")"
    return
  fi
  if qa_ere_suffixes "$1"; then
    _qsm_flags=$-
    _qsm_sep=""
    _qsm_ifs="$IFS"; IFS='
'; set -f
    for _qsm_file in $QA_STAGED; do
      for _qsm_suffix in $QA_ERE_SUFFIXES; do
        case "$_qsm_file" in *"$_qsm_suffix")
          if [ "${2:-}" = capture ]; then
            QA_MATCH="$QA_MATCH$_qsm_sep$_qsm_file"
            _qsm_sep='
'
          else
            printf '%s\n' "$_qsm_file"
          fi
          break ;;
        esac
      done
    done
    case "$_qsm_flags" in *f*) : ;; *) set +f ;; esac
    IFS="$_qsm_ifs"
    return 0
  fi
  if [ "${2:-}" = capture ]; then
    QA_MATCH="$(qa_staged_match "$1")"
    return
  fi
  printf '%s\n' "$QA_STAGED" | grep -E "$1" 2>/dev/null || true
}
# Files that are staged but ALSO have unstaged edits (re-stage hazard).
qa_partial_files() {
  # Unquoted, like QA_STAGED, so these names compare equal to the files the gates restage.
  s="$(git -c core.quotePath=false diff --cached --name-only --diff-filter=ACMR 2>/dev/null)"
  u="$(git -c core.quotePath=false diff --name-only --diff-filter=ACMR 2>/dev/null)"
  [ -n "$s" ] && [ -n "$u" ] || return 0
  printf '%s\n' "$s" | while IFS= read -r f; do
    [ -n "$f" ] || continue
    printf '%s\n' "$u" | grep -qxF -- "$f" && printf '%s\n' "$f"
  done
}
# Snapshot of files that were partially staged BEFORE any auto-fix ran. Captured
# LAZILY on first use (deferred so docs-only / no-autofix commits pay nothing):
# an auto-fix rewrites a file on disk, which then makes that file look
# "unstaged", so we cannot re-derive the partial set afterward. A file is safe
# to auto-restage IFF it was NOT in this original set.
QA_ORIG_PARTIAL=""
QA_ORIG_PARTIAL_DONE=0
qa_was_partial() {
  # $1 = file. 0 (true) if it was partially staged before auto-fix.
  if [ "$QA_ORIG_PARTIAL_DONE" = "0" ]; then
    QA_ORIG_PARTIAL="$(qa_partial_files)"
    QA_ORIG_PARTIAL_DONE=1
  fi
  [ -n "$QA_ORIG_PARTIAL" ] || return 1
  printf '%s\n' "$QA_ORIG_PARTIAL" | grep -qxF -- "$1"
}

# Re-stage a file ONLY if it had no unstaged component BEFORE auto-fix (avoids
# swallowing pre-existing unstaged hunks into the commit). $1 = file.
qa_restage_safe() {
  f="$1"
  if qa_was_partial "$f"; then
    qa_warn "auto-fixed '$f' but it was partially staged — re-stage manually (NOT auto-added to avoid swallowing unstaged edits)."
    return 0
  fi
  git --literal-pathspecs add -- "$f" 2>/dev/null && qa_info "re-staged auto-fixed file: $f"
}

have() { command -v "$1" >/dev/null 2>&1; }

# Resolve a Python tool, preferring the REPO'S OWN pinned virtualenv over
# whatever happens to be on PATH. Prints the resolved path, or nothing if the
# tool is unavailable anywhere (so callers can test with [ -n "$x" ]).
#
# Why: a repo that pins its linter is green by its own toolchain but can be
# BLOCKED by a newer ambient one. Measured 2026-08-16 on David-Martel/clarius,
# which pins ruff 0.15.20 in .venv: `ruff check build.py` passes with the repo's
# ruff and reports 12 errors with ~/.local/bin/ruff 0.16.3 — the same file, the
# same repo config, a different binary. Newer ruff releases add rules and change
# defaults, so this blocks commits for lint the project's own CI does not have,
# in every Python repo on the machine whose pin trails the ambient install.
#
# The gate already honors repo *config* (it passes no --select when pyproject
# declares [tool.ruff]); honoring the repo's *binary* is the same principle.
# The repo's pin is authoritative for the repo.
#
# A linked worktree (`git worktree add`) normally has no .venv of its own, so the
# main checkout's .venv is the project environment there. Measured 2026-11-05 on
# dtm-p1gen7 (vigil-audio worktree, git-guard v0.2.17): without this step the
# lookup fell through to ~/.local/bin/mypy, which cannot import the repo's
# `pydantic.mypy` plugin, and every Python commit was blocked with a bare
# "mypy type errors." qa_py_tool_from_env tells a project-env tool from a PATH
# fallback, so a fallback that fails can say so (see qa_check_python).
QA_MAIN_ROOT=""
QA_MAIN_ROOT_SET=0
qa_main_checkout_root() {
  # The main checkout owns the common dir `<main>/.git`; a linked worktree's
  # REPO_ROOT differs from it. Empty when not in a linked worktree.
  if [ "$QA_MAIN_ROOT_SET" = 1 ]; then
    [ -n "$QA_MAIN_ROOT" ] && printf '%s\n' "$QA_MAIN_ROOT"
    return 0
  fi
  _qmc_common="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  case "$_qmc_common" in
    */.git) _qmc_main="${_qmc_common%/.git}" ;;
    *) return 0 ;;
  esac
  [ -n "$REPO_ROOT" ] && [ "$_qmc_main" != "$REPO_ROOT" ] && printf '%s\n' "$_qmc_main"
  return 0
}
# Resolve the main checkout once, in THIS shell. qa_py_tool runs inside `$( )`
# for each tool, so a cache it filled itself would be lost; the callers fill it
# here first and each lookup reuses the answer instead of running git again.
qa_main_checkout_root_init() {
  [ "$QA_MAIN_ROOT_SET" = 1 ] && return 0
  QA_MAIN_ROOT="$(qa_main_checkout_root)"
  QA_MAIN_ROOT_SET=1
}

qa_py_tool() {
  _qpt_name="$1"
  _qpt_main="$(qa_main_checkout_root)"
  # Repo-local virtualenv first, then the main checkout's when this is a linked
  # worktree (POSIX layout, then the Windows Scripts/ layout for each).
  for _qpt_root in "$REPO_ROOT" ${_qpt_main:+"$_qpt_main"}; do
    for _qpt_cand in \
      "$_qpt_root/.venv/bin/$_qpt_name" \
      "$_qpt_root/.venv/Scripts/$_qpt_name.exe"
    do
      if [ -x "$_qpt_cand" ]; then printf '%s\n' "$_qpt_cand"; return 0; fi
    done
  done
  # An ACTIVE virtualenv is next best (both layouts). Guarded on non-empty: unset
  # VIRTUAL_ENV would otherwise build the absolute path "/bin/<tool>" and can match
  # a real system binary, silently reintroducing the ambient-tool bug this fixes.
  if [ -n "${VIRTUAL_ENV:-}" ]; then
    for _qpt_cand in "$VIRTUAL_ENV/bin/$_qpt_name" "$VIRTUAL_ENV/Scripts/$_qpt_name.exe"; do
      if [ -x "$_qpt_cand" ]; then printf '%s\n' "$_qpt_cand"; return 0; fi
    done
  fi
  # Fall back to PATH. `|| true` so `set -u`/`set -e` callers see empty, not a
  # non-zero exit, when the tool is absent everywhere.
  command -v "$_qpt_name" 2>/dev/null || true
}

# True when a tool path from qa_py_tool belongs to a project environment (a .venv
# or the active VIRTUAL_ENV) rather than an ambient PATH install.
qa_py_tool_from_env() {
  case "$1" in */.venv/*) return 0 ;; esac
  if [ -n "${VIRTUAL_ENV:-}" ]; then
    case "$1" in "$VIRTUAL_ENV"/*) return 0 ;; esac
  fi
  return 1
}

QA_FIND="find"
if [ -x /usr/bin/find ]; then QA_FIND=/usr/bin/find
elif have gfind; then QA_FIND="$(command -v gfind)"
elif have find; then QA_FIND="$(command -v find)"
fi

# Does $QA_FIND actually support the `-name X -newer Y` predicate combination the
# rule-cache staleness check depends on? uutils find (common on PATH via a ~/bin
# coreutils shim) rejects it with "the argument '--name <PATTERN>' cannot be used
# multiple times". That failure is INVISIBLE at the call site, which discards
# stderr: the query yields no output, "no files newer than the stamp" is
# indistinguishable from "the query never ran", and the cache is then treated as
# fresh FOREVER — silently enforcing stale rules. Probe once, here, so the
# staleness check can fail SAFE (rebuild) instead of fail FRESH (skip).
# The probe costs five processes, so it runs on first use (qa_refresh_rule_cache,
# in this shell), not on every commit: a docs-only commit never needs it.
QA_FIND_OK=""
qa_find_probe() {
  [ -z "$QA_FIND_OK" ] || return 0
  QA_FIND_OK=0
  _qa_ft="$(mktemp -d 2>/dev/null)" || _qa_ft=""
  if [ -n "$_qa_ft" ]; then
    : > "$_qa_ft/stamp"
    : > "$_qa_ft/probe.yml"
    # Make probe.yml strictly newer than stamp regardless of filesystem timestamp
    # granularity (FAT/ReFS can share an mtime for files created in the same tick).
    touch -t 202001010000 "$_qa_ft/stamp" 2>/dev/null
    if [ "$("$QA_FIND" "$_qa_ft" -name '*.yml' -newer "$_qa_ft/stamp" -print 2>/dev/null | wc -l)" -eq 1 ]; then
      QA_FIND_OK=1
    fi
    rm -rf "$_qa_ft"
  fi
}

# Resolve a Python interpreter ONCE, by the rule in qa_python.sh (prefer
# `python`, fall back to `python3`; empty when neither is present). The rule
# lives there so `git-guard doctor` probes the same interpreter.
# shellcheck source=hooks/common/qa_python.sh disable=SC1091
. "$QA_SELF_DIR/qa_python.sh"
QA_PY="$(qa_python_select)"

# ----------------------------------------------------------------------------
# Language detection (reuses the quality-pipeline.sh:detect_project_type logic).
# ----------------------------------------------------------------------------
qa_detect_types() {
  t=""
  if [ -f "$REPO_ROOT/Cargo.toml" ] || ls "$REPO_ROOT"/*/Cargo.toml >/dev/null 2>&1; then t="${t}rust "; fi
  { [ -f "$REPO_ROOT/pyproject.toml" ] || [ -f "$REPO_ROOT/setup.py" ] || [ -f "$REPO_ROOT/requirements.txt" ]; } && t="${t}python "
  [ -f "$REPO_ROOT/package.json" ] && t="${t}node "
  ls "$REPO_ROOT"/*.sln "$REPO_ROOT"/**/*.csproj >/dev/null 2>&1 && t="${t}csharp "
  printf '%s' "$t"
}

# ----------------------------------------------------------------------------
# ast-grep — ONE batched scan over the validated rule cache, classified by
# ruleId. sg's exit code is 0 even on matches, so we detect via the JSON output.
# ----------------------------------------------------------------------------
# The validated rule cache is MACHINE-GLOBAL by default: one directory shared by
# every repo whose commits this account-wide hook gates. That is deliberate (the
# rebuild is expensive, so it should be amortised), but it makes the cache a
# shared mutable resource, and anything that rebuilds it from a DIFFERENT rules
# dir silently changes what the next commit in every other repo checks.
#
# That is not hypothetical. tests/run.sh exports GIT_GUARD_RULES_DIR to the
# bundled rules-examples so the suite is overlay-proof; because the cache was
# unconditionally shared, running the suite repointed the live gate at the
# bundled rules. On 2026-08-15 that delivered a stale destructive autofix
# (use-walrus-operator) into a real commit in another repo, corrupting a source
# file. GIT_GUARD_RULE_CACHE lets a caller that overrides the rules dir also
# isolate the cache, so testing cannot mutate machine state.
QA_CACHE_ROOT="${GIT_GUARD_RULE_CACHE:-$QA_SELF_DIR/qa-rules}"
# The EFFECTIVE sgconfig is GENERATED at runtime with ABSOLUTE ruleDirs (see
# qa_rule_config). ast-grep resolves `ruleDirs` relative to the scan CWD (the
# target repo), NOT the sgconfig's own location — so a committed sgconfig with
# relative paths would silently find zero rules. Generating absolute paths from
# the (machine-local) cache dir makes resolution correct AND portable across
# machines/clones. The committed qa-sgconfig.yml is a human REFERENCE only.
# The narrow BLOCK trio is matched inline in qa_astgrep_run's case statement
# (avoid-static-mut / no-glob-reexport / unsafe-with-panic).
#
# Panic-set classification. Historically this was a single `qa_is_panic_id` that
# forced the WHOLE set to WARN-ONLY *unconditionally* — even for a repo that
# explicitly set `astgrep=block`. The rules fired, carried `severity: error`, and
# could never block anything, so "no unwrap() in production code" was advice, not
# a gate. Keeping the account-wide DEFAULT at warn is right (blocking every
# .unwrap() across dozens of legacy repos would brick commits); making it
# *unreachable* was not. `astgrep_panics` (below) is the opt-in that lets a repo
# which has done the cleanup actually hold the line.
#
# Sets QA_PCLASS rather than echoing, to stay spawn-free like qa_cfg:
#   unconditional — panics EVERY time the line executes if the value isn't the
#                   happy case; there is no input for which it is safe. This is
#                   the class the "no unwrap" policy is actually about.
#   heuristic     — panics only for SOME inputs, and a caller-side check can make
#                   it genuinely unreachable (e.g. an index inside a region whose
#                   length the caller already validated). Real code defends these
#                   correctly often enough that blocking them account-wide would
#                   punish correct work, so they need the stricter opt-in.
#   ""            — not a panic-set rule at all.
# shellcheck disable=SC2221,SC2222
qa_panic_class() {
  case "$1" in
    # NOT a panic rule, despite matching the old `*expect*` glob: this one is
    # about #[allow] vs #[expect] ATTRIBUTES. The fuzzy match silently made it
    # un-blockable even under astgrep=block. Listed first so it wins.
    prefer-expect-over-allow) QA_PCLASS="" ;;
    # NOT a panic rule either. Its pattern is `let $VAR: [$TYPE; $SIZE] = $INIT;`
    # — i.e. EVERY explicitly-typed fixed-size array declaration. Rust checks
    # array length and element type at COMPILE time, so a mismatch is a build
    # error, never a runtime panic; there is no panic condition to gate on. Left
    # in the heuristic tier it made `astgrep_panics=strict` reject ordinary valid
    # declarations like `let bytes: [u8; 4] = [0; 4];` (reproduced with
    # ast-grep 0.27.3). Its own severity is `info`, which is the honest level.
    fixed-size-init) QA_PCLASS="" ;;
    unwrap-call|library-unwrap|avoid-unwrap|as-ref-unwrap|match-arm-unwrap|try-into-unwrap|expect-call|panic-macro|todo-macro|unimplemented-macro|unreachable-macro)
      QA_PCLASS="unconditional" ;;
    unchecked-index|unchecked-division|string-slice-panic|fixed-size-init)
      QA_PCLASS="heuristic" ;;
    # A newly added rule whose id looks panic-ish stays in the set, but lands in
    # the conservative tier: adding a rule file must never silently start
    # blocking commits in every repo that opted into `block`.
    *unwrap*|*panic*|*unreachable*|*unchecked*|*string-slice*|*try-into*|*match-arm*|*todo*|*expect*)
      QA_PCLASS="heuristic" ;;
    *) QA_PCLASS="" ;;
  esac
}

# Recompute the exact config on a cache hit. A stamp alone says nothing
# about missing directories or a truncated ruleDirs list.
QA_RULE_DIRS="core security rust rust/panics csharp powershell python typescript"
qa_rule_config() {
  base="$QA_RULE_CACHE"
  if command -v cygpath >/dev/null 2>&1; then
    base="$(cygpath -m "$QA_RULE_CACHE")" || return 1
  fi
  printf 'ruleDirs:\n' || return 1
  for d in $QA_RULE_DIRS; do
    [ -d "$QA_RULE_CACHE/$d" ] && [ ! -L "$QA_RULE_CACHE/$d" ] || return 1
    [ "$d" = rust/panics ] || printf '  - %s/%s\n' "$base" "$d" || return 1
  done
}

# Names and content together catch removed rules and replacements with
# preserved timestamps. One cksum per tree, never one process per rule.
qa_rule_inventory() (
  cd "$1" || exit 1
  skip_rules=${2:-}
  set --
  for d in $QA_RULE_DIRS; do
    if [ -e "$d" ] || [ -L "$d" ]; then
      [ -d "$d" ] && [ -r "$d" ] && [ -x "$d" ] || exit 1
    fi
    for f in "$d"/*.yml; do
      if [ ! -f "$f" ]; then
        [ "$f" = "$d/*.yml" ] && [ ! -L "$f" ] && continue
        exit 1
      fi
      case "$skip_rules" in *"|$f|"*) continue ;; esac
      set -- "$@" "$f"
    done
  done
  [ "$#" -gt 0 ] && cksum "$@"
)

# Readers pin one immutable generation. Concurrent writers validate privately
# and publish only a short generation name by rename within the cache volume.
qa_select_rules() {
  QA_RULE_CACHE="$1"
  QA_SGCONFIG="$QA_RULE_CACHE/sgconfig.generated.yml"
  stamp="$QA_RULE_CACHE/.built-from"
  inventory="$QA_RULE_CACHE/.inventory"
}

qa_refresh_rule_cache() {
  src="$(cd "$QA_RULES_DIR" && pwd -P)" || return 1
  source_rules="$(qa_rule_inventory "$src")" || {
    qa_warn "cannot inventory ast-grep rules in $src"; return 1
  }
  mkdir -p "$QA_CACHE_ROOT" || return 1
  root="$(cd "$QA_CACHE_ROOT" && pwd -P)" || return 1
  case "$root/" in "$src/"*) qa_warn "cache inside ast-grep sources"; return 1 ;; esac
  case "$src/" in "$root/"*) qa_warn "ast-grep sources inside cache"; return 1 ;; esac
  pointer="$root/.git-guard-generation"
  [ ! -L "$pointer" ] || return 1
  if [ -e "$pointer" ]; then
    [ -f "$pointer" ] && generation="$(cat "$pointer")" || return 1
    case "$generation" in
      *[!a-zA-Z0-9.]*|*.*.*) return 1 ;;
      rules.??????????) : ;;
      *) return 1 ;;
    esac
    qa_select_rules "$root/$generation"
    newest=unknown
    qa_find_probe
    if [ "$QA_FIND_OK" = "1" ]; then
      if [ -f "$stamp" ]; then
        newest="$("$QA_FIND" "$src" -name '*.yml' -newer "$stamp" -print)" || newest=unknown
      fi
    else
      qa_warn "'$QA_FIND' cannot check rule freshness. Rebuilding the ast-grep cache."
    fi
    if [ -z "$newest" ] && [ ! -L "$QA_RULE_CACHE" ] && [ -f "$inventory" ] && [ -f "$QA_SGCONFIG" ] &&
       stamp_src="$(cat "$stamp")" && [ "$stamp_src" = "$src" ] &&
       config="$(qa_rule_config)" && actual="$(cat "$QA_SGCONFIG")" && [ "$config" = "$actual" ] &&
       cached_rules="$(qa_rule_inventory "$QA_RULE_CACHE")" && recorded="$(cat "$inventory")" &&
       [ "$recorded" = "$source_rules
$cached_rules" ]; then
      return 0
    fi
  fi

  printf '%s\n' "git-guard: ast-grep rule cache is stale — revalidating rules (one-time, ~30s)…" >&2
  candidate="$(mktemp -d "$root/rules.XXXXXXXXXX")" || return 1
  qa_select_rules "$candidate"
  probe="$candidate/.probe"
  mkdir "$probe" || return 1
  excluded="|"
  for d in $QA_RULE_DIRS; do
    mkdir -p "$QA_RULE_CACHE/$d" || return 1
    for f in "$src/$d"/*.yml; do
      [ -f "$f" ] || continue
      dest="$QA_RULE_CACHE/$d/${f##*/}"
      cp "$f" "$dest" || return 1
      # Validate the copied bytes against the empty probe directory. Only
      # unsupported PowerShell grammar rules have a known exclusion. Bash
      # rules in powershell/ and all other validation failures must count.
      if errors="$("$QA_SG" scan --rule "$dest" --json=compact "$probe" 2>&1)"; then
        continue
      else
        rc=$?
      fi
      case "$d:$rc:$errors" in
        powershell:8:*SgLang*)
          if grep -Eq '^language:[[:space:]]*powershell[[:space:]]*$' "$dest"; then
            qa_warn "ast-grep does not support PowerShell grammar: $f"
            excluded="$excluded$d/${f##*/}|"
            rm "$dest" || return 1
            continue
          fi ;;
      esac
      qa_warn "ast-grep validation failed for $f (exit $rc)"
      return 1
    done
  done
  config="$(qa_rule_config)" || return 1
  printf '%s\n' "$config" > "$QA_SGCONFIG" || return 1
  cached_rules="$(qa_rule_inventory "$QA_RULE_CACHE")" || return 1
  expected="$(qa_rule_inventory "$src" "$excluded")" && [ "$expected" = "$cached_rules" ] || return 1
  current="$(qa_rule_inventory "$src")" && [ "$current" = "$source_rules" ] || return 1
  printf '%s\n%s\n' "$source_rules" "$cached_rules" > "$inventory" || return 1
  rmdir "$probe" || return 1
  printf '%s\n' "$src" > "$stamp" || return 1
  printf '%s\n' "${candidate##*/}" > "$candidate/.publish" || return 1
  mv "$candidate/.publish" "$pointer" || return 1
}

# Extract unique ruleIds from a compact-JSON scan result.
qa_sg_rule_ids() { grep -o '"ruleId":"[^"]*"' 2>/dev/null | sed 's/.*:"//; s/"$//' | sort -u; }

# ----------------------------------------------------------------------------
# CHECK: nul-cleanup (mandatory hygiene; PII-safe)
# ----------------------------------------------------------------------------
qa_check_nul() {
  # The pre-commit hook may run nul-cleanup itself (unconditional hygiene) and
  # set QA_SKIP_NUL=1 to avoid a double-run. Honor that.
  [ "${QA_SKIP_NUL:-0}" = "1" ] && { qa_dbg "nul-cleanup already run by pre-commit"; return 0; }
  qa_cfg_v nul_cleanup block; mode="$QA_V"
  [ "$mode" = "off" ] && { qa_dbg "nul_cleanup off"; return 0; }
  [ -x "$QA_SELF_DIR/nul-cleanup.sh" ] || { qa_dbg "nul-cleanup.sh absent"; return 0; }
  qa_dbg "running nul-cleanup (mode=$mode)"
  if [ "$mode" = "block" ]; then
    NUKENUL_MANDATORY=1 "$QA_SELF_DIR/nul-cleanup.sh" >/tmp/qa_nul.$$ 2>&1
    rc=$?
    [ "$QA_DEBUG" = "1" ] && cat /tmp/qa_nul.$$ >&2
    rm -f /tmp/qa_nul.$$
    [ "$rc" -ne 0 ] && qa_block "reserved-filename (NUL) cleanup failed."
  else
    NUKENUL_MANDATORY=0 "$QA_SELF_DIR/nul-cleanup.sh" >/dev/null 2>&1 || qa_warn "nul-cleanup reported issues (non-blocking)."
  fi
}

# ----------------------------------------------------------------------------
# CHECK: ast-grep structural rules — ONE batched scan, classified by ruleId.
#   - autofix (OPT-IN, default off): apply fixable rules, safe-restage.
#   - BLOCK trio always blocks (unless astgrep=off).
#   - panic-set ids follow `astgrep_panics` (warn default | block = unconditional
#     panics only | strict = the whole set) — INDEPENDENT of `astgrep`, so a repo
#     can hold a hard no-unwrap line without blocking on every other style rule,
#     or vice versa.
#   - everything else WARN (or block if astgrep=block).
# The rule cache validates each rule, so ruleDirs load cleanly in one process.
# ast-grep's own `files:` globs handle per-language file targeting, so we pass
# ALL staged source files and let the rules self-gate by language/path.
# ----------------------------------------------------------------------------
qa_astgrep_staged_ids() (
  # Scan the index, including the caller's alternate GIT_INDEX_FILE. Copy raw
  # blobs under their original paths so file globs still apply and neither
  # checkout filters nor symlinks can substitute working-tree contents.
  staged_dir="$(mktemp -d "${TMPDIR:-/tmp}/git-guard-astgrep.XXXXXX")" || exit 1
  trap 'rm -rf -- "$staged_dir"' EXIT
  config_dir="$(cd "$(dirname "$QA_SGCONFIG")" && pwd -P)" || exit 1
  staged_scanner="$(command -v "$QA_SG")" || exit 1
  case "$staged_scanner" in
    /*|[a-zA-Z]:/*) : ;;
    */*) staged_scanner="$PWD/$staged_scanner" ;;
  esac
  for staged_path do
    case "$staged_path" in
      */*)
        staged_parent="$staged_dir/${staged_path%/*}"
        [ -d "$staged_parent" ] || mkdir -p -- "$staged_parent" || exit 1 ;;
    esac
    git cat-file blob ":$staged_path" > "$staged_dir/$staged_path" || exit 1
  done

  staged_findings="$(
    cd "$staged_dir" || exit 2
    "$staged_scanner" scan -c "$config_dir/${QA_SGCONFIG##*/}" --json=compact -- "$@"
  )"
  scan_status=$?
  case "$scan_status" in 0|1) : ;; *) exit 1 ;; esac
  case "$staged_findings" in
    '[]') [ "$scan_status" -eq 0 ] ;;
    '['*']')
      staged_ids="$(printf '%s\n' "$staged_findings" | qa_sg_rule_ids)"
      [ -n "$staged_ids" ] || exit 1
      printf '%s\n' "$staged_ids" ;;
    *) exit 1 ;;
  esac
)

qa_astgrep_autofix() {
  # Do not rewrite files with local work. Query each literal path so Git's
  # quoting and pathspec expansion cannot misclassify unusual filenames.
  ag_fix_files="$(
    for ag_path do
      # H is an ordinary indexed path. Skip entries hidden from git diff by
      # assume-unchanged (lowercase) or skip-worktree (S).
      ag_status="$(git --literal-pathspecs ls-files -v -- "$ag_path")"
      if [ -f "$ag_path" ] && [ ! -L "$ag_path" ] &&
        [ "${ag_status%% *}" = H ] &&
        git --literal-pathspecs diff --quiet --no-ext-diff -- "$ag_path"; then
        printf '%s\n' "$ag_path"
      else
        qa_warn "skipping ast-grep autofix for '$ag_path': worktree is not a clean regular index entry."
      fi
    done
  )"
  [ -n "$ag_fix_files" ] || return 0
  # shellcheck disable=SC2086  # split only at newlines, as in qa_astgrep_run
  qa_ifs_lines; set -- $ag_fix_files; qa_ifs_restore

  ag_pre="$("$QA_SG" scan -c "$QA_SGCONFIG" --json=compact -- "$@" 2>/dev/null | qa_sg_rule_ids)"
  # Preserve the caller's failure contract, including with custom rule packs.
  # Only opt matched, literal IDs into -U. A panic rule must never invent a
  # return type, an error variant or a fallback before the staged scan.
  ag_filter=
  while IFS= read -r ag_id; do
    case "$ag_id" in ''|*[!a-zA-Z0-9_-]*) continue ;; esac
    qa_panic_class "$ag_id"
    [ -z "$QA_PCLASS" ] || continue
    ag_filter="$ag_filter${ag_filter:+|}$ag_id"
  done <<EOF
$ag_pre
EOF
  [ -n "$ag_filter" ] || return 0
  # Capture the partial set before rewrites make fixed files appear unstaged.
  QA_ORIG_PARTIAL="$(qa_partial_files)"; QA_ORIG_PARTIAL_DONE=1
  qa_dbg "autofix pass (-U)"
  "$QA_SG" scan -c "$QA_SGCONFIG" --filter "^($ag_filter)$" -U -- "$@" >/dev/null 2>&1 || true
  for ag_path do
    if ! git --literal-pathspecs diff --quiet --no-ext-diff -- "$ag_path"; then
      qa_restage_safe "$ag_path"
    fi
  done
}

qa_astgrep_run() {
  qa_cfg_v astgrep warn; master="$QA_V"
  [ "$master" = "off" ] && { qa_dbg "astgrep off"; return 0; }

  qa_staged_match '\.(rs|cs|ps1|py|ts|tsx|js|jsx|sh|bash|json)$' capture; files="$QA_MATCH"
  [ -n "$files" ] || { qa_dbg "no ast-grep-relevant staged files"; return 0; }
  # Probe only when a scan is due. Linux /usr/bin/sg can be the unrelated
  # set-group command, so keep the identity check for both executable names.
  if have sg && sg --version 2>/dev/null | grep -qi 'ast-grep'; then QA_SG="sg"
  elif have ast-grep && ast-grep --version 2>/dev/null | grep -qi 'ast-grep'; then QA_SG="ast-grep"
  else qa_dbg "ast-grep CLI absent"; return 0; fi
  # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
  qa_ifs_lines; set -- $files; qa_ifs_restore
  qa_dbg "ast-grep batched scan on: $*"

  if ! qa_refresh_rule_cache; then
    qa_block "cannot validate ast-grep cache $QA_CACHE_ROOT."
    return 0
  fi
  qa_cfg_v astgrep_autofix off
  if [ "$QA_V" = "on" ]; then
    qa_astgrep_autofix "$@"
  fi
  if ! ids="$(qa_astgrep_staged_ids "$@")"; then
    qa_block "ast-grep could not scan the staged source files."
    return 0
  fi
  [ -n "$ids" ] || return 0
  qa_cfg_v astgrep_panics warn; _qa_panics="$QA_V"
  for rid in $ids; do
    case " $rid " in
      *" avoid-static-mut "*|*" no-glob-reexport "*|*" unsafe-with-panic "*)
        qa_block "ast-grep rule '$rid' (BLOCK trio)." ;;
      *)
        qa_panic_class "$rid"
        if [ -n "$QA_PCLASS" ]; then
          # Default `warn` keeps the account-wide anti-brick promise intact.
          case "$_qa_panics" in
            strict)
              qa_block "ast-grep panic-set '$rid' (astgrep_panics=strict)." ;;
            block)
              if [ "$QA_PCLASS" = "unconditional" ]; then
                qa_block "ast-grep panic-set '$rid' — unconditional panic (astgrep_panics=block)."
              else
                qa_warn "ast-grep panic-set '$rid' — input-dependent panic; defend it or set astgrep_panics=strict to block."
              fi ;;
            *)
              qa_warn "ast-grep panic-set '$rid' — consider ?/explicit handling (non-blocking)." ;;
          esac
        elif [ "$master" = "block" ]; then
          qa_block "ast-grep rule '$rid'."
        else
          qa_warn "ast-grep '$rid' — review (non-blocking)."
        fi ;;
    esac
  done
}

# ----------------------------------------------------------------------------
# CHECK: quality mandate (hooks/common/mandate_scan.sh; docs/QA_TOOLING.md
# "Quality mandate"). Per-rule `mandate.<rule>` keys decide off/warn/changed/
# block; `changed` (the default for most rules) holds only the lines this
# commit adds or modifies, so old debt in a touched file never blocks. The
# scanner prints every finding with its fix and its debt-recording form, and a
# final BLOCKED / PASSED / TOOL ERROR line. Exit 1 = findings, 2 = the mandate
# could not be evaluated; both refuse the commit. Its own `mandate.enabled`
# key, not `qa.enabled`, switches it off, so a repo that disables this gate to
# run its own can still call mandate_scan.sh directly.
# ----------------------------------------------------------------------------
qa_check_mandate() {
  # Git still C-quotes paths containing quotes or control characters.
  qa_staged_match '\.(py|rs)"?$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  # No short-circuit on this file's view of `mandate.enabled`: that is the
  # WORKING-TREE conf, and the commit is held to the STAGED one, which the
  # scanner reads from the index itself (git-guard #72 review).
  [ -f "$QA_SELF_DIR/mandate_scan.sh" ] || {
    qa_block "quality mandate scanner missing at $QA_SELF_DIR/mandate_scan.sh (broken install; re-run git-guard install)."
    return 0
  }
  ( cd "$REPO_ROOT" && sh "$QA_SELF_DIR/mandate_scan.sh" --staged )
  rc=$?
  case "$rc" in
    0) : ;;
    1) qa_block "quality mandate findings on staged lines (each is listed above with its fix)." ;;
    2) qa_block "quality mandate TOOL ERROR (above): the mandate could not be evaluated, so the commit is refused rather than passed unchecked." ;;
    *) qa_block "quality mandate scanner exited $rc (expected 0, 1 or 2)." ;;
  esac
}

# ----------------------------------------------------------------------------
# CHECK: Rust (fmt advisory, clippy off-by-default)
# ----------------------------------------------------------------------------
qa_check_rust() {
  qa_staged_match '\.rs$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  have cargo || { qa_dbg "cargo absent"; return 0; }

  qa_cfg_v rust.fmt warn; fmt_mode="$QA_V"
  if [ "$fmt_mode" != "off" ]; then
    # Staged-scope advisory only: never auto `cargo fmt --all` (would reformat
    # unstaged/whole-workspace files -> partial-staging hazard).
    if ! ( cd "$REPO_ROOT" && cargo fmt --all --check >/dev/null 2>&1 ); then
      if [ "$fmt_mode" = "block" ]; then
        qa_block "Rust formatting (run: cargo fmt --all)."
      else
        qa_warn "Rust formatting differs (run: cargo fmt --all) (non-blocking)."
      fi
    fi
  fi

  qa_cfg_v rust.clippy off; clippy_mode="$QA_V"
  if [ "$clippy_mode" != "off" ]; then
    qa_dbg "running clippy (mode=$clippy_mode) — may be slow"
    if ! ( cd "$REPO_ROOT" && cargo clippy --all-targets -- -D warnings >/dev/null 2>&1 ); then
      if [ "$clippy_mode" = "block" ]; then
        qa_block "Rust clippy warnings (cargo clippy --all-targets -- -D warnings)."
      else
        qa_warn "Rust clippy warnings present (non-blocking)."
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------
# Print only staged files that belong to a checker scope declared in
# pyproject.toml. Passing explicit files to mypy or basedpyright bypasses their
# project-level `files`/`include` boundaries; that made the account-wide hook
# report type debt from ROS/generated trees a repository had deliberately not
# admitted to its gate yet. An absent checker section or absent scope key keeps
# the historical all-staged-files behavior.
#
# The list is newline-delimited and must stay LF-only (issue #52). Native
# Windows Python writes "\r\n" from text-mode stdout, so every path but the
# last reached mypy as `src/a.py\r`; mypy could not open it, and a blocking
# gate refused every commit with two or more staged Python files. The embedded
# script pins its stdout to LF, and qa_python_scoped_files also strips any CR
# that still arrives (an interpreter or sitecustomize that rewrites stdout),
# while keeping the interpreter's exit status: a scope that cannot be read must
# still block. bin/git-guard-run strips wsl.exe output with `tr -d '\r'` too.
qa_python_scoped_files() {
  _qps_out="$(qa_python_scoped_files_raw "$@")"
  _qps_rc=$?
  # Output is passed on even when rc != 0, as before the wrapper existed; on a
  # failure the raw helper has written nothing to stdout (warnings go to
  # stderr), and the callers act on the returned status alone.
  [ -n "$_qps_out" ] && printf '%s\n' "$_qps_out" | tr -d "$QA_CR"
  return "$_qps_rc"
}

qa_python_scoped_files_raw() {
  _qps_checker="$1"
  shift
  if [ -z "$QA_PY" ] || [ ! -f "$REPO_ROOT/pyproject.toml" ]; then
    printf '%s\n' "$@"
    return 0
  fi

  "$QA_PY" - "$_qps_checker" "$REPO_ROOT/pyproject.toml" "$@" <<'PY'
from __future__ import annotations

import fnmatch
import pathlib
import sys

# LF-only output: the shell word-splits this list into checker arguments, and
# Windows text-mode stdout would otherwise end every line with "\r\n" (#52).
# A stdout that is not a TextIOWrapper (replaced stream) keeps its own line
# endings; the shell-side `tr -d` in qa_python_scoped_files is the backstop.
try:
    sys.stdout.reconfigure(newline="\n")
except (AttributeError, ValueError):
    pass

try:
    import tomllib
except ImportError:
    try:
        import tomli as tomllib
    except ImportError:
        print("git-guard WARN: Python checker scope needs Python 3.11+ or tomli; install tomli for this interpreter.", file=sys.stderr)
        raise SystemExit(2)

checker, config_path, *files = sys.argv[1:]
try:
    with open(config_path, "rb") as stream:
        config = tomllib.load(stream)
except (OSError, tomllib.TOMLDecodeError) as exc:
    print(f"git-guard WARN: cannot read Python checker scope from {config_path}: {exc}", file=sys.stderr)
    raise SystemExit(2) from exc

tool = config.get("tool", {}).get(checker)
scope_key = "files" if checker == "mypy" else "include"
if not isinstance(tool, dict):
    print(*files, sep="\n")
    raise SystemExit(0)


def patterns(value: object, comma_separated: bool = False) -> tuple[str, ...]:
    if isinstance(value, str):
        if comma_separated:
            return tuple(part.strip() for part in value.split(",") if part.strip())
        return (value,)
    if isinstance(value, list) and all(isinstance(item, str) for item in value):
        return tuple(value)
    raise TypeError(f"tool.{checker}.{scope_key} must be a string or list of strings")


def matches(path: str, pattern: str) -> bool:
    normalized = pattern.replace("\\", "/").rstrip("/")
    candidate = path.replace("\\", "/")
    if normalized.startswith("./"):
        normalized = normalized[2:]
    if candidate.startswith("./"):
        candidate = candidate[2:]
    return (
        normalized in ("", ".")
        or candidate == normalized
        or candidate.startswith(f"{normalized}/")
        or pathlib.PurePosixPath(candidate).match(normalized)
        or fnmatch.fnmatchcase(candidate, normalized)
    )


try:
    included = patterns(tool[scope_key], checker == "mypy") if scope_key in tool else None
    excluded = patterns(tool.get("exclude", [])) if checker == "basedpyright" else ()
except TypeError as exc:
    print(f"git-guard WARN: invalid Python checker scope in {config_path}: {exc}", file=sys.stderr)
    raise SystemExit(2) from exc

for file in files:
    if (included is None or any(matches(file, pattern) for pattern in included)) and not any(
        matches(file, pattern) for pattern in excluded
    ):
        print(file)
PY
}

# CHECK: Python (ruff check block, ruff format warn, mypy/basedpyright warn)
# ----------------------------------------------------------------------------
qa_check_python() {
  qa_staged_match '\.py$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
  qa_ifs_lines; set -- $files; qa_ifs_restore

  # Prefer each tool from the repo's own virtualenv over an ambient PATH copy —
  # see qa_py_tool. A repo pinned to an older linter must not be blocked by a
  # newer one it never asked for.
  qa_main_checkout_root_init
  QA_RUFF="$(qa_py_tool ruff)"
  QA_MYPY="$(qa_py_tool mypy)"
  QA_BASEDPYRIGHT="$(qa_py_tool basedpyright)"

  # ruff check
  qa_cfg_v python.ruff_check block; rc_mode="$QA_V"
  if [ "$rc_mode" != "off" ] && [ -n "$QA_RUFF" ]; then
    if [ -f "$REPO_ROOT/pyproject.toml" ] && grep -q '\[tool.ruff' "$REPO_ROOT/pyproject.toml" 2>/dev/null; then
      ruff_args=""   # use repo config
    else
      ruff_args="--select E,F --isolated"  # minimal, near-zero-false-positive defaults
    fi
    # shellcheck disable=SC2086  # ruff_args is zero or three intentional arguments
    if ! ( cd "$REPO_ROOT" && "$QA_RUFF" check $ruff_args "$@" >/tmp/qa_ruff.$$ 2>&1 ); then
      [ "$QA_DEBUG" = "1" ] && cat /tmp/qa_ruff.$$ >&2
      if [ "$rc_mode" = "block" ]; then
        qa_block "ruff lint errors (ruff check --fix to auto-fix many)."
        head -20 /tmp/qa_ruff.$$ >&2 2>/dev/null || true
      else
        qa_warn "ruff lint findings (non-blocking)."
      fi
    fi
    rm -f /tmp/qa_ruff.$$
  fi

  # ruff format (WARN if it would change staged files; no auto-restage of partial)
  qa_cfg_v python.ruff_format warn; rf_mode="$QA_V"
  if [ "$rf_mode" != "off" ] && [ -n "$QA_RUFF" ]; then
    rf_isolated=""
    [ -n "${ruff_args:-}" ] && rf_isolated="--isolated"
    # shellcheck disable=SC2086  # rf_isolated is a single optional flag, intentionally unquoted
    if ! ( cd "$REPO_ROOT" && "$QA_RUFF" format --check $rf_isolated "$@" >/dev/null 2>&1 ); then
      if [ "$rf_mode" = "block" ]; then
        qa_block "ruff format differences (run: ruff format)."
      else
        qa_warn "ruff format would change staged files (run: ruff format) (non-blocking)."
      fi
    fi
  fi

  # mypy (warn by default — strict mypy needs full project context+stubs)
  qa_cfg_v python.mypy warn; mp_mode="$QA_V"
  if [ "$mp_mode" != "off" ] && [ -n "$QA_MYPY" ]; then
    mp_files="$(qa_python_scoped_files mypy "$@")"; mp_scope_rc=$?
    # shellcheck disable=SC2086  # newline-delimited staged paths, split on newlines only (qa_ifs_lines)
    if [ "$mp_scope_rc" -ne 0 ]; then
      if [ "$mp_mode" = "block" ]; then
        qa_block "mypy project scope could not be read; configured blocking check cannot run."
      else
        qa_warn "mypy project scope could not be read; refusing a misleading staged-file type check."
      fi
    elif [ -z "$mp_files" ]; then
      qa_dbg "no staged Python files are inside the configured mypy scope"
    elif ! ( cd "$REPO_ROOT" && qa_ifs_lines && "$QA_MYPY" --ignore-missing-imports --no-error-summary $mp_files >/tmp/qa_mypy.$$ 2>&1 ); then
      [ "$QA_DEBUG" = "1" ] && cat /tmp/qa_mypy.$$ >&2
      # A mypy that is not the project's own (PATH fallback) usually fails on the
      # project config itself, e.g. "Error importing plugin 'pydantic.mypy'". That
      # is a missing environment, not a type error: name the env and the fix.
      if ! qa_py_tool_from_env "$QA_MYPY" \
        && grep -Eqi "error importing plugin|no module named|invalid config|error constructing plugin" /tmp/qa_mypy.$$ 2>/dev/null; then
        mp_main="$(qa_main_checkout_root)"
        mp_msg="mypy from PATH ($QA_MYPY) cannot load this project's mypy configuration; the project environment is missing."
        if [ -n "$mp_main" ]; then
          mp_msg="$mp_msg This linked worktree has no .venv and neither has its main checkout ($mp_main). Fix: run \`uv sync\` in $mp_main (its .venv is used for worktrees too), or create .venv in $REPO_ROOT."
        else
          mp_msg="$mp_msg Fix: create the project environment in $REPO_ROOT (\`uv sync\`), or activate it (VIRTUAL_ENV)."
        fi
        if [ "$mp_mode" = "block" ]; then qa_block "$mp_msg"; else qa_warn "$mp_msg (non-blocking)"; fi
      elif [ "$mp_mode" = "block" ]; then
        qa_block "mypy type errors ($QA_MYPY):"
      else
        qa_warn "mypy type findings (non-blocking)."
      fi
      if [ "$mp_mode" = "block" ]; then head -20 /tmp/qa_mypy.$$ >&2 2>/dev/null || true; fi
    fi
    rm -f /tmp/qa_mypy.$$
  fi

  # basedpyright (often absent -> skip silently)
  qa_cfg_v python.basedpyright warn; bp_mode="$QA_V"
  if [ "$bp_mode" != "off" ] && [ -n "$QA_BASEDPYRIGHT" ]; then
    bp_files="$(qa_python_scoped_files basedpyright "$@")"; bp_scope_rc=$?
    # shellcheck disable=SC2086  # newline-delimited staged paths, split on newlines only (qa_ifs_lines)
    if [ "$bp_scope_rc" -ne 0 ]; then
      if [ "$bp_mode" = "block" ]; then
        qa_block "basedpyright project scope could not be read; configured blocking check cannot run."
      else
        qa_warn "basedpyright project scope could not be read; refusing a misleading staged-file type check."
      fi
    elif [ -z "$bp_files" ]; then
      qa_dbg "no staged Python files are inside the configured basedpyright scope"
    elif ! ( cd "$REPO_ROOT" && qa_ifs_lines && "$QA_BASEDPYRIGHT" $bp_files >/dev/null 2>&1 ); then
      if [ "$bp_mode" = "block" ]; then
        qa_block "basedpyright type errors."
      else
        qa_warn "basedpyright findings (non-blocking)."
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------
# CHECK: Shell (shellcheck — fast, high-signal -> block on WARNING+ by default)
# Block threshold is -S warning: info/style findings are stylistic suggestions
# with high false-positive rate for BLOCKING (anti-brick policy: block only on
# near-zero-FP issues). Run `shellcheck` directly for the full style report.
# ----------------------------------------------------------------------------
qa_check_shell() {
  qa_staged_match '\.(sh|bash)$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  qa_cfg_v shell.shellcheck block; mode="$QA_V"
  [ "$mode" = "off" ] && return 0
  have shellcheck || { qa_dbg "shellcheck absent"; return 0; }
  # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
  qa_ifs_lines; set -- $files; qa_ifs_restore
  if ! ( cd "$REPO_ROOT" && shellcheck -S warning "$@" >/tmp/qa_sc.$$ 2>&1 ); then
    [ "$QA_DEBUG" = "1" ] && cat /tmp/qa_sc.$$ >&2
    if [ "$mode" = "block" ]; then
      qa_block "shellcheck errors."
      head -20 /tmp/qa_sc.$$ >&2 2>/dev/null || true
    else
      qa_warn "shellcheck findings (non-blocking)."
    fi
  fi
  rm -f /tmp/qa_sc.$$
}

# ----------------------------------------------------------------------------
# CHECK: C/C++ (clang-format --dry-run --Werror on staged index content -> warn)
# ----------------------------------------------------------------------------
qa_check_cpp() {
  qa_staged_match '\.(c|h|cc|cpp|cxx|hh|hpp|hxx)$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  qa_cfg_v cpp.clang_format warn; mode="$QA_V"
  [ "$mode" = "off" ] && return 0
  have clang-format || { qa_dbg "clang-format absent"; return 0; }
  _cpp_tmp="$(mktemp "${TMPDIR:-/tmp}/qa-cpp.XXXXXX")" || {
    qa_block "clang-format gate: cannot create temp file."
    return 0
  }
  _bad=""
  _read_err=""
  qa_ifs_lines
  for f in $files; do
    case "$f" in
      vendor/*|*/vendor/*|_vendor/*|*/_vendor/*|third_party/*|*/third_party/*|external*/*|*/external*/*) continue ;;
    esac
    _mode="$(git -C "$REPO_ROOT" ls-files --stage -- "$f" 2>/dev/null | awk 'NR==1 { print $1 }')"
    case "$_mode" in
      100644|100755) ;;
      *) continue ;;
    esac
    if ! git -C "$REPO_ROOT" show ":$f" > "$_cpp_tmp" 2>/dev/null; then
      _read_err="${_read_err}${_read_err:+ }$f"
      continue
    fi
    if ! ( cd "$REPO_ROOT" && clang-format --dry-run --Werror --assume-filename="$f" ) < "$_cpp_tmp" >/dev/null 2>&1; then
      _bad="${_bad}${_bad:+ }$f"
    fi
  done
  qa_ifs_restore
  rm -f "$_cpp_tmp"
  if [ -n "$_read_err" ]; then
    qa_block "clang-format gate: failed to read staged content for: $_read_err."
  fi
  if [ -n "$_bad" ]; then
    if [ "$mode" = "block" ]; then
      qa_block "clang-format differences: $_bad."
    else
      qa_warn "clang-format would change files (non-blocking): $_bad."
    fi
  fi
}

# ----------------------------------------------------------------------------
# CHECK: Fleet policy (changed lines in staged diff; zero Python dependency)
#   - policy.python_min_version: reject newly added Python <=3.12 floors/pins
#   - policy.retired_vigil_ref:  reject newly added retired vigil-paradigm/ or
#                                renamed David-Martel/vigil-* GitHub URLs
# ----------------------------------------------------------------------------
qa_check_fleet_policy() {
  qa_cfg_v policy.python_min_version block; _py_mode="$QA_V"
  qa_cfg_v policy.retired_vigil_ref block; _vigil_mode="$QA_V"
  [ "$_py_mode" = "off" ] && [ "$_vigil_mode" = "off" ] && return 0
  if [ ! -f "$QA_SELF_DIR/fleet_policy.sh" ]; then
    qa_block "hooks/common/fleet_policy.sh is missing; reinstall git-guard."
    return 0
  fi
  sh "$QA_SELF_DIR/fleet_policy.sh" \
    --python-min-version "$_py_mode" \
    --retired-vigil-ref "$_vigil_mode" \
    --repo-root "$REPO_ROOT"
  _fp_rc=$?
  if [ "$_fp_rc" -eq 1 ]; then
    QA_FAILED=1
  elif [ "$_fp_rc" -ne 0 ]; then
    qa_block "fleet_policy.sh failed (exit $_fp_rc)."
  fi
}

# ----------------------------------------------------------------------------
# CHECK: C# (dotnet format if available -> warn)
# ----------------------------------------------------------------------------
qa_check_csharp() {
  qa_staged_match '\.cs$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  qa_cfg_v csharp.format warn; mode="$QA_V"
  [ "$mode" = "off" ] && return 0
  have dotnet || { qa_dbg "dotnet absent"; return 0; }
  if ! ( cd "$REPO_ROOT" && dotnet format --verify-no-changes >/dev/null 2>&1 ); then
    if [ "$mode" = "block" ]; then
      qa_block "dotnet format differences."
    else
      qa_warn "dotnet format would change files (non-blocking)."
    fi
  fi
}

# ----------------------------------------------------------------------------
# CHECK: PowerShell — PSScriptAnalyzer (warn), with a narrow security BLOCK set.
#
# This replaces a comment that claimed PowerShell was "covered by the batched
# ast-grep scan" because "the powershell/ rule dir self-gates to *.ps1 via each
# rule's `language` field". It does not, and it never did:
#
#   - ast-grep has NO PowerShell grammar. Rules declaring `language: powershell`
#     fail to parse and are validated OUT of the rule cache entirely.
#   - The surviving rules use a `language: bash # PowerShell` workaround, which
#     gates them to *bash* files. A .ps1 is not a bash file, so they never match.
#
# Measured 2026-08-15: a .ps1 containing BOTH `Invoke-Expression $payload` and
# `iex $payload` produced ZERO findings from no-invoke-expression.yml — a rule
# carrying `severity: error` and the message "critical security vulnerability
# and is blocked". It blocked nothing, and the comment above asserted otherwise,
# so nothing ever reported the gap. Same class as a check that cannot report
# "I did not run".
#
# PSScriptAnalyzer flags all of it on the same fixture (PSAvoidUsingInvokeExpression
# x2, PSAvoidUsingCmdletAliases for the `iex` alias, PSAvoidUsingWriteHost).
# ~1.7s via pwsh (4.8s via Windows PowerShell 5.1 — prefer pwsh), and only when
# PowerShell files are actually staged.
# ----------------------------------------------------------------------------
qa_check_powershell() {
  qa_staged_match '\.(ps1|psm1|psd1)$' capture; files="$QA_MATCH"
  [ -n "$files" ] || return 0
  qa_cfg_v powershell.psscriptanalyzer warn; mode="$QA_V"
  [ "$mode" = "off" ] && return 0

  # Prefer pwsh (fast, cross-platform); fall back to Windows PowerShell.
  _ps=""
  if have pwsh; then _ps="pwsh"
  elif have powershell; then _ps="powershell"
  else qa_dbg "no pwsh/powershell -> PSScriptAnalyzer skipped"; return 0; fi

  # Severability: a clone without the module must degrade to a no-op, not a
  # false green. qa_dbg records WHY, so "skipped" is distinguishable from "clean".
  if ! "$_ps" -NoLogo -NoProfile -NonInteractive \
        -c "if (-not (Get-Module -ListAvailable PSScriptAnalyzer)) { exit 3 }" >/dev/null 2>&1; then
    qa_dbg "PSScriptAnalyzer module absent -> PowerShell check skipped"
    return 0
  fi

  _out="/tmp/qa_pssa.$$"
  _lst="/tmp/qa_pssa_files.$$"
  # Pass the file list through a FILE, not string interpolation into the -c
  # payload: paths here routinely contain spaces, and a shell loop building a
  # PowerShell array literal inside a double-quoted -c argument has to survive
  # two levels of quoting. One mis-escape silently scans nothing and reports
  # clean — the exact failure mode this whole check exists to remove.
  printf '%s\n' "$files" > "$_lst"
  # pwsh is a NATIVE binary and cannot open a POSIX path — exactly the hazard
  # already documented for ast-grep in qa_rule_config. Passing "/tmp/qa_pssa_files.N"
  # makes Get-Content fail, the scan produce nothing, and the check report CLEAN
  # on a file containing Invoke-Expression. Caught by this check's own positive
  # control before it shipped, which is the entire argument for having one.
  _lst_native="$_lst"
  if command -v cygpath >/dev/null 2>&1; then
    _lst_native="$(cygpath -m "$_lst" 2>/dev/null || printf '%s' "$_lst")"
  fi
  # Run the payload from a FILE via -File, never inline via -c. An inline payload
  # crosses the bash->PowerShell quoting boundary, and PowerShell's own sigils
  # ($_, $paths) do not survive it intact: the -c form silently reported ZERO
  # findings on a .ps1 containing Invoke-Expression, while the byte-identical
  # payload run with -File reported PSAvoidUsingInvokeExpression correctly.
  # A scan that returns nothing is indistinguishable from a clean file, so this
  # would have shipped as another gate that cannot report "I did not run".
  # Same lesson as composing commit messages with a file rather than a heredoc.
  _pl="/tmp/qa_pssa_payload.$$.ps1"
  # shellcheck disable=SC2016  # PowerShell sigils are intentionally literal here
  {
    printf '%s\n' '$ErrorActionPreference = "Stop"'
    printf '$list = Get-Content -LiteralPath "%s" | Where-Object { $_ -ne "" }\n' "$_lst_native"
    printf '%s\n' '$paths = $list | Where-Object { Test-Path -LiteralPath $_ }'
    printf '%s\n' 'if (-not $paths) { exit 0 }'
    printf '%s\n' 'Invoke-ScriptAnalyzer -Path $paths -Severity Error,Warning |'
    printf '%s\n' '  ForEach-Object { "{0}|{1}|{2}|{3}" -f $_.RuleName, $_.Severity, $_.ScriptName, $_.Line }'
  } > "$_pl"
  _pl_native="$_pl"
  if command -v cygpath >/dev/null 2>&1; then
    _pl_native="$(cygpath -m "$_pl" 2>/dev/null || printf '%s' "$_pl")"
  fi
  ( cd "$REPO_ROOT" && "$_ps" -NoLogo -NoProfile -NonInteractive -File "$_pl_native" ) > "$_out" 2>/dev/null
  rm -f "$_lst" "$_pl"
  qa_dbg "PSScriptAnalyzer: $(wc -l < "$_out" 2>/dev/null | tr -d ' ') finding(s) across $(printf '%s\n' "$files" | wc -l | tr -d ' ') staged file(s)"

  # The security subset always blocks (unless the check is off) — mirrors the
  # narrow ast-grep BLOCK trio. These are the RCE / plaintext-credential rules;
  # they are near-zero-false-positive, which is the bar for blocking here.
  _sec="$(grep -E '^(PSAvoidUsingInvokeExpression|PSAvoidUsingPlainTextForPassword|PSAvoidUsingConvertToSecureStringWithPlainText|PSAvoidUsingUserNameAndPasswordParams)\|' "$_out" 2>/dev/null)"
  if [ -n "$_sec" ]; then
    qa_block "PowerShell security findings (PSScriptAnalyzer):"
    printf '%s\n' "$_sec" | head -20 >&2
  elif [ -s "$_out" ]; then
    if [ "$mode" = "block" ]; then
      qa_block "PSScriptAnalyzer findings."
      head -20 "$_out" >&2 2>/dev/null || true
    else
      qa_warn "PSScriptAnalyzer findings (non-blocking): $(wc -l < "$_out" | tr -d ' ') in $(printf '%s\n' "$files" | wc -l | tr -d ' ') file(s)."
      [ "$QA_DEBUG" = "1" ] && head -20 "$_out" >&2
    fi
  fi
  rm -f "$_out"
}

# ----------------------------------------------------------------------------
# CHECK: structured-data validation (json block, yaml warn) — cheap, real.
# Uses python only if present; never forces uv install.
# ----------------------------------------------------------------------------
# qa_validate_files KIND NAME... — KIND is json or yaml; NAMEs are staged paths.
# Sets QA_VALIDATE_BAD to the names whose working-tree file does not parse, one
# per line in the given order, and returns 0; returns 3 when PyYAML cannot be
# imported (the check is skipped, as before). Names that are not regular files
# are skipped, as before.
#
# One interpreter parses every file: an interpreter start costs 100-400 ms on
# Windows, and the per-file loop paid it once per staged file. Paths go through
# stdin, not argv, so no command-line limit applies; the script answers with the
# 1-based positions of the files that failed. If the batch itself cannot finish
# (the interpreter dies, or answers with anything but positions), every file is
# checked on its own exactly as before, so a crash can never pass a bad file.
qa_validate_batch_py='import os, sys
kind = sys.argv[1]
try:
    if kind == "yaml":
        import yaml
        load = yaml.safe_load
    else:
        import json
        load = json.loads
except ImportError:
    raise SystemExit(3)
paths = sys.stdin.buffer.read().split(b"\n")
if paths and paths[-1] == b"":
    paths.pop()
bad = []
for position, raw in enumerate(paths, 1):
    try:
        with open(os.fsdecode(raw), "rb") as stream:
            load(stream.read())
    except BaseException:  # the per-file check failed on any non-zero exit
        bad.append(b"%d\n" % position)
sys.stdout.buffer.write(b"".join(bad))'
qa_validate_files() {
  _qvf_kind="$1"; shift
  _qvf_list=""
  for _qvf_name in "$@"; do
    [ -f "$REPO_ROOT/$_qvf_name" ] && _qvf_list="$_qvf_list$_qvf_name
"
  done
  QA_VALIDATE_BAD=""
  [ -n "$_qvf_list" ] || return 0
  # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
  qa_ifs_lines; set -- $_qvf_list; qa_ifs_restore
  _qvf_out="$(for _qvf_name in "$@"; do printf '%s\n' "$REPO_ROOT/$_qvf_name"; done |
    "$QA_PY" -c "$qa_validate_batch_py" "$_qvf_kind" 2>/dev/null)"
  _qvf_rc=$?
  if [ "$_qvf_rc" = 3 ] && [ "$_qvf_kind" = yaml ]; then return 3; fi
  if [ "$_qvf_rc" = 0 ]; then
    _qvf_bad=""
    _qvf_ok=1
    for _qvf_pos in $_qvf_out; do
      _qvf_pos="${_qvf_pos%"$QA_CR"}"
      case "$_qvf_pos" in ''|*[!0-9]*) _qvf_ok=0; break ;; esac
      _qvf_i=0
      _qvf_hit=0
      for _qvf_name in "$@"; do
        _qvf_i=$((_qvf_i + 1))
        if [ "$_qvf_i" = "$_qvf_pos" ]; then _qvf_bad="$_qvf_bad$_qvf_name
"; _qvf_hit=1; break; fi
      done
      [ "$_qvf_hit" = 1 ] || { _qvf_ok=0; break; }
    done
    if [ "$_qvf_ok" = 1 ]; then QA_VALIDATE_BAD="$_qvf_bad"; return 0; fi
  fi
  # Fallback: the original one-interpreter-per-file check.
  qa_dbg "batched $_qvf_kind validation did not finish (rc=$_qvf_rc); checking file by file"
  if [ "$_qvf_kind" = yaml ]; then
    "$QA_PY" -c "import yaml" >/dev/null 2>&1 || return 3
  fi
  for _qvf_name in "$@"; do
    if [ "$_qvf_kind" = yaml ]; then
      "$QA_PY" -c "import yaml,sys; yaml.safe_load(open(sys.argv[1],'rb').read())" "$REPO_ROOT/$_qvf_name" >/dev/null 2>&1
    else
      "$QA_PY" -c "import json,sys; json.loads(open(sys.argv[1],'rb').read())" "$REPO_ROOT/$_qvf_name" >/dev/null 2>&1
    fi || QA_VALIDATE_BAD="$QA_VALIDATE_BAD$_qvf_name
"
  done
  return 0
}
qa_check_validate() {
  [ -n "$QA_PY" ] || { qa_dbg "no python interpreter -> structured-data validation skipped"; return 0; }
  qa_cfg_v validate.json block; jmode="$QA_V"
  if [ "$jmode" != "off" ]; then
    qa_staged_match '\.json$' capture; jf="$QA_MATCH"
    if [ -n "$jf" ]; then
      # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
      qa_ifs_lines; set -- $jf; qa_ifs_restore
      qa_validate_files json "$@"
      qa_ifs_lines
      for f in $QA_VALIDATE_BAD; do
        if [ "$jmode" = "block" ]; then
          qa_block "invalid JSON: $f."
        else
          qa_warn "invalid JSON: $f (non-blocking)."
        fi
      done
      qa_ifs_restore
    fi
  fi
  qa_cfg_v validate.yaml warn; ymode="$QA_V"
  if [ "$ymode" != "off" ]; then
    qa_staged_match '\.(yml|yaml)$' capture; yf="$QA_MATCH"
    if [ -n "$yf" ]; then
      # shellcheck disable=SC2086  # split on newlines only (qa_ifs_lines), names stay whole
      qa_ifs_lines; set -- $yf; qa_ifs_restore
      if qa_validate_files yaml "$@"; then
        qa_ifs_lines
        for f in $QA_VALIDATE_BAD; do
          if [ "$ymode" = "block" ]; then
            qa_block "invalid YAML: $f."
          else
            qa_warn "invalid YAML: $f (non-blocking)."
          fi
        done
        qa_ifs_restore
      fi
    fi
  fi
}

# ----------------------------------------------------------------------------
# CHECK: large file guard (warn)
# ----------------------------------------------------------------------------
qa_check_largefile() {
  qa_cfg_v largefile warn; mode="$QA_V"
  [ "$mode" = "off" ] && return 0
  qa_cfg_v largefile_kb 5120; kb="$QA_V"
  case "$kb" in ''|*[!0-9]*) kb=5120 ;; esac
  max=$((kb * 1024))
  # One find over every staged file prints only those over the limit (-H reads
  # through a symlink as `[ -f ]` and `wc -c <` did); `wc -c` then runs only for
  # those, to print the size. The per-file loop below cost two forks per staged
  # file. If find cannot finish, the loop runs as before.
  [ -n "$QA_STAGED" ] || return 0
  _qlf_list=""
  qa_ifs_lines
  for f in $QA_STAGED; do
    [ -f "$REPO_ROOT/$f" ] && _qlf_list="$_qlf_list$REPO_ROOT/$f
"
  done
  qa_ifs_restore
  [ -n "$_qlf_list" ] || return 0
  # xargs keeps the command line under the host's limit; the paths carry no
  # newline (QA_STAGED), so a NUL-separated list is exact.
  # shellcheck disable=SC2016  # $1/$2/$@ belong to the inner sh, not this one
  if _qlf_big="$(printf '%s' "$_qlf_list" | tr '\n' '\000' |
      xargs -0 sh -c 'qlf_find=$1; qlf_size=$2; shift 2; exec "$qlf_find" -H "$@" -prune -size "$qlf_size" -print' \
        qa-largefile "$QA_FIND" "+${max}c" 2>/dev/null)"; then
    qa_ifs_lines
    for _qlf_path in $_qlf_big; do
      f="${_qlf_path#"$REPO_ROOT/"}"
      sz=$(wc -c < "$_qlf_path" 2>/dev/null || echo 0)
      printf 'qa-gate WARN: large staged file %s (%s bytes > %s KB) — consider Git LFS. (non-blocking)\n' "$f" "$sz" "$kb" >&2
    done
    qa_ifs_restore
    return 0
  fi
  qa_dbg "batched large-file check did not finish; checking file by file"
  # `|| [ -n "$f" ]`: qa_staged_all prints no trailing newline, so a bare
  # `read` dropped the LAST staged file, and a single-file commit was never
  # size-checked at all (found by tests/25-preserve-exemption.t.sh).
  qa_staged_all | while IFS= read -r f || [ -n "$f" ]; do
    [ -n "$f" ] && [ -f "$REPO_ROOT/$f" ] || continue
    sz=$(wc -c < "$REPO_ROOT/$f" 2>/dev/null || echo 0)
    if [ "$sz" -gt "$max" ]; then
      # Note: warn-mode cannot set QA_FAILED from a subshell pipe; block-mode
      # for large files is intentionally NOT offered (LFS repos vary widely).
      printf 'qa-gate WARN: large staged file %s (%s bytes > %s KB) — consider Git LFS. (non-blocking)\n' "$f" "$sz" "$kb" >&2
    fi
  done
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
qa_main() {
  # A malformed config line already printed file:line above. Refuse
  # unconditionally here rather than falling into the qa.enabled / no-staged-
  # files short-circuits below — both read values that come FROM the config
  # that just failed to parse, so trusting them would let a broken conf file
  # (e.g. qa.enabled parsed as unset -> defaults to "on", fine; but a repo that
  # sets qa.enabled=off on a later, valid line would silently exit 0 despite
  # an earlier malformed line) skip the very block it caused.
  [ "$QA_CFG_MALFORMED" = "0" ] || exit 1
  qa_cfg_v qa.enabled on; qa_enabled="$QA_V"
  [ "$qa_enabled" = "on" ] || { qa_dbg "qa.enabled=off -> skip"; exit 0; }
  # Fast no-op when nothing is staged. A staged name with a newline is not in QA_STAGED,
  # so it counts here, or a commit of only such names skipped qa_check_staged_names.
  [ -n "$QA_STAGED" ] || [ -n "$QA_STAGED_NL" ] || { qa_dbg "no staged files"; exit 0; }

  # Restricted run for sibling hooks: only the named STRUCTURAL checks
  # (hooks/common/preserve.sh, the preserve/* exemption). An unknown name
  # refuses rather than silently running nothing.
  if [ -n "$QA_SELECTED_CHECKS" ]; then
    for qa_only in $QA_SELECTED_CHECKS; do
      case "$qa_only" in
        largefile) qa_check_largefile ;;
        *) qa_block "unknown restricted check '$qa_only'." ;;
      esac
    done
    [ "$QA_FAILED" = "0" ] && exit 0 || exit 1
  fi

  if [ "$QA_DEBUG" = "1" ]; then
    printf 'qa-gate[debug] repo=%s types="%s" repo_conf=%s\n' "$REPO_ROOT" "$(qa_detect_types)" "${QA_REPO_CONF:-<none>}" >&2
    start_total=$(date +%s 2>/dev/null || echo 0)
  fi

  # nul-cleanup first (filesystem hygiene, language-agnostic).
  qa_check_nul

  # A staged name with a newline cannot reach the gates whole; refuse or report it.
  qa_check_staged_names

  # Language-gated checks — each is a TRUE no-op if no matching staged files.
  qa_check_shell
  qa_check_python
  qa_check_rust
  qa_check_cpp
  qa_check_csharp
  qa_check_powershell

  # Fleet policy on changed lines of the staged diff (Python >=3.14 floor +
  # retired vigil-paradigm / renamed David-Martel/vigil-* URLs).
  qa_check_fleet_policy

  # ast-grep: ONE batched scan over core/security/rust/csharp/powershell rules.
  # Rules self-gate by language via their `language:`/`files:` fields. Trio
  # blocks, panic-set warns, rest warn (or block if astgrep=block).
  qa_astgrep_run

  # Owner quality mandate on changed lines of staged *.py / *.rs.
  qa_check_mandate

  # Structured-data + size.
  qa_check_validate
  qa_check_largefile

  if [ "$QA_DEBUG" = "1" ]; then
    end_total=$(date +%s 2>/dev/null || echo 0)
    printf 'qa-gate[debug] total %ss, result=%s\n' "$((end_total - start_total))" "$([ "$QA_FAILED" = 0 ] && echo PASS || echo BLOCK)" >&2
  fi

  [ "$QA_FAILED" = "0" ] && exit 0 || exit 1
}

qa_main
