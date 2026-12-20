#!/bin/sh
#
# git-guard tests -- private-values blind spots and the WARN-only shape pass.
#
# Why this exists: on 2026-12-10 a fork-doc scrub found two real values that
# exact whole-word matching (grep -w -F, and secret_scan.sh's matcher) missed:
#   * a listed MAC embedded as bare hex in a Linux interface name, enx<12 hex>;
#   * a listed subnet written in brace form, a.b.15{2,3,4,5}.0/24.
# secret_scan.sh now matches every MAC spelling (colon, hyphen, Cisco dotted,
# bare hex, the bare form also inside a longer token) and expands
# address-shaped brace groups before matching. It also WARNs, without
# blocking, about private-network-shaped values that are not in the list.
#
# Uses the _pv_* helpers and fixture values from 49-private-values.t.sh, which
# run.sh sources before this file. Documentation values only (RFC 5737,
# RFC 7042). The RFC 1918 / CGNAT / ULA / MAC values in the shape cases are
# generic examples that name no real host. Every negative case has a positive
# control on the same fixture.
#
# shellcheck disable=SC2154  # _pv_rc/_pv_out/_pv_mac are set by 49-private-values.t.sh

# _pv_expect_warn NAME KIND VALUE -- allowed (rc 0), a WARN names KIND at
# file:line, and no spelling of VALUE appears in the output.
_pv_expect_warn() {
  case "$_pv_out" in *"WARN: "*":1 has a $2 that is not in the private-values list"*) _pv_w=1 ;; *) _pv_w=0 ;; esac
  if _pv_no_value "$3"; then _pv_clean=1; else _pv_clean=0; fi
  if [ "$_pv_rc" = 0 ] && [ "$_pv_w" = 1 ] && [ "$_pv_clean" = 1 ]; then t_ok "warns: $1"
  else t_fail "warns: $1 (rc=$_pv_rc, warned=$_pv_w, value_absent=$_pv_clean)"; fi
}

# _pv_no_fragment VALUE -- true when no colon-separated group of VALUE that is
# four or more characters long appears in $_pv_out (any case). Shorter
# groups (db8, 0, 1) occur in ordinary text. Sets _pv_frag to the leaked group.
_pv_no_fragment() {
  _pv_lo="$(_pv_lower "$_pv_out")"
  for _pv_g in $(printf '%s' "$1" | tr ':' ' '); do
    [ "${#_pv_g}" -ge 4 ] || continue
    case "$_pv_lo" in *"$(_pv_lower "$_pv_g")"*) _pv_frag="$_pv_g"; return 1 ;; esac
  done
  return 0
}

# _pv_expect_quiet NAME -- allowed with no WARN and no BLOCK line at all.
_pv_expect_quiet() {
  if [ "$_pv_rc" = 0 ] && [ -z "$_pv_out" ]; then t_ok "quiet: $1"
  else t_fail "quiet: $1 (rc=$_pv_rc, output=$( [ -n "$_pv_out" ] && echo yes || echo no ))"; fi
}

t_case_private_values_shapes() {
  # Protects: listed MACs/subnets in the spellings that leaked on 2026-12-10,
  #   and a heads-up for unlisted private-network values.
  # Detects: enx<mac>/bare-hex/dotted MACs and brace-form subnets slipping past
  #   the exact matcher; shape warnings that block, print the value, fire on
  #   documentation values or fire with no list present.
  # Needs: git and a POSIX awk; no network.
  # Breadcrumb: hooks/common/secret_scan.sh machex/addmac/expand/shape.
  t_begin "50 secret_scan: private-values spellings, brace subnets, shape warnings"
  if ! have git; then t_skip "private values shapes: git absent"; return 0; fi

  r="$(gg_mktemp_repo)" || { t_fail "fixture repo"; return 1; }
  list="$r.list"
  {
    printf 'lab-router-mac\t%s\n' "$_pv_mac"
    printf 'lab-net\t198.51.100.0/24\n'
    printf 'bare-mac\t00005e005302\n'
  } > "$list"
  hex="$(_pv_lower "$_pv_mac" | tr -d ':')"

  # --- MAC spellings ---------------------------------------------------------
  _pv_stage "$r" net.conf "iface enx$hex inet dhcp"
  _pv_scan "$r" "$list"; _pv_expect_block "listed colon MAC inside an enx<hex> interface name" lab-router-mac "$_pv_mac"
  _pv_stage "$r" net.conf "iface enx00005e0053ff inet dhcp"
  _pv_scan "$r" "$list"
  if [ "$_pv_rc" = 0 ]; then t_ok "allows: control: enx name of an unlisted documentation MAC"
  else t_fail "allows: control: enx name of an unlisted documentation MAC (rc=$_pv_rc)"; fi

  _pv_stage "$r" net.conf "mac $(_pv_upper "$hex")"
  _pv_scan "$r" "$list"; _pv_expect_block "listed colon MAC written as bare hex" lab-router-mac "$_pv_mac"
  _pv_stage "$r" net.conf "mac 0000.5e00.5301"
  _pv_scan "$r" "$list"; _pv_expect_block "listed colon MAC written in Cisco dotted form" lab-router-mac "$_pv_mac"
  _pv_stage "$r" net.conf "mac 00:00:5e:00:53:02"
  _pv_scan "$r" "$list"; _pv_expect_block "MAC listed as bare hex, written with colons" bare-mac 00005e005302

  # Retain literal matching when a brace joins the address to adjacent text
  # or the bounded expansion does not reach the final alternative.
  _pv_stage "$r" routes.txt "routes{198.51.100.0/24,198.51.101.0/24}"
  _pv_scan "$r" "$list"; _pv_expect_block "literal subnet beside a brace boundary" lab-net 198.51.100.0/24
  prefix=$(awk 'BEGIN { for (i=0; i<256; i++) printf "1," }')
  _pv_stage "$r" routes.txt "route {${prefix}198.51.100.0/24}"
  _pv_scan "$r" "$list"; _pv_expect_block "literal after the expansion cap" lab-net 198.51.100.0/24

  # Mixed separators were already accepted by the original list parser.
  printf 'mixed-mac\t00-00:5e-00:53-03\n' >> "$list"
  for form in 00:00:5e:00:53:03 00-00-5e-00-53-03 00-00:5e-00:53-03; do
    _pv_stage "$r" net.conf "mac $form"
    _pv_scan "$r" "$list"; _pv_expect_block "mixed list entry, spelling $form" mixed-mac "$form"
  done

  # --- brace-form subnets ----------------------------------------------------
  _pv_stage "$r" routes.txt "route 198.51.10{0,1}.0/24 via lan"
  _pv_scan "$r" "$list"; _pv_expect_block "listed subnet inside a brace list" lab-net 198.51.100.0/24
  _pv_stage "$r" routes.txt "route 198.51.{99..101}.0/24 via lan"
  _pv_scan "$r" "$list"; _pv_expect_block "listed subnet inside a numeric brace range" lab-net 198.51.100.0/24
  _pv_stage "$r" routes.txt "route 198.51.10{1,2}.0/24 via lan"
  _pv_scan "$r" "$list"; _pv_expect_quiet "control: brace list that does not include the listed subnet"
  _pv_stage "$r" routes.txt 'cfg = {"a": 1, "b": "198.51.100"}'
  _pv_scan "$r" "$list"; _pv_expect_quiet "JSON braces are not expanded, and a partial address is no match"

  # A pathological brace line must finish (capped expansion), not hang.
  _pv_stage "$r" routes.txt "x {0..9}{0..9}{0..9}{0..9}{0..9}{0..9}{0..9}{0..9}{0..9} 198.51.100.0/24"
  _pv_scan "$r" "$list"; _pv_expect_block "capped expansion still finds a plain listed value" lab-net 198.51.100.0/24

  # Unlisted host forms should warn even when compression starts at the first
  # separator. Bare network constants and malformed text must stay quiet.
  for addr in fd12::1 fc00::7; do
    _pv_stage "$r" lan.conf "peer [$addr]"
    _pv_scan "$r" "$list"; _pv_expect_warn "compressed ULA" "private (ULA) IPv6 address" "$addr"
  done
  for addr in fe80::1 fe80:0:0:0:1:2:3:4; do
    _pv_stage "$r" lan.conf "peer $addr%eth0"
    _pv_scan "$r" "$list"; _pv_expect_warn "link-local host" "IPv6 link-local address with an interface ID" "$addr"
  done
  _pv_stage "$r" lan.conf "fc00::/7 fd00::/8 fe80::/10 fe80:0:0:0:0:0:0:0 fd12:3:4"
  _pv_scan "$r" "$list"; _pv_expect_quiet "network prefixes, zero host and incomplete IPv6"

  # --- shape warnings (list present, value not listed) -----------------------
  _pv_stage "$r" lan.conf "gateway 10.20.30.40"
  _pv_scan "$r" "$list"; _pv_expect_warn "RFC 1918 10/8 address" "private IPv4 address" 10.20.30.40
  _pv_stage "$r" lan.conf "gateway 172.20.0.1"
  _pv_scan "$r" "$list"; _pv_expect_warn "RFC 1918 172.16/12 address" "private IPv4 address" 172.20.0.1
  _pv_stage "$r" lan.conf "peer 100.100.7.8"
  _pv_scan "$r" "$list"; _pv_expect_warn "CGNAT/tailnet address" "CGNAT/tailnet IPv4 address" 100.100.7.8
  _pv_stage "$r" lan.conf "peer fd12:3456:789a::1"
  _pv_scan "$r" "$list"; _pv_expect_warn "ULA IPv6 address" "private (ULA) IPv6 address" fd12:3456:789a::1
  _pv_stage "$r" lan.conf "nic 02:42:ac:11:00:02"
  _pv_scan "$r" "$list"; _pv_expect_warn "unlisted MAC address" "MAC address" 02:42:ac:11:00:02
  _pv_stage "$r" lan.conf "iface enx0242ac110002 up"
  _pv_scan "$r" "$list"; _pv_expect_warn "unlisted enx<mac> interface" "MAC-named interface (enx/wlx)" 0242ac110002

  # Controls: documentation values, out-of-range lookalikes, the bare range
  # networks and a 16-pair fingerprint stay quiet.
  _pv_stage "$r" lan.conf "doc 192.0.2.5 and 00:00:5e:00:53:10 and 2001:db8::1"
  _pv_scan "$r" "$list"; _pv_expect_quiet "control: documentation values"
  _pv_stage "$r" lan.conf "public 100.128.0.1, 172.32.0.1, ranges 10.0.0.0/8 192.168.0.0/16, ver 1.10.0.1.2"
  _pv_scan "$r" "$list"; _pv_expect_quiet "control: out-of-range lookalikes and bare range networks"
  _pv_stage "$r" lan.conf "md5 aa:bb:cc:dd:ee:ff:00:11:22:33:44:55:66:77:88:99"
  _pv_scan "$r" "$list"; _pv_expect_quiet "control: a 16-pair fingerprint is not a MAC"

  # The shape pass runs only where a list exists, like the rest of the check.
  _pv_stage "$r" lan.conf "gateway 10.20.30.40"
  _pv_scan "$r" "$r.no-such-list"; _pv_expect_quiet "no list: no shape warnings"
  _pv_scan "$r" "$list"; _pv_expect_warn "control: same line warns with the list present" "private IPv4 address" 10.20.30.40

  # --- IPv6 values never leak as fragments ----------------------------------
  # 2026-12-11: a sibling scan script split `path:line:label` records on every
  # colon and printed part of an IPv6 value where the label belonged. Here the
  # list splits at the first TAB and reports print only path, line, label or
  # kind, so no colon-separated group of a value may reach stdout or stderr.
  # Values are RFC 3849 documentation addresses with distinctive groups.
  v6list="$r.v6list"
  {
    printf 'lab-v6\t2001:db8:abcd:ef01::beef\n'
    printf '2001:db8:abcd:ef02::cafe\n'
    printf 'lab-ll\tfe80::\n'
  } > "$v6list"
  _pv_stage "$r" v6.conf "peer 2001:db8:abcd:ef01::beef"
  _pv_scan "$r" "$v6list"; _pv_expect_block "IPv6 entry with a TAB label" lab-v6 2001:db8:abcd:ef01::beef
  if _pv_no_fragment 2001:db8:abcd:ef01::beef; then t_ok "no fragment of a labelled IPv6 value in the output"
  else t_fail "no fragment of a labelled IPv6 value in the output (found: $_pv_frag)"; fi
  _pv_stage "$r" v6.conf "peer 2001:db8:abcd:ef02::cafe"
  _pv_scan "$r" "$v6list"; _pv_expect_block "bare IPv6 entry (no TAB)" "private-values line 2" 2001:db8:abcd:ef02::cafe
  if _pv_no_fragment 2001:db8:abcd:ef02::cafe; then t_ok "no fragment of a bare IPv6 value in the output"
  else t_fail "no fragment of a bare IPv6 value in the output (found: $_pv_frag)"; fi
  _pv_stage "$r" v6.conf "peer fd12:3456:789a:bcde::1"
  _pv_scan "$r" "$v6list"; _pv_expect_warn "unlisted ULA in a run with IPv6 entries" "private (ULA) IPv6 address" fd12:3456:789a:bcde::1
  if _pv_no_fragment fd12:3456:789a:bcde::1; then t_ok "no fragment of a shape-warned IPv6 value in the output"
  else t_fail "no fragment of a shape-warned IPv6 value in the output (found: $_pv_frag)"; fi
  # Positive control for the fragment check itself: it must fire on output
  # that does carry a group.
  _pv_saved="$_pv_out"; _pv_out="git-guard BLOCKED: private value in v6.conf:1 (ef01)."
  if _pv_no_fragment 2001:db8:abcd:ef01::beef; then t_fail "control: the fragment check detects a leaked group"
  else t_ok "control: the fragment check detects a leaked group"; fi
  _pv_out="$_pv_saved"
  rm -f "$v6list"

  gg_rmrepo "$r"
  return 0
}
