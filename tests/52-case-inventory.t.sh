#!/bin/sh

# Protects: a green suite runs each registered test exactly once.
# Detects: silent shadowing, repeated registrations, omitted tests and
# stale names, including when a caller filters to one unrelated case.
# Needs: POSIX awk, two temporary fixtures and the suite helpers.
# Breadcrumb: tests/run.sh gg_check_cases and docs/QA_TOOLING.md.
t_case_registration() {
  t_begin "52 test inventory and duplicate selectors"
  reg_a="$GG_T_TMPROOT/first fixture"
  reg_b="$GG_T_TMPROOT/second fixture"
  printf '%s\n' 't_case_alpha() { :; }' > "$reg_a"
  printf '%s\n' '# t_case_unused() { :; }' 't_case_beta () { :; }' > "$reg_b"
  reg_list='t_case_beta
t_case_alpha'
  if gg_check_cases "$reg_list" "$reg_a" "$reg_b"; then
    t_ok "one registration per definition across files in any order"
  else t_fail "valid test inventory rejected"; fi

  _reg_reject "duplicate registration" "$reg_list t_case_beta" "$reg_a" "$reg_b"
  _reg_reject "NOT in GG_CASES" "t_case_alpha" "$reg_a" "$reg_b"
  _reg_reject "missing test function: t_case_beta" "$reg_list" "$reg_a"
  printf '%s\n' 't_case_alpha() { :; }' >> "$reg_b"
  _reg_reject "duplicate definition of t_case_alpha" "$reg_list" "$reg_a" "$reg_b"
  if gg_check_cases "t_case_alpha" "$reg_a" "$GG_T_TMPROOT/absent-case-file" 2>/dev/null; then
    t_fail "inventory read error went unnoticed"
  else t_ok "unreadable inventory fails closed"; fi
}

_reg_reject() {
  reg_expected=$1
  shift
  if reg_error=$(gg_check_cases "$@" 2>&1); then
    t_fail "inventory accepted $reg_expected"
  else
    case "$reg_error" in
      *"$reg_expected"*) t_ok "inventory rejects $reg_expected" ;;
      *) t_fail "wrong reason for $reg_expected ($reg_error)" ;;
    esac
  fi
}
