#!/bin/sh
#
# git-guard tests -- the private-values denylist in secret_scan.sh.
#
# Why this exists: on 2026-12-10 an agent committed a real gateway IP and MAC
# to a public repository as a test positive control. Neither secret-scan tier
# can see such a value (it is shaped exactly like a documentation value), so
# each host keeps a private list of its real values and secret_scan.sh blocks
# any ADDED line that contains one, at commit time and over a pushed range.
#
# Every value below is a documentation value: RFC 5737 TEST-NET-1 addresses,
# the RFC 7042 documentation MAC block 00:00:5E:00:53:xx, and a fake SHA256
# fingerprint (base64 of "test-only-fake-fingerprint-00000"). run.sh pins
# GIT_GUARD_PRIVATE_VALUES_FILE to a missing file so no other case can read the
# host's real list; every probe here names its own fixture list.
#
# Each "allows" assertion is paired with a positive control on the same fixture
# and list that must block: without the control a no-op implementation would
# pass every negative case.

_pv_ip=192.0.2.10
_pv_mac=00:00:5E:00:53:01
_pv_fp=SHA256:dGVzdC1vbmx5LWZha2UtZmluZ2VycHJpbnQtMDAwMDA

_pv_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }
_pv_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

# _pv_list FILE -- write the standard fixture list (label<TAB>value, LF).
_pv_list() {
  {
    printf '# fixture private values (documentation values only)\n\n'
    printf 'lab-gateway\t%s\n' "$_pv_ip"
    printf 'lab-router-mac\t%s\n' "$_pv_mac"
    printf 'lab-hostkey\t%s\n' "$_pv_fp"
    printf '# 192.0.2.77 is commented out and must not match\n'
    printf 'empty-value\t\n'
  } > "$1"
}

# _pv_stage REPO FILE CONTENT -- make FILE the only staged path, holding
# CONTENT (printf %b, so \n splits lines). Clearing the index first keeps one
# probe's planted value from leaking into the next probe's diff; paths
# committed earlier then show as deletions, which add no lines.
_pv_stage() {
  ( cd "$1" && git rm -rq --cached --ignore-unmatch . ) >/dev/null 2>&1
  printf '%b\n' "$3" > "$1/$2"
  ( cd "$1" && git add -- "$2" ) >/dev/null 2>&1
}

# _pv_scan REPO LIST [scanner args...] -- run the scanner with LIST as the
# private-values file. Sets _pv_rc and _pv_out (stdout+stderr).
_pv_scan() {
  _pv_r="$1"; _pv_l="$2"; shift 2
  _pv_out="$(cd "$_pv_r" && GIT_GUARD_PRIVATE_VALUES_FILE="$_pv_l" sh "$GG_ROOT/hooks/common/secret_scan.sh" "$@" 2>&1)"
  _pv_rc=$?
}

# _pv_no_value VALUE -- true when no spelling of VALUE (as listed, lower,
# upper, MAC hyphen/colon) appears in _pv_out.
_pv_no_value() {
  for _pv_v in "$1" "$(_pv_lower "$1")" "$(_pv_upper "$1")" \
      "$(printf '%s' "$1" | tr ':' '-')" "$(_pv_lower "$1" | tr ':' '-')"; do
    case "$_pv_out" in *"$_pv_v"*) return 1 ;; esac
  done
  return 0
}

# _pv_expect_block NAME LABEL VALUE -- blocked (rc 1), the diagnostic names
# LABEL, and no spelling of VALUE appears in it.
_pv_expect_block() {
  case "$_pv_out" in *"($2)"*) _pv_lab=1 ;; *) _pv_lab=0 ;; esac
  if _pv_no_value "$3"; then _pv_clean=1; else _pv_clean=0; fi
  if [ "$_pv_rc" = 1 ] && [ "$_pv_lab" = 1 ] && [ "$_pv_clean" = 1 ]; then
    t_ok "blocks: $1"
  else
    t_fail "blocks: $1 (rc=$_pv_rc, label_shown=$_pv_lab, value_absent=$_pv_clean)"
  fi
}

_pv_expect_allow() {
  if [ "$_pv_rc" = 0 ]; then t_ok "allows: $1"; else t_fail "allows: $1 (rc=$_pv_rc)"; fi
}

# _pv_commit REPO MESSAGE -- commit the index with plumbing (no hooks run),
# print the new commit id.
_pv_commit() {
  ( cd "$1" || exit 1
    _t="$(git write-tree)" || exit 1
    if _p="$(git rev-parse -q --verify HEAD)"; then
      _c="$(printf '%s\n' "$2" | git commit-tree -p "$_p" "$_t")" || exit 1
    else
      _c="$(printf '%s\n' "$2" | git commit-tree "$_t")" || exit 1
    fi
    git update-ref HEAD "$_c" && printf '%s' "$_c" )
}

t_case_private_values() {
  # Protects: real host IPs/MACs/host-key fingerprints never land in a commit.
  # Detects: a missed listed value (any case, either MAC spelling, after
  #   diff-shaped content, in a pushed commit), a value echoed into hook output,
  #   prefix/removed-line/comment/missing-list false positives, and an
  #   unreadable list failing open.
  # Needs: git and a POSIX awk; no network.
  # Breadcrumb: hooks/common/secret_scan.sh gg_pv_file / gg_pv_match.
  t_begin "49 secret_scan: private-values denylist"
  if ! have git; then t_skip "private values: git absent"; return 0; fi

  r="$(gg_mktemp_repo)" || { t_fail "fixture repo"; return 1; }
  list="$r.list"; _pv_list "$list"

  # Protects the per-line cost of the private-values pass on large diffs.
  # Detects a full boundary walk on absent literals. The real awk program
  # must still call hit for a present literal and report the first list
  # label, even when an earlier occurrence is inside a longer token.
  # Needs POSIX awk and the synthetic list below. No host values are used.
  # Breadcrumb: hooks/common/secret_scan.sh gg_pv_match, docs/QA_TOOLING.md.
  _pv_prog=$(awk '
    /^  GG_PV_FILE=.* awk / { body = 1; next }
    /"\$gg_pv_added"$/ { body = 0 }
    body { print; if (/^    function hit\(/) print "      print \"boundary-probe\"" }
  ' "$GG_ROOT/hooks/common/secret_scan.sh")
  _pv_many="$r.many"
  awk 'BEGIN {
    for (i = 1; i <= 128; i++) printf "fixture-%d\titem-%06d\n", i, i
  }' > "$_pv_many"
  # The same normalized content must reuse the decision but report both
  # locations. Reusing a diagnostic would misattribute the second hit.
  _pv_profile=$(printf '\tfixture\t1\tordinary text\n\tfixture\t2\tITEM-000128x item-000128\n\tother\t9\titem-000128x ITEM-000128\n' |
    GG_PV_FILE="$_pv_many" GG_PV_LINES=3 awk "$_pv_prog")
  _pv_status=$?
  _pv_calls=$(printf '%s\n' "$_pv_profile" | grep -c '^boundary-probe$')
  case "$_pv_status:$_pv_calls:$_pv_profile" in
    0:1:*"fixture:2 (fixture-128)."*"other:9 (fixture-128)."*) t_ok "one boundary walk, two locations" ;;
    *) t_fail "boundary probes for one candidate (rc=$_pv_status, calls=$_pv_calls, expected 1)" ;;
  esac

  _pv_stage "$r" fixture "item-000128 item-000004"
  _pv_scan "$r" "$_pv_many"; _pv_expect_block "first listed match wins over text order" fixture-4 item-000004

  # Distinct numeric strings, eviction and long lines must not share a
  # decision. A full scan still sees the last hit after the cache fills.
  printf 'padded\t00042\n' >> "$_pv_many"
  _pv_stage "$r" fixture "42\n00042"
  _pv_scan "$r" "$_pv_many"
  case "$_pv_rc:$_pv_out" in
    *"fixture:1 "*) t_fail "numeric text conflated" ;;
    1:*"fixture:2 (padded)."*) t_ok "numeric text stays distinct" ;;
    *) t_fail "missing padded numeric match" ;;
  esac
  awk 'BEGIN {
    print "item-000004"
    for (i = 1; i <= 520; i++) print "unique row " i
    printf "%0300d item-000004\n", 0
    print "item-000004"
  }' > "$r/fixture"
  (cd "$r" && git add -- fixture) || t_fail "stage eviction fixture"
  _pv_scan "$r" "$_pv_many"
  case "$_pv_rc:$_pv_out" in
    1:*"fixture:1 (fixture-4)."*"fixture:522 (fixture-4)."*"fixture:523 (fixture-4)."*)
      t_ok "long and evicted lines still block" ;;
    *) t_fail "long or evicted line was lost" ;;
  esac
  # An unbounded cache would return the right label but perform only two
  # walks. The repeated short line must cost a third walk after eviction.
  _pv_profile=$(awk '{ printf "\tfixture\t%d\t%s\n", NR, $0 }' "$r/fixture" |
    GG_PV_FILE="$_pv_many" GG_PV_LINES=523 awk "$_pv_prog")
  _pv_status=$?
  _pv_calls=$(printf '%s\n' "$_pv_profile" | grep -c '^boundary-probe$')
  if [ "$_pv_status" = 0 ] && [ "$_pv_calls" = 3 ]; then
    t_ok "the bounded cache discarded the first decision"
  else t_fail "eviction probe (rc=$_pv_status, calls=$_pv_calls, expected 3)"; fi

  # --- positive cases -------------------------------------------------------
  _pv_stage "$r" gw.conf "gateway = $_pv_ip"
  case "$(cat "$r/gw.conf")" in *"$_pv_ip"*) t_ok "control: fixture line carries the listed IP" ;;
    *) t_fail "control: fixture line carries the listed IP" ;; esac
  _pv_scan "$r" "$list"; _pv_expect_block "listed IPv4 on an added line" lab-gateway "$_pv_ip"

  _pv_stage "$r" gw.conf "mac $(_pv_upper "$_pv_mac")"
  _pv_scan "$r" "$list"; _pv_expect_block "MAC, listed colon form, upper case" lab-router-mac "$_pv_mac"
  _pv_stage "$r" gw.conf "mac $(_pv_lower "$_pv_mac" | tr ':' '-')"
  _pv_scan "$r" "$list"; _pv_expect_block "MAC, hyphen spelling, lower case" lab-router-mac "$_pv_mac"

  hy="$r.hyphen-list"
  printf 'hyphen-mac\t%s\n' "$(printf '%s' "$_pv_mac" | tr ':' '-')" > "$hy"
  _pv_stage "$r" gw.conf "mac=$(_pv_lower "$_pv_mac")"
  _pv_scan "$r" "$hy"; _pv_expect_block "MAC listed in hyphen form matches colon spelling" hyphen-mac "$_pv_mac"

  _pv_stage "$r" known.txt "host $(_pv_lower "$_pv_fp") key"
  _pv_scan "$r" "$list"; _pv_expect_block "fingerprint, different case" lab-hostkey "$_pv_fp"

  _pv_stage "$r" gw.conf "a 192.0.2.100 b $_pv_ip"
  _pv_scan "$r" "$list"; _pv_expect_block "second occurrence after a longer number" lab-gateway "$_pv_ip"

  _pv_stage "$r" gw.conf "gateway = $_pv_ip  # pragma: allowlist secret"
  _pv_scan "$r" "$list"; _pv_expect_block "the allowlist pragma does not exempt a private value" lab-gateway "$_pv_ip"

  # Diff-shaped content before the value must not drop the file context.
  _pv_stage "$r" gw.conf "++ /dev/null\n++ b/other.rs\ngateway = $_pv_ip"
  _pv_scan "$r" "$list"; _pv_expect_block "value after diff-shaped content lines" lab-gateway "$_pv_ip"
  case "$_pv_out" in *"gw.conf:3 (lab-gateway)"*) t_ok "reports file:line of the hit" ;;
    *) t_fail "reports file:line of the hit" ;; esac

  # --- negative cases, each with its control --------------------------------
  _pv_stage "$r" gw.conf "next = 192.0.2.100\nprev = 1192.0.2.10\nsub = 192.0.2.10_1"
  _pv_scan "$r" "$list"; _pv_expect_allow "listed value only as part of a longer token"
  _pv_stage "$r" gw.conf "next = 192.0.2.100\nprev = $_pv_ip."
  _pv_scan "$r" "$list"; _pv_expect_block "control: same lines plus the exact value (trailing dot)" lab-gateway "$_pv_ip"

  _pv_stage "$r" gw.conf "host 192.0.2.77"
  _pv_scan "$r" "$list"; _pv_expect_allow "value present only in a comment line of the list"
  cl="$r.comment-control"; printf 'uncommented\t192.0.2.77\n' > "$cl"
  _pv_scan "$r" "$cl"; _pv_expect_block "control: same value uncommented" uncommented 192.0.2.77

  _pv_stage "$r" gw.conf "nothing private here"
  _pv_scan "$r" "$list"; _pv_expect_allow "an empty listed value matches nothing"

  # A generic well-known prefix names no host: a bare link-local entry blocked
  # a doc that only discussed the prefix (2026-12-10). It is skipped with a
  # warning naming the line and label, never the value.
  gl="$r.generic-list"
  printf 'll-prefix\tfe80::\nula-prefix\tfd00::/8\nlab-gateway\t%s\n' "$_pv_ip" > "$gl"
  _pv_stage "$r" doc.md "Link-local addresses start with fe80:: and ULAs come from fd00::/8."
  _pv_scan "$r" "$gl"; _pv_expect_allow "generic well-known prefixes in the list are ignored"
  case "$_pv_out" in
    *"line 1 (ll-prefix) is a generic"*"line 2 (ula-prefix) is a generic"*) _pv_warn=1 ;;
    *) _pv_warn=0 ;;
  esac
  if [ "$_pv_warn" = 1 ] && _pv_no_value "fe80::" && _pv_no_value "fd00::/8"; then
    t_ok "warns about each generic entry by line and label, not value"
  else t_fail "warns about each generic entry by line and label, not value (warned=$_pv_warn)"; fi
  _pv_stage "$r" doc.md "Link-local addresses start with fe80::, and the lab gateway is $_pv_ip."
  _pv_scan "$r" "$gl"; _pv_expect_block "control: a concrete value in the same list still blocks" lab-gateway "$_pv_ip"

  _pv_stage "$r" gw.conf "gateway = $_pv_ip"
  _pv_scan "$r" "$r.no-such-list"; _pv_expect_allow "missing list skips the check"
  _pv_scan "$r" "$list"; _pv_expect_block "control: same staged line with the list present" lab-gateway "$_pv_ip"

  # Removed line: commit the value, then stage its removal.
  _pv_commit "$r" "fixture: value committed without hooks" >/dev/null || t_fail "fixture commit"
  _pv_stage "$r" gw.conf "gateway = from-local-config"
  _pv_scan "$r" "$list"; _pv_expect_allow "a removed line carrying the value"
  _pv_stage "$r" gw.conf "gateway = from-local-config\nbackup = $_pv_ip"
  _pv_scan "$r" "$list"; _pv_expect_block "control: the value re-added beside the removal" lab-gateway "$_pv_ip"

  # --- list format ----------------------------------------------------------
  # A fresh repo from here: HEAD above holds the value, so re-staging the same
  # line (or the same content under a new name: a pure rename) adds nothing.
  lists="$r"; gg_rmrepo "$r"
  r="$(gg_mktemp_repo)" || { t_fail "second fixture repo"; return 1; }
  crlf="$lists.crlf-list"
  printf '# crlf list\r\n\r\ncrlf-gateway\t%s\r\n' "$_pv_ip" > "$crlf"
  _pv_stage "$r" gw.conf "gateway = $_pv_ip"
  _pv_scan "$r" "$crlf"; _pv_expect_block "CRLF list" crlf-gateway "$_pv_ip"

  bare="$r.bare-list"; printf '# bare\n%s\n' "$_pv_ip" > "$bare"
  _pv_scan "$r" "$bare"; _pv_expect_block "bare value without a TAB, labelled by line" "private-values line 2" "$_pv_ip"

  # --- list location --------------------------------------------------------
  ( cd "$r" && git config gitGuard.privateValuesFile "$list" )
  _pv_out="$(cd "$r" && GIT_GUARD_PRIVATE_VALUES_FILE='' sh "$GG_ROOT/hooks/common/secret_scan.sh" 2>&1)"; _pv_rc=$?
  _pv_expect_block "list from git config gitGuard.privateValuesFile" lab-gateway "$_pv_ip"
  ( cd "$r" && git config --unset gitGuard.privateValuesFile )

  xdg="$r.xdg"; mkdir -p "$xdg/git-guard"; _pv_list "$xdg/git-guard/private-values"
  noglobal="$r.noglobal"; : > "$noglobal"
  _pv_out="$(cd "$r" && GIT_GUARD_PRIVATE_VALUES_FILE='' XDG_CONFIG_HOME="$xdg" GIT_CONFIG_GLOBAL="$noglobal" GIT_CONFIG_NOSYSTEM=1 \
    sh "$GG_ROOT/hooks/common/secret_scan.sh" 2>&1)"; _pv_rc=$?
  _pv_expect_block "default list under XDG_CONFIG_HOME" lab-gateway "$_pv_ip"

  # An unreadable list must fail closed. A directory at the path is unreadable
  # as a list on every platform (chmod 000 is ignored on Windows).
  mkdir -p "$r.dir-list"
  _pv_stage "$r" gw.conf "nothing private here"
  _pv_scan "$r" "$r.dir-list"
  case "$_pv_out" in *"cannot be read"*) _pv_why=1 ;; *) _pv_why=0 ;; esac
  if [ "$_pv_rc" = 1 ] && [ "$_pv_why" = 1 ]; then t_ok "blocks: a list that exists but cannot be read"
  else t_fail "blocks: a list that exists but cannot be read (rc=$_pv_rc, reason=$_pv_why)"; fi

  # A dangling symlink at the list path must block too (Gemini review of
  # #164): `test -e` follows the link and reports it missing, which would
  # skip the check. Control: the same link with its target present blocks on
  # the value. Skipped where ln -s does not make a symlink (Windows without
  # native symlinks makes a copy or fails on a missing target).
  ln -s "$r.no-such-target" "$r.dangling-list" 2>/dev/null || true
  if [ -L "$r.dangling-list" ]; then
    _pv_scan "$r" "$r.dangling-list"
    case "$_pv_out" in *"cannot be read"*) _pv_why=1 ;; *) _pv_why=0 ;; esac
    if [ "$_pv_rc" = 1 ] && [ "$_pv_why" = 1 ]; then t_ok "blocks: a dangling symlink at the list path"
    else t_fail "blocks: a dangling symlink at the list path (rc=$_pv_rc, reason=$_pv_why)"; fi
    _pv_list "$r.no-such-target"
    _pv_stage "$r" gw.conf "gateway = $_pv_ip"
    _pv_scan "$r" "$r.dangling-list"; _pv_expect_block "control: the same symlink with its target present" lab-gateway "$_pv_ip"
    rm -f "$r.dangling-list" "$r.no-such-target"
  else
    rm -rf "$r.dangling-list"
    t_skip "dangling symlink list: ln -s does not create symlinks here"
  fi

  # A full or quota-limited temp filesystem must fail closed too (Codex
  # review of #164): an unchecked write to the added-lines spool, or a spool
  # the matcher reads short, would pass a listed value unchecked. No portable
  # way fills a filesystem from a test, so these are structural: the spool
  # write is guarded, and the matcher compares its line count with the walk's.
  # Control: the same grep finds the unguarded write it replaced is absent.
  _pv_src="$GG_ROOT/hooks/common/secret_scan.sh"
  if grep -q '"\$content" >&3 || {' "$_pv_src" && ! grep -q '"\$content" >&3$' "$_pv_src"; then
    t_ok "structural: every added-lines spool write is checked"
  else t_fail "structural: every added-lines spool write is checked"; fi
  if grep -q 'if (NR != ENVIRON\["GG_PV_LINES"\] + 0) exit 3' "$_pv_src" && grep -q 'GG_PV_LINES="\$gg_pv_n"' "$_pv_src"; then
    t_ok "structural: the matcher rejects a spool shorter than the walk wrote"
  else t_fail "structural: the matcher rejects a spool shorter than the walk wrote"; fi

  # --- pushed range: --commits mode ----------------------------------------
  _pv_stage "$r" pushed.txt "peer = $(_pv_upper "$_pv_mac")"
  c="$(_pv_commit "$r" "fixture: value in a commit being pushed")" || t_fail "fixture commit for --commits"
  _pv_scan "$r" "$list" --commits "$c"
  _pv_expect_block "--commits: value in a pushed commit" lab-router-mac "$_pv_mac"
  case "$_pv_out" in *"pushed.txt:1 (lab-router-mac) in commit $c"*) t_ok "--commits names the commit" ;;
    *) t_fail "--commits names the commit" ;; esac

  gg_rmrepo "$r"
  return 0
}
