#!/bin/sh
#
# git-guard generic secret-scan guard (account-wide MVC).
#
# Scans the *added lines* of the staged diff and BLOCKS the commit on a hit.
# Two tiers, deliberately different in how much context they need:
#
#   TIER 1 -- HIGH-CONFIDENCE PROVIDER FORMATS.
#     AWS, GitHub, GitLab, Slack, Stripe, OpenAI, Anthropic, Google, npm,
#     Discord, SendGrid, Twilio, PyPI, Azure, JWT, PEM private keys. These are
#     structurally unmistakable, so they are flagged wherever they appear and no
#     context is consulted.
#
#   TIER 2 -- CONTEXTUAL `key = value` LITERALS.
#     password / api_key / secret_key / client_secret / token / private_key.
#     This tier is where every false positive came from, because the KEY half
#     matches perfectly ordinary code. Before 2026-08-12 the rule took
#     everything after the first ':' or '=' and called it a secret if it was 6+
#     chars, which blocked any module that legitimately *handles* credentials:
#
#         self.password = fallback.password;      -> "fallback.password;"
#         api_key: String,                        -> "String,"
#         let k = config.api_key.clone();         -> "config.api_key.clone();"
#         POSTGRES_PASSWORD: postgres             -> "postgres"
#
#     None are secrets; all four blocked commits. The fix is to judge the VALUE
#     half in context, on one principle:
#
#         A hardcoded credential is a LITERAL. A false positive is an
#         EXPRESSION. Literals and expressions are cheap to tell apart.
#
#     Concretely:
#       * In SOURCE files a credential must be a QUOTED STRING LITERAL. An
#         unquoted right-hand side in Rust/Python/Go/... is an identifier, a
#         type, a field access or a call -- never a hardcoded secret.
#       * In CONFIG/data/shell files (.env/.ini/.yml/.toml/.json/Dockerfile/
#         .sh/.ps1) an unquoted bare token IS how a credential is normally
#         written, so those are still scanned -- but code-shaped values are
#         rejected there too.
#       * Rejected everywhere: code shapes (calls, field access, generics,
#         operators, trailing ';'/','), interpolated templates (${X}, $VAR,
#         {{x}}, %X%, $(cmd)), placeholders (YOUR*/TEST*/DUMMY*/FAKE*/MOCK*/
#         SAMPLE*/CHANGEME*/EXAMPLE*/...), and low-entropy all-lowercase words
#         under 12 chars (postgres, admin, guest, root -- the CI-service-
#         container defaults).
#
# Both tiers honour the detect-secrets-compatible line pragma:
#     ... # pragma: allowlist secret
#
#   PRIVATE VALUES -- A PER-HOST DENYLIST (owner directive 2026-12-10).
#     Real home/fleet network values (host IPs, MACs, SSH host-key
#     fingerprints) have no structural shape a regex could recognise: they look
#     exactly like the documentation values a test is supposed to use. On
#     2026-12-10 an agent committed a real gateway IP and MAC to a public repo
#     as a test positive control, and neither tier could see it. So each host
#     keeps a private list of the exact values, and an added line containing
#     one blocks. The list is never in a repository:
#         $GIT_GUARD_PRIVATE_VALUES_FILE, else
#         git config gitGuard.privateValuesFile, else
#         ${XDG_CONFIG_HOME:-$HOME/.config}/git-guard/private-values
#     A missing file skips this check silently; one that exists but cannot be
#     read blocks. Format: `label<TAB>value` per line (CRLF tolerated, `#`
#     comments and blank lines ignored; a line without a TAB is a bare value
#     labelled `private-values line N`). Matching is fixed-string,
#     case-insensitive and whole-token: where a value starts or ends with a
#     word character ([A-Za-z0-9_]) the diff text must not continue with
#     another one, so 192.0.2.1 does not match inside 192.0.2.10. A listed MAC
#     matches as aa:bb:.., aa-bb-.., aabb.ccdd.eeff and bare hex, the bare
#     form also inside a longer token (enx<mac>); address-shaped brace groups
#     (a.b.15{2,3}.0/24, {1..5}) are expanded first. Generic well-known
#     entries (::, ::1, 0.0.0.0, 127.0.0.1, broadcast, fe80::, fc00::,
#     fd00::, with or without /len) are skipped with a warning. Lines that
#     match nothing are checked for private-network SHAPES (RFC 1918, CGNAT,
#     ULA, MACs, enx<mac>), which WARN, or BLOCK with gitGuard.privateShapes
#     set to block. The pragma does NOT exempt a
#     private value, and a hit reports file:line and the LABEL only -- never
#     the value, because agent transcripts capture hook output. Values reach
#     the matcher only by awk reading the file itself: never argv, the
#     environment or a temp file.
#
# Scans ADDED lines only (git diff --cached -U0, '^+'), so pre-existing benign
# matches across the ~48 account repos never start blocking.
#
# Exit 0 = clean (or nothing staged). Exit 1 = secret/private value, blocked.
# Invoke as a SUBPROCESS (./secret_scan.sh || exit 1) -- do not `.`-source it.
#
# Bypass (conscious, documented): `LEFTHOOK=0 git commit ...` / `GIT_GUARD=0`
# short-circuits in the calling hook before this runs. There is no
# secret-scan-specific opt-out; that is intentional. Prefer the line pragma.

set -u

# Scan authority comes only from explicit arguments. Ambient historical scan
# selectors must never replace the ordinary pre-commit's staged diff.
gg_scan_history=0
gg_scan_targets=""
if [ "$#" -gt 0 ]; then
  if [ "$1" != "--commits" ] || [ "$#" -lt 2 ]; then
    printf 'usage: secret_scan.sh [--commits <full-commit-sha> ...]\n' >&2
    exit 1
  fi
  shift
  gg_object_format="$(git rev-parse --show-object-format 2>/dev/null)" || exit 1
  case "$gg_object_format" in sha1) gg_oid_length=40 ;; sha256) gg_oid_length=64 ;; *) exit 1 ;; esac
  gg_target_bad=0
  for gg_target in "$@"; do
    case "$gg_target" in ''|*[!0-9a-f]*) gg_target_bad=1 ;; esac
    [ "${#gg_target}" -eq "$gg_oid_length" ] || gg_target_bad=1
  done
  # One cat-file for every target: pre-push can pass 500, and a process per
  # target cost minutes on Git Bash. Every line must be "commit"; a missing
  # object prints "<sha> missing".
  if [ "$gg_target_bad" = 0 ]; then
    gg_target_types="$(printf '%s\n' "$@" | git cat-file --batch-check='%(objecttype)' 2>/dev/null)" || gg_target_bad=1
    [ "$(printf '%s\n' "$gg_target_types" | grep -cx commit)" -eq "$#" ] || gg_target_bad=1
  fi
  if [ "$gg_target_bad" != 0 ]; then
    printf 'git-guard BLOCKED: historical secret scan requires existing full commit SHAs.\n' >&2
    exit 1
  fi
  gg_scan_history=1
  gg_scan_targets="$*"
fi

_GG_TIER1RE='(AKIA[0-9A-Z]{16})|(ghp_[A-Za-z0-9_]{30,})|(github_pat_[A-Za-z0-9_]{30,})|(gh[osur]_[A-Za-z0-9_]{30,})|(glpat-[A-Za-z0-9_-]{20,})|(xox[baprse]-[A-Za-z0-9-]{10,})|(AIza[0-9A-Za-z_-]{35})|(\b[sr]k_live_[0-9a-zA-Z]{16,})|(sk-ant-[A-Za-z0-9_-]{20,})|(sk-proj-[A-Za-z0-9_-]{20,})|(sk-[A-Za-z0-9]{32,})|(npm_[A-Za-z0-9]{36})|(pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{20,})|(SG\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,})|(\bSK[0-9a-fA-F]{32}\b)|(\b[MNO][A-Za-z0-9_-]{23,}\.[A-Za-z0-9_-]{6}\.[A-Za-z0-9_-]{27,})|(AccountKey=[A-Za-z0-9+/=]{60,})|(eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.)|([-]----BEGIN ([A-Z]+ )?PRIVATE KEY-----)'

# --- context helpers ---------------------------------------------------------

# Credential-key regex, spelled with character classes rather than `grep -i`,
# because the same expression is reused by `sed` (which has no portable
# case-insensitive flag) to locate the key's own ':'/'=' delimiter.
_GG_KEYRE='([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Aa][Ss][Ss][Ww][Dd]|[Pp][Ww][Dd]|[Aa][Pp][Ii][_-]?[Kk][Ee][Yy]|[Ss][Ee][Cc][Rr][Ee][Tt][_-]?[Kk][Ee][Yy]|[Cc][Ll][Ii][Ee][Nn][Tt][_-]?[Ss][Ee][Cc][Rr][Ee][Tt]|[Aa][Uu][Tt][Hh][_-]?[Tt][Oo][Kk][Ee][Nn]|[Aa][Cc][Cc][Ee][Ss][Ss][_-]?[Tt][Oo][Kk][Ee][Nn]|[Rr][Ee][Ff][Rr][Ee][Ss][Hh][_-]?[Tt][Oo][Kk][Ee][Nn]|[Bb][Oo][Tt][_-]?[Tt][Oo][Kk][Ee][Nn]|[Pp][Rr][Ii][Vv][Aa][Tt][Ee][_-]?[Kk][Ee][Yy])'

# True for compiled/interpreted SOURCE files, where an unquoted RHS is code.
# NOTE: shell/PowerShell/batch are deliberately NOT here -- an unquoted
# `PASSWORD=<value>` in a .sh IS a real credential assignment, and this scanner
# blocks it. (This very comment tripped the rule during development, which is
# the intended behaviour; documenting an example value is what the pragma is
# for.)  # pragma: allowlist secret
_gg_is_source_ext() {
  case "$1" in
    *.rs|*.py|*.pyi|*.js|*.mjs|*.cjs|*.ts|*.tsx|*.jsx|*.go|*.java|*.kt|*.kts \
    |*.scala|*.c|*.h|*.cc|*.cpp|*.hpp|*.cxx|*.cs|*.rb|*.php|*.swift|*.dart \
    |*.zig|*.lua|*.pl|*.pm|*.jl|*.ex|*.exs|*.erl|*.hs|*.ml|*.vb|*.mm)
      return 0 ;;
    *) return 1 ;;
  esac
}

# True when the value is shaped like code rather than a literal token.
_gg_looks_like_code() {
  v="$1"
  case "$v" in
    # calls, blocks, indexing, generics, paths, closures, pipes.
    # `=>` and `->` need no arms of their own: `*'>'*` already covers them.
    *'('*|*')'*|*'{'*|*'}'*|*'['*|*']'*|*'<'*|*'>'*|*'::'*|*'|'*)
      return 0 ;;
    # trailing statement/list punctuation
    *';'|*','|*'.') return 0 ;;
    # more than one word: prose, a comment, or a code fragment -- not a token
    *' '*|*"$(printf '\t')"*) return 0 ;;
  esac
  # ident.ident[.ident...] -- field access / attribute chain
  if printf '%s' "$v" | grep -Eq '^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$'; then
    return 0
  elif [ "$?" -gt 1 ]; then
    return 2
  fi
  # bare type names that show up as struct-field declarations
  case "$v" in
    String|str|Str|int|Int|bool|Bool|bytes|Bytes|Option|Vec|Self|None|null|nil|undefined|true|false|True|False)
      return 0 ;;
  esac
  return 1
}

# True when the value is a placeholder / template / low-entropy default.
_gg_is_placeholder() {
  v="$1"
  # shellcheck disable=SC2016  # the '${' / '$(' arms are literal template sigils, not expansions
  case "$v" in
    ""|x|xx|xxx|xxxx|xxxxx|X|XX|XXX|XXXX|XXXXX) return 0 ;;
    *'<'*'>'*) return 0 ;;                       # <your-token-here>
    '${'*|'{{'*|'%'*|'$('*|'#{'*) return 0 ;;    # ${ENV} {{var}} %VAR% $(cmd) #{rb}
    YOUR*|your*|MY_*|my_*) return 0 ;;
    CHANGEME*|changeme*|CHANGE_ME*|change_me*|CHANGEIT*|changeit*) return 0 ;;
    TODO*|todo*|FIXME*|fixme*) return 0 ;;
    PLACEHOLDER*|placeholder*|EXAMPLE*|example*|SAMPLE*|sample*) return 0 ;;
    TEST*|test*|DUMMY*|dummy*|FAKE*|fake*|MOCK*|mock*|STUB*|stub*) return 0 ;;
    FOO*|foo*|BAR*|bar*|BAZ*|baz*) return 0 ;;
    REDACTED*|redacted*|OMITTED*|omitted*|MASKED*|masked*) return 0 ;;
    NONE|none|NULL|null|NIL|nil|EMPTY|empty|UNSET|unset) return 0 ;;
    '****'*|'...'*|'---'*) return 0 ;;
  esac
  # Shell / PowerShell / Make interpolation anywhere in the value: "$safeTag-$sha".
  # `$` followed by an identifier or opening brace/paren. A leading `$2b$` bcrypt
  # hash is NOT matched (digit after `$`), so hashes still reach the checks.
  if printf '%s' "$v" | grep -Eq '\$[A-Za-z_{(]'; then return 0; elif [ "$?" -gt 1 ]; then return 2; fi
  # Low-entropy: a single-case alphabetic word shorter than 12 chars. Covers the
  # CI-service defaults (postgres, mysql, root, admin, guest, secret) without a
  # hand-maintained denylist. A real credential of this shape is already weak.
  if printf '%s' "$v" | grep -Eq '^[a-z]{1,11}$'; then return 0; elif [ "$?" -gt 1 ]; then return 2; fi
  if printf '%s' "$v" | grep -Eq '^[A-Z]{1,11}$'; then return 0; elif [ "$?" -gt 1 ]; then return 2; fi
  return 1
}

# --- pattern engine ----------------------------------------------------------

scan_match() {
  # $1 = candidate line content (without the leading '+')
  # $2 = path of the file the line belongs to (context for tier 2)
  line="$1"
  sfile="${2:-}"

  # Allowlist pragma (detect-secrets compatible): a line tagged with
  # `pragma: allowlist secret` is intentionally exempt -- for documenting
  # patterns, test fixtures, or known-safe example values.
  case "$line" in *'pragma: allowlist secret'*) return 1 ;; esac

  # One exact-union probe avoids 19 process starts on contextual-only lines.
  # Preserve the existing ordered provider labels on a positive union match.
  tier1_status=0
  printf '%s' "$line" | grep -Eq "$_GG_TIER1RE" || tier1_status=$?
  case "$tier1_status" in
    0)
    # ---- TIER 1: high-confidence provider formats (context-free) -------------
    # AWS access key id
    if printf '%s' "$line" | grep -Eq 'AKIA[0-9A-Z]{16}'; then
      echo "AWS access key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # GitHub classic personal access token
    if printf '%s' "$line" | grep -Eq 'ghp_[A-Za-z0-9_]{30,}'; then
      echo "GitHub PAT"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # GitHub fine-grained PAT / other github_pat_ tokens
    if printf '%s' "$line" | grep -Eq 'github_pat_[A-Za-z0-9_]{30,}'; then
      echo "GitHub fine-grained PAT"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Other GitHub token classes: oauth / user-to-server / server-to-server / refresh
    if printf '%s' "$line" | grep -Eq 'gh[osur]_[A-Za-z0-9_]{30,}'; then
      echo "GitHub token"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # GitLab personal access token
    if printf '%s' "$line" | grep -Eq 'glpat-[A-Za-z0-9_-]{20,}'; then
      echo "GitLab PAT"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Slack tokens (bot/user/app/refresh/legacy)
    if printf '%s' "$line" | grep -Eq 'xox[baprse]-[A-Za-z0-9-]{10,}'; then
      echo "Slack token"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Google API key
    if printf '%s' "$line" | grep -Eq 'AIza[0-9A-Za-z_-]{35}'; then
      echo "Google API key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Stripe live secret / restricted key
    if printf '%s' "$line" | grep -Eq '\b[sr]k_live_[0-9a-zA-Z]{16,}'; then
      echo "Stripe live key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Anthropic API key
    if printf '%s' "$line" | grep -Eq 'sk-ant-[A-Za-z0-9_-]{20,}'; then
      echo "Anthropic API key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # OpenAI API key (classic and project-scoped)
    if printf '%s' "$line" | grep -Eq 'sk-proj-[A-Za-z0-9_-]{20,}'; then
      echo "OpenAI project key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    if printf '%s' "$line" | grep -Eq 'sk-[A-Za-z0-9]{32,}'; then
      echo "OpenAI API key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # npm access token
    if printf '%s' "$line" | grep -Eq 'npm_[A-Za-z0-9]{36}'; then
      echo "npm token"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # PyPI upload token
    if printf '%s' "$line" | grep -Eq 'pypi-AgEIcHlwaS5vcmc[A-Za-z0-9_-]{20,}'; then
      echo "PyPI token"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # SendGrid API key
    if printf '%s' "$line" | grep -Eq 'SG\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}'; then
      echo "SendGrid API key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Twilio API key SID
    if printf '%s' "$line" | grep -Eq '\bSK[0-9a-fA-F]{32}\b'; then
      echo "Twilio key SID"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Discord bot token (3 dot-separated segments, id.timestamp.hmac)
    if printf '%s' "$line" | grep -Eq '\b[MNO][A-Za-z0-9_-]{23,}\.[A-Za-z0-9_-]{6}\.[A-Za-z0-9_-]{27,}'; then
      echo "Discord bot token"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # Azure storage account key in a connection string
    if printf '%s' "$line" | grep -Eq 'AccountKey=[A-Za-z0-9+/=]{60,}'; then
      echo "Azure storage key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # JSON Web Token (header.payload., both base64url of a JSON object)
    if printf '%s' "$line" | grep -Eq 'eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.'; then
      echo "JWT"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
    # PEM private key header. The leading '-' must not be parsed as an option, and
    # `-e` is NOT a portable way to achieve that: uutils grep (increasingly common
    # on PATH via ~/bin coreutils shims) rejects `-e` outright, so this test errored
    # on every line and the detector FAILED OPEN — demonstrated 2026-08-15 by
    # committing an OPENSSH PRIVATE KEY successfully with uutils grep ahead of GNU
    # grep, while the AWS detector on the next lines still blocked correctly.
    # Bracketing the first dash makes the pattern not start with '-' at all, which
    # needs no flag and is verified matching under BOTH greps.
    if printf '%s' "$line" | grep -Eq '[-]----BEGIN ([A-Z]+ )?PRIVATE KEY-----'; then
      echo "private key"; return 0
    elif [ "$?" -gt 1 ]; then
      return 2
    fi
      ;;
    1) : ;;
    *) return 2 ;;
  esac

  # An empty quoted Python key marker has no credential value. Normalize only
  # that marker before the unchanged contextual assignment scan; real quoted
  # assignments and the original Tier1 input remain intact.
  case "$sfile" in
    *.py)
      line="$(printf '%s' "$line" | sed -E "s/([\"'])[A-Za-z0-9_-]*${_GG_KEYRE}[[:space:]]*[:=][[:space:]]*\\1/\\1\\1/g")" || return 2
      ;;
  esac

  # ---- TIER 2: contextual key = value literals ------------------------------
  # Require an assignment to a credential-ish key. Comparisons are not
  # assignments: `if password == expected` assigns nothing.
  key_status=0
  printf '%s' "$line" | grep -Eq "${_GG_KEYRE}[[:space:]]*[:=]" || key_status=$?
  case "$key_status" in 0) : ;; 1) return 1 ;; *) return 2 ;; esac
  case "$line" in *'=='*|*'!='*|*'<='*|*'>='*) return 1 ;; esac

  # Right-hand side: everything after the CREDENTIAL KEY's own ':' or '=' — NOT
  # after the first delimiter on the line. Consider this Rust:
  #     let c = Config { password: "s3cr3t" };   # pragma: allowlist secret
  # its first '=' is in `let c =`, so splitting there yields `Config { ... }`,
  # which is unquoted and code-shaped -- the real literal was never examined and
  # the line was silently allowed (a false NEGATIVE). Splitting at the key's own
  # delimiter fixes it. The leading `.*` is greedy, so on a line carrying several
  # credential keys the LAST one wins.
  rhs="$(printf '%s' "$line" | sed -E "s/^.*${_GG_KEYRE}[[:space:]]*[:=][[:space:]]*//")"
  # Drop a trailing line comment so `KEY=abc  # set me` judges only `abc`.
  rhs="$(printf '%s' "$rhs" | sed -E 's/[[:space:]]+(#|\/\/).*$//')"
  rhs="$(printf '%s' "$rhs" | sed -E 's/[[:space:]]+$//')"

  # Is the value a quoted string literal? If so, take the literal's contents.
  quoted=0
  case "$rhs" in
    '"'*) val="$(printf '%s' "$rhs" | sed -e 's/^"//' -e 's/".*$//')"; quoted=1 ;;
    "'"*) val="$(printf '%s' "$rhs" | sed -e "s/^'//" -e "s/'.*\$//")"; quoted=1 ;;
    '`'*) val="$(printf '%s' "$rhs" | sed -e 's/^`//' -e 's/`.*$//')"; quoted=1 ;;
    *)    val="$rhs" ;;
  esac

  if [ "$quoted" -eq 0 ]; then
    # In real source code an unquoted RHS is an identifier / type / call /
    # field access -- structurally incapable of being a hardcoded literal.
    _gg_is_source_ext "$sfile" && return 1
    # In config/shell, still reject anything code-shaped.
    if _gg_looks_like_code "$val"; then code_status=0; else code_status=$?; fi
    case "$code_status" in 0) return 1 ;; 1) : ;; *) return 2 ;; esac
  fi

  if _gg_is_placeholder "$val"; then placeholder_status=0; else placeholder_status=$?; fi
  case "$placeholder_status" in 0) return 1 ;; 1) : ;; *) return 2 ;; esac

  # Plausible value: require at least 6 chars to avoid empty/short noise.
  if [ "${#val}" -ge 6 ]; then
    echo "credential literal"; return 0
  fi
  return 1
}

# --- staged-diff walk --------------------------------------------------------

# Collect added lines from the staged diff, tagged with their file path so we
# can report file:line. -U0 keeps context to zero; --diff-filter=ACMR ignores
# deletions. Renamed files (R) are included so a line added while renaming is scanned;
# a pure rename adds no lines, so it costs nothing. We parse the unified diff ourselves to
# track the current file and the new-file line number of each '+' line.
#
# Explicit `--commits <full-sha> ...` scans those COMMITS instead (each
# against its first parent, a root commit against the empty tree). pre-push
# passes it for preserve/* pushes (hooks/common/preserve.sh): refs/preserve/*
# commits are written by update-ref, so no pre-commit scan ever saw them.
# hooks/pre-push passes every commit a push publishes (up to 500).
#
# One `git log` produces every diff: a `git diff` per commit took 145 s for 500
# commits on Git Bash, against 1 s for this, with byte-identical diff lines.
# `-m --first-parent` diffs a merge against its first parent and `--root` a
# root commit against the empty tree, as the per-commit form did. Each diff is
# preceded by a `git-guard-commit <sha>` line naming the commit, so a hit can
# say which commit to rewrite; diff content lines always start with '+', '-',
# ' ' or '\', so no file content can forge it.
gg_scan_commits() {
  # shellcheck disable=SC2086  # validated full commit SHAs, one per word
  git log --no-walk=unsorted --root -m --first-parent -p -U0 --diff-filter=ACMR \
    --no-color --no-ext-diff --no-show-signature --format='git-guard-commit %H' \
    $gg_scan_targets --
}
if [ "$gg_scan_history" = 1 ]; then
  added="$(gg_scan_commits)" || {
    printf '%s\n' "git-guard BLOCKED: secret scan could not read the commits being pushed ($gg_scan_targets). Nothing was pushed." >&2
    exit 1
  }
else
  added="$(git diff --cached -U0 --diff-filter=ACMR --no-color 2>/dev/null)"
fi
[ -z "$added" ] && exit 0

# The loop below reads the diff from a temporary file, never a here-document.
# Git Bash's sh (bash 5.3, Cygwin) writes a here-document body into a 64 KiB pipe
# before the loop reads any of it, and only switches to a file for bodies of
# about 65,670 bytes and more, so a diff of 65,537 to about 65,670 bytes blocked
# the hook forever (2026-11-27; tests/44-heredoc-pipe-window.t.sh). The loop
# stays in this shell because it sets the hit_* variables read after it.
if [ "$gg_scan_history" = 1 ]; then
  gg_scan_kept="Nothing was pushed."
else
  gg_scan_kept="Staged work is preserved."
fi
gg_scan_input=""
gg_pv_added=""
gg_ps_allow=""
trap '[ -z "$gg_scan_input" ] || rm -f "$gg_scan_input"; [ -z "$gg_pv_added" ] || rm -f "$gg_pv_added"; [ -z "$gg_ps_allow" ] || rm -f "$gg_ps_allow"' EXIT
# A signal must end the scan, not resume it after the cleanup.
trap 'exit 130' INT
trap 'exit 143' TERM
gg_scan_input="$(mktemp "${TMPDIR:-/tmp}/git-guard-secret-scan.XXXXXX")" || {
  gg_scan_input=""
  printf '%s\n' "git-guard BLOCKED: secret scan could not create a temporary file in ${TMPDIR:-/tmp} for the diff, so nothing was scanned. $gg_scan_kept" >&2
  exit 1
}
printf '%s\n' "$added" > "$gg_scan_input" || {
  printf '%s\n' "git-guard BLOCKED: secret scan could not write the diff to its temporary file $gg_scan_input, so nothing was scanned. $gg_scan_kept" >&2
  exit 1
}
# Set on the first line read: the diff is not empty, so a loop that read
# nothing could not open the file and must not report a clean scan.
gg_scan_read=0

# --- private values: resolve the per-host denylist ---------------------------
# Only when the list exists does the walk below record each added line (one
# builtin printf to fd 3) for gg_pv_match after it. Without the list this costs
# one `git config` and starts no matcher process, so the provider/contextual
# checks run exactly as before.
gg_pv_file="${GIT_GUARD_PRIVATE_VALUES_FILE:-}"
[ -n "$gg_pv_file" ] || gg_pv_file="$(git config --path --get gitGuard.privateValuesFile 2>/dev/null || true)"
if [ -z "$gg_pv_file" ]; then
  if [ -n "${XDG_CONFIG_HOME:-}" ]; then gg_pv_file="$XDG_CONFIG_HOME/git-guard/private-values"
  elif [ -n "${HOME:-}" ]; then gg_pv_file="$HOME/.config/git-guard/private-values"
  fi
fi
# A symlink counts as present even when its target is missing (-e follows the
# link): a dangling link must block as unreadable, not skip the check.
gg_pv_list=""   # the list when it exists; the matcher reads none when empty
if [ -n "$gg_pv_file" ] && { [ -e "$gg_pv_file" ] || [ -L "$gg_pv_file" ]; }; then
  if [ ! -f "$gg_pv_file" ] || [ ! -r "$gg_pv_file" ]; then
    printf '%s\n' "git-guard BLOCKED: the private-values file $gg_pv_file exists but cannot be read (a directory, a dangling symlink or no read permission), so the added lines cannot be checked against it. Fix it or move it aside. $gg_scan_kept" >&2
    exit 1
  fi
  gg_pv_list="$gg_pv_file"
fi

# --- private-network shapes: mode and reviewed exceptions --------------------
# gitGuard.privateShapes (env GIT_GUARD_PRIVATE_SHAPES beats it; empty means
# unset): `warn` (default) reports shapes on added lines when a private-values
# list exists; `block` also fails on an RFC 1918, CGNAT or ULA address, with or
# without a list (MACs and link-local still warn); `off` skips the shape pass.
# Any other value blocks: a mistyped setting must not quietly weaken the check.
gg_ps_mode="${GIT_GUARD_PRIVATE_SHAPES:-}"
[ -n "$gg_ps_mode" ] || gg_ps_mode="$(git config --get gitGuard.privateShapes 2>/dev/null || true)"
case "$gg_ps_mode" in
  ""|warn) gg_ps_mode=warn ;;
  block|off) ;;
  *)
    printf '%s\n' "git-guard BLOCKED: gitGuard.privateShapes (or GIT_GUARD_PRIVATE_SHAPES) must be warn, block or off. $gg_scan_kept" >&2
    exit 1 ;;
esac
if [ -n "$gg_pv_list" ] || [ "$gg_ps_mode" = block ]; then
  # Exceptions live in the tracked .git-guard/private-shapes-allow (one IP, CIDR
  # or MAC per line, `#` comments), so each one can be reviewed. A staged scan
  # reads the index, never the working tree: an uncommitted edit exempts
  # nothing. In a push each commit is checked against its own copy, so an
  # exception that a later commit removes cannot cover that later commit.
  # One `git grep` labels every line `[<commit>:]<path>:<line>:`, which file
  # content cannot forge. It goes through a file because a push can hold 500
  # copies, more than one environment string may (128 KiB on Linux).
  if [ "$gg_ps_mode" != off ]; then
    gg_ps_allow="$(mktemp "${TMPDIR:-/tmp}/git-guard-private-shapes.XXXXXX")" || {
      gg_ps_allow=""
      printf '%s\n' "git-guard BLOCKED: the private-shapes check could not create a temporary file in ${TMPDIR:-/tmp}. $gg_scan_kept" >&2
      exit 1
    }
    # The empty pattern matches every line. git grep takes options only before
    # it and commits only after it. The arguments were read above.
    # shellcheck disable=SC2086  # validated full commit SHAs, one per word
    if [ "$gg_scan_history" = 1 ]; then set -- '' $gg_scan_targets; else set -- --cached ''; fi
    gg_ps_status=0
    git grep --no-color --no-column --full-name --no-recurse-submodules -a -n -F "$@" \
      -- ':(top,literal).git-guard/private-shapes-allow' > "$gg_ps_allow" 2>/dev/null || gg_ps_status=$?
    # 1 means no such file, which is normal.
    if [ "$gg_ps_status" -gt 1 ]; then
      printf '%s\n' "git-guard BLOCKED: the private-shapes check could not read .git-guard/private-shapes-allow from git (status $gg_ps_status). $gg_scan_kept" >&2
      exit 1
    fi
  fi
  # Holds ADDED diff lines (repository content, never denylist values), as
  # `commit<TAB>file<TAB>line<TAB>content`. mktemp makes it 0600, unpredictable.
  gg_pv_added="$(mktemp "${TMPDIR:-/tmp}/git-guard-private-values.XXXXXX")" || {
    gg_pv_added=""
    printf '%s\n' "git-guard BLOCKED: the private-values check could not create a temporary file in ${TMPDIR:-/tmp}. $gg_scan_kept" >&2
    exit 1
  }
fi

cur_file=""
new_lineno=0
# In a hunk (after an "@@" line, until the next "diff --git") every line is file
# CONTENT, however much it looks like diff structure: an added line "++ /dev/null"
# is the diff line "+++ /dev/null". "+++ " is a header only outside a hunk.
in_hunk=0
hit_file=""
hit_line=""
hit_label=""
cur_commit=""
hit_commit=""
# Added lines recorded for the private-values matcher; it checks it read them all.
gg_pv_n=0

# Read the unified diff line by line. We need POSIX-safe iteration that
# preserves leading spaces, so use read -r with IFS unset.
while IFS= read -r diffline; do
  gg_scan_read=1
  case "$in_hunk:$diffline" in
    ?:"git-guard-commit "*) cur_commit="${diffline#git-guard-commit }"; cur_file=""; in_hunk=0 ;;
    ?:"diff --git "*) in_hunk=0 ;;
    0:"+++ "*)
      # New-file path: "+++ b/path/to/file" or "+++ /dev/null".
      p="${diffline#+++ }"
      case "$p" in
        /dev/null) cur_file="" ;;
        b/*)       cur_file="${p#b/}" ;;
        *)         cur_file="$p" ;;
      esac
      ;;
    ?:"@@ "*)
      # Hunk header: @@ -old,cnt +new,cnt @@ ...  Extract the new-file start.
      # Keep the digits after the first +, before the optional count or
      # space. A function suffix may contain more + signs. Avoid a pipeline
      # per hunk on Git Bash, including in the pre-push history scan.
      newpart=${diffline#*+}
      newpart=${newpart%%[!0-9]*}
      case "$newpart" in
        ''|*[!0-9]*) new_lineno=0 ;;
        *) new_lineno="$newpart" ;;
      esac
      in_hunk=1
      ;;
    0:"+++"*) : ;;  # stray, outside a hunk; inside one it is content (below)
    ?:"+"*)
      # An added content line (but not the +++ header).
      content="${diffline#+}"
      if [ -n "$cur_file" ]; then
        # Every added line goes to the private-values matcher, independent of
        # the trigger pre-filter below: a private value has no trigger word.
        # A failed write (full or quota-limited temp filesystem) must block:
        # the matcher would otherwise pass an incomplete spool.
        if [ -n "$gg_pv_added" ]; then
          printf '%s\t%s\t%s\t%s\n' "$cur_commit" "$cur_file" "$new_lineno" "$content" >&3 || {
            printf '%s\n' "git-guard BLOCKED: the private-values check could not record added line ${cur_file}:${new_lineno} in its temporary file $gg_pv_added (is ${TMPDIR:-/tmp} full?), so the added lines cannot be checked. $gg_scan_kept" >&2
            exit 1
          }
          gg_pv_n=$((gg_pv_n + 1))
        fi
        # Cheap pure-shell pre-filter: only invoke the subprocess-heavy
        # scan_match on lines containing a trigger substring. On large commits
        # this avoids many grep spawns PER added line -- the Git-Bash hot-path
        # killer. The pre-filter is a deliberate SUPERSET; a false trigger just
        # costs one scan_match call that then decides precisely. Every TIER 1
        # pattern MUST have a trigger here or it can never fire.
        case "$content" in
          *AKIA*|*ghp_*|*gho_*|*ghs_*|*ghu_*|*ghr_*|*github_pat_*|*glpat-* \
          |*xox*|*AIza*|*sk_live_*|*rk_live_*|*sk-*|*npm_*|*pypi-*|*SG.* \
          |*SK[0-9a-fA-F]*|*AccountKey=*|*eyJ*|*"PRIVATE KEY"* \
          |*[Pp][Aa][Ss][Ss][Ww]*|*[Pp][Ww][Dd]*|*[Aa][Pp][Ii][-_][Kk][Ee][Yy]* \
          |*[Aa][Pp][Ii][Kk][Ee][Yy]*|*[Ss][Ee][Cc][Rr][Ee][Tt]* \
          |*[Tt][Oo][Kk][Ee][Nn]*|*[Pp][Rr][Ii][Vv][Aa][Tt][Ee][-_][Kk][Ee][Yy]*)
            if label="$(scan_match "$content" "$cur_file")"; then scan_status=0; else scan_status=$?; fi
            case "$scan_status" in
              0)
                hit_file="$cur_file"
                hit_line="$new_lineno"
                hit_label="$label"
                hit_commit="$cur_commit"
                break
                ;;
              1) : ;;
              *)
                printf 'git-guard BLOCKED: secret scan matcher failed at %s:%s. Staged work is preserved.\n' "$cur_file" "$new_lineno" >&2
                exit 1
                ;;
            esac
            ;;
        esac
      fi
      new_lineno=$((new_lineno + 1))
      ;;
    ?:"-"*)
      # Removed line: does not advance the new-file counter.
      : ;;
    *)
      # Context / metadata line: advances the new-file counter only for
      # actual context (space-prefixed) lines inside a hunk.
      case "$diffline" in
        " "*) new_lineno=$((new_lineno + 1)) ;;
        *) : ;;
      esac
      ;;
  esac
done < "$gg_scan_input" 3>"${gg_pv_added:-/dev/null}"
if [ "$gg_scan_read" != 1 ]; then
  printf '%s\n' "git-guard BLOCKED: secret scan could not read the diff from its temporary file $gg_scan_input, so nothing was scanned. $gg_scan_kept" >&2
  exit 1
fi

if [ -n "$hit_label" ] && [ "$gg_scan_history" = 1 ]; then
  printf '%s\n' "git-guard BLOCKED: possible secret in ${hit_file}:${hit_line} (${hit_label}) in commit ${hit_commit:-<unknown>}, which is being pushed. Nothing was pushed. Rewrite the commit to remove the secret (and rotate it if it is real); if it is genuinely not a secret, tag the line '# pragma: allowlist secret'." >&2
  exit 1
fi
if [ -n "$hit_label" ]; then
  printf '%s\n' "git-guard BLOCKED: possible secret in ${hit_file}:${hit_line} (${hit_label}). Your changes are STAGED but UNCOMMITTED — do NOT 'git reset --hard' (it permanently destroys git-add'ed work). Remove the secret, use .env/secret store, re-stage, re-commit. If it is genuinely not a secret, tag the line '# pragma: allowlist secret'. Verify: git log -1 --pretty='%h %G? %s'" >&2
  exit 1
fi

# --- private values: match the recorded added lines -------------------------
# One awk process. It reads the denylist itself (path via ENVIRON, not -v,
# which would interpret backslashes in a Windows path), lowercases both sides,
# and tries EVERY occurrence of a value in a line, so `192.0.2.100 192.0.2.10`
# still finds the second. Output: `commit<TAB>file<TAB>line<TAB>label` per hit
# line, never the value. Exit 2 when the list cannot be read, 3 when it read
# fewer recorded lines than the walk wrote (a truncated spool).
gg_pv_match() {
  GG_PV_FILE="$gg_pv_list" GG_PV_LINES="$gg_pv_n" GG_PS_MODE="$gg_ps_mode" GG_PS_ALLOW="$gg_ps_allow" awk '
    function word(c) { return c ~ /^[A-Za-z0-9_]$/ }
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    # anyw = 1: match as a plain substring, with no token boundary.
    function add(v, l, anyw) { nv++; val[nv] = v; lab[nv] = l; any[nv] = anyw }
    function hexrun(v,   i) {
      for (i = 1; i <= length(v); i++) if (substr(v, i, 1) !~ /^[0-9a-f]$/) return 0
      return 1
    }
    # The 12 bare hex digits of a MAC written as aa:bb:cc:dd:ee:ff,
    # aa-bb-cc-dd-ee-ff, aabb.ccdd.eeff or aabbccddeeff; "" for anything
    # else. (No interval expressions: mawk.)
    function machex(v,   i, c, h) {
      if (length(v) == 12) return hexrun(v) ? v : ""
      if (length(v) == 14) {
        if (substr(v, 5, 1) != "." || substr(v, 10, 1) != ".") return ""
        h = substr(v, 1, 4) substr(v, 6, 4) substr(v, 11, 4)
        return hexrun(h) ? h : ""
      }
      if (length(v) != 17) return ""
      h = ""
      for (i = 1; i <= 17; i++) {
        c = substr(v, i, 1)
        if (i % 3 == 0) { if (c != ":" && c != "-") return "" }
        else if (c !~ /^[0-9a-f]$/) return ""
        else h = h c
      }
      return h
    }
    # Every spelling of one MAC. The bare form also matches inside a longer
    # token, because Linux names a USB NIC enx<12 hex digits> (2026-12-10:
    # a listed MAC leaked that way past whole-word matching).
    function addmac(h, l,   p, q, i) {
      p = substr(h, 1, 2); q = p
      for (i = 3; i <= 11; i += 2) { p = p ":" substr(h, i, 2); q = q "-" substr(h, i, 2) }
      add(p, l, 0); add(q, l, 0)
      add(substr(h, 1, 4) "." substr(h, 5, 4) "." substr(h, 9, 4), l, 0)
      add(h, l, 1)
    }
    # Address-shaped brace groups expand before matching, so
    # 198.51.10{0,1}.0/24 is checked as 198.51.100.0/24 and 198.51.101.0/24
    # (a listed subnet leaked in that form, 2026-12-10). Only a group whose
    # alternatives are hex digits, dots, colons or slashes, or a numeric
    # range {a..b}, is expanded; JSON or code braces are left alone. At most
    # 8 groups and 256 expansions per line.
    function addrgroup(s,   off, t, n2, j, ok, parts) {
      off = 0
      while (match(substr(s, off + 1), /\{[^{}]*\}/)) {
        t = substr(s, off + RSTART + 1, RLENGTH - 2)
        ok = 0
        if (t ~ /^[0-9]+\.\.[0-9]+$/) ok = 1
        else if (index(t, ",")) {
          n2 = split(t, parts, ","); ok = 1
          for (j = 1; j <= n2; j++) if (parts[j] !~ /^[0-9a-f.:\/]*$/) ok = 0
        }
        if (ok) { G0 = off + RSTART; GL = RLENGTH; GB = t; return 1 }
        off = off + RSTART
      }
      return 0
    }
    function expand(s,   iter, i, k, nq, cur, pre, post, alts, na, lo, hi, changed) {
      split("", ex); split("", qq); nex = 1; ex[1] = s
      for (iter = 0; iter < 8; iter++) {
        changed = 0; nq = 0
        for (i = 1; i <= nex; i++) {
          cur = ex[i]
          if (!addrgroup(cur)) { if (nq < 256) qq[++nq] = cur; continue }
          changed = 1
          pre = substr(cur, 1, G0 - 1); post = substr(cur, G0 + GL)
          if (GB ~ /\.\./) {
            lo = substr(GB, 1, index(GB, "..") - 1) + 0; hi = substr(GB, index(GB, "..") + 2) + 0
            if (lo > hi) { k = lo; lo = hi; hi = k }
            for (k = lo; k <= hi && nq < 256; k++) qq[++nq] = pre k post
          } else {
            na = split(GB, alts, ",")
            for (k = 1; k <= na && nq < 256; k++) qq[++nq] = pre alts[k] post
          }
        }
        split("", ex); for (i = 1; i <= nq; i++) ex[i] = qq[i]; nex = nq; split("", qq)
        if (!changed) break
      }
    }
    # Well-known shared addresses and prefixes (unspecified, loopback,
    # broadcast, IPv6 link-local and ULA), optionally with a /len. They name
    # no host, and a bare one blocked a doc that only discussed the prefix
    # (2026-12-10), so such an entry is skipped with a warning.
    function generic(v,   b) {
      b = v; sub(/\/[0-9]+$/, "", b)
      return b == "::" || b == "::0" || b == "::1" || b == "0.0.0.0" || \
        b == "127.0.0.1" || b == "255.255.255.255" || \
        b == "fe80" || b == "fe80:" || b == "fe80::" || \
        b == "fc00" || b == "fc00:" || b == "fc00::" || \
        b == "fd00" || b == "fd00:" || b == "fd00::"
    }
    # --- shape pass (WARN, or BLOCK in block mode) --------------------------
    # A real value the list does not (yet) hold has no exact match, so added
    # lines are also checked for private-network SHAPES: RFC 1918 and CGNAT
    # (tailnet) IPv4, ULA and link-local-with-interface-ID IPv6, MACs and
    # enx/wlx<mac> interface names. Documentation values (RFC 5737, RFC 3849,
    # 00:00:5E:00:53:xx) and the bare network addresses of those ranges do
    # not count. Only block mode fails on one: plenty of code legitimately
    # holds 10.0.0.1. shape() returns the kind, never the value.
    function octet(o) { return o ~ /^[0-9]+$/ && o + 0 <= 255 }
    function v4kind(s,   off, m, pre, post, o, a, b) {
      off = 0
      while (match(substr(s, off + 1), /[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
        m = substr(s, off + RSTART, RLENGTH)
        pre = off + RSTART > 1 ? substr(s, off + RSTART - 1, 1) : ""
        post = substr(s, off + RSTART + RLENGTH, 2)
        off = off + RSTART + RLENGTH - 1
        if (pre ~ /[0-9.]/ || post ~ /^[0-9]/ || post ~ /^\.[0-9]/) continue
        split(m, o, ".")
        if (!(octet(o[1]) && octet(o[2]) && octet(o[3]) && octet(o[4]))) continue
        if (m == "10.0.0.0" || m == "172.16.0.0" || m == "192.168.0.0" || m == "100.64.0.0") continue
        a = o[1] + 0; b = o[2] + 0
        if (!(a == 10 || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127))) continue
        if (allowed4(m)) continue
        return a == 100 ? "CGNAT/tailnet IPv4 address" : "private IPv4 address"
      }
      return ""
    }
    # Check the number of hextets before classifying the prefix. A single
    # compression marker replaces at least one group, including just after
    # the first hextet. Ignore all-zero suffixes used as network constants.
    function v6host(m,   gap, a, n, i, host) {
      if (m ~ /:::/ || m ~ /:$/ && m !~ /::$/) return 0
      gap = index(m, "::")
      if (gap) {
        if (index(substr(m, gap + 2), "::")) return 0
        sub(/::/, ":", m)
        sub(/:$/, "", m)
      }
      n = split(m, a, ":")
      if (gap ? n >= 8 : n != 8) return 0
      host = 0
      for (i = 2; i <= n; i++) {
        if (!length(a[i]) || length(a[i]) > 4) return 0
        if (a[i] ~ /[1-9a-f]/) host = 1
      }
      return host
    }
    # A link-local address only ever warns, so keep looking for a ULA after one.
    function v6kind(s,   off, m, pre, kind) {
      off = 0; kind = ""
      while (match(substr(s, off + 1), /f[c-e][0-9a-f][0-9a-f]:[0-9a-f:]+/)) {
        m = substr(s, off + RSTART, RLENGTH)
        pre = off + RSTART > 1 ? substr(s, off + RSTART - 1, 1) : ""
        off = off + RSTART + RLENGTH - 1
        if (pre ~ /[0-9a-z:]/ || !v6host(m) || allowed6(m)) continue
        if (m ~ /^f[cd]/) return "private (ULA) IPv6 address"
        if (m ~ /^fe[89ab]/) kind = "IPv6 link-local address with an interface ID"
      }
      return kind
    }
    # --- reviewed exceptions (.git-guard/private-shapes-allow) --------------
    # An address without a /len is its own /32 or /128. Every table is keyed by
    # commit (empty for a staged scan); `at` is the commit of the current line.
    function v4num(m,   o) {
      if (m !~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) return -1
      split(m, o, ".")
      if (!(octet(o[1]) && octet(o[2]) && octet(o[3]) && octet(o[4]))) return -1
      return ((o[1] * 256 + o[2]) * 256 + o[3]) * 256 + o[4]
    }
    # The 32 hex digits of an IPv6 address, or "" for anything else.
    function v6hex(m,   gap, head, tail, a, b, nh, nt, i, out) {
      if (m !~ /^[0-9a-f:]+$/ || !index(m, ":")) return ""
      gap = index(m, "::"); head = m; tail = ""
      if (gap) { head = substr(m, 1, gap - 1); tail = substr(m, gap + 2) }
      if (index(tail, "::")) return ""
      nh = split(head, a, ":"); nt = split(tail, b, ":")
      if (gap ? nh + nt > 7 : nh != 8) return ""
      for (i = 1; i <= nt; i++) a[8 - nt + i] = b[i]
      out = ""
      for (i = 1; i <= 8; i++) {
        if (i > nh && i <= 8 - nt) a[i] = "0"
        if (length(a[i]) < 1 || length(a[i]) > 4) return ""
        out = out substr("0000", length(a[i]) + 1) a[i]
      }
      return out
    }
    function allowed4(m,   i, x) {
      x = v4num(m)
      for (i = 1; i <= n4[at]; i++) if (int(x / div4[at, i]) == net4[at, i]) return 1
      return 0
    }
    # Whole hex digits first, then the one that a /len splits.
    function samenet6(x, y, len,   d, r) {
      d = int(len / 4); r = 2 ^ (4 - len % 4)
      if (substr(x, 1, d) != substr(y, 1, d)) return 0
      return len % 4 == 0 || int(digit(x, d + 1) / r) == int(digit(y, d + 1) / r)
    }
    function digit(x, i) { return index("0123456789abcdef", substr(x, i, 1)) - 1 }
    function allowed6(m,   i, x) {
      if (!n6[at] || (x = v6hex(m)) == "") return 0
      for (i = 1; i <= n6[at]; i++) if (samenet6(x, net6[at, i], len6[at, i])) return 1
      return 0
    }
    # Anything that is not an IP address, CIDR or MAC is named by line number
    # and ignored, which only makes the check stricter.
    function addallow(c, e, line,   p, net, len, x, i) {
      if ((x = machex(e)) != "") { allowmac[c, x] = 1; return }
      p = index(e, "/"); net = p ? substr(e, 1, p - 1) : e; len = p ? substr(e, p + 1) : ""
      if (!p || len ~ /^[0-9][0-9]?[0-9]?$/) {
        x = v4num(net); if (!p && x >= 0) len = 32
        if (x >= 0 && len + 0 <= 32) { i = ++n4[c]; div4[c, i] = 2 ^ (32 - len); net4[c, i] = int(x / div4[c, i]); return }
        x = x < 0 ? v6hex(net) : ""; if (!p) len = 128
        if (x != "" && len + 0 <= 128) { i = ++n6[c]; net6[c, i] = x; len6[c, i] = len + 0; return }
      }
      if (told[line, e]++) return
      printf "git-guard WARN: .git-guard/private-shapes-allow line %d is not an IP address, CIDR or MAC; ignored.\n", line > "/dev/stderr"
    }
    # Reads `[<commit>:]<path>:<line>:<content>`. Returns 0 on a read error.
    function readallow(f,   path, raw, p, c, e, line, rc) {
      path = ".git-guard/private-shapes-allow:"; rc = 0
      while (f != "" && (rc = (getline raw < f)) > 0) {
        p = index(raw, path); c = p > 1 ? substr(raw, 1, p - 2) : ""
        e = substr(raw, p + length(path)); p = index(e, ":")
        line = substr(e, 1, p - 1); e = substr(e, p + 1)
        sub(/\r$/, "", e); sub(/#.*/, "", e); e = tolower(trim(e))
        if (e != "") addallow(c, e, line)
      }
      if (f != "" && rc >= 0) close(f)
      return rc >= 0
    }
    function docmac(h) { return substr(h, 1, 10) == "00005e0053" || h == "ffffffffffff" || h == "000000000000" }
    function mackind(s,   off, m, pre, post, h) {
      off = 0
      while (match(substr(s, off + 1), /[0-9a-f][0-9a-f][:-][0-9a-f][0-9a-f][:-][0-9a-f][0-9a-f][:-][0-9a-f][0-9a-f][:-][0-9a-f][0-9a-f][:-][0-9a-f][0-9a-f]/)) {
        m = substr(s, off + RSTART, RLENGTH)
        pre = off + RSTART > 1 ? substr(s, off + RSTART - 1, 1) : ""
        post = substr(s, off + RSTART + RLENGTH, 1)
        off = off + RSTART
        if (pre ~ /[0-9a-z:-]/ || post ~ /[0-9a-z:-]/) continue
        h = machex(m)
        if (h != "" && !docmac(h) && !((at, h) in allowmac)) return "MAC address"
      }
      off = 0
      while (match(substr(s, off + 1), /(enx|wlx)[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]/)) {
        m = substr(s, off + RSTART + 3, 12)
        post = substr(s, off + RSTART + RLENGTH, 1)
        off = off + RSTART
        if (post ~ /[0-9a-f]/ || docmac(m) || ((at, m) in allowmac)) continue
        return "MAC-named interface (enx/wlx)"
      }
      return ""
    }
    # index() pre-checks skip the regex walks on lines that cannot match.
    function shape(s,   k) {
      k = ""
      if (index(s, ".") && (index(s, "10.") || index(s, "172.") || index(s, "192.168.") || index(s, "100."))) k = v4kind(s)
      if (k == "" && index(s, ":") && (index(s, "fc") || index(s, "fd") || index(s, "fe"))) k = v6kind(s)
      if (k == "" && (index(s, ":") || index(s, "-") || index(s, "enx") || index(s, "wlx"))) k = mackind(s)
      return k
    }
    # The caller already found the first occurrence. Only a rejected word
    # boundary needs a suffix search. Advance one character to keep overlaps.
    function hit(s, v, anyw, b,   L, p, e) {
      if (anyw) return 1
      L = length(v)
      while (1) {
        e = b + L - 1
        if ((b == 1 || !word(substr(v, 1, 1)) || !word(substr(s, b - 1, 1))) &&
            (e == length(s) || !word(substr(v, L, 1)) || !word(substr(s, e + 1, 1))))
          return 1
        p = index(substr(s, b + 1), v)
        if (!p) return 0
        b += p
      }
    }
    # Search the original first, then the expansions in their existing order.
    # No substring means no boundary walk or suffix copy for this pair.
    function first_match(s,   x, i, pos) {
      if (index(s, "{")) expand(s); else nex = 0
      ex[0] = s
      for (x = 0; x <= nex; x++)
        for (i = 1; i <= nv; i++) {
          pos = index(ex[x], val[i])
          if (pos && hit(ex[x], val[i], any[i], pos)) return i
        }
      return 0
    }
    # The list and matching policy are fixed for this awk process. Cache
    # only the winner (zero for no match), never a location or diagnostic.
    # Prefix keys to distinguish numeric-looking text and bound both the
    # number and length of retained lines. Long lines are still scanned.
    function decision(s,   key) {
      if (!nv) return 0
      if (length(s) > 256) return first_match(s)
      key = ":" s
      if (key in memo) return memo[key]
      if (used >= 512) { split("", memo); used = 0 }
      used++
      memo[key] = first_match(s)
      return memo[key]
    }
    BEGIN {
      mode = ENVIRON["GG_PS_MODE"]
      if (!readallow(ENVIRON["GG_PS_ALLOW"])) { bad = 4; exit 4 }
      f = ENVIRON["GG_PV_FILE"]; nv = 0; n = 0; rc = 0
      while (f != "" && (rc = (getline raw < f)) > 0) {
        n++
        sub(/\r$/, "", raw)
        if (raw ~ /^[ \t]*(#|$)/) continue
        t = index(raw, "\t")
        if (t > 0) { l = trim(substr(raw, 1, t - 1)); v = trim(substr(raw, t + 1)) }
        else { l = ""; v = trim(raw) }
        v = tolower(v)
        if (v == "") continue
        if (l == "") l = "private-values line " n
        if (generic(v)) {
          printf "git-guard WARN: private-values line %d (%s) is a generic well-known address or prefix, not a host value; ignored. List concrete host values only.\n", n, l > "/dev/stderr"
          continue
        }
        h = machex(v)
        if (h != "") {
          addmac(h, l)
          if (index(v, ":") && index(v, "-")) add(v, l, 0)
        } else add(v, l, 0)
      }
      if (rc < 0) { bad = 2; exit 2 }
      if (f != "") close(f)
    }
    # Record: commit (empty for a staged scan) TAB file TAB line TAB content.
    # Content is last, so a TAB inside it stays content.
    {
      rec = $0
      t = index(rec, "\t"); c = substr(rec, 1, t - 1); rec = substr(rec, t + 1)
      t = index(rec, "\t"); fn = substr(rec, 1, t - 1); rec = substr(rec, t + 1)
      t = index(rec, "\t"); ln = substr(rec, 1, t - 1); s = tolower(substr(rec, t + 1))
      where = (c == "" ? "." : " in commit " c ", which is being pushed.")
      at = c; winner = decision(s)
      if (winner) {
        hits++
        if (hits <= 20)
          printf "git-guard BLOCKED: private value in %s:%s (%s)%s\n", fn, ln, lab[winner], where
      } else if (mode == "off" || (k = shape(s)) == "") {
        next
      } else if (mode == "block" && k !~ /^(MAC|IPv6 link-local)/) {
        hits++
        if (hits <= 20)
          printf "git-guard BLOCKED: %s in %s:%s, not in .git-guard/private-shapes-allow%s\n", k, fn, ln, where
      } else {
        warns++
        if (warns <= 10)
          printf "git-guard WARN: %s:%s has a %s that is not in the private-values list%s If it is a real host value, move it to local config and add it to the list.\n", \
            fn, ln, k, (c == "" ? "." : " (commit " c ").") > "/dev/stderr"
      }
    }
    END {
      if (bad) exit bad
      if (hits > 20) printf "  ... and %d more line(s).\n", hits - 20
      if (warns > 10) printf "git-guard WARN: ... and %d more line(s) with private-network-shaped values.\n", warns - 10 > "/dev/stderr"
      if (NR != ENVIRON["GG_PV_LINES"] + 0) exit 3
    }
  ' "$gg_pv_added"
}
if [ -n "$gg_pv_added" ]; then
  if gg_pv_hits="$(gg_pv_match)"; then gg_pv_status=0; else gg_pv_status=$?; fi
  if [ "$gg_pv_status" != 0 ]; then
    case "$gg_pv_status" in
      3) gg_pv_why="it read fewer added lines than were recorded in $gg_pv_added (truncated temporary file)" ;;
      4) gg_pv_why="it could not read the exceptions copied to $gg_ps_allow" ;;
      *) gg_pv_why="status $gg_pv_status reading $gg_pv_file" ;;
    esac
    printf '%s\n' "git-guard BLOCKED: the private-values check failed ($gg_pv_why), so the added lines were not checked. $gg_scan_kept" >&2
    exit 1
  fi
  if [ -n "$gg_pv_hits" ]; then
    printf '%s\n' "$gg_pv_hits" >&2
    case "$gg_pv_hits" in *"BLOCKED: private value in "*)
      printf '%s\n' "  Lines with a private value match $gg_pv_file (real host IPs, MACs or host-key fingerprints). Read the value from local config and commit an example with documentation values instead (192.0.2.0/24, 00:00:5E:00:53:xx)." >&2 ;;
    esac
    case "$gg_pv_hits" in *", not in .git-guard/private-shapes-allow"*)
      printf '%s\n' "  This repository sets gitGuard.privateShapes to block, so a private-network address (RFC 1918, CGNAT, ULA) must come from local config or be a documentation value. If it names no real host, add it to the tracked .git-guard/private-shapes-allow in the same commit or an earlier one, for review." >&2 ;;
    esac
    if [ "$gg_scan_history" = 1 ]; then
      printf '%s\n' "  Nothing was pushed. Rewrite the commit(s). The allowlist pragma does not apply." >&2
    else
      printf '%s\n' "  Your changes are STAGED but UNCOMMITTED — do NOT 'git reset --hard'. Fix the lines, re-stage and re-commit. The allowlist pragma does not apply. Verify: git log -1 --pretty='%h %G? %s'" >&2
    fi
    exit 1
  fi
fi

exit 0
