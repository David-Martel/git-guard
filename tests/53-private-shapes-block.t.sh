#!/bin/sh
#
# git-guard tests -- gitGuard.privateShapes=block and the reviewed allowlist.
#
# Why this exists: on 2026-12-11 a whole-repo scan of agent-hub found
# private-range addresses in 6 files that the private-values denylist did not
# hold, so exact matching could never catch them. `block` mode fails a commit
# or push on any RFC 1918, CGNAT (100.64/10) or ULA (fc00::/7) literal that is
# not a documentation value, unless it sits in the repo-tracked
# .git-guard/private-shapes-allow, where every exception passes code review.
# The default stays `warn`: git-guard gates every fleet repo, and plenty of
# them legitimately hold such literals.
#
# Uses the _pv_* helpers from 49-private-values.t.sh, which run.sh sources
# first. The private-range literals here are generic examples that name no
# real host. Every negative case has a blocking control on the same fixture.
#
# shellcheck disable=SC2154  # _pv_rc/_pv_out are set by helpers in 49-private-values.t.sh

# _ps_scan REPO MODE [scanner args...] -- run the scanner with no private-values
# list and GIT_GUARD_PRIVATE_SHAPES=MODE. Sets _pv_rc and _pv_out.
_ps_scan() {
  _ps_r="$1"; _ps_m="$2"; shift 2
  _pv_out="$(cd "$_ps_r" && GIT_GUARD_PRIVATE_VALUES_FILE="$_ps_r.no-list" GIT_GUARD_PRIVATE_SHAPES="$_ps_m" \
    sh "$GG_ROOT/hooks/common/secret_scan.sh" "$@" 2>&1)"
  _pv_rc=$?
}

# _ps_expect_block NAME KIND VALUE -- blocked (rc 1), the message names KIND at
# file:line, and no spelling of VALUE appears.
_ps_expect_block() {
  case "$_pv_out" in *"BLOCKED: $2 in "*":1, not in .git-guard/private-shapes-allow"*) _ps_k=1 ;; *) _ps_k=0 ;; esac
  if _pv_no_value "$3"; then _ps_clean=1; else _ps_clean=0; fi
  if [ "$_pv_rc" = 1 ] && [ "$_ps_k" = 1 ] && [ "$_ps_clean" = 1 ]; then t_ok "blocks: $1"
  else t_fail "blocks: $1 (rc=$_pv_rc, kind_shown=$_ps_k, value_absent=$_ps_clean)"; fi
}

# _ps_expect_pass NAME -- allowed (rc 0) with no BLOCKED line.
_ps_expect_pass() {
  case "$_pv_out" in *BLOCKED*) _ps_b=1 ;; *) _ps_b=0 ;; esac
  if [ "$_pv_rc" = 0 ] && [ "$_ps_b" = 0 ]; then t_ok "passes: $1"
  else t_fail "passes: $1 (rc=$_pv_rc, blocked_line=$_ps_b)"; fi
}

# _ps_allow REPO CONTENT -- stage .git-guard/private-shapes-allow next to
# whatever _pv_stage staged.
_ps_allow() {
  mkdir -p "$1/.git-guard"
  printf '%b\n' "$2" > "$1/.git-guard/private-shapes-allow"
  ( cd "$1" && git add -- .git-guard/private-shapes-allow ) >/dev/null 2>&1
}

t_case_private_shapes_block() {
  # Protects: private-network literals in repos whose owner set block mode,
  #   with reviewed exceptions only through a tracked allowlist.
  # Detects: block mode passing an RFC 1918/CGNAT/ULA literal, printing the
  #   value, honouring an uncommitted allowlist edit, or blocking documentation
  #   values, allowlisted literals, CIDR members, MACs or warn/off modes.
  # Needs: git and a POSIX awk; no network.
  # Breadcrumb: hooks/common/secret_scan.sh gg_ps_mode, readallow, addallow, v4kind.
  t_begin "53 secret_scan: private-network shapes in block mode, reviewed allowlist"
  if ! have git; then t_skip "private shapes block: git absent"; return 0; fi
  r="$(gg_mktemp_repo)" || { t_fail "fixture repo"; return 1; }

  # --- block mode, no private-values list --------------------------------------
  _pv_stage "$r" net.conf "gateway 10.20.30.40"
  _ps_scan "$r" block; _ps_expect_block "RFC 1918 10/8 address" "private IPv4 address" 10.20.30.40
  _pv_stage "$r" net.conf "gateway 172.20.0.1"
  _ps_scan "$r" block; _ps_expect_block "RFC 1918 172.16/12 address" "private IPv4 address" 172.20.0.1
  _pv_stage "$r" net.conf "gateway 192.168.77.5"
  _ps_scan "$r" block; _ps_expect_block "RFC 1918 192.168/16 address" "private IPv4 address" 192.168.77.5
  _pv_stage "$r" net.conf "peer 100.100.7.8"
  _ps_scan "$r" block; _ps_expect_block "CGNAT/tailnet address" "CGNAT/tailnet IPv4 address" 100.100.7.8
  _pv_stage "$r" net.conf "peer fd12:3456:789a::1"
  _ps_scan "$r" block; _ps_expect_block "ULA IPv6 address" "private (ULA) IPv6 address" fd12:3456:789a::1
  _pv_stage "$r" net.conf "peer fe80::1:2 then fd12:3456:789a::1"
  _ps_scan "$r" block; _ps_expect_block "ULA after a link-local on the same line" "private (ULA) IPv6 address" fd12:3456:789a::1

  # Controls: documentation values, lookalikes outside the ranges, the bare
  # range networks, and kinds that only warn (MAC, link-local) pass.
  _pv_stage "$r" net.conf "doc 192.0.2.5 198.51.100.7 203.0.113.9 2001:db8::1"
  _ps_scan "$r" block; _ps_expect_pass "control: documentation values"
  _pv_stage "$r" net.conf "public 100.128.0.1 172.32.0.1 11.0.0.1, ranges 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 fc00::/7"
  _ps_scan "$r" block; _ps_expect_pass "control: lookalikes and bare range networks"
  _pv_stage "$r" net.conf "nic 02:42:ac:11:00:02 ll fe80::1:2"
  _ps_scan "$r" block
  case "$_pv_out" in *"WARN: net.conf:1 has a "*) _ps_w=1 ;; *) _ps_w=0 ;; esac
  if [ "$_pv_rc" = 0 ] && [ "$_ps_w" = 1 ]; then t_ok "passes with a warning: MAC and link-local in block mode"
  else t_fail "passes with a warning: MAC and link-local in block mode (rc=$_pv_rc, warned=$_ps_w)"; fi

  # --- modes --------------------------------------------------------------------
  _pv_stage "$r" net.conf "gateway 10.20.30.40"
  _ps_scan "$r" warn; _ps_expect_pass "warn mode without a list (shape pass needs a list there)"
  _ps_scan "$r" off; _ps_expect_pass "off mode"
  _ps_scan "$r" bloc
  case "$_pv_out" in *"must be warn, block or off"*) _ps_i=1 ;; *) _ps_i=0 ;; esac
  if [ "$_pv_rc" = 1 ] && [ "$_ps_i" = 1 ]; then t_ok "blocks: a mistyped mode fails closed"
  else t_fail "blocks: a mistyped mode fails closed (rc=$_pv_rc, reason=$_ps_i)"; fi
  # git config sets the mode when the environment does not.
  ( cd "$r" && git config gitGuard.privateShapes block )
  _ps_scan "$r" ""; _ps_expect_block "mode from git config gitGuard.privateShapes" "private IPv4 address" 10.20.30.40
  _ps_scan "$r" warn; _ps_expect_pass "control: the environment beats git config"
  ( cd "$r" && git config --unset gitGuard.privateShapes )

  # --- the reviewed allowlist ----------------------------------------------------
  _pv_stage "$r" net.conf "gateway 10.20.30.40\npeer 100.100.7.8\nula fd12:3456:789a::1"
  _ps_allow "$r" "# reviewed exceptions\n10.20.30.40\n100.64.0.0/10  # tailnet range constant\nfd12:3456::/32"
  _ps_scan "$r" block; _ps_expect_pass "allowlisted literal, CGNAT CIDR member and ULA CIDR member"
  _pv_stage "$r" net.conf "gateway 10.20.30.41"
  _ps_allow "$r" "10.20.30.40\n100.64.0.0/10\nfd12:3456::/32"
  _ps_scan "$r" block; _ps_expect_block "control: a neighbour of an allowlisted literal" "private IPv4 address" 10.20.30.41
  _pv_stage "$r" net.conf "peer fd12:3457:789a::1"
  _ps_allow "$r" "fd12:3456::/32"
  _ps_scan "$r" block; _ps_expect_block "control: an address just outside an allowlisted IPv6 CIDR" "private (ULA) IPv6 address" fd12:3457:789a::1
  _pv_stage "$r" net.conf "gateway 10.20.30.40"
  _ps_allow "$r" "not-an-address\n10.20.30.40"
  _ps_scan "$r" block
  case "$_pv_out" in *"private-shapes-allow line 1 is not an IP address"*) _ps_w=1 ;; *) _ps_w=0 ;; esac
  if [ "$_pv_rc" = 0 ] && [ "$_ps_w" = 1 ]; then t_ok "an invalid allowlist line is reported by number and ignored"
  else t_fail "an invalid allowlist line is reported by number and ignored (rc=$_pv_rc, warned=$_ps_w)"; fi

  # A prefix length that splits a hex digit covers exactly its own addresses.
  _pv_stage "$r" net.conf "peer fd12:3456:7893::1"
  _ps_allow "$r" "fd12:3456:7890::/46"
  _ps_scan "$r" block; _ps_expect_pass "the last network inside an IPv6 /46"
  _pv_stage "$r" net.conf "peer fd12:3456:7894::1"
  _ps_allow "$r" "fd12:3456:7890::/46"
  _ps_scan "$r" block; _ps_expect_block "control: the first network outside that /46" "private (ULA) IPv6 address" fd12:3456:7894::1
  _pv_stage "$r" net.conf "peer fd12:3456::1"
  _ps_allow "$r" "FD12:3456:0:0:0:0:0:1"
  _ps_scan "$r" block; _ps_expect_pass "an IPv6 exception in another spelling"

  # An allowed MAC stops warning. Control: its neighbour still warns.
  _pv_stage "$r" net.conf "nic 02:42:ac:11:00:02\nnic 02:42:ac:11:00:03"
  _ps_allow "$r" "0242.ac11.0002"
  _ps_scan "$r" block
  case "$_pv_out" in *"net.conf:1 "*) _ps_w=0 ;; *"net.conf:2 has a MAC address"*) _ps_w=1 ;; *) _ps_w=0 ;; esac
  if [ "$_pv_rc" = 0 ] && [ "$_ps_w" = 1 ]; then t_ok "an allowed MAC is quiet and its neighbour warns"
  else t_fail "an allowed MAC is quiet and its neighbour warns (rc=$_pv_rc, right_line=$_ps_w)"; fi

  # The matcher remembers its decision for a repeated line. Every copy must
  # still block, with a list that holds neither line and with none at all.
  printf 'other\t198.51.100.99\n' > "$r.other"
  _pv_stage "$r" net.conf "gateway 10.20.30.40\ngateway 10.20.30.40\nlisted 198.51.100.99"
  _ps_scan "$r" block
  case "$_pv_out" in *"net.conf:1, not in"*"net.conf:2, not in"*) _ps_k=1 ;; *) _ps_k=0 ;; esac
  _pv_out="$(cd "$r" && GIT_GUARD_PRIVATE_VALUES_FILE="$r.other" GIT_GUARD_PRIVATE_SHAPES=block \
    sh "$GG_ROOT/hooks/common/secret_scan.sh" 2>&1)"
  _pv_rc=$?
  case "$_pv_out" in *"net.conf:1, not in"*"net.conf:2, not in"*"private value in net.conf:3 (other)"*) _ps_k=$((_ps_k + 1)) ;; esac
  if [ "$_pv_rc" = 1 ] && [ "$_ps_k" = 2 ]; then t_ok "blocks: a repeated line at each place, with and without a list"
  else t_fail "blocks: a repeated line at each place, with and without a list (rc=$_pv_rc, runs=$_ps_k)"; fi
  rm -f "$r.other"

  # Only the reviewed (staged) allowlist counts: a working-tree-only edit
  # exempts nothing. Control: the same file staged does exempt.
  _pv_stage "$r" net.conf "gateway 10.20.30.40"
  mkdir -p "$r/.git-guard"; printf '10.20.30.40\n' > "$r/.git-guard/private-shapes-allow"
  _ps_scan "$r" block; _ps_expect_block "an unstaged allowlist edit exempts nothing" "private IPv4 address" 10.20.30.40
  ( cd "$r" && git add -- .git-guard/private-shapes-allow ) >/dev/null 2>&1
  _ps_scan "$r" block; _ps_expect_pass "control: the same allowlist, staged"

  # --- pushed range ---------------------------------------------------------------
  _pv_stage "$r" pushed.conf "peer 100.100.7.8"
  c="$(_pv_commit "$r" "fixture: private address committed without hooks")" || t_fail "fixture commit"
  _ps_scan "$r" block --commits "$c"
  case "$_pv_out" in *"CGNAT/tailnet IPv4 address in pushed.conf:1, not in .git-guard/private-shapes-allow in commit $c"*) _ps_k=1 ;; *) _ps_k=0 ;; esac
  if [ "$_pv_rc" = 1 ] && [ "$_ps_k" = 1 ] && _pv_no_value 100.100.7.8; then t_ok "blocks: --commits names the commit, not the value"
  else t_fail "blocks: --commits names the commit, not the value (rc=$_pv_rc, located=$_ps_k)"; fi
  _pv_stage "$r" pushed.conf "peer 100.100.7.9"
  _ps_allow "$r" "100.64.0.0/10"
  c="$(_pv_commit "$r" "fixture: allowlisted in the same commit")" || t_fail "fixture commit"
  _ps_scan "$r" block --commits "$c"; _ps_expect_pass "--commits reads the allowlist from the pushed commit"

  # Each pushed commit answers to its own allowlist. An exception that the next
  # commit removes must not cover that commit, or it would be gone from the
  # final diff. Control: the same address passes while the exception is there.
  _pv_stage "$r" first.conf "gateway 10.20.30.40"
  _ps_allow "$r" "10.20.30.40"
  a="$(_pv_commit "$r" "fixture: exception and its address")" || t_fail "fixture commit"
  # Other text, or Git reports a rename and no added line.
  _pv_stage "$r" second.conf "the backup site still uses 10.20.30.40"
  _ps_allow "$r" "# none"
  b="$(_pv_commit "$r" "fixture: exception removed, address added again")" || t_fail "fixture commit"
  _ps_scan "$r" block --commits "$a"; _ps_expect_pass "control: the commit that holds the exception"
  for _ps_order in "$a $b" "$b $a"; do
    # shellcheck disable=SC2086  # two commit ids
    _ps_scan "$r" block --commits $_ps_order
    case "$_pv_out" in *first.conf*) _ps_k=0 ;; *"in second.conf:1, not in .git-guard/private-shapes-allow in commit $b"*) _ps_k=1 ;; *) _ps_k=0 ;; esac
    if [ "$_pv_rc" = 1 ] && [ "$_ps_k" = 1 ]; then t_ok "blocks: an exception covers only its own commit"
    else t_fail "blocks: an exception covers only its own commit (rc=$_pv_rc, right_commit=$_ps_k)"; fi
  done

  # 200 commits with a 1 KB allowlist hold more text than one environment
  # string may (128 KiB on Linux). fast-import builds them in one process.
  awk 'BEGIN {
    list = "10.20.30.40\n"; while (length(list) < 1000) list = list "# why this exception is fine\n"
    for (i = 1; i <= 200; i++) {
      printf "commit refs/heads/many\ncommitter T <t@example.invalid> %d +0000\ndata 1\nx\n", 1000000000 + i
      line = "gateway 10.20.30.4" (i == 77 ? "1" : "0") "\n"
      printf "M 100644 inline .git-guard/private-shapes-allow\ndata %d\n%s\n", length(list), list
      printf "M 100644 inline f%d.conf\ndata %d\n%s\n", i, length(line), line
    }
  }' | ( cd "$r" && git fast-import --quiet ) || t_fail "fixture: 200 commits"
  many="$(cd "$r" && git rev-list many | tr '\n' ' ')"
  bad="$(cd "$r" && git log --format=%H many -- f77.conf)"
  # shellcheck disable=SC2086  # commit ids
  _ps_scan "$r" block --commits $many
  if [ "$_pv_rc" = 1 ] && [ "$(printf '%s\n' "$_pv_out" | grep -c 'BLOCKED: private IPv4')" = 1 ]; then
    case "$_pv_out" in *"in commit $bad"*) t_ok "blocks: the one bad commit of 200" ;; *) t_fail "blocks: the one bad commit of 200 (wrong commit)" ;; esac
  else t_fail "blocks: the one bad commit of 200 (rc=$_pv_rc)"; fi
  # shellcheck disable=SC2046  # commit ids
  _ps_scan "$r" block --commits $(printf '%s' "$many" | sed "s/$bad//")
  _ps_expect_pass "control: the other 199 commits"

  rm -rf "$r/.git-guard"
  gg_rmrepo "$r"
  return 0
}
