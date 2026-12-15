#!/bin/sh
#
# git-guard pre-push pass cache — opt-in, per worktree, downstream gate only.
#
# Why: a repo's pre-push gate (lefthook, pre-commit or .git-guard/pre-push.local)
# can take minutes; stm32n6570's unit suite took 10-18 minutes on a loaded bench
# host on 2026-11-29. A push the remote then refused (non-fast-forward, network,
# auth), or a second push of the same commit, ran the whole gate again for the
# same tree. This file lets such a retry skip ONLY that downstream gate, and
# only when nothing it could have tested has changed.
#
# Off unless enabled: `git config gitGuard.prepushCache true` (repo or global),
# or GIT_GUARD_PREPUSH_CACHE=1 for one push. GIT_GUARD_PREPUSH_CACHE=0 forces it
# off. Everything else in hooks/pre-push (LFS, identity, preserve/*, the
# pushed-range secret scan, hygiene, the quality mandate) runs on every push.
#
# A cached pass is used only when ALL of these hold:
#   * the worktree is clean (no staged, unstaged, untracked, or submodule
#     change, overriding submodule.<name>.ignore, and no assume-unchanged or
#     skip-worktree index flags in the repo or any initialized submodule;
#     ignored files do not count, so the key cannot see build outputs: see the
#     salt);
#   * every ref the push publishes has HEAD's tree, so the gate that ran in
#     this worktree tested exactly what is being published;
#   * the downstream provider is validated as runnable and its raw files hash
#     cleanly (--no-filters), and repository resolution matches the pushed
#     repository;
#   * no LEFTHOOK_* variable is set and no lefthook config or lefthook-local
#     file declares `extends` or `remotes`: those inputs live outside the tree,
#     so such a push is never cached (hooks/pre-push git_guard_provider_id);
#   * a record exists for the key, written only after the same gate exited 0
#     and post-gate revalidation reproduced the exact same key, and is younger
#     than gitGuard.prepushCacheTtlMinutes (default 1440).
# The key hashes: HEAD's commit and tree, the raw on-disk tracked worktree
# content digest (--no-filters, so Git clean filters cannot hide tracked edits
# from git status), this worktree's path, git-guard's VERSION, the push remote
# name and URL, the exact ref transaction stream (local ref, local commit,
# remote ref, previous remote tip), the provider identity (its kind plus
# verified raw content hashes of the hook file or config, any lefthook-local
# overrides and the lefthook version, and a hash of the command-scope Git
# config: GIT_CONFIG_PARAMETERS, the GIT_CONFIG_COUNT pairs and the
# GIT_CONFIG_GLOBAL/SYSTEM/NOSYSTEM variables), the recursive submodule checkout state
# (initialized vs uninitialized, each gitlink SHA and path, plus each
# initialized submodule's raw tracked worktree content digest) and
# GIT_GUARD_PREPUSH_CACHE_SALT, which a repo can set to anything else its gate
# depends on (a toolchain version, a lockfile hash). Only an identical retry of
# the same push transaction hits; a failed gate is never recorded. Records live
# in <git-common-dir>/git-guard/prepush-pass/<key>.
#
# Subcommands (all print nothing on stdout except `key`):
#   enabled                                     exit 0 when the cache is on
#   key REFLIST PROVIDER [REMOTE] [REMOTE_URL]  print the key, or exit 1 when
#                                               this push is not eligible
#   hit KEY                                     exit 0 when a fresh pass exists
#   record KEY                                  record a pass (best effort, 0)
#
# Reference: docs/QA_TOOLING.md "Pre-push pass cache".

set -u

gg_pc_say() { printf '%s\n' "$*" >&2; }

gg_pc_enabled() {
  case "${GIT_GUARD_PREPUSH_CACHE:-}" in
    0|false|off|no) return 1 ;;
    1|true|on|yes) return 0 ;;
  esac
  [ "$(git config --bool --get gitGuard.prepushCache 2>/dev/null)" = "true" ]
}

gg_pc_dir() {
  _gcd="$(git rev-parse --git-common-dir 2>/dev/null)" || return 1
  [ -n "$_gcd" ] || return 1
  printf '%s/git-guard/prepush-pass' "$_gcd"
}

gg_pc_ttl_seconds() {
  _ttl="$(git config --int --get gitGuard.prepushCacheTtlMinutes 2>/dev/null)" || _ttl=1440
  case "$_ttl" in ''|*[!0-9]*) _ttl=1440 ;; esac
  printf '%s' "$((_ttl * 60))"
}

gg_pc_now() { date +%s; }

# gg_pc_scrub_git_env — clear the same Git repo/index/object-store env vars
# that hooks/pre-push's git_guard_scrubbed clears before invoking a provider
# (keeping GIT_CONFIG_PARAMETERS and GIT_CONFIG_COUNT). Call only in a subshell.
gg_pc_scrub_git_env() {
  _local_vars="$(git rev-parse --local-env-vars 2>/dev/null)" || return 1
  [ -n "$_local_vars" ] || return 1
  # shellcheck disable=SC2086  # word-split list of Git env var names
  for _gv in $_local_vars; do
    case "$_gv" in
      GIT_CONFIG_PARAMETERS|GIT_CONFIG_COUNT) ;;
      *) unset "$_gv" ;;
    esac
  done
}

# gg_pc_worktree_content_digest — hash the index path/mode listing together
# with the raw on-disk bytes (--no-filters) of every tracked regular file in
# the current repository (CWD must be the repo root in a scrubbed Git env),
# printing one hex digest on stdout. Clean filters (filter.<name>.clean /
# .process), ident, working-tree-encoding and CRLF rules can keep `git status`
# clean while tracked source on disk differs; hashing raw bytes binds cache
# reuse and post-gate revalidation to the actual files the gate reads. Fails
# closed on any unreadable index, unmerged/unknown entry, missing/unhashable
# file, or output count mismatch.
gg_pc_worktree_content_digest() (
  _ls_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-idx.XXXXXX" 2>/dev/null)" || exit 1
  _paths_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-paths.XXXXXX" 2>/dev/null)" || {
    rm -f "$_ls_tmp"
    exit 1
  }
  _oids_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-oids.XXXXXX" 2>/dev/null)" || {
    rm -f "$_ls_tmp" "$_paths_tmp"
    exit 1
  }
  trap 'rm -f "$_ls_tmp" "$_paths_tmp" "$_oids_tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  git -c core.quotePath=true ls-files -s > "$_ls_tmp" 2>/dev/null || exit 1
  awk -F '\t' '
    BEGIN { bad = 0 }
    {
      if (NF != 2 || $2 == "") { bad = 1; exit 1 }
      if ($1 ~ /^(100644|100755) [0-9a-f]+ 0$/) {
        print $2
      } else if ($1 ~ /^(120000|160000) [0-9a-f]+ 0$/) {
        # Symlinks and gitlinks never pass through clean filters; gitlinks
        # are validated and hashed recursively by gg_pc_submodule_state.
      } else {
        bad = 1; exit 1
      }
    }
    END { if (bad) exit 1 }
  ' "$_ls_tmp" > "$_paths_tmp" 2>/dev/null || exit 1

  if [ -s "$_paths_tmp" ]; then
    git hash-object --no-filters --stdin-paths < "$_paths_tmp" > "$_oids_tmp" 2>/dev/null || exit 1
    _want_n="$(wc -l < "$_paths_tmp" 2>/dev/null | tr -d '[:space:]')" || exit 1
    case "$_want_n" in ''|*[!0-9]*) exit 1 ;; esac
    awk -v want="$_want_n" '
      BEGIN { bad = 0; n = 0 }
      {
        if ($0 !~ /^[0-9a-f]+$/ || length($0) < 40) { bad = 1; exit 1 }
        n++
      }
      END { if (bad || n != (want + 0)) exit 1 }
    ' "$_oids_tmp" 2>/dev/null || exit 1
  else
    : > "$_oids_tmp" || exit 1
  fi

  _digest="$({
    printf 'ls-files\n'
    cat "$_ls_tmp"
    printf 'raw-oids\n'
    cat "$_oids_tmp"
  } | git hash-object --no-filters --stdin 2>/dev/null)" || exit 1
  case "$_digest" in ''|*[!0-9a-f]*) exit 1 ;; esac
  printf '%s\n' "$_digest"
)

# gg_pc_provider_context_clean TOP CALLER_GIT_DIR HEAD_COMMIT HEAD_TREE —
# verify that under the exact scrubbed environment providers execute in
# (hooks/pre-push's git_guard_scrubbed: cd TOP with GIT_INDEX_FILE, GIT_DIR,
# GIT_WORK_TREE, etc. unset), Git resolves the same physical repository and
# HEAD, has a completely clean default index/worktree, and has no hidden index
# flags (assume-unchanged / skip-worktree) in the default index, then print the
# raw tracked worktree content digest on stdout.
gg_pc_provider_context_clean() (
  _pc_top="$1"; _pc_caller_gd="$2"; _pc_head="$3"; _pc_tree="$4"
  _want_gd="$(cd "$_pc_caller_gd" 2>/dev/null && pwd -P)" || exit 1
  [ -n "$_want_gd" ] || exit 1
  gg_pc_scrub_git_env || exit 1
  cd "$_pc_top" >/dev/null 2>&1 || exit 1
  _cdup="$(git rev-parse --show-cdup 2>/dev/null)" || exit 1
  [ -z "$_cdup" ] || exit 1
  _seen_gd="$(git rev-parse --absolute-git-dir 2>/dev/null)" || exit 1
  _got_gd="$(cd "$_seen_gd" 2>/dev/null && pwd -P)" || exit 1
  [ "$_got_gd" = "$_want_gd" ] || exit 1
  _prov_head="$(git rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || exit 1
  [ "$_prov_head" = "$_pc_head" ] || exit 1
  _prov_tree="$(git rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null)" || exit 1
  [ "$_prov_tree" = "$_pc_tree" ] || exit 1
  _prov_status="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none 2>/dev/null)" || exit 1
  [ -z "$_prov_status" ] || exit 1
  gg_pc_no_hidden_index_flags_repo "$_pc_top" || exit 1
  gg_pc_worktree_content_digest || exit 1
)

# gg_pc_no_hidden_index_flags_repo REPO — exit 0 only when every index entry in
# REPO has a plain cached flag (`H `). `git status` honors assume-unchanged and
# skip-worktree, which could otherwise let a gate pass against substituted
# worktree source and cache that pass for HEAD.
gg_pc_no_hidden_index_flags_repo() {
  _nh_repo="$1"
  _ls_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-ls.XXXXXX" 2>/dev/null)" || return 1
  if ! git -C "$_nh_repo" -c core.quotePath=true ls-files -v > "$_ls_tmp" 2>/dev/null; then
    rm -f "$_ls_tmp"
    return 1
  fi
  grep -qv '^H ' "$_ls_tmp" 2>/dev/null
  _grc=$?
  rm -f "$_ls_tmp"
  [ "$_grc" -eq 1 ]
}

# gg_pc_submodule_state REPO TREE PREFIX DEPTH — inspect every gitlink in TREE
# recursively, verify initialized submodules are clean, synced to their gitlink
# commit, free of hidden index flags and free of in-progress Git operations,
# hash each initialized submodule's raw tracked worktree bytes (--no-filters),
# and emit deterministic `init <sha> <digest> <path>` / `uninit <sha> <path>`
# lines on stdout. Subshell body keeps each recursion level's variables and
# traps private.
gg_pc_submodule_state() (
  _sm_repo="$1"; _sm_tree="$2"; _sm_prefix="$3"; _sm_depth="$4"
  [ "$_sm_depth" -lt 16 ] || exit 1
  _tree_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-tree.XXXXXX" 2>/dev/null)" || exit 1
  _links_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-links.XXXXXX" 2>/dev/null)" || {
    rm -f "$_tree_tmp"
    exit 1
  }
  trap 'rm -f "$_tree_tmp" "$_links_tmp"' EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM

  git -C "$_sm_repo" -c core.quotePath=true ls-tree -r "$_sm_tree" > "$_tree_tmp" 2>/dev/null || exit 1
  grep '^160000 ' "$_tree_tmp" > "$_links_tmp" 2>/dev/null
  _grc=$?
  if [ "$_grc" -eq 1 ]; then
    exit 0
  elif [ "$_grc" -ne 0 ]; then
    exit 1
  fi

  _tab="$(printf '\t')"
  _read_any=0
  while IFS= read -r _line; do
    _read_any=1
    _rest="${_line#* }"; _rest="${_rest#* }"
    _sha="${_rest%%"$_tab"*}"; _path="${_rest#*"$_tab"}"
    [ "$_sha" != "$_rest" ] || exit 1
    case "$_sha" in ''|*[!0-9a-f]*) exit 1 ;; esac
    case "$_path" in ''|\"*) exit 1 ;; esac
    _shown="${_sm_prefix}${_path}"
    _sub="${_sm_repo}/${_path}"
    if [ ! -e "$_sub/.git" ] && [ ! -L "$_sub/.git" ]; then
      # Uninitialized submodule: directory must be present, non-symlink, empty.
      [ ! -L "$_sub" ] && [ -d "$_sub" ] || exit 1
      for _entry in "$_sub"/* "$_sub"/.[!.]* "$_sub"/..?*; do
        if [ -e "$_entry" ] || [ -L "$_entry" ]; then
          exit 1
        fi
      done
      printf 'uninit %s %s\n' "$_sha" "$_shown" || exit 1
      continue
    fi
    (
      gg_pc_scrub_git_env || exit 1
      cd "$_sub" >/dev/null 2>&1 || exit 1
      _cdup="$(git rev-parse --show-cdup 2>/dev/null)" || exit 1
      [ -z "$_cdup" ] || exit 1
      _actual="$(git rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || exit 1
      [ "$_actual" = "$_sha" ] || exit 1
      _sub_tree="$(git rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null)" || exit 1
      [ -n "$_sub_tree" ] || exit 1
      for _op in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD rebase-merge rebase-apply; do
        _op_path="$(git rev-parse --git-path "$_op" 2>/dev/null)" || exit 1
        [ ! -e "$_op_path" ] || exit 1
      done
      _sub_status="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none 2>/dev/null)" || exit 1
      [ -z "$_sub_status" ] || exit 1
      gg_pc_no_hidden_index_flags_repo "$_sub" || exit 1
      _sub_digest="$(gg_pc_worktree_content_digest)" || exit 1
      case "$_sub_digest" in ''|*[!0-9a-f]*) exit 1 ;; esac
      printf 'init %s %s %s\n' "$_sha" "$_sub_digest" "$_shown" || exit 1
      gg_pc_submodule_state "$_sub" "$_sub_tree" "$_shown/" $((_sm_depth + 1)) || exit 1
    ) || exit 1
  done < "$_links_tmp"
  if [ -s "$_links_tmp" ] && [ "$_read_any" != 1 ]; then
    exit 1
  fi
  exit 0
)

# gg_pc_key REFLIST PROVIDER [REMOTE] [REMOTE_URL] — the cache key, or exit 1.
gg_pc_key() {
  _refs="${1:-}"; _provider="${2:-}"; _remote_name="${3:-}"; _remote_url="${4:-}"
  [ -n "$_provider" ] && [ -n "$_refs" ] && [ -f "$_refs" ] || return 1
  _head_commit="$(git rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || return 1
  [ -n "$_head_commit" ] || return 1
  _head_tree="$(git rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null)" || return 1
  [ -n "$_head_tree" ] || return 1
  _top="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  [ -n "$_top" ] || return 1
  _caller_git_dir="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  [ -n "$_caller_git_dir" ] || return 1
  # Clean worktree, untracked files and submodules included (never honor
  # submodule.<name>.ignore=all), and no assume-unchanged / skip-worktree index
  # flags hiding tracked edits — checked in BOTH the caller's environment and
  # the scrubbed provider environment (where hooks/pre-push unsets
  # GIT_INDEX_FILE et al.). A status or index listing that cannot be read is
  # not clean.
  _status="$(git status --porcelain=v1 --untracked-files=all --ignore-submodules=none 2>/dev/null)" || return 1
  [ -z "$_status" ] || return 1
  gg_pc_no_hidden_index_flags_repo "$_top" || return 1
  _content_digest="$(gg_pc_provider_context_clean "$_top" "$_caller_git_dir" "$_head_commit" "$_head_tree")" || return 1
  case "$_content_digest" in ''|*[!0-9a-f]*) return 1 ;; esac
  _published=0
  _tx=""
  _nl='
'
  while read -r _lref _lsha _rref _rsha _more; do
    [ -n "${_lref:-}" ] || [ -n "${_lsha:-}" ] || continue
    [ -n "${_lref:-}" ] && [ -n "${_lsha:-}" ] && [ -n "${_rref:-}" ] && [ -n "${_rsha:-}" ] || return 1
    [ -z "${_more:-}" ] || return 1
    _tx="${_tx}${_lref} ${_lsha} ${_rref} ${_rsha}${_nl}"
    case "$_lsha" in *[!0]*) : ;; *) continue ;; esac   # a deletion publishes nothing
    _tree="$(git rev-parse --verify --quiet "${_lsha}^{tree}" 2>/dev/null)" || return 1
    [ "$_tree" = "$_head_tree" ] || return 1
    _published=1
  done < "$_refs"
  [ "$_published" = 1 ] || return 1
  _sub_tmp="$(mktemp "${TMPDIR:-/tmp}/git-guard-ppc-sub.XXXXXX" 2>/dev/null)" || return 1
  if ! ( gg_pc_scrub_git_env || exit 1; gg_pc_submodule_state "$_top" "$_head_tree" "" 0 ) > "$_sub_tmp"; then
    rm -f "$_sub_tmp"
    return 1
  fi
  _version="$(cat "$(dirname "$0")/../../VERSION" 2>/dev/null)" || _version=unknown
  _key="$({
    printf 'git-guard-prepush-pass/v4\nhead %s\ntree %s\ncontent %s\nworktree %s\nversion %s\nremote %s\nurl %s\nprovider %s\nsalt %s\nsubmodules\n' \
      "$_head_commit" "$_head_tree" "$_content_digest" "$_top" "$_version" "$_remote_name" "$_remote_url" "$_provider" "${GIT_GUARD_PREPUSH_CACHE_SALT:-}"
    cat "$_sub_tmp"
    printf 'refs\n%s' "$_tx"
  } | git hash-object --no-filters --stdin 2>/dev/null)" || { rm -f "$_sub_tmp"; return 1; }
  rm -f "$_sub_tmp"
  case "$_key" in ''|*[!0-9a-f]*) return 1 ;; esac
  printf '%s\n' "$_key"
}

gg_pc_hit() {
  _key="${1:-}"
  case "$_key" in ''|*[!0-9a-f]*) return 1 ;; esac
  _dir="$(gg_pc_dir)" || return 1
  [ -f "$_dir/$_key" ] || return 1
  _at="$(sed -n 's/^passed_at //p' "$_dir/$_key" 2>/dev/null | head -n1)"
  case "$_at" in ''|*[!0-9]*) return 1 ;; esac
  _age=$(( $(gg_pc_now) - _at ))
  [ "$_age" -ge 0 ] && [ "$_age" -le "$(gg_pc_ttl_seconds)" ] || return 1
  gg_pc_say "git-guard pre-push: downstream gate skipped: this clean tree passed it $((_age / 60)) min ago in this worktree (gitGuard.prepushCache; GIT_GUARD_PREPUSH_CACHE=0 runs it again)."
  return 0
}

gg_pc_record() {
  _key="${1:-}"
  case "$_key" in ''|*[!0-9a-f]*) return 0 ;; esac
  _dir="$(gg_pc_dir)" || return 0
  mkdir -p "$_dir" 2>/dev/null || return 0
  _now="$(gg_pc_now)"
  _ttl="$(gg_pc_ttl_seconds)"
  # Expire old records so the directory stays small.
  for _f in "$_dir"/*; do
    [ -f "$_f" ] || continue
    _at="$(sed -n 's/^passed_at //p' "$_f" 2>/dev/null | head -n1)"
    case "$_at" in ''|*[!0-9]*) rm -f "$_f"; continue ;; esac
    [ $((_now - _at)) -le "$_ttl" ] || rm -f "$_f"
  done
  _tmp="$_dir/.$_key.$$"
  if printf 'passed_at %s\ntree %s\n' "$_now" "$(git rev-parse --verify --quiet 'HEAD^{tree}' 2>/dev/null)" > "$_tmp" 2>/dev/null; then
    mv -f "$_tmp" "$_dir/$_key" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
  else
    rm -f "$_tmp" 2>/dev/null
  fi
  return 0
}

case "${1:-}" in
  enabled) gg_pc_enabled ;;
  key) shift; gg_pc_key "$@" ;;
  hit) shift; gg_pc_hit "$@" ;;
  record) shift; gg_pc_record "$@" ;;
  *) gg_pc_say "usage: prepush_cache.sh enabled | key REFLIST PROVIDER | hit KEY | record KEY"; exit 2 ;;
esac
