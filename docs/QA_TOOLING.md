# QA_TOOLING.md — Account-wide git QA subsystem (canonical reference)

> The single source of truth for the **git-guard QA layer (subsystem A)**: the
> broad, language-gated, configurable, blocking-on-real-errors quality gate
> composed into the GLOBAL `~/.git-hooks` chain. If a check fires unexpectedly,
> if a commit is blocked, or if you need to add/extend a rule — start here.
>
> Companion docs: [`~/.agents/GIT_COMMIT_SAFETY.md`](GIT_COMMIT_SAFETY.md)
> (commit-safety doctrine / IRON RULES) and [`PLAN.md`](../PLAN.md) (at the
> root of the git-guard checkout or release tree, not beside `~/.agents`: the
> severable-engine architecture and staged rollout plan, which superseded §3 of
> the earlier, no-longer-published VIGIL partition plan). See `git log` for
> this file's revision history.
>
> **Since PR-4:** `~/.git-hooks` resolves through `~/.local/share/git-guard/current`
> to an IMMUTABLE, `git archive`-materialized version dir, not git-guard's live
> working checkout. A `git checkout`/WIP edit in the git-guard checkout no
> longer changes anyone's installed hooks — see the README "Quick start" and
> `install.sh`'s header comment for the mechanism (`git-guard install` /
> `git-guard update --to <tag>`).
>
> **Since the PR-4 follow-up:** `hooks/pre-commit` and `qa_gate.sh` resolve
> their own directory with `pwd -P` (physical) ONCE at entry and reuse that
> resolved path for every `common/*.sh` they dispatch to — so a single hook
> invocation is pinned to whichever version was `current` when it STARTED,
> even if a concurrent `git-guard update --to <tag>` re-points `current`
> mid-invocation. An unknown/misspelled `.qa-gate.conf` key is now also a
> hard, blocking error (see §5), and `install.sh`/`update` give a clear error
> when run from an installed archive instead of `.git-guard`'s live checkout.

---

## 1. Architecture — how a commit flows through the hooks

The active `core.hooksPath` chooses the entry point. A repository override
(`.githooks`, for example) remains its own authority; the global chain does not
replace it or automatically dispatch a separate `.pre-commit-config.yaml`.

```text
GLOBAL ~/.git-hooks/pre-commit
  secret scan -> reserved paths -> preserve exemption -> qa_gate
  -> branch/staging warnings -> one downstream provider

GLOBAL ~/.git-hooks/pre-push
  LFS upload -> identity -> preserve exemption -> backlog hygiene
  -> one downstream provider with original remote arguments/ref stdin

Provider precedence
  explicit downstream -> executable .git-guard/<hook>.local
  -> declared lefthook configuration -> declared pre-commit configuration
```

A PATH-only lefthook does not replace a declared pre-commit framework. A repo
with no downstream declaration stays unaffected. Missing configured tools refuse
loudly; provider errors propagate. Repositories with their own hooks keep their
QA semantics (including intentional git-guard QA disabling), and this change does
not enable or rewrite them. Post-commit identity and Agent trailer handling stay
separate from software QA provider selection.

### Partial-staging warning

The [pre-commit hook](../hooks/pre-commit) compares Git's complete path
lines byte-for-byte in one pass and prints the overlapping paths in staged
order. Git quotes embedded newlines. Spaces and shell metacharacters stay on
their original path line. The advisory stays quiet if a diff is empty or the
diff or comparison fails.

The `t_case_gate_controls` [partial-staging cases](../tests/28-gate-controls.t.sh)
check the exact warning path, disjoint edits, empty diffs and partial output
from a failed diff or comparison. The changed selector is **UNREVIEWED**
pending independent review. SHA-256 of the test file is
`677c26dbd1d59f763549ff8fa17cce3a894cfca5aa636c75ddb7fff23b3977df`.
SHA-256 of the hook is
`8f82d6d3c7732b9db572cf4562ea6d374e7aa431a4cde9412a58593296e04aad`.

### Scanner startup and debug timing

The [QA gate](../hooks/common/qa_gate.sh) checks the scanner identity only
when ast-grep is enabled and at least one staged path matches its file types.
It still checks `sg --version` before trusting that name and falls back to
`ast-grep` because Linux also ships an unrelated `sg`. Set `QA_DEBUG=1`
to time the gate and see why it skipped a scan.

Run `sh tests/run.sh qa_gate_process_count` to check the
[process log](../tests/47-qa-gate-process-count.t.sh) for a README-only
commit, an enabled source scan with both names unavailable, and a disabled
scan. The [review record](QA_PROBE_REVIEW.json) includes Git Bash timings.

### Checking the test inventory

The [test runner](../tests/run.sh) checks the full inventory even for a
filtered run. Give each test a unique `t_case_name` and list it once in
`GG_CASES`. Write each declaration on its own line starting with the name,
as in `t_case_name() {`. The check reads declarations one line at a time.
Avoid a second definition after a semicolon or a literal declaration in a
here-document. Quote fixture text as in the
[registration tests](../tests/52-case-inventory.t.sh).

Run `sh tests/run.sh registration` to exercise the positive fixture and
each rejection. A duplicate definition can replace an earlier test before
it runs. Repeating a registration can inflate the pass count. Both stop
the suite before dispatch, as do missing names and inventory read errors.
One awk invocation reads all case files in place of one sed process per
file. The [review and startup measurements](CASE_INVENTORY_REVIEW.json)
cover a filtered run on Windows. They do not measure the entire CI suite.

### Hunk line numbers in the secret scan

The [scanner](../hooks/common/secret_scan.sh) reads the new line number
from each Git hunk header in the shell. It uses the first plus sign and the
digits immediately after it. This handles both `+2` and `+11,2` and ignores
numbers in trailing function names. Both staged and pre-push scans use this
parser. The matcher and the order in which it checks lines stay the same.

Run `sh tests/run.sh secret_scan_diff_parsing` to check the
[two-hunk fixture](../tests/36-secret-scan-diff-parsing.t.sh). It counts
`sed` starts on a clean diff and then verifies the diagnostic at line 12.
The [review record](SECRET_SCAN_HUNK_REVIEW.json) includes the measured
Git Bash timings. Process counts make the regression check independent
of host load.

### Reusing private-value matches

The [private-value matcher](../hooks/common/secret_scan.sh) checks for the
first literal occurrence before it examines word boundaries. If a boundary
fails, the search resumes one character later to allow overlapping matches.
It checks the original line before brace expansions and retains list order.

One awk process reads one list. For up to 512 distinct lowercased lines of
at most 256 characters, it remembers the winning list index or a miss. It
clears the table before admitting the next distinct line. Longer lines take
the full path. A new invocation always reads the list again. Each occurrence
still counts toward the spool check and receives its own path, line, commit
and warning or block. No decision is written to disk or reused across pushes.

Run `sh tests/run.sh private_values private_values_shapes` to exercise the
[cost and eviction controls](../tests/49-private-values.t.sh) and
[address variants](../tests/50-private-values-shapes.t.sh). The
[review and timings](PRIVATE_MATCH_REVIEW.json) separate matcher cost from
the full pre-commit path. To reproduce the latter, stage a synthetic text
file of 6,000 lines in a new test repository with bundled rules. Use
`coefficient[i] = (float) frequencies[j] / sample_rate;` with four leading
spaces and replace the first index with the row number or its remainder
modulo 100. Point the fixture at 512 tab-separated labels and literals from
`fixture-1` and `item-000001` through `fixture-512` and `item-000512`.
Time both pre-commit scripts in the recorded order. Append the last literal,
stage again and verify that both scripts block line 6,001. The matcher-only
run doubles the rows and substitutes the last literal every thousandth row.
The speedup depends on line reuse and list size.

### Pushed-range history traversal

The [pre-push hook](../hooks/pre-push) reads up to 501 commits in the
destination-relative range. Through 500 commits it uses that list directly.
For a larger range it counts all new commits for the diagnostic and scans
the same newest 500. A failed traversal blocks the push before scanning.
The range excludes tracking refs when a matching fetch URL and an unambiguous
standard fetch namespace establish the destination's history. The known forge
allowlist permits cross-transport, `.git` suffix, and trailing slash variants.
Other web endpoints retain the literal path. Their authenticated URLs require an
exact string match. Nested remote names with overlapping tracking namespaces and
custom fetch refspecs fall back to the destination's reported old values. For a
new ref without verified tracking history, the warning explains the fallback and
gives the commit count. It omits the URL because URLs can contain credentials.
See [FLEET_ROLLOUT.md §5](FLEET_ROLLOUT.md#5-what-pre-push-re-checks).

The [range controls](../tests/40-prepush-content-and-bare.t.sh) exercise
empty, below-cap, exact-cap, and larger ranges and failures in either
traversal. Independent review is pending. The control file SHA-256 is
`43b3abe48ba0aed0a59675b84ab377b9c11e2cb86a03d570de97a2af2223b0b3`.
The [destination controls](../tests/45-prepush-scan-scope.t.sh) run the hook
with a recording scanner. They check that a push by URL and a pushurl twin scan
only the new commit on allowlisted single-namespace forges (`github.com`,
`gitlab.com`, `bitbucket.org`), unauthenticated web URLs with equivalent host
and scheme spelling, and empty-authority `file:///abs` local paths. Look-alike
URLs, percent-encoded spellings, and ambiguous tracking namespaces exercise the
fallback in local fixtures. Identical percent-bearing URLs still use tracked
history. The recording scanner checks the commit identities in both cases.
The suite also checks the unknown-destination warning and the refusal of local
pushes containing the existing synthetic secret fixture. Independent review is
pending for the changed controls.
The control file SHA-256 is
`383ce625d94d8b5ea4577fb8d19a195fa2a43ff16881a0a1fb9459eabdebfe4a`.
The hook SHA-256 is
`71484410b9412390ddd3afb86e69d2afbb08b1e1e95a92836a30b5ef5d541052`.

### Bypass / escape hatches (documented, not accidental)
- `LEFTHOOK=0 git commit …` — short-circuits the stub BEFORE the git-guard block
  (so it skips secret-scan AND QA). Conscious bypass.
- `git commit --no-verify` — skips all client hooks. Discouraged (see GIT_COMMIT_SAFETY).
- Per-repo `.qa-gate.conf` — the granular, in-band escape hatch (see §5).

### Environment variables and installer flags

Every `GIT_GUARD_*` variable the hooks, `bin/` and `install.sh` read on this
branch. "Unset" means the default behaviour applies.

| Variable | Read by | Effect |
|---|---|---|
| `GIT_GUARD=0` | `hooks/pre-commit`, `hooks/pre-push`, `hooks/prepare-commit-msg` | **A near-total bypass, not an attribution switch** (the auditable human emergency escape). `pre-commit` exits at its first check (`hooks/pre-commit:16`), so secret scanning, NUL cleanup, the QA gate and the downstream pre-commit chain are all skipped. `pre-push` still uploads git-lfs objects, then exits before any downstream push gate (`hooks/pre-push:37`). `prepare-commit-msg` adds no `Agent:` trailer. `post-commit` does not read it. `LEFTHOOK=0` has the same effect in `pre-commit` and `pre-push`. Git's hook-skip flag does not skip `prepare-commit-msg`. To suppress only attribution, set `GIT_GUARD_AGENT` to any value other than `codex`/`claude` (for example `none`) instead of using this near-total bypass. |
| `GIT_GUARD_AGENT` | `hooks/prepare-commit-msg` | Forces attribution: `claude`, `codex`, `gemini` or `copilot`. Any other non-empty value refuses the commit (`GIT_GUARD=0` is the only bypass). In every shell, each `Agent:` value must name a known agent (`jules` and lane suffixes such as `codex-asus` included), and `hooks/commit-msg` re-checks the final message, so a value typed in the editor is held to the same rule. The hooks cannot see `-v` or `--cleanup`, so the check reads the message both as written and with comment lines stripped by `core.commentChar`, and does not stop at a scissors line. It reads an `Agent` line with any `trailer.separators` character (`Agent=x` under `:=`), and refuses when Git cannot read its configuration. It also validates every Agent trailer in Git's own parse (`git interpret-trailers --parse --no-divider`), so an alias such as `trailer.ai.key=Agent` with `ai: x` is checked too. Unset means auto-detect from `CODEX_THREAD_ID` / `CLAUDECODE` / `CLAUDE_CODE_ENTRYPOINT`. |
| `GIT_GUARD_DOWNSTREAM_HOOK` | `hooks/pre-commit` | Executable chained after git-guard's pre-commit. It takes precedence over the repo's `.git-guard/pre-commit.local` and over lefthook. |
| `GIT_GUARD_DOWNSTREAM_PRE_PUSH` | `hooks/pre-push` | The same, for pre-push (precedence over `.git-guard/pre-push.local` and lefthook). |
| `GIT_GUARD_DOWNSTREAM_POST_COMMIT` | `hooks/post-commit` | The same, for post-commit (precedence over `.git-guard/post-commit.local` and `git config gitGuard.downstreamPostCommit`). Its failure never fails the commit. |
| `GIT_GUARD_ALLOW_MISSING_LEFTHOOK=1` | `hooks/pre-commit`, `hooks/pre-push` | Allows a repo that ships a lefthook config to commit/push while lefthook is not installed. Without it, that case BLOCKS, because otherwise every lefthook gate would be skipped silently. |
| `GIT_GUARD_RULES_DIR` | `hooks/common/qa_gate.sh`, `bin/git-guard`, `bin/git-guard-run` | Overlay rules dir. It takes precedence over `rules_dir` in `qa-gate.conf` and over the bundled `rules-examples/` (see §4). |
| `GIT_GUARD_RULE_CACHE` | `hooks/common/qa_gate.sh` | Validated ast-grep rule cache dir. The default is the machine-global `<hooks>/common/qa-rules`. Set it together with `GIT_GUARD_RULES_DIR` so a test or experiment cannot repoint the live cache (`tests/run.sh` does this). |
| `GIT_GUARD_PRIVATE_VALUES_FILE` | `hooks/common/secret_scan.sh` (via `pre-commit`, `pre-push`) | Path of the per-host private-values denylist. Beats `git config gitGuard.privateValuesFile`, which beats `${XDG_CONFIG_HOME:-$HOME/.config}/git-guard/private-values`; empty means unset. A missing file skips the check; an unreadable one (including a directory or a dangling symlink) blocks. `tests/run.sh` pins it to a missing file so the host's real list never decides a test. See the README "Private values" section. |
| `GIT_GUARD_PRIVATE_SHAPES` | `hooks/common/secret_scan.sh` (via `pre-commit`, `pre-push`) | Private-network shape mode: `warn` (default), `block` or `off`. Beats `git config gitGuard.privateShapes`; empty means unset; any other value blocks. `tests/run.sh` pins it to `warn`. Exceptions: the tracked `.git-guard/private-shapes-allow`, read from the index, or from each pushed commit for its own lines. See the README "Private values" section. |
| `GIT_GUARD_VERSIONS_PYTHON` | `hooks/common/fleet_versions.sh` | Interpreter for the fleet version checker (default `python3`); see "Fleet version minimums". |
| `GIT_GUARD_BACKEND`, `GIT_GUARD_IMAGE` | `bin/git-guard-run` | Force the `docker` / `wsl` / `native` backend, and set the Docker image tag (default `git-guard:local`). The README documents these. |
| `GIT_GUARD_STORE` | `install.sh` | Version store root (default `~/.local/share/git-guard`). Same as `--store`. |
| `GIT_GUARD_HOOKS_LINK` | `install.sh` | Path of the hooks symlink that `core.hooksPath` is set to (default `~/.git-hooks`). Same as `--hooks-link`. |
| `GIT_GUARD_PRECOMMIT_SUBMODULES` | `hooks/common/precommit-provider.sh` (via `pre-push`) | Submodule policy of the declared pre-commit pre-push route: `validate` (default) checks each gitlink recursively, `refuse` refuses any gitlink. Beats `git config gitGuard.precommitSubmodules`; any other value refuses. |
| `GIT_GUARD_PREPUSH_CACHE` | `hooks/common/prepush_cache.sh` (via `pre-push`) | `1` turns the pre-push pass cache on for this push, `0` forces it off even when `gitGuard.prepushCache` is true. Unset means the config decides (off by default). See §11a. |
| `GIT_GUARD_PREPUSH_CACHE_SALT` | `hooks/common/prepush_cache.sh` | Any extra input the repo's gate depends on (a toolchain version, a lockfile hash); a different value never reuses a pass recorded under another. See §11a. |
| `GIT_GUARD_HYGIENE` | `hooks/common/hygiene.sh` (via `pre-push`, `post-checkout`) | Backlog-limit mode for this invocation: `off`, `warn` or `enforce`. Beats `git config hygiene.mode`; an unknown value means `warn`. See §12. |
| `GIT_GUARD_HYGIENE_GH` | `hooks/common/hygiene.sh` | `gh` executable for the open-PR count (tests stub it). |
| `GIT_GUARD_IDENTITY_WORKER_BIN` | `hooks/common/identity.sh`, `install.sh` | Explicit path to a compiled `git-guard-identity-worker` Rust binary (`tools/git-guard-identity-worker`). Takes highest priority over auto-discovered release/installed binaries and fails closed (exit 3 at verify time; exit 2 in `install.sh` promotion gate) when missing, non-executable, or failing `--check-runtime`. |
| `GIT_GUARD_IDENTITY_WORKER_MODE` | `hooks/common/identity.sh`, `install.sh` | Set to `python` to force the legacy `uv` + `hooks/common/identity_worker.py` path instead of a compiled Rust worker binary during both verification and `install.sh` promotion gating. |
| `GIT_GUARD_TEST_PAUSE_AFTER_RESOLVE` | `hooks/pre-commit` | **Test-only** seam (seconds to sleep after the version resolve). Never set it in real use. |

**Pushed-ref binding.** A repo's `.git-guard/pre-push.local` and
`lefthook run pre-push` run in the working tree, so they qualify the checkout,
not the pushed commits. Before either runs, pre-push therefore refuses a push
with a changed update whose commit is not `HEAD`, and names each such ref, its
commit and the checked-out commit. The same refusal applies when the checkout
configures no such gate but a pushed commit declares one
(`.git-guard/pre-push.local` or a lefthook config at its root), since selecting
the gate from the checkout would skip it. Deletions, refs the remote already
holds at that commit, and tags of `HEAD` pass. A repo with no worktree gate is
unaffected, and an allowed missing lefthook (`GIT_GUARD_ALLOW_MISSING_LEFTHOOK=1`
without the binary) is not a gate. `GIT_GUARD_DOWNSTREAM_PRE_PUSH` is exempt: it
is the host's explicit hook, replaces the repo's providers, receives the ref
list, and must bind its own checks to the pushed commits. Push another branch
from its own checkout: `git worktree add <dir> <branch>` shares this
repository's objects. The pre-commit framework route enforces the same binding
in `precommit-provider.sh` (below). Pinned by
[`tests/50-prepush-ref-binding.t.sh`](../tests/50-prepush-ref-binding.t.sh).

The [pre-push hook](../hooks/pre-push) looks for all worktree providers in
one root-relative tree query per inspected commit. This replaces up to 13
Git launches when the checkout has no gate. It checks both pre-commit
filenames together as well. A failed tree query falls back to the individual
path probes. Results stay local to that lookup, so a later push inspects
its own commits. The [review and timings](PROVIDER_PROBE_REVIEW.json)
cover discovery cost and a real push with a nested Lefthook configuration.

Declared repository providers run after the explicit downstream and executable
`.git-guard/*.local` providers: a declared lefthook configuration keeps priority;
otherwise `.pre-commit-config.yaml` (or `.yml`, when `.yaml` is absent) dispatches
the pre-commit framework. A
lefthook binary on PATH without a repository configuration does not claim this
role. Missing configured providers fail loudly. Repositories with their own
`core.hooksPath` remain authoritative; this does not enable git-guard there.
An explicitly allowed missing declared lefthook remains a skip of that provider,
and does not fall through to the pre-commit framework. The framework executable
must resolve to an executable file; a shell lookup alone is insufficient.
Existing entries and symlinks count as declarations even when broken or not
regular files. A broken `.yaml` declaration keeps priority and refuses instead
of substituting `.yml`. Valid linked configs keep framework semantics at commit
time; the new pre-push route requires a regular, non-symlink config in both the
working checkout and the pushed HEAD, since a linked target is not sealed here.

The framework route uses `pre-commit hook-impl`, preserving the hook stage,
remote arguments and original pre-push stdin. Because the framework selects one
update and runs tools in the working checkout, this route admits only one changed
update whose commit is current HEAD, with a clean tracked workspace and a config
belonging to that HEAD. Annotated tags are compared by their commit. Delete-only
and unchanged-source pushes do not run software QA. Other heads, dirty tracked
sources and multiple changed updates refuse before execution; publish them
separately from their corresponding checkout or use an explicit repository gate
that qualifies immutable snapshots. This route does not seal untracked files,
environments or dependencies and is not a remote/offload qualification receipt.
Parent comparisons cannot seal a submodule's own index and tracked bytes, so
the route validates every gitlink in the pushed HEAD recursively before the
framework runs. An uninitialized submodule (no `.git`, empty directory) is
admitted with a note: QA sees only its recorded commit id, and the dependency's
own repository gates qualify its content. An initialized submodule is admitted
only when its HEAD equals the recorded gitlink, its tracked workspace and staged
index match that commit through a private index (so `assume-unchanged` and
`skip-worktree` cannot hide edits), no merge, rebase, cherry-pick or revert is in
progress, and every nested gitlink passes the same check. Untracked files are not
sealed, in the parent or in a submodule. A checkout at another commit, tracked or
staged changes, a missing directory, stray content in an uninitialized directory,
an unreadable `.git`, nesting deeper than 16 levels or a path Git must quote
refuses before execution and names the path and the fix (usually
`git submodule update --init --recursive`). `git config
gitGuard.precommitSubmodules refuse` (or `GIT_GUARD_PRECOMMIT_SUBMODULES=refuse`,
which beats it) restores the former refusal of any gitlink; any value other than
`validate` or `refuse` also refuses. Commit-time framework dispatch and the other
providers retain their existing semantics.
The explicit/local/lefthook providers retain their own semantics, and the
documented emergency bypass remains available.

`install.sh` flags (`./install.sh --help` prints the header). `git-guard install`
passes all of its arguments straight to `install.sh` (`bin/git-guard`
`cmd_install`):

| Flag | Effect |
|---|---|
| `--to <tag>` | Materializes that tag into the store and atomically points `current` at it. The default is `v$(cat VERSION)`. |
| `--store <dir>` | Version store root (overrides `GIT_GUARD_STORE`). |
| `--rules-dir <abs-path>` | Versioned install: writes `rules_dir=` into the persistent overlay `<store>/qa-gate.conf.local`, which is carried across updates, and copies it into the installed version. With `--dev-symlink` it writes only the live checkout's gitignored `hooks/common/qa-gate.conf.local` (`install.sh:314-320`): no persistent overlay is created, so a later switch to a versioned install does **not** keep it. |
| `--hooks-link <path>` | Hooks symlink path (overrides `GIT_GUARD_HOOKS_LINK`). |
| `--dev-symlink` | Legacy mode: links the hooks at this live checkout. Only for git-guard's own development. |
| `--no-git-defaults` | Skips setting the recommended global git config (§12). By default the installer sets each listed key only when it is unset. |
| `--dry-run` | Prints every mutation as `DRY: …` and changes nothing. |
| `--status` | Runs `bin/git-guard status` (install state, version, resolved rules dir). |
| `--uninstall` | Removes the `~/.git-hooks` symlink and restores its pre-git-guard backup, removes the `~/.agents/QA_TOOLING.md` and `GIT_COMMIT_SAFETY.md` symlinks and restores their backups. It leaves `core.hooksPath` and the materialized versions under the store in place (`install.sh:110-124`). |

---

## 2. The checks (what runs, what gates it, block vs warn)

**Governing policy (the anti-brick rule):** a check may **BLOCK** only if (a) the
tool is present, AND (b) the repo is configured for it OR the check is
near-zero-false-positive, AND (c) it is fast. Otherwise it **WARNs**. This keeps
~40 naked WIP repos committing while still hard-failing real, fast, configured
errors. The default blocking surface is deliberately NARROW.

**Staged names reach every check whole.** `qa_gate.sh` reads the staged list with
`git diff --cached --name-only -z` and passes it to each tool split on newlines only,
with globbing off (`qa_ifs_lines`). Under the default IFS, `src/my bad.rs` reached
ast-grep as `src/my` and `bad.rs`, so a BLOCK-trio violation in it was committed, and
the JSON/YAML validators skipped such files. A name with a newline cannot be carried
in that list. With an extension a check reads (`.rs`, `.py`, `.sh`, `.json`, `.yml`
and so on), it BLOCKs (rename the file). With any other extension it is reported as
unchecked (WARN).

| Check | Trigger (staged files) | Tool | Default | Notes |
|---|---|---|---|---|
| secret-scan | added lines (any file) | `secret_scan.sh` | **BLOCK** | MVC; added-lines-only |
| private values | added lines (any file), when the per-host denylist exists | `secret_scan.sh` (awk matcher) | **BLOCK** | exact host IPs/MACs/host-key fingerprints from a local `label<TAB>value` list; fixed-string, case-insensitive, whole-token; a listed MAC also matches in colon/hyphen/dotted/bare-hex form and as bare hex inside a token (`enx<mac>`); address-shaped brace groups are expanded; reports path:line and label, never the value; the allowlist pragma does not exempt; also runs over the pushed range at pre-push; README "Private values" |
| private-network shapes | added lines that match no list entry: when the list exists, or always with `gitGuard.privateShapes=block` | `secret_scan.sh` (awk matcher) | **WARN**; **BLOCK** in `block` mode for RFC 1918, CGNAT and ULA | RFC 1918, CGNAT/tailnet IPv4, ULA and link-local-with-ID IPv6, MACs, `enx`/`wlx` interface names; documentation values and the tracked `.git-guard/private-shapes-allow` (IP, CIDR or MAC) excluded; reports path:line and kind, never the value; warnings stop at 10 lines then a count |
| nul-cleanup | always | bundled Rust inventory / physical shell scan; Git-visible listing where audit-only | **BLOCK** | owned regular single-link zero-byte removal only; directories, symlinks and nonempty/ambiguous matches are preserved, and block only when tracked or staged; untracked/ignored content, unreadable subtrees and toolchain failures warn; a crashed candidate worker blocks only when a reserved path is tracked or staged; audit-only under Git Bash/MSYS/Cygwin; skipped for a `/` or `$HOME` work tree |
| ast-grep trio | `*.rs` | `sg` (batched) | **BLOCK** | avoid-static-mut, no-glob-reexport, unsafe-with-panic |
| ast-grep panic-set | `*.rs` | `sg` | **WARN** | unwrap/panic/unchecked…; `astgrep_panics=block` blocks unconditional panics, `strict` blocks the whole set |
| ast-grep other | source files | `sg` | **WARN** | core/security/csharp/powershell rules |
| ruff check | `*.py` | `ruff` | **BLOCK** | repo config if present, else `--select E,F --isolated` |
| ruff format | `*.py` | `ruff` | **WARN** | warns if it would reformat staged files |
| mypy | configured staged `*.py` | `mypy` | **WARN** | honors `[tool.mypy].files`; strict mypy needs full project context |
| basedpyright | configured staged `*.py` | `basedpyright` | **WARN** | honors `[tool.basedpyright].include`/`exclude`; absent tools skip |
| shellcheck | `*.sh`/`*.bash` | `shellcheck` | **BLOCK** | fast, high-signal |
| cargo fmt | `*.rs` | `cargo` | **WARN** | advisory; never auto-`--all`-restage |
| cargo clippy | `*.rs` | `cargo` | **off** | slow + WIP repos don't build clean → off by default |
| dotnet format | `*.cs` | `dotnet` | **WARN** | if available |
| json validate | `*.json` | python | **BLOCK** | parse only |
| yaml validate | `*.yml`/`*.yaml` | python+pyyaml | **WARN** | parser may be absent |
| largefile | always | builtin | **WARN** | > `largefile_kb` (default 5120) → suggest LFS |
| quality mandate | `*.py`/`*.rs` | `mandate_scan.sh` (ruff + ast-grep + text) | **BLOCK on changed lines** | per-rule `mandate.<rule>`; old debt in a touched file does not block; see §13 |

**Language gating:** checks are gated by STAGED FILE EXTENSION, not just repo
type. A docs-only commit is a TRUE no-op (no language tool runs). Python tools
never run on a rust-only diff and vice-versa.

For mypy and basedpyright, extension gating is followed by repository-scope
gating. Explicit staged paths normally override each checker's project
`files`/`include` boundary, so git-guard filters them first and never widens a
repository's admitted type-check surface. Mypy string scopes are comma-separated;
basedpyright exclusions apply even when `include` is omitted. Scope parsing uses
`tomllib` on Python 3.11+ or `tomli` on older Python. Missing parsers and malformed
scopes are reported, and a checker configured as `block` blocks the commit when
its scope cannot be read. The default `warn` mode remains non-blocking.

A blocked commit prints the un-missable message (IRON RULE 1):
`git-guard QA BLOCKED: <reason>. Your changes are STAGED but UNCOMMITTED — do NOT
'git reset --hard' … Verify: git log -1 --pretty='%h %G? %s'`

---

## 3. Tool inventory + where each config lives

Every tool is resolved via `PATH` (`command -v`) and **self-skips when absent** —
no tool is required. The table shows where each reads its config.

| Tool | Resolution | Its config |
|---|---|---|
| sg / ast-grep | `PATH` | `qa-rules/.git-guard-generation` selects the directory containing `sgconfig.generated.yml` |
| ruff | same lookup as mypy (repo `.venv`, main checkout's `.venv`, active venv, `PATH`) | repo `pyproject.toml [tool.ruff]`, else `--select E,F --isolated` |
| mypy | repo `.venv`, then the main checkout's `.venv` in a linked worktree, active venv (`bin/` or `Scripts/`), then `PATH` | repo `[tool.mypy]`; staged paths filtered by `files` |
| basedpyright | repo `.venv`, then the main checkout's `.venv` in a linked worktree, active venv (`bin/` or `Scripts/`), then `PATH` | repo `[tool.basedpyright]`; staged paths filtered by `include`/`exclude` |
| shellcheck | `PATH` | none |
| cargo | `PATH` | repo `rustfmt.toml` / `Cargo.toml` |
| dotnet | `PATH` | repo `.editorconfig` |
| clang-format | `PATH` | repo `.clang-format` (skips vendored trees when absent) |
| Reserved-path inventory | bundled Rust source + `rustc` on Linux x64/ARM64; physical POSIX scan otherwise | external `NUKENUL_BIN` is never executed |

[Native CI](../.github/workflows/qa.yml) checks the shipped hook entrypoints
and non-hidden `.sh` files directly in `hooks/common`, `tools` and `tests` before
installing Rust. Two ShellCheck workers process batches of up to twelve paths.
NUL separators preserve whitespace. Any failed batch fails the step. This
keeps newly added helpers in scope without maintaining a second file list.
See the [coverage controls and timing samples](SHELLCHECK_REVIEW.json).

A blocking mypy that fails shows its first 20 lines of output. When the only mypy
found is a `PATH` install and it cannot load the project's configuration (for
example `Error importing plugin 'pydantic.mypy'`), the gate reports the missing
project environment and the fix (`uv sync` in the main checkout or the repo)
instead of a generic "mypy type errors." (tests/38-python-worktree-env.t.sh).

Reserved-path hygiene traverses the full eligible metadata tree, not only a
staged-file delta. Its availability and cost therefore depend on that tree.
Where it is audit-only (Git Bash/MSYS/Cygwin) it lists the paths Git can see
instead: tracked and staged paths plus untracked paths that are not ignored,
narrowed by glob pathspecs to names that start like a reserved name. Only an
indexed path can block, and every indexed path is in that listing, so the
blocking result is the walk's (tests/46-reserved-path-visible.t.sh compares
both). What the listing drops is warnings: about ignored or globally excluded
paths and about empty reserved directories. Deletion platforms keep the walk,
because removing zero-byte files from ignored output is part of their cleanup.
A listing that fails, warns on stderr, or encounters an inaccessible directory
or metadata error on a candidate path falls back to the walk with
`WARN_VISIBLE_INVENTORY` (preserving fail-closed `--index-reserved` blocking);
`GIT_GUARD_NUL_SCAN=walk` forces the walk. On dtm-p1gen9 the walk took about
20 s per commit in a 339k-entry checkout (275k entries in ignored `logs/`);
the listing took under a second.
Reserved-name directories/symlinks and nonempty matches are preserved. They
block only when the path is tracked or staged (`git ls-files -z` over the
index, which honours a partial commit's `GIT_INDEX_FILE`); untracked and
ignored content and unreadable subtrees only warn. Inspect/rename a blocking
path outside the hook, never bypass it with unsafe chmod or deletion. On Linux the
bundled helper compiles from the neutral physical `/` cwd using absolute
source/output paths and `RUSTUP_AUTO_INSTALL=0`. Repository-local toolchain
files cannot select the compiler; trusted host/user Rustup defaults and explicit
`RUSTUP_TOOLCHAIN` / `RUSTUP_HOME` remain authoritative, but are never
auto-installed. The runtime build uses `--cap-lints warn` (the self-test
compiles with `-D warnings`). A compiler or inventory failure warns
(`WARN_INVENTORY_BUILD` / `WARN_INVENTORY_RUN`), discards any partial output
and falls back to the physical scan; it never blocks the commit.

Files OWNED by this subsystem (all under `~/.git-hooks/common/` unless noted):

| File | Role |
|---|---|
| `qa_gate.sh` | the QA engine (language gating, config, ast-grep, checks) |
| `fleet_policy.sh` | changed-line fleet policy gate (`policy.python_min_version`, `policy.retired_vigil_ref`) |
| `qa-gate.conf` | GLOBAL DEFAULT config (block/warn/off per check) |
| `qa-sgconfig.yml` | ast-grep root config → points at the validated rule cache |
| `qa-rules/` | VALIDATED rule cache (auto-rebuilt; see §4) |
| `nul-cleanup.sh` | scope, owner, type, identity and zero-byte checks plus qualified removal |
| `reserved_path_inventory.rs` | read-only NUL-delimited inventory with protected-scope pruning |
| `~/.git-hooks/pre-commit` | git-guard sentinel block invokes the above |
| `~/.config/codex-security/git-hooks/pre-commit` | override-repo entry → secret-scan + QA |

---

## 4. The ast-grep rule cache (why it exists, how to refresh)

**Where the rules come from.** `qa_gate.sh` resolves one rules directory, first
hit wins: `$GIT_GUARD_RULES_DIR` (env) → the `rules_dir` key in `qa-gate.conf` /
`qa-gate.conf.local` (written only by `install.sh --rules-dir DIR`) → the bundled
`rules-examples/` two levels above `qa_gate.sh`. **No overlay is configured by
default, so an installed git-guard enforces the bundled `rules-examples/` set.**
Measured on asuspro13 2026-10-14: the installed v0.2.10 cache's stamp
(`qa-rules/.built-from`) reads `…/v0.2.10/hooks/common/../../rules-examples`, there
is no `qa-gate.conf.local`, and no `rules_dir` is set, so the 78 rules in
`~/.claude/rules` are not used by git-guard on that host. (An earlier version of
this section said the installer always points `rules_dir` at `~/.claude/rules`;
that is true only when `--rules-dir` is passed.)

The bundled set the cache loop reads is `core` 3, `security` 3, `rust` 15,
`rust/panics` 16, `csharp` 6, `powershell` 2, `python` 6, `typescript` 5 rule
files (counted 2026-10-14). `rules-examples/mandate/` is **not** read by this
cache: those rules belong to the quality mandate scanner (see "Quality mandate"
below), which loads them itself so that they are never double-reported here.

The [gate](../hooks/common/qa_gate.sh) builds each validated rule set in a new
`rules.*` directory under `<install>/hooks/common/qa-rules/` or
`$GIT_GUARD_RULE_CACHE`. It validates each copied rule against an empty directory
before publishing the directory name by renaming a small file to
`.git-guard-generation`. Concurrent cold starts can duplicate validation work.
Each reader keeps its own directory through autofix and detection, so a competing
build cannot remove a rule under a running scan. There is no lock to expire.

The old layout allowed a valid stamp beside a file named `rust` where a directory
should have been. The next reader ignores that layout. A warm read checks the
source path and modification times, the generated absolute rule directories
and the names and POSIX `cksum` results of both source and cached rules.
These checks detect accidental damage and replacements with older timestamps.
The cache directory must remain trusted. Keep it separate from the rule sources.

An unexpected copy, validation, inventory or publication error blocks the gate.
Some overlays declare `language: powershell` under `powershell/`. When ast-grep
rejects that grammar (exit 8 with `SgLang`), the gate warns and omits that rule.
The Bash rules in the same directory still validate normally. See the
[cache regression](../tests/11-cache-staleness.t.sh) and its
[review record](RULE_CACHE_REVIEW.json).

[`qa_astgrep_staged_ids`](../hooks/common/qa_gate.sh) reads source blobs from the
index and scans them in one batch under their original relative paths. This
keeps path-based rules and strict whole-file checks intact on partially staged
files. A failed scan blocks with a diagnostic. The [panic-set regression
tests](../tests/08-panic-set.t.sh) exercise both directions of a worktree/index
disagreement. See the [test review](ASTGREP_STAGED_REVIEW.json) for the exact
reviewed source and test hashes.

### Classification (which rule blocks)
- **BLOCK trio** (by ruleId): `avoid-static-mut`, `no-glob-reexport`,
  `unsafe-with-panic`. Precedent: the same three-rule loop in
  `~/.claude/hooks/rust-pre-commit.sh` (cited by rule name, not line number —
  the previous `:44-46` reference silently went stale when that file gained a
  status header and the loop shifted to 66-68). Note that hook is **reference
  material only**: it installs to `.git/hooks/pre-commit`, which a global
  `core.hooksPath` pointing here overrides in every repo, so it never runs.
  It is the *origin* of this trio, not a second enforcement path.
- **Panic-set → governed by `astgrep_panics`, independent of `astgrep`.**
  Blocking every `.unwrap()` across 40 repos by default would be a disaster, so
  the default stays `warn`. But it used to be *unconditionally* warn-only — a
  repo that had done the cleanup and set `astgrep=block` still could not make
  "no `unwrap()` in production code" hold, because the classifier ignored config
  entirely. The rules fired, carried `severity: error`, and gated nothing.
  `astgrep_panics` is the opt-in that closes that gap:

  | value | effect |
  |---|---|
  | `warn` *(default)* | whole panic set warns — unchanged account-wide behaviour |
  | `block` | **unconditional** panics block; **heuristic** ones still warn |
  | `strict` | the whole panic set blocks |

  - **unconditional** — panics every time the line executes off the happy path;
    no input makes it safe: `unwrap-call`, `library-unwrap`, `avoid-unwrap`,
    `as-ref-unwrap`, `match-arm-unwrap`, `try-into-unwrap`, `expect-call`,
    `panic-macro`, `todo-macro`, `unimplemented-macro`, `unreachable-macro`.
  - **heuristic** — panics only for *some* inputs, and a caller-side check can
    make it genuinely unreachable (an index inside a region whose length the
    caller already validated is a real defence, not a latent crash):
    `unchecked-index`, `unchecked-division`, `string-slice-panic`,
    `fixed-size-init`. These need `strict`.
  - `astgrep=off` still overrides every tier — the escape hatch is absolute.
  - Note `prefer-expect-over-allow` is **not** a panic rule (it is about
    `#[allow]` vs `#[expect]` attributes). The old fuzzy `*expect*` glob swept it
    into the deny-set and made it permanently un-blockable; classification is now
    by exact ruleId, with the fuzzy globs kept only as a conservative fallback so
    a newly added rule lands in `heuristic` rather than silently blocking.
- **Everything else → WARN** (or BLOCK only if a repo sets `astgrep=block`).

Adopting `block`/`strict` on an existing crate is a cleanup project, not a flag
day — measure first (`sg scan` the panic set, count findings), fix or defend each
site, then flip the key so it cannot regress.

### How to ADD / UPDATE an ast-grep rule
1. Drop/edit the `.yml` in the resolved rules directory (by default the
   bundled `rules-examples/<lang>/`; the cache is derived from it). Validate it
   standalone: `ast-grep scan --rule rules-examples/<lang>/<id>.yml --json=compact <somefile>`,
   and add its failing/passing row to `tests/27-rule-behaviour.t.sh`.
2. The next relevant commit rebuilds the cache. For a cold diagnostic run, set
   `GIT_GUARD_RULE_CACHE` to a fresh, separate directory. The gate leaves older
   generations and interrupted builds in place. Retire only verified disposable
   generations after all users of that cache have stopped.
3. To make a NEW rule BLOCK: add its ruleId to the trio `case` in
   `qa_gate.sh:qa_astgrep_run` (search for `avoid-static-mut`). Keep the block
   set narrow + near-zero-false-positive.
4. To scan a NEW language dir: add it to `ruleDirs` in `qa-sgconfig.yml` AND to
   the `for d in …` list in `qa_refresh_rule_cache`.

---

## 5. Per-repo override — schema + precedence

**Precedence (highest wins):** repo `.qa-gate.conf` (or `.git-guard/qa-gate.conf`)
→ global `~/.git-hooks/common/qa-gate.conf` → built-in defaults.

**Format:** flat `key=value`, one per line, `#` comments, no sections, no
quotes. The reader in `qa_gate.sh` uses only shell builtins. Dotted keys map
internally (`python.ruff_check` → `qacfg_python_ruff_check`).

**Per-check values:** `block` (refuse commit) | `warn` (print, proceed) | `off`
(skip). A repo can only set keys that exist in the global default — an
**unknown key is now a hard, blocking error** (since the PR-4 follow-up; see
below), not silently accepted.

**Malformed lines are a hard, blocking error (since PR-4).** A non-blank,
non-comment line that has no `=`, has an empty key before the `=`, or whose
value contains a character outside `[A-Za-z0-9_,.:/-]` refuses the commit and
names the exact `file:line`, e.g.:

```
git-guard QA BLOCKED: malformed config line .qa-gate.conf:5 (no '=' — expected key=value).
  >> python.ruff_check   block   # lint errors block the commit
```

This used to be silent (the line was just `continue`d and the override never
took effect, with zero output anywhere). That is precisely how
vigil-friction's `.qa-gate.conf` shipped 4 space-separated `key value`
overrides that did nothing for weeks — see §9. Every malformed line in the
file is reported, not just the first, and the refusal holds even if a *later*,
well-formed line in the same file sets `qa.enabled=off` (the config that
failed to parse cannot be trusted to gate its own bypass).

**An unknown key is ALSO a hard, blocking error (PR-4 follow-up), even when
the line is otherwise syntactically valid `key=value`.** This is the *other*
half of the vigil-friction defect: its `python.pyright=warn` line was
syntactically fine but named a key git-guard doesn't have (the real key is
`python.basedpyright`), so it still did nothing even once the `=` is fixed.
The engine now refuses and lists every valid key:

```
git-guard QA BLOCKED: unknown config key at .qa-gate.conf:8: 'python.pyright'.
  >> python.pyright=warn
Valid keys:
  astgrep astgrep_autofix astgrep_panics csharp.format largefile largefile_kb
  nul_cleanup powershell.astgrep powershell.psscriptanalyzer preserve_exemption
  python.basedpyright python.mypy python.ruff_check python.ruff_format
  qa.enabled rules_dir rust.clippy rust.fmt shell.shellcheck validate.json
  validate.yaml
```

`powershell.astgrep` is a deliberate exception: it is never read via `qa_cfg`
(ast-grep has no PowerShell grammar — see the note under §2) but stays a
*recognized* key so an existing repo conf that sets it does not now start
erroring.

**Keys** (defaults shown):
```
qa.enabled=on             # master kill-switch for the whole QA layer
nul_cleanup=block
astgrep=warn              # warn|block|off (trio blocks unless off)
astgrep_panics=warn       # warn|block|strict — panic set (unwrap/expect/panic!/index…).
                          #   block  = unconditional panics only; strict = whole set.
                          #   Independent of `astgrep`; `astgrep=off` overrides both.
astgrep_autofix=off       # OPT-IN: apply fix: rules + restage (see WARNING below)
rust.fmt=warn   rust.clippy=off
python.ruff_check=block   python.ruff_format=warn   python.mypy=warn   python.basedpyright=warn
shell.shellcheck=block
csharp.format=warn
cpp.clang_format=warn
policy.python_min_version=block  # reject newly added Python <=3.12 floors/pins
policy.retired_vigil_ref=block   # reject newly added retired vigil-paradigm / renamed vigil-* URLs
powershell.astgrep=warn   powershell.psscriptanalyzer=warn
validate.json=block   validate.yaml=warn
largefile=warn   largefile_kb=5120
preserve_exemption=on     # off: preserve/* commits get the normal gates (§11)
rules_dir=                # unset by default; see §4 (SEVERABLE rule source)
mandate.enabled=on        # quality mandate master switch (independent of qa.enabled); §13
mandate.<rule>=…          # off|warn|changed|block per rule; the 20 rules and defaults are in §13
mandate.vendored=         # comma-separated repo-relative dirs exempt from the mandate; §13
```

This list is the literal `QA_KNOWN_KEYS` schema `qa_gate.sh` validates every
config line against (unknown-key check, above) — the two are meant to be kept
in lockstep; if you add a check with a new key, add it to both.

**Examples** (place at repo root as `.qa-gate.conf`):
```ini
# Opt the whole repo out (escape hatch for an unusual repo):
qa.enabled=off
```
```ini
# SENSITIVE PII repos (finance-warehouse / fin-aid-applications) — lighter
# profile: keep secret-scan+nul (those run regardless / in the pre-commit), but
# soften QA noise. They are naked repos, so this file is how they tune it.
python.mypy=off
python.ruff_format=off
astgrep=warn
largefile=off
```
```ini
# A repo that DOES build clean and wants the strict gate:
rust.clippy=block
astgrep=block
python.mypy=block
```
```ini
# A repo where the println!->tracing!::info auto-fix is known-safe:
astgrep_autofix=on
```

> **WARNING — `astgrep_autofix`:** default OFF on purpose. A `fix:` such as
> `avoid-println` rewrites `println!(…)` → `tracing::info!(…)` and re-stages it.
> In a repo that does NOT depend on `tracing`, that silently produces a
> NON-COMPILING commit. Only enable per-repo where the fixes are known-safe.
> When enabled, the fixer works on fully staged files. Partially staged files
> keep their working copy and index entry and still receive staged-content checks.

---

## 6. DEBUG mode

`QA_DEBUG=1 git commit …` (or run `QA_DEBUG=1 ~/.git-hooks/common/qa_gate.sh`
with files staged) prints, to stderr:
- repo root, detected types, which `.qa-gate.conf` (if any) is in effect
- each check as it runs (`qa-gate[debug] running …`)
- full tool output for the failing/warning check (ruff/shellcheck/ast-grep)
- total elapsed seconds + PASS/BLOCK

Use it to identify exactly which check fired and why. Example:
```bash
QA_DEBUG=1 ~/.git-hooks/common/qa_gate.sh   # with files staged
```

---

## 7. How to fix / extend the tooling

- **A check is too aggressive across repos:** lower its global default in
  `qa-gate.conf` to `warn`/`off`. Keep the block set narrow.
- **Add a new language/tool:** model the check on `qa_check_shell` in
  [qa_gate.sh](../hooks/common/qa_gate.sh). Call `qa_staged_match '\.rs$' capture`
  with your extension and copy `"$QA_MATCH"` before the next filter. Return on
  an empty selection. Read the mode with `qa_cfg_v` and copy `"$QA_V"` before
  the next lookup. Honor block/warn/off and guard with `have <tool>`. Call the
  check from `qa_main` and add its keys to `qa-gate.conf`.
- **Add an ast-grep rule:** see §4.
- **Performance:** the hot path must avoid per-line/per-call subprocess spawns
  (each is ~60-200ms on Windows Git-Bash). Use builtins (`case`, parameter
  expansion); cache git/config reads once (`QA_STAGED`, `qacfg_*`). Measure with
  `bash -x … 2>trace` then count external commands.
  Capture keeps ordinary suffix matches in the current shell. Lists over
  8,192 characters use the streaming implementation to bound repeated string
  copies. General expressions retain the grep fallback. See the
  [selector tests](../tests/47-qa-gate-process-count.t.sh) and the
  [paired timings and review](STAGED_FILTER_REVIEW.json).
- **Validate after any edit:** `sh -n qa_gate.sh` (POSIX syntax), then re-run the
  matrix in §9.

---

## 8. Known gaps

1. **Local-hooksPath-override repos** only get QA if their `.githooks/pre-commit`
   calls the codex-security hook (intublade does; jetson/pixel use a separate
   pwsh secret scanner and would need a one-line add to gain the full QA).
2. **`--no-verify` / `LEFTHOOK=0`** bypass all client-side hooks. Client hooks
   are advisory by nature — server-side rulesets are the real enforcement.
3. **Server-side rulesets ARE available** (verified: `gh api
   repos/David-Martel/intublade/rules/branches/main` returns active
   `required_signatures`/`non_fast_forward`/`pull_request` rules). The earlier
   "plan-blocked 403" claim was overstated. Use rulesets for true enforcement.
4. **basedpyright** is not installed on this host → its check no-ops.
5. **First commit after editing `~/.claude/rules`** pays a ~15s one-time cache
   rebuild.
6. Reserved-name normalization includes extensions and trailing spaces/dots.
   Only owned regular single-link zero-byte matches can be removed; meaningful
   or ambiguous matches are retained, and block only when tracked or staged.
   On Windows the shell hook runs under Git Bash/MSYS/Cygwin and is audit-only
   there until Windows qualification; `nul-cleanup.ps1` is not wired into any
   hook. The POSIX stat-to-unlink race remains documented;
   neither inventory nor repeated checks establish an atomic filesystem snapshot.

---

## 9. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| Commit blocked, "QA BLOCKED: ruff" | real lint error in staged `.py` | `ruff check --fix`, re-stage; or `python.ruff_check=warn` in repo `.qa-gate.conf` |
| Blocked "ast-grep rule 'avoid-static-mut'" | `static mut` in staged rust | use atomics/OnceLock; or `astgrep=off` for the repo |
| Every `.unwrap()` warns | panic-set rules (advisory) | informational only — never blocks |
| Commit very slow (>10s) | cold ast-grep rule cache rebuild | one-time; subsequent commits fast |
| Docs commit slow | accumulated generated outputs, physical fallback scans or downstream gates | prune obsolete owned outputs; inspect inventory/gate timings. Native inventory still scans metadata and compiles per invocation. |
| "shellcheck errors" on a fine script | real SC finding | fix, or `shell.shellcheck=warn` |
| QA not running at all | `LEFTHOOK=0`, `--no-verify`, or `qa.enabled=off` | remove the bypass |
| Commit blocked, "malformed config line FILE:N" | a `.qa-gate.conf` line has no `=`, an empty key, or a value with a disallowed character | fix that exact line (message quotes it); values limited to `[A-Za-z0-9_,.:/-]` |
| Commit blocked, "unknown config key FILE:N" | the key is syntactically fine but isn't one git-guard recognizes (typo, or a name from a different tool) | the message lists every valid key; check filename/location too (`.qa-gate.conf` or `.git-guard/qa-gate.conf` at repo root — a file in the wrong place is never loaded at all, so it produces neither error) |
| `git-guard update --to <tag>` fails with a confusing git error, or "not a git checkout" | ran from an INSTALLED, ARCHIVED release (e.g. `~/.local/share/git-guard/current/bin/git-guard update …`) — it has no `.git` to resolve tags from | run install/update from an actual git-guard clone: `cd ~/dev/repos/git-guard && sh bin/git-guard update --to <tag>` |
| A rule never fires | rule outside selected languages or incompatible grammar | validate standalone (§4) and check the selected generation |
| Wrong/no language detected | gating is by staged file EXTENSION | ensure the file is staged; check `QA_DEBUG=1` types line |

---

## Fleet version minimums

The explicit `git-guard versions` command invokes
`vigil-utils/tools/fleet_versions/check.py` with its own
`policy/fleet-versions.toml`. git-guard does not copy minimums, compare package
versions, invent compatibility lanes, or fetch a newer policy during a check.

```sh
git-guard versions --repo "$TARGET_CHECKOUT" --commit "$TARGET_SHA" \
  --checker-root "$UTILS_CHECKOUT" --checker-commit "$UTILS_SHA" --enforce --json "$EVIDENCE_DIR/versions.json"
```

Use `--report` for initial inventory; review and declare justified lanes through
the canonical registry process, then explicitly select `--enforce` in the
repository's CI or existing hook owner. Neither installing git-guard nor adding
this command enables enforcement elsewhere. Repositories with their own
`core.hooksPath` retain it. A pre-push caller must provide the exact committed
snapshot being pushed, not assume its working directory represents every ref.

The contract is deliberately restrictive:

- Supply full lowercase 40-character commit IDs for the target and checker.
  The checker pin is independent of another repository's QA-tooling cutoff.
  The caller must obtain both pins from reviewed configuration; a matching hash
  proves identity, not approval of an arbitrary checker supplied by the caller.
- Use isolated checkouts with no concurrent writers. The adapter verifies HEAD,
  clean index/worktree status, all tracked Git blob bytes, and absence of
  untracked or ignored inputs before and after the checker runs. This catches
  staged downgrades, `assume-unchanged` edits, and ignored manifests that the
  canonical filesystem scanner could otherwise read. Keep virtual environments,
  generated caches and reports outside these checkouts. CRLF or smudge-filter
  transformations that change committed bytes are refused.
- A tracked symlink must use a relative target, and every hop of its chain must
  itself be a tracked entry, ending at a tracked regular file. So a link into
  Git metadata (`check.py -> ../../.git/evil.py`), through any untracked path,
  to an absolute path, or to a directory is refused before anything runs. A
  tracked file reached through a symlinked directory is refused as well.
  Broken links, escapes, submodule entries, sparse/missing files and non-regular
  file substitutions are refused rather than treated as an incomplete clean
  inventory. This does not
  make a concurrently mutable directory an atomic snapshot.
- Python 3.11+ and Git must already be available. Set
  `GIT_GUARD_VERSIONS_PYTHON` to an existing interpreter path if necessary. The
  canonical checker runs with isolated Python, no site packages or bytecode,
  and only its verified local module directory added for imports. A checker
  revision requiring third-party imports needs a separately reviewed runtime
  contract. No tool is installed. Network lookups are disabled explicitly.

For Linux, macOS or Windows Git Bash CI, prepare fresh checkouts using
`git -c core.autocrlf=false clone --no-checkout ...` and
`git -c core.autocrlf=false checkout --detach <full-sha>`. Disable configured
smudge filters in that disposable clone before checkout; LFS pointers must stay
as committed pointer bytes for this source-inventory check. Materialize LFS
artifacts separately. This is not a universal ordinary developer hook.

The command prints target/checker commits, inventory digests, policy/checker
SHA256 hashes, the adapter helper SHA256, interpreter identity and mode. It preserves checker stdout and
stderr and returns the exact checker exit status; provenance/setup failures
return 2. Git operations have a 60-second timeout and the checker a 120-second
timeout. Invocation does not change source, the index, hooks or host software.
`--json` writes a new receipt outside both snapshots, preserving the full canonical
JSON object under `canonical_report` with provenance and `checker_exit_code`.
It never overwrites a receipt. UNKNOWN/unresolved findings, warnings and lane
errors remain unchanged; exit zero does not establish complete coverage. A
checker setup failure may have no report (recorded as null), while exit 0/1
without a valid report fails closed. Keep the receipt together with stderr.

**Canonical semantics remain authoritative.** At reviewed `vigil-utils`
`a2bea934a08ae594f596a2dbc82e80593096a176`, enforcement rejects minimum violations,
invalid lanes and parse warnings. It still treats floating refs as unresolved
without rejecting them, drops prerelease suffixes when comparing versions, and
treats a low declared floor as advisory while relying on resolved pins. These
are outstanding canonical-checker concerns, not fixes delivered by this adapter.
`--enforce` success is therefore the selected checker's result, not proof of
complete SemVer/PEP440 compliance or installed/loaded fleet version alignment.
Expand adoption only after those semantics and the applicable lanes are reviewed.

The adapter's fixture tests run through `tests/run.sh fleet_versions`; the
normal suite includes them. They prove real CLI delegation, exact exit-code
propagation, clean/provenance refusal and environment isolation. Canonical
policy correctness remains covered by vigil-utils' own tests and ratchet.

## 10. Revert / rollback

- **Whole QA layer (keep MVC):** restore `~/.git-hooks.pre-qa-backup`:
  `rm -rf ~/.git-hooks && cp -r ~/.git-hooks.pre-qa-backup ~/.git-hooks` (then
  `rm -rf ~/.git-hooks/common/qa-rules` if desired). Also remove the
  `qa_gate`/`nul`/QA lines from the pre-commit sentinel (or use the backup).
- **Everything (MVC + QA):** restore the original pre-everything state:
  `rm -rf ~/.git-hooks && mv ~/.git-hooks.pre-mvc-backup ~/.git-hooks`.
- **Granular:** delete the `# >>> git-guard mvc >>>` … `# <<< git-guard mvc <<<`
  blocks in `pre-commit`/`post-commit`; `rm` `qa_gate.sh`, `qa-gate.conf`,
  `qa-sgconfig.yml`, `qa-rules/`, and `~/.config/codex-security/git-hooks/pre-commit`.
- **Per-check:** set the offending check to `off` in `qa-gate.conf` (global) or a
  repo `.qa-gate.conf` (one repo). No file deletion needed.

## 11. preserve/* exemption

A preservation commit snapshots work-in-progress that the hooks did not author,
so a repo's language/lint gates (clarius's lefthook ast-grep/pyright/
rust-no-panic, intublade's `astgrep_panics=strict`) refuse it. That pushed
preservation out of commits and into fragile `git stash create` objects. The
exemption lets such a commit through with **only the structural checks**.

**It applies only when both hold:**

- the branch is `preserve/*` (at pre-push: **every** updated remote ref is
  `refs/heads/preserve/*` or `refs/preserve/*`), and
- the message carries `Preserve-Of: <ref-or-sha>` and the value resolves to a
  commit (`git rev-parse --verify <value>^{commit}`). Only ref names and shas
  are accepted. Revision syntax such as `:/text` or `@{...}` is refused, so a
  trailer naming nothing unlocks nothing.

```
git switch -c preserve/clarius-wip-20261004
git add -A
git commit -m "preserve: WIP from the clarius lane" -m "Preserve-Of: $(git rev-parse --short HEAD)"
```

**What still runs:**

| Check | Where it lives | On an exempted commit / push |
|---|---|---|
| Secret scan (BLOCK) | `pre-commit` step 1, `common/secret_scan.sh` | runs before the exemption is consulted; at pre-push, every new commit being pushed is scanned too (`refs/preserve/*` written by `update-ref` never met a commit hook) |
| NUL / reserved-path cleanup (BLOCK) | `pre-commit` step 2, `common/nul-cleanup.sh` | runs before the exemption is consulted |
| Large-file guard (WARN) | `common/qa_gate.sh` | runs via explicit `qa_gate.sh --only largefile` (listed in `GG_PRESERVE_QA_STRUCTURAL`, `common/preserve.sh`). It is warn-only, as everywhere |

**Scan authority.** Ordinary `pre-commit` invokes the secret scanner and QA gate
without selectors: staged added lines and the full configured gate always run.
Ambient `GIT_GUARD_SECRET_SCAN_COMMITS` and `QA_ONLY_CHECKS` are ignored.
The preserve helper explicitly requests `secret_scan.sh --commits <full-sha> ...`
for pushed history; every argument must name an existing commit using the
repository's full hexadecimal object ID. Its structural-only QA call uses
`qa_gate.sh --only largefile`. Missing or unknown arguments fail closed. These
arguments select a scan, and do not grant a preservation exemption: branch,
trailer and push-ref admission remain in `preserve.sh`.

**What it skips:** the rest of `qa_gate.sh` (the language and lint checks) and
the repo's downstream chain (`GIT_GUARD_DOWNSTREAM_HOOK` /
`GIT_GUARD_DOWNSTREAM_PRE_PUSH`, `.git-guard/pre-commit.local` /
`pre-push.local`, `lefthook run`).

**How it works.** The message does not exist yet at pre-commit, so on a
`preserve/*` branch pre-commit runs the structural checks and writes a deferral
marker (`$(git rev-parse --git-path git-guard/preserve-deferred)`, holding the
index tree and branch). The `commit-msg` hook consumes it. A valid trailer logs
the exemption and passes. A missing or invalid trailer, or a marker that does
not match the commit, re-runs the full `pre-commit` right there, so no QA is
skipped without a valid trailer. pre-commit deletes any marker it did not write
itself.

**Logging.** Every use prints `git-guard: preserve exemption USED (...)` on
stderr and appends a line to
`$(git rev-parse --git-common-dir)/git-guard/preserve-exemptions.log`. That is
one log per repository, shared by its worktrees, with the timestamp, hook,
branch or refs, the index tree or commit count, the resolved `Preserve-Of`
values, and what was skipped.

**Opt-out:** `preserve_exemption=off` in the repo's `.qa-gate.conf` (§5), or
`GIT_GUARD_PRESERVE_EXEMPTION=0` in the environment. The environment can only
disable it. A malformed `.qa-gate.conf` also disables it (fail closed), and the
normal gate then reports the error.

## 11a. Pre-push pass cache

A repo's pre-push gate can take minutes. stm32n6570's unit suite took 10-18
minutes on a loaded bench host on 2026-11-29, and a push the remote then
refused (non-fast-forward, network, auth) ran the whole gate again on retry.
The pass cache ([prepush_cache.sh](../hooks/common/prepush_cache.sh)) lets an
identical retry skip the repo's downstream gate, and only that gate. LFS upload,
identity attestation, the `preserve/*` exemption, the pushed-range secret
scan, hygiene and the quality mandate run on every push as before.

It is off unless enabled: `git config gitGuard.prepushCache true` in a repo
(or globally), or `GIT_GUARD_PREPUSH_CACHE=1` for one push.
`GIT_GUARD_PREPUSH_CACHE=0` forces it off. A cached pass is used only when
all of these hold:

- the downstream provider is a runnable `GIT_GUARD_DOWNSTREAM_PRE_PUSH`,
  `.git-guard/pre-push.local` or lefthook (a `pre-commit` provider is never
  cached), its raw file bytes hash cleanly (`git hash-object --no-filters`),
  and repository resolution matches the pushed repository;
- no `LEFTHOOK_*` variable is set (`LEFTHOOK_CONFIG` replaces the config,
  `LEFTHOOK_EXCLUDE` drops commands) and neither the lefthook config nor a
  `lefthook-local` file declares `extends` or `remotes` (a bare, double- or
  single-quoted key, in YAML, JSON or TOML). Those inputs live
  outside the tree, so the key cannot see them changing. A pass recorded under
  a passing `LEFTHOOK_CONFIG` override was once reused after the override was
  removed, which skipped the failing default gate; such a push is now never
  cached;
- the worktree is clean: no staged, unstaged, untracked, or submodule change
  (`--ignore-submodules=none`), and no `assume-unchanged` or `skip-worktree`
  index flags in the worktree or any initialized submodule (ignored files do
  not count);
- every ref the push publishes has HEAD's tree, so the gate that ran in this
  worktree tested what is being published. The pre-push ref binding already
  refuses a changed ref whose commit is not HEAD before the cache is consulted;
  this check is the cache's own guard behind it;
- a record exists for the key, written only after the same gate exited 0 in
  this worktree and post-gate revalidation reproduced the exact pre-gate key
  (any mid-gate edit to tracked files, index, HEAD, submodules or provider
  skips recording), and is younger than `gitGuard.prepushCacheTtlMinutes`
  (default 1440).

The key hashes HEAD's commit and tree, the raw on-disk tracked worktree content
digest (`git hash-object --no-filters`, so Git clean filters cannot hide
tracked source edits from `git status`), the worktree path, git-guard's
`VERSION`, the remote name and URL, the exact ref transaction stream (local
ref, local commit, remote ref, previous remote tip), the provider identity
(its kind plus verified raw `--no-filters` content hashes of the hook file or
lefthook config, any `lefthook-local` override and the lefthook version, plus
a hash of the command-scope Git config every provider inherits:
`GIT_CONFIG_PARAMETERS` from `git -c` and `--config-env`, the
`GIT_CONFIG_COUNT` key/value pairs and the `GIT_CONFIG_GLOBAL`, `_SYSTEM` and
`_NOSYSTEM` variables, so a pass under one setting never serves a push made
under another), the recursive submodule checkout state (initialized vs uninitialized, each gitlink
commit and path, plus each initialized submodule's raw tracked worktree content
digest) and `GIT_GUARD_PREPUSH_CACHE_SALT`. Ignored files
are invisible to the key, so a gate that reads build outputs, a toolchain or
other environment variables should put their identity in the salt. Any change to the remote, target ref,
remote tip, commit SHA, provider readiness, or submodule state (including
initializing or deinitializing a submodule) misses the cache and runs the gate.
A failed gate is never recorded. A hit prints `git-guard pre-push: downstream
gate skipped: this clean tree passed it N min ago in this worktree` before the
usual receipt. Records live in
`$(git rev-parse --git-common-dir)/git-guard/prepush-pass/` and expire with
the TTL. [tests/45-prepush-cache.t.sh](../tests/45-prepush-cache.t.sh) covers
the identical-retry positive control and every negative condition above.

## 12. Backlog hygiene limits

Clear merged worktrees, branches and PRs before starting new work. In
enforce mode, [hygiene.sh](../hooks/common/hygiene.sh) refuses a push that creates
a new remote branch when the stale-branch or open-PR count exceeds its limit.
A linked-worktree overage warns at checkout and on first push. This lets a
local branch reach review and merge so its checkout can drain. Git runs
`post-checkout` after adding the linked checkout.
Commits, pushes of existing branches, deletes, tags, `preserve/*` pushes and
the first publish of the default branch (`main`, `master` or the base's own
name) are never blocked. Only the check's refusal code refuses a push; any
other failure of the check prints a warning and the push proceeds. (The check
signals a refusal with exit 77, so a crash is never mistaken for one.) `post-checkout` prints a warning after `git worktree add`
when the repo is over a limit, and never fails.

| Key (`git config`) | Default | Counts |
|---|---|---|
| `hygiene.mode` | `enforce` | `enforce`, `warn` or `off` (`GIT_GUARD_HYGIENE` beats it) |
| `hygiene.maxWorktrees` | 3 | linked worktrees, primary excluded; advisory in hooks; `0` turns the check off |
| `hygiene.maxStaleBranches` | 5 | local branches whose upstream is gone or whose tip is merged into `<remote>/HEAD`; `main`, `master`, `preserve/*` and branches a worktree uses (checked out, or under an in-progress rebase, `rebase --update-refs` or bisect) are excluded; `0` is off |
| `hygiene.maxOpenPRs` | unset (off) | open non-bot PRs on the GitHub remote, through `gh api` REST; set it to enable |
| `hygiene.exemptLockPrefix` | `vigil.operator-release/`, `vigil.fleet-build/`, `vigil.operator-build/` (set by `defaults` when none is configured) | multi-valued; a worktree locked with a reason that starts with one of these is infrastructure (for example `vigil.operator-release/`, `vigil.fleet-build/`, or a vigil-spark `vigil.operator-build/v1` build worktree that `operator_build_prune.py` retires) and is never counted or drained |
| `hygiene.baseRef` | unset | integration ref used when `refs/remotes/<remote>/HEAD` is not set; without either, `refs/remotes/<remote>/main` or `/master` is tried, and if none exists the merged test is skipped |
| `hygiene.drainMinAgeMinutes` | 1440 | `drain` keeps a worktree whose HEAD moved (worktree add, checkout, commit) within this many minutes, because a fresh worktree is clean and "merged" but may be another agent's live checkout; `0` disables |
| `hygiene.preserveDir` | `${XDG_STATE_HOME:-~/.local/state}/git-guard/preserve` | where `drain` writes bundles |
| `hygiene.sync` | unset (on) | `false` in a repository keeps `sync` out of it; `false` globally turns `sync` off everywhere that does not set it back |
| `hygiene.syncExclude` | unset | multi-valued, read from the global and system config only, never a repository's own; a path or glob (`~` expanded) that `sync` neither fetches nor moves, nor anything below it. Lines of `${XDG_CONFIG_HOME:-~/.config}/git-guard/sync.exclude` (`#` comments allowed) count the same. Use it for a repository this host must not write to, such as one another org owns |
| `hygiene.syncRemove` | unset (off) | `true` in the global or system config makes `sync` run `drain --apply --unattended` in each repository instead of the dry run; a repository's own `false` opts it out, and its own `true` alone does nothing. See "Auto-remove" below |
| `hygiene.custodyBus` | unset (on) | global only; `false` lets `--unattended` grant custody without asking agent-bus for claims |
| `hygiene.custodyBusCommand` | `agent-bus` | global only; the agent-bus CLI that `--unattended` asks for claims (a systemd timer's PATH is short, so give a full path) |
| `hygiene.syncRoots` | `~/dev/repos`, `~/.claude/repos` | multi-valued (`git config --global --add`); `sync` takes each directory that has a `.git` directory, and each direct child that does |
| `hygiene.syncFetchTimeout` | 60 | seconds allowed for each remote fetch in `sync` |
| `hygiene.syncDrainTimeout` | 300 | seconds allowed for each repository's drain dry run in `sync` |

**Audit the preservation folder.** The [Rust helper](../tools/git-guard-preserve/src/main.rs)
counts files and bytes directly under the checkout's named folder in
`hygiene.preserveDir`. Install it once from the reviewed checkout. For example,
in a POSIX shell with the default Cargo install location:

```sh
cargo install --locked --path tools/git-guard-preserve
export GIT_GUARD_PRESERVE_BIN="${CARGO_HOME:-$HOME/.cargo}/bin/git-guard-preserve"
sh bin/git-guard hygiene report
git-guard-preserve --repo "$PWD" --inventory-only
git-guard-preserve --repo "$PWD"
```

The [report](../hooks/common/hygiene.sh) uses the configured executable only
for offline inventory. Automatic hooks do not launch it. An unavailable
inventory is unknown. The last command audits one repository against a
fresh advertisement from its origin and prints JSON. It leaves the files in
place. Check the origin and checkout first, particularly when two checkouts
share a basename. Use `--directory` with an absolute path to inspect a legacy
folder. An inventory of one folder excludes siblings and nested folders.

After reviewing the list and checking that no writer is active, running
`git-guard-preserve --repo "$PWD" --apply` rechecks eligibility. The
[bundle checks](../tools/git-guard-preserve/src/bundle.rs) require the
single-tip Git Guard format, matching SHA-256 sidecar and an exact object ID
advertised on a branch or pull request head. This includes a squash
merge whose original tip survives only on the pull request. A commit
somewhere behind a remote tip, a manual backup, multiple heads, a missing
sidecar or an unreadable remote cannot authorize removal. Preserve the
JSON receipt and check the exit code. A failed invocation can leave work
partly done. A failed write or flush of the receipt returns exit code 2.
It cannot undo a completed deletion. Inventory the folder before retrying.

Use a trusted checkout and verify the SSH or HTTPS destination, including
any SSH aliases and commands. The helper rejects local paths, file URLs,
custom upload-pack settings, encoded authorities and literal IP addresses.
Only plain login names are accepted. A missing default folder counts as empty
only after the tool checks the existing directories above it. A dangling link
or an unreadable ancestor makes the inventory unavailable. Tags do not count.
It asks the server again after hashing each candidate. A ref can still move
after that check. Keep any archive that must survive future remote changes.

Upgrade the [drain writer](../hooks/common/hygiene.sh) before using apply.
Both hold the same `.git-guard-retention.lock` directory during changes.
Older writers and manual operations cannot observe that lock. After an
interruption, confirm the owner has exited before removing an empty lock.
The [contract tests](../tools/git-guard-preserve/tests/contract.rs) use a
separate local Git server fixture. See the [review record](PRESERVE_REVIEW.json).

**Plan archive storage across local roots.** To size one off-device archive
before copying anything, run the [storage planner](../tools/git-guard-preserve/src/storage.rs)
from any directory. Give it one or more disjoint, absolute paths on local
storage. Avoid network mounts and run when writers are idle.

```sh
git-guard-preserve --storage-plan --root "$HOME/.local/state/git-guard/preserve"
git-guard-preserve --storage-plan --root /data/preserve --root /data/legacy --grace-days 14
```

The planner reads regular `*.bundle` files at each root and one directory
below it, including legacy files without sidecars. It hashes the entire
content without calling Git, connecting to an origin, copying or deleting
anything. It refuses overlapping roots, links, missing directories and
changes detected while reading a file. On exit 2 discard any partial output.

In the [tested JSON report](../tools/git-guard-preserve/tests/storage.rs)
(`git-guard-storage-plan/v1`), each key under `objects` is one proposed
`sha256/<full digest>` archive object with its byte length and source paths.
`bytes` counts logical bytes by path. `unique_bytes` counts each digest once.
`duplicate_bytes` is the difference. Hard links and filesystem compression
can make actual disk use smaller. The plan treats different pack encodings
of the same commits as different content.

`past_grace_bytes` counts paths last modified at least seven full days ago
by default. A future timestamp gives `age_days: null` and stays within grace.
Age and matching hashes establish neither that a bundle can be restored nor
that another machine has a copy. Verify the archive, its prerequisite commits
and a restore before any separate retention decision. Keep reports private
because they name local paths.

Repo-local values beat global ones (git's own precedence), so a repo with a
legitimate need sets `git config hygiene.maxWorktrees 6` locally. Anything
that cannot be measured (no base ref, no `gh`, offline, not GitHub) is
skipped, never blocked.

**Escape hatches.** `GIT_GUARD_HYGIENE=warn git push …` for one push,
`GIT_GUARD_HYGIENE=off` to skip, `GIT_GUARD=0` for all hooks. Never the
hook-skip flag.

**Draining.** The CLI is not on PATH by default; run it as
`sh ~/.local/share/git-guard/current/bin/git-guard hygiene …` (hook messages
print the exact path). `git-guard hygiene report` prints counts against limits;
`check` exits 1 when over. `git-guard hygiene drain` is a dry run; `--apply`
removes only what passes every check:

- its HEAD has not moved within `hygiene.drainMinAgeMinutes` (default a day);
- the worktree is not locked (or exempt), has no staged, unstaged or untracked
  changes, and no merge, rebase, cherry-pick, revert or bisect in progress;
- it has no ignored files, unless `--allow-ignored` (`git worktree remove`
  deletes ignored files);
- its tip is an ancestor of the base, or every commit is patch-equivalent, or
  every file it touched has the same content on the base (squash merge);
- no stash was made on the branch, and its upstream, if still present, did not
  move after the merge (LEARNED_RULES 48).

Merge state is judged from your remote-tracking refs, so run
`git fetch --prune` first; drain does not fetch. Plain drain is not
owner-aware: read the dry-run list and use `--apply` only when every item is
yours or is covered by an explicit custody transfer. `--unattended` (below)
adds the custody check.

Before anything else, drain reads which branches the worktrees are using:
each git dir's HEAD and its rebase and bisect state. If it cannot list or
search `.git/worktrees`, a worktree's git dir or rebase state directory, or
cannot read a HEAD or state file that exists, it cannot tell which branches
are in use, so it treats every branch as in use: the dry run and `--apply`
both exit non-zero, remove nothing and name the path that could not be read.
If `git worktree list` itself fails, the refusal repeats git's own error
lines (prefixed `git:`); a common cause is a shell that sets
`GIT_CONFIG_COUNT` without every `GIT_CONFIG_KEY_n`/`GIT_CONFIG_VALUE_n`
pair, which makes every git command fail.

A tip that is not an ancestor is preserved before anything is removed: it is
pinned to a temporary ref, bundled, verified with `git bundle verify`, a
`.sha256` file is written beside the bundle, and only then is the temporary ref
deleted. If any of those steps fails, nothing is removed. When Git reports
shallow history or cannot establish whether the repository is shallow, drain
keeps any tip that needs preservation and does not create or reuse a bundle.
A bundle made in a shallow clone can pass local verification and still omit
parents needed for restore. Use a complete clone for bundle-dependent cleanup.
Dry-run inspection and cleanup of exact ancestors remain available.

Every branch is deleted with an atomic compare-and-delete of the checked tip
(`git update-ref -d <ref> <tip>`), never `git branch -d`, which deletes whatever
the branch points at now. An ancestor of the base needs no bundle; squash-merged
work is deleted only after its bundle exists. Because a same-tip checkout does
not move the ref, every worktree's use of the branch is read again right before
the delete, and the branch is kept if any worktree has it checked out or is
rebasing or bisecting it (a worktree in that state is listed as detached; drain
reads its rebase and bisect state files, as `git branch -d` does), or if that
scan fails. Right before a worktree is removed, its HEAD, branch, status
(including ignored files, unless `--allow-ignored`) and in-progress operations
are read again, and it is kept if anything changed since inspection. A branch
whose upstream is gone but whose commits are not on the base is bundled and
kept for its owner. Removal uses plain
`git worktree remove`, never force. A nonzero removal exit stops that drain
before any subsequent checkout or branch deletion. Git can remove the
registration while checkout files still exist. The failure log shows both
paths' presence, Git's error, the branch tip and the bundle path when present.
Completed removals remain in the sync ledger. Inspect and reconcile the failed
checkout before retrying. The `hygiene_partial_remove` selector in
[`tests/29-hygiene.t.sh`](../tests/29-hygiene.t.sh) injects refusals before and
after deregistration and restores the preserved checkout from its bundle and
known base. Remote branches are left to GitHub's
`delete_branch_on_merge`. Missing worktree registrations (`prunable`) are only
reported, because the drive may simply be offline.

**Global defaults.** `install.sh` (and `git-guard hygiene defaults`) sets these
global keys only when they are unset: `fetch.prune=true`,
`worktree.guessRemote=true`, `rerere.enabled=true`, `hygiene.maxWorktrees=3`,
`hygiene.maxStaleBranches=5`, and the three infrastructure lock prefixes above
(seeded only when no `hygiene.exemptLockPrefix` is set globally, so removing
one of them is respected). Because of that rule, a host that already has the
older two prefixes does not gain `vigil.operator-build/` from `defaults`; add it
with `git config --global --add hygiene.exemptLockPrefix vigil.operator-build/`.
Two keys are deliberately left alone. Shortening `gc.worktreePruneExpire` would
prune the registration of a worktree whose drive is merely offline.
`fetch.pruneTags` would delete local-only tags on every fetch.
`install.sh --uninstall` does not remove these keys.

**Relation to vigil-utils.** `tools/backlog_caps/report.py` with
`policy/backlog-caps.toml` is the fleet-wide, lane-attributed GitHub report
(per-lane PR and worktree caps, remote stale branches). git-guard is the
local, per-host enforcement half. The units differ: `hygiene.maxWorktrees`
counts every linked worktree of one repo on one host;
`agent_worktrees_per_repo` and `active_worktrees_per_lane` are lane-attributed.

---


### Sync: fast-forward clean checkouts

Owner direction (2026-10-30): more repositories should fast-forward on their
own, so the backlog drains with less effort. `git-guard sync` (the same as
`git-guard hygiene sync`) does one pass:

1. It takes every repository under `hygiene.syncRoots` (a root that is itself
   a repository counts too). It skips, before any fetch, a repository with
   `hygiene.sync=false` and one the host excludes: an entry of a global
   `hygiene.syncExclude` or a line of `~/.config/git-guard/sync.exclude`,
   each a path or glob that also covers everything below it. The host
   exclude needs no write to the repository, so it is the way to keep `sync`
   off a checkout you must not change (its report record says
   `excluded (<source>: <entry>)`). An entry that names an existing
   directory also matches its physical path.
2. It fetches each repository once per remote that `origin` or a checked-out
   branch tracks: `git fetch --prune`, bounded by `hygiene.syncFetchTimeout`,
   with `GIT_TERMINAL_PROMPT=0`, `GCM_INTERACTIVE=never` and, unless you set
   one, `GIT_SSH_COMMAND='ssh -o BatchMode=yes -o ConnectTimeout=10'`. An
   inherited `GIT_DIR` and the other git local variables are dropped first.
3. It fast-forwards each checkout to the commit it compared with HEAD. A concurrent fetch can update the remote-tracking ref, so sync passes the compared commit SHA to `git merge --ff-only`. It attempts the fast-forward only when
   every one of these holds, and otherwise logs one skip with the reason:
   - the path is not under `/opt/` and has no `_work` or `actions-runner`
     component (deployment slots and runner work dirs);
   - the worktree is not locked; HEAD is a branch, not `preserve/*`;
   - a primary checkout is on the default branch (`<remote>/HEAD`); a linked
     worktree may be on any branch;
   - the branch tracks a configured remote, that remote's fetch succeeded in
     this pass, and the upstream ref still exists;
   - no merge, rebase, cherry-pick, revert or bisect is in progress, and there
     is no `index.lock`;
   - no index entry is skip-worktree or assume-unchanged;
   - `git status` shows nothing, untracked files included (ignored files are
     fine, but the fast-forward refuses to overwrite one that upstream now
     tracks, logged as `merge-refused`);
   - the branch has no commits ahead of its upstream and is behind it;
   - no process other than `sync` and its ancestors has its working
     directory in the tree, read from `/proc/<pid>/cwd`. Services run from
     checkouts. Processes of other users whose cwd cannot be read are not
     seen. Off Linux there is no such check yet, so every candidate is
     skipped with `cwd-check-unavailable`.
4. It runs `git-guard hygiene drain --dry-run` in each repository, bounded by
   `hygiene.syncDrainTimeout`, and writes everything to
   `${XDG_STATE_HOME:-~/.local/state}/git-guard/sync-report.json`: one record
   per checkout (`ff`, `would-ff`, `current` or `skip`, the reason, and the
   before and after commits), one per fetch, and the drain lines and exit code
   per repository. The file is replaced atomically.

`sync` never deletes, never resets and never merges anything that is not a
fast-forward. It runs the repository's own hooks as `git pull` would. It
prints nothing on stdout: one line per checkout goes to stderr (the journal,
under the timer), then a summary. `--dry-run` fetches and decides the same way
but moves nothing (`would-ff`). `--no-drain` leaves the drain section empty. A
lock in the state directory keeps two passes apart; a lock older than two
hours is treated as a crashed run.

**Auto-remove (opt-in, default off).** Owner direction (2026-10-31): sync may
remove what drain already proves integrated, but never another lane's work
without proof of custody. With `hygiene.syncRemove=true` set globally, each
pass runs `drain --apply --unattended` in place of the dry run (`sync
--dry-run` runs `drain --dry-run --unattended`, which shows the custody
verdicts and removes nothing). With removal on, sync fetches every remote that
a local branch's upstream lives on, plus the remote that owns the integration
ref drain will use (`<remote>/HEAD`, else `hygiene.baseRef`, which may name
any remote, including one whose name has a slash), not only the remotes of
checked-out branches. A repository keeps the plain dry run, and the report
says `removal withheld`, when any of those fetches failed or timed out, when an
upstream's remote has no URL (it cannot be fetched), when nothing was fetched,
or when the integration ref is unknown, is not a remote-tracking ref (a local
branch, a tag, a commit) or belongs to a remote this pass did not fetch. An
upstream that is a local branch (remote `.`) needs no fetch. A successful
fetch is not taken as proof either, since a narrow or negative refspec
(`remote.<r>.fetch`) can leave a ref untouched. Each ref that drain reads is
compared with `git ls-remote` of its remote: the integration ref
`refs/remotes/<r>/<b>` against `refs/heads/<b>`, and every local branch's
upstream (`branch.<b>.remote` and `.merge`) against what `<b>@{upstream}`
resolves to. Removal is withheld (`... is stale`) on any difference, or when a
remote cannot be listed. An upstream that is absent on both sides is
consistent: it is gone. An integration ref whose remote-side name differs
under a custom refspec cannot be proven fresh, so removal is withheld. Drain judges integration from
remote-tracking refs, and after a failed fetch those refs are stale: they can
miss an upstream that resumed after its merge. `--unattended` is ordinary drain plus:

- it refuses `--allow-ignored` outright. A tree holding ignored data (a venv,
  build output) is always kept, because nothing is ever archived; only
  bundles and manifests are written;
- the age guard cannot be shortened below a day, whatever a repository sets
  in `hygiene.drainMinAgeMinutes`. It covers stale branches too, by each
  branch's own reflog (a branch with no reflog has an unknown age and is
  kept);
- every removal needs custody. First, a line of
  `${XDG_CONFIG_HOME:-~/.config}/git-guard/custody.grants`,
  `<repo path or glob><TAB><branch glob>` (`#` comments, `~` expanded),
  must match the repository's physical path and the branch (`(detached)`
  for a detached worktree). Then, unless `hygiene.custodyBus=false`, no
  agent-bus claim of any status may name the branch or the path. The
  listing is parsed with Python 3 and matched on decoded strings, so a JSON
  escape (`\/`, `\u00e9`, `\"`) cannot hide a name. A missing CLI, a failed
  or timed-out read (20 s), output that is not an object with a `claims`
  list of objects, one that carries an `error`, or a host with no Python 3
  keeps every item. The CLI is read once per repository per pass;
- a worktree is removed only when no process has its current directory in
  the tree, the same check sync makes before a fast-forward. It runs after
  custody and again right before `git worktree remove`; no process is exempt,
  not even the shell that started the run. Off Linux there is no `/proc` to
  ask, so every worktree is kept (`cwd-check-unavailable`), as sync keeps
  every checkout there. Processes of other users whose cwd cannot be read are
  not visible to the check.

Every drain, attended or not, also keeps a worktree whose index has
`skip-worktree` or `assume-unchanged` entries: they hide modified bytes from
`git status`, so its clean check cannot see them. It also keeps a worktree
whose `index.lock` exists, checked at inspection and again as the last step
before `git worktree remove` (`locked: index.lock`): a git process run with
`git -C` can hold that lock while its cwd is elsewhere, where the in-use check
cannot see it.

Each drain line names the tip's `Agent:` trailer and the custody verdict.
Each removal is recorded in the report's `removals` array and appended to
`${XDG_STATE_HOME:-~/.local/state}/git-guard/sync-removals.jsonl`, with its
repository, kind, path, branch, tip, how it was integrated, bundle, agent and
custody reason. The report is replaced on every pass, but the manifest is
only ever appended to. An ancestor of the base is removed without a bundle,
as with plain drain, because the base still reaches it.

**Timer.** `git-guard sync install-timer` writes
`~/.config/systemd/user/git-guard-sync.{service,timer}`: a oneshot service at
`Nice=19` and `IOSchedulingClass=idle`, and a timer with `OnCalendar=*:0/30`,
`RandomizedDelaySec=600` and `Persistent=true`. It then runs
`systemctl --user daemon-reload` and `enable --now`. When the running release
is the one the store's `current` link points at, the service starts
`<store>/current/bin/git-guard`, so `git-guard update` moves the timer with
it. Logs: `journalctl --user -u git-guard-sync`. `uninstall-timer` disables
and removes both units. There is no Windows scheduler yet; on Windows run
`git-guard sync` by hand. A scheduled-task installer is a follow-up.

**Interplay.** dtm-claude's SessionStart hook `ff-live-clone.mjs`
fast-forwards the live dtm-claude clone under the same rules. When both run
at once, git's `index.lock` makes one of them refuse; the next pass catches
up.

Tests: [`tests/36-sync.t.sh`](../tests/36-sync.t.sh).

## 13. Quality mandate

**What it is.** The owner's commit-time quality mandate (2026-10-14): pydantic v2
only, no strings as enumerations, no explicit `Any`, no error path that turns a
failure into `None`/`False`/an empty value, clearly typed and informative errors,
no silent failures. The canonical policy text is vigil-ai-tpm
`templates/strict-python-module/RULES.md` at commit `ecbedf353d4a`; each rule
below also cites the repo line it comes from. Enforcement lives in
[`hooks/common/mandate_scan.sh`](../hooks/common/mandate_scan.sh) (a POSIX entry
point) and [`mandate_scan.py`](../hooks/common/mandate_scan.py) (standard library
only, run with `python3 -I`). Its ast-grep rules are in
[`rules-examples/mandate/`](../rules-examples/mandate/), which the §4 rule cache
does not read, so nothing is reported twice.

**Where it runs.**
- **pre-commit**, through `qa_gate.sh` (`qa_check_mandate`), on staged `*.py` and
  `*.rs`. The staged content is exported with `git checkout-index` into a
  temporary tree; the working tree is never read. A commit with no staged `*.py`
  is scanned by `mandate_native.sh`, in sh, git, awk and ast-grep, with no
  interpreter run or probed (git-guard #118): the same index policy, rules
  (rust_panic, suppression_reason), test-path and vendored exemptions,
  suppressions, merge-parent intersection, output and exit codes. Staged Python
  keeps the Python scanner. Test 42 (`native_staged_mandate`) runs that route
  with interpreter tripwires on PATH and checks its rule table against
  `mandate_scan.py`. Every git, `qa_gate.sh` and ast-grep run on that route is bounded
  by `GIT_GUARD_MANDATE_TIMEOUT` (default 300 s) through `timeout -k`, as the Python
  scanner bounds its tools. That includes the `sg --version` probe that tells ast-grep
  from util-linux `sg` when only `sg` is on PATH, and, on the scanner route,
  `mandate_scan.sh`'s Python interpreter probe. A timeout, an invalid value or a host
  without a usable `timeout` is a TOOL ERROR (2). Comment text keeps its tabs, so
  `//<TAB>ast-grep-ignore` needs a reason as it does with a space. One difference from
  the Python scanner is deliberate: a staged name that contains a tab or newline and
  could be a Rust file (it contains `.rs`) is a TOOL ERROR. The native route's records
  are tab- and newline-separated and cannot carry it, and before this refusal such a
  file escaped the scan silently. Rename the file (codex autopilot review of #121).
- **pre-push**, through `hooks/pre-push`, only for a pushed commit that carries
  `.git-guard/mandate-baseline.json` (the debt register below). A repo without
  one pushes exactly as before and the scanner prints nothing. `mandate_scan.sh`
  makes that selection in sh and git alone (`mandate_pushed_baselines`), so such a
  push runs no interpreter and probes for none (git-guard #118); a ref list git
  cannot resolve is a TOOL ERROR (exit 2), never a pass.
- **Directly**, from a repo whose own hooks replace git-guard's (vigil-utils,
  vigil-spark): `sh <git-guard>/hooks/common/mandate_scan.sh --staged`, or
  `--range origin/main..HEAD` in CI. `qa.enabled=off` does not switch it off;
  `mandate.enabled=off` does. A direct caller owns the preserve/* decision:
  the exemption in §11 covers only the hook path.

**POSIX prerequisite: `timeout(1)` with `-k`.** On Linux, WSL, macOS and other POSIX
hosts, pre-push identity attestation, the pre-push mandate selection and the native
pre-commit mandate route all run their tools under `timeout -k`, from GNU coreutils
or uutils coreutils. Without a usable `timeout` (for example on stock macOS, which
ships none), the mandate prints `git-guard mandate TOOL ERROR` and exits 2, which
makes pre-push refuse every push unless `mandate.enabled=off`. Identity attestation
fails closed with exit 3. Neither falls back to running
unbounded, and neither passes. Install coreutils first (on macOS, `brew install
coreutils` provides `gtimeout`; put a `timeout` from it on PATH). Before you roll out a
git-guard release, check it on each host with `timeout -k 1 5 sh -c :`.

**Policy comes from the snapshot being checked.** The repo layer of the
config (`.qa-gate.conf`, else `.git-guard/qa-gate.conf`) is read from the same
snapshot as the code: from the **index** at pre-commit (`git cat-file blob
:.qa-gate.conf`), and from **each pushed commit** at pre-push. A multi-ref push
therefore judges every ref by its own committed policy, a checkout with
`mandate.enabled=off` cannot switch off a pushed branch whose own conf is on, and
an unstaged conf edit has no effect on the commit (stage it). The global
defaults and the machine overlay (`qa-gate.conf.local` beside `qa_gate.sh`)
still apply on top; every summary line ends with `policy: <snapshot> <file>`,
naming the overlay when one is present, so the governing policy is never an
invisible input. (git-guard #72 review; `qa_gate.sh --get-prefix mandate.
--repo-conf FILE` is the interface.)

**Output encoding.** The scanner writes stdout and stderr as UTF-8 on every
platform (`utf8_output()` in `mandate_scan.py`). A piped stream would otherwise
use the locale code page: on Windows that is cp1252, and the summary line's em
dash reached callers as the byte 0x97, which a UTF-8 decoder rejects
(pyclarius-vigil#399). The wrapper runs Python with `-I`, which ignores
`PYTHONIOENCODING` and `PYTHONUTF8`, so the setting lives in the scanner.
`t_case_quality_mandate_utf8` in
[`tests/32-quality-mandate.t.sh`](../tests/32-quality-mandate.t.sh) checks the
PASSED and BLOCKED lines under a forced cp1252 stream.

**Severities.** One key per rule, `mandate.<rule>=off|warn|changed|block`:

| value | effect |
|---|---|
| `off` | the rule does not run |
| `warn` | findings on added/modified lines are printed; the commit proceeds |
| `changed` | findings on added/modified lines **block**; old debt in a touched file does not |
| `block` | any finding anywhere in a staged file blocks |

Changed lines come from `git diff --cached -U0 -M --diff-filter=d --ignore-cr-at-eol`
for the index and the corresponding diff between commits for ranges. Rename
detection and [Git's CR handling](https://git-scm.com/docs/git-diff/2.20.0#Documentation/git-diff.txt---ignore-cr-at-eol)
keep moves and CRLF conversions from turning old findings into new ones. A finding
counts as changed when any line of its span is an added line. Use a Git build
that supports this flag. An unsupported flag fails the scan as a tool error.

Both [the Rust-only staged path](../hooks/common/mandate_native.sh) and
[the mixed and range scanner](../hooks/common/mandate_scan.py) collect the
full path list separately. A file changed only by line endings still gets
whole-file `block` checks. Run `sh tests/run.sh mandate_crlf` to exercise
[all three routes](../tests/32-quality-mandate.t.sh) with real Git snapshots
and ast-grep, including a new panic next to an inherited one. The
[review record](MANDATE_CRLF_REVIEW.json) ties the selector and scanner
sources to the tested commit.

During a staged merge, [staged_changes](../hooks/common/mandate_scan.py) reads the
per-worktree `MERGE_HEAD` and verifies HEAD and every merge parent. Only index
postimage lines added relative to **all** parents count as changed. This lets an
unrelated registry merge inherit main's existing debt, while new resolution code
still blocks. The union of changed file paths remains subject to whole-file
`block` rules. Missing or invalid merge parent commits refuse the scan.

`--range BASE..HEAD` and `BASE...HEAD` still scan the entire supplied base-to-head
diff. They do not use only the final merge's parents: that would hide violations
introduced by earlier unpublished commits. The existing
[quality-mandate case](../tests/32-quality-mandate.t.sh) covers the actual Audio
main-side `Mapping[str, Any]` failure, a new resolution finding and retained
unpublished branch debt. Range scanning can still report main-side code in the
supplied range; this change only adjusts staged merges.

**The rules.**

| Rule (`mandate.<rule>`) | Policy | Protects against | Tool / code | Default | Source | Fix |
|---|---|---|---|---|---|---|
| `pydantic_v1` | PY-01 | v1 APIs in a v2-only fleet | ast-grep `mandate-pydantic-v1` (`pydantic.v1`, `@validator`, `@root_validator`, `class Config:` in a BaseModel, `parse_obj`/`parse_raw`/`parse_file`/`from_orm`) | block | vigil-spark AGENTS.md:188-190; vigil-ai-tpm CLAUDE.md:76 | `field_validator`/`model_validator`, `model_config = ConfigDict(...)`, `model_validate` |
| `pydantic_v1_ambiguous` | PY-01 | `.dict()` / `.copy(update=)` | ast-grep `mandate-pydantic-v1-ambiguous` | warn | as above | `model_dump()` / `model_copy(update=)` |
| `bare_except` | PY-06 | Ctrl-C and `sys.exit()` swallowed | ruff `E722` | block | clarius AGENTS.md:653-655 | catch a named exception |
| `blind_except` | PY-06 | every failure handled alike | ruff `BLE001` | changed | clarius AGENTS.md:653-655; vigil-ai-tpm pyproject.toml:80-87 | catch what you can recover from |
| `except_pass` | PY-06 | a failure discarded (logging does not count as handling) | ruff `S110` + ast-grep `mandate-except-pass` | changed | clarius AGENTS.md:653-655 | re-raise typed, or `contextlib.suppress(Specific)` |
| `except_continue` | PY-06 | a skipped item with no record | ruff `S112` + ast-grep `mandate-except-continue` | changed | clarius AGENTS.md:653-655 | record it (`failures.append`) and surface it |
| `except_sentinel` | PY-05 | failure returned as `None`/`False`/`""`/`[]`/`{}` | ast-grep `mandate-except-sentinel` | warn | clarius CLAUDE.md:422-423 | raise typed, or return a typed outcome |
| `broad_suppress` | PY-06 | `contextlib.suppress(Exception)` | ast-grep `mandate-broad-suppress` | changed | clarius AGENTS.md:653-655 | name the expected exceptions |
| `no_any` | PY-03 | the type checker switched off | ruff `ANN401` + ast-grep `mandate-explicit-any` (annotations, generics, aliases, the import) | changed | clarius AGENTS.md:657-658; vigil-ai-tpm RULES.md:10-11; vigil-oto CLAUDE.md:117 | `object`, a Protocol/TypeVar, a JSON alias, a model |
| `raise_from` | PY-07 | a lost exception chain | ruff `B904` | changed | vigil-ai-tpm RULES.md:48-52 | `raise X(...) from exc` |
| `bare_exception_raise` | PY-08 | `raise Exception(...)` | ruff `TRY002` | changed | clarius README.md:123-125 | a specific exception class |
| `raise_without_message` | PY-08 | `raise X()` / `raise XError` with no reason | ast-grep `mandate-raise-without-message` | changed | clarius README.md:123-125 | say what failed and how to fix it |
| `unchecked_subprocess` | PY-13 | a failing child ignored | ruff `PLW1510` | changed | vigil-ai-tpm RULES.md:123-125 | `check=True`, or `check=False` and branch |
| `suppression_code` | PY-09 | blanket `# noqa` / `# type: ignore` | ruff `PGH004`, `PGH003` | changed | vigil-ai-tpm RULES.md:83-86 | name the code |
| `suppression_reason` | PY-09 | a mandate suppression with no reason | text check | changed | vigil-ai-tpm RULES.md:83-86 | add `# SAFETY: <reason>` on the line |
| `str_enum_param` | PY-04 | `mode: str`, `kind: int` and similar | ast-grep `mandate-str-enum-param` | warn | clarius CLAUDE.md:420-422; vigil-spark AGENTS.md:200 | an Enum, parsed at the boundary |
| `literal_enum` | PY-04 | `Literal["a", "b"]` as an enum | ast-grep `mandate-literal-enum` | warn | vigil-spark rule (vigil-ai-tpm RULES.md:11 recommends `Literal`) | an Enum |
| `magic_number` | PY-04 | unexplained numbers in comparisons | ruff `PLR2004` | warn | clarius CLAUDE.md:420-422 | a named constant or IntEnum |
| `python_syntax` | PY-10 | a file nothing could check | ruff parse errors | changed | git-guard | fix the syntax error |
| `rust_panic` | RS-01 | `unwrap`, `expect`, their `_err` forms, `panic!`, `todo!`, `unimplemented!`, `unreachable!` and `std::panic::panic_any` in production Rust | ast-grep `mandate-rust-panic` | changed | clarius CLAUDE.md:57; vigil-audio AGENTS.md:31-38; agent-hub CLAUDE.md:253 | a typed error or an explicit recovery branch |

The whole-file panic set of §4 (`astgrep_panics`, default warn) is unchanged and
independent of `rust_panic`.

[RS-01](../rules-examples/mandate/rust/mandate-rust-panic.yml) protects callers
from unhandled failures in new production code. It requires ast-grep and checks syntax,
including standard macro paths and common associated calls such as `Result::unwrap_err(x)`.
Aliases, custom methods, macros that expand to a panic and failures inside dependencies
need compiler checks and review. See the [positive and negative fixtures](../tests/27-rule-behaviour.t.sh).

The [opt-in fixer](../hooks/common/qa_gate.sh) skips panic-class rule IDs, including
heuristics, before the staged check. Only matched IDs made of ASCII letters, digits,
underscore or hyphen are eligible. Classify custom rules in `qa_panic_class` before
enabling fixes. Direct ast-grep invocations do not inherit this protection.
The [mixed-fix test](../tests/02-warn-autofix.t.sh) checks the index and worktree.

For adoption, audit the repository with `mandate_scan.sh --all --rev HEAD` first.
Check skipped tools and review existing debt. Keep changed-line enforcement while
adding scoped Clippy checks for unchecked indexing, lossy conversions and ignored
must-use results at input boundaries. Preserve the original error with field context,
distinguish missing optional values from invalid ones and test the caller's failure
output. Win32 callbacks need an explicit mapping to their documented return value.
Validate these paths in each repository's own CI before expanding scope.

`except_sentinel` and `str_enum_param` are advisory by default. A syntax match
cannot prove whether `False` is an expected classification result or whether a
parameter such as `command: str` has a closed domain. Valid open-text/predicate
code keeps its existing interface; warnings remain visible. A repository that
chooses these conventions may explicitly set either key to `changed` or `block`
in its staged/committed QA configuration. All other rule defaults and tool-error
handling are unchanged. The actual staged, range and pre-commit regression
controls are in [category 32](../tests/32-quality-mandate.t.sh).

**Exemptions.**
- Test code (`tests/`/`test/` dirs, `test_*.py`, `*_test.py`, `conftest.py`;
  Rust `tests/`, `benches/`, `examples/`, `*_test.rs`, `tests.rs`, `build.rs`,
  and inline `#[cfg(test)]` modules and `#[test]` functions) is exempt from
  `no_any`, the silent-failure rules (`bare_except`, `blind_except`,
  `except_*`, `broad_suppress`), `str_enum_param`, `literal_enum`,
  `magic_number` and `rust_panic`. It is **not** exempt from `pydantic_v1`,
  `raise_*`, `unchecked_subprocess` or the suppression rules.
- Vendored trees are exempt from everything: any path with a `vendor`,
  `_vendor`, `third_party`, `external*`, `node_modules`, `.venv` or
  `site-packages` directory component, plus any repo-relative directory the
  repo declares with `mandate.vendored=dir/a,dir/b` (vigil-spark needs
  `qobi/chumpy`, a vendored copy of chumpy that holds the only whole-file
  `bare_except` hit measured across four fleet repos). An entry that is absolute
  or contains `..` is a config TOOL ERROR. `*.pyi` stubs are not scanned.

**Recording justified debt (on the line).** Every finding prints the rule, the
`file:line`, the offending line, why the rule exists (with its source), how to
fix it, and the exact suppression to use if the code is right as written:
```python
except Exception as exc:  # noqa: BLE001  # SAFETY: collected and re-raised by the caller
except OSError:  # ast-grep-ignore: mandate-except-pass  # SAFETY: optional probe; absence is the answer
```
```rust
let first = v.first().expect("non-empty");  // ast-grep-ignore: mandate-rust-panic  // SAFETY: len checked above
```
A ruff-backed rule accepts its ruff code in `# noqa:` (`S110` also covers
`mandate-except-pass`, `S112` covers `mandate-except-continue`, `ANN401` covers
`mandate-explicit-any`); every rule accepts `ast-grep-ignore: <rule-id>` on the
line or on a comment line directly above it. git-guard applies this
suppression model itself rather than relying on ast-grep's: ast-grep 0.39.5 (the
CI pin) ignores a same-line `ast-grep-ignore: id  # SAFETY: ...` that 0.45.3
honours, so the result would otherwise depend on the installed version. On an
added line, a mandate suppression without `SAFETY:` or `best-effort:` is itself a
`suppression_reason` finding. A blanket `# noqa` never suppresses a mandate
ast-grep rule.

**Outcomes.** The scanner always ends with one determined line:
`BLOCKED — n finding(s) …: rule (count), …` (exit 1), `PASSED — 0 blocking
findings …` (exit 0, with warnings and any unevaluated rules counted), or
`TOOL ERROR` (exit 2). A TOOL ERROR is never read as a clean scan, and it refuses
the commit:
- ruff exiting with anything but 0/1, output that is not a JSON list, or an exit
  code that disagrees with the number of diagnostics;
- ast-grep exiting non-zero (all mandate rules are `severity: warning`, so a
  finding never makes it exit non-zero) or printing a line that is not a finding;
- the rule files under `rules-examples/mandate/` not matching the scanner's table;
- an executable named `ast-grep` whose `--version` exits non-zero or does not
  name ast-grep (a broken install is not a missing tool). An `sg` that is not
  ast-grep, such as util-linux set-group, still just means ast-grep is absent;
- an invalid `mandate.<rule>` value, or a `.qa-gate.conf` that does not parse;
- any child process still running after `GIT_GUARD_MANDATE_TIMEOUT` seconds
  (default 300). It is killed. Measured 2026-10-14: ast-grep 0.39.5 (the CI pin)
  deadlocked in a futex wait on a one-file `scan --rule` while the host was busy,
  so a hang would otherwise hold a commit forever.

A scanner that is **not installed** (or a `python3` that cannot start, such as an
unconfigured version-manager shim) is a WARN that names every rule it left
unevaluated, then exit 0: the anti-brick rule of §2. ruff is resolved like the
ruff check in §2 (repo `.venv`, then `$VIRTUAL_ENV`, then `PATH`), ast-grep only
when the binary identifies itself as ast-grep. ruff runs with `--isolated` and an
explicit `--select`, so a repo's ruff config cannot turn a mandate rule off; only
`mandate.<rule>` can. ruff's "syntax added in Python 3.x" version advisories are
ignored; a real parse failure is `python_syntax`.

**Debt register (pre-push ratchet).** A repo with a backlog it cannot fix at once
records it per rule **per file** in `.git-guard/mandate-baseline.json`:
```json
{
  "version": 1,
  "policy_revision": "git-guard-mandate-1",
  "measured_at_commit": "<sha>",
  "rules": {
    "except_pass": {"src/legacy.py": 3},
    "no_any": {}
  }
}
```
`--write-baseline` writes it from the index (or `--rev REV`) for every enforced
(`changed`/`block`) rule, and refuses when a rule could not be evaluated rather
than record a zero for it. `--check-baseline [--rev REV]` (pre-push runs it for
each pushed commit carrying the file) counts that commit's tree and blocks on:

| Problem | Meaning | Fix the message gives |
|---|---|---|
| MALFORMED | not JSON, wrong `version`, a missing field, a non-positive count | fix the file or regenerate it |
| REGRESSION | a file's count rose above its ceiling | fix the new finding, or raise that ceiling in the same diff with a reason |
| UNRATCHETED | a count fell but the ceiling did not | the exact edit: `set rules.<rule>["<path>"] to N` or `delete …` |
| UNDECLARED | an enforced rule has findings and no entry | fix them, or declare the backlog with `--write-baseline` |
| STALE | an entry for an unknown or non-enforced rule, except the two WARN migrations below | delete the entry |

Historical `except_sentinel` and `str_enum_param` ceilings become advisory only
when that rule's effective policy is `warn`. The scanner names each such legacy
entry instead of refusing a push merely because a packaged default changed.
Explicit `changed`/`block` opt-ins retain the full existing ratchet; unrelated
WARN entries still produce STALE, and malformed/unknown entries still block.
Schema validation runs before this narrow migration. New baselines already omit
WARN rules, so no broad register rewrite is required.

Ceilings are per file so that fixing a finding in one file cannot pay for a new
one in another. A `policy_revision` different from the scanner's prints a note
and the counts are still compared. Whole-tree counts (`--all [--rev REV]`, JSON
on stdout) are how a repo measures its backlog before adopting the register.

**Not enforced, by decision.** A general ban on `Optional`/`None` (about 16.7k
fleet lines; no source asks for it): the error-path reading above
(`except_sentinel`) is advisory by default, and returning `None` for a genuinely
absent value remains fine. Dataclasses and TypedDict are allowed (vigil-oto
CLAUDE.md:116-117). `Literal[...]` stays at `warn` because vigil-ai-tpm recommends
it. The sentinel matcher includes intentional predicate `False` results; a
repository explicitly enforcing that heuristic may record their meaning with a
`SAFETY:` suppression. The account-wide default requires no such suppression.

### Advisory heuristic defaults test review

Review status: **APPROVED_WITH_SCOPE by independent Codex parent-root** at the
exact scanner, defaults and category-32 test hashes below. Root inspected the
functional diff and detecting regressions: only `except_sentinel` and
`str_enum_param` become advisory defaults, and only their historical WARN-policy
ceilings become advisory. Schema validation stays first; explicit strict opt-ins,
unrelated STALE entries and other defaults stay enforced. Rule metadata matcher
cores are unchanged; their notes document ambiguity. This approval covers the
three functional files, not a live deployment, release tag, inherited source
changes or outside-family final-head PR review.

Protects: valid open command text and a documented `ValueError` classification
predicate can commit and push without adopting a different interface. Detects:
account-wide heuristic vetoes, legacy ceilings restoring those vetoes, or broad
migration exceptions hiding genuine ratchet/schema failures. Needs: real Git
snapshots, Ruff and ast-grep, and actual pre-commit/pre-push hook entrypoints in
isolated repositories. Breadcrumb:
[category 32](../tests/32-quality-mandate.t.sh), `check_baseline` and `RULES` in
[mandate_scan.py](../hooks/common/mandate_scan.py), and the defaults below.

| Qualified source (exact bytes) | SHA256 |
|---|---|
| [`hooks/common/qa-gate.conf`](../hooks/common/qa-gate.conf) | `391df8ba56ff021917d26651bf9b874ce2cf7ba9070d3913b23cd36270740c9f` |
| [`hooks/common/mandate_scan.py`](../hooks/common/mandate_scan.py) | `133d4321e5c74095961d4b980b873aedcb284082e1c018980256638b7fc5b456` |
| [`tests/32-quality-mandate.t.sh`](../tests/32-quality-mandate.t.sh) | `6ac88cdf62b41528a1bdf2d052d125447d0a6c4c0105e39c6f1d3b2d8be1f2d5` |
| [`rules-examples/mandate/python/mandate-except-sentinel.yml`](../rules-examples/mandate/python/mandate-except-sentinel.yml) | `32d07a4cdc1762c2707ec62c7cab8c93f542b6e1c7fe6bfd0f35b338a181520d` |
| [`rules-examples/mandate/python/mandate-str-enum-param.yml`](../rules-examples/mandate/python/mandate-str-enum-param.yml) | `196145b849d1770b02751791e78c26f8a1e82e47221aa4116cb4ef28a0ebe2de` |

The staged/range/pre-commit regression failed nine default-admission/warning
assertions against the predecessor defaults (175 passed, 9 failed, zero skipped),
then passed all 184 assertions after the two defaults changed. The real legacy
baseline migration subsequently failed four new assertions without compatibility
(203 passed, 4 failed), then passed **207 assertions, zero failures or skips**
with the WARN-only compatibility. Strict `changed` and `block` opt-ins retain
actual pre-push regression failures; unrelated WARN→STALE, unknown-rule and
malformed-advisory-register controls still refuse pushes. Ruff formatting,
repository-compatible E/F checks and ShellCheck passed. The full final suite
passed **1,465 assertions, zero failures, 18 explicit platform/tool skips**;
its earlier interrupted attempt is not qualification. The inherited staged-merge
parent attribution from git-guard#83 remains separately authored source and is
not part of this patch's authorship or review claim. Raw logs are preserved
under the implementing host's
`~/.codex/backups/execpolicy-removal/git-guard-advisory-heuristics/`.

### Native fixture portability successor review

The predecessor review above remains bound to its historical source. Independent
Codex parent-root reviewed and **APPROVED_WITH_SCOPE** the fixture-only successor
[`tests/32-quality-mandate.t.sh`](../tests/32-quality-mandate.t.sh), SHA256
`6abfae27b192564eeaa70c08c90650b3a4ce9076dc5e7c20635d7ee487f04f70`. Production scanner and defaults retain their
exact hashes from the prior register. Final-head CI and outside-family controller
review remain separate requirements.

Protects: real missing-tool warnings and fail-closed scanner errors are tested
through runnable native tools, with successful staging of platform-valid Unicode
filenames. Detects: copied executables losing runtime DLLs, CMD reparsing regex
arguments, raw drive-colon PATH prefixes hiding injected tools, or a loader error
falsely satisfying a negative control. Needs: Git Bash/MSYS, native Windows Python,
Ruff and ast-grep for native qualification; ordinary POSIX tools on Linux.
All 180 predecessor assertion call lines and the three exact original U+2028
payloads remain. Source editing must split on literal LF, since `splitlines()`
would destroy those physical-line negative controls.

On POSIX the existing symlink and repo-venv discovery behavior remains. On Windows,
explicitly present native tools and Git/shell runtimes are copied into restricted
fixture bins with source/copy SHA256 equality, DLL collision checks and an exact
executable allowlist; absent tools stay absent. Injected Ruff error payloads use
PATH-first CMD discovery on Windows, with invocation markers and the original
semantic stderr/JSON/timeout assertions. Real regex-bearing scanner calls use
native PEs. Windows filenames retain Unicode, spaces and apostrophes; POSIX
retains the original literal backslash and double-quote variants.

Exact successor source passed **222 native Windows category-32 assertions, zero
failures or skips**, and the native-host Linux full suite passed **1,477 assertions,
zero failures, 18 explicit platform/tool skips**. Focused actual native scanner
absence controls passed 10 assertions; focused actual pre-push positive/fault
controls passed five. ShellCheck and diff checks passed. Earlier failed candidate
logs are retained and are not qualification. Native assertions exit zero, but the
test harness still reports an in-use TEMP directory during cleanup, as the
predecessor did; that directory was retained and filesystem cleanup is not
qualified. Evidence and exact log hashes are in
`~/.codex/backups/execpolicy-removal/git-guard-advisory-heuristics/FIXTURE_SUCCESSOR_RECEIPT.json`
on ASUS and the Windows implementing host. No release tag or live installation
is authorized by this source review.

## Optional Windows Git SSH adapter

Install/build/test/run: first install a reviewed git-guard release using the
[normal versioned installer](../README.md#quick-start); no adapter build is needed.
Run `sh tests/run.sh windows_ssh_adapter windows_ssh_adapter_install` from a clone
to test the adapter. Then invoke the installed
[migration script](../tools/windows/install-git-ssh-wrapper.ps1) with PowerShell 7.1 or later:

```powershell
$adapter = Join-Path $HOME '.local/share/git-guard/current/tools/windows/install-git-ssh-wrapper.ps1'
& $adapter         # Read-only plan against the ~/bin wrapper pair (or its absence)
& $adapter -Apply  # Apply only after reviewing that installed release
```

This is an optional install or migration for wrapper consumers. It never writes
Git configuration, enables an unset `core.sshCommand`, changes the global hook
installer, registers a service, or starts an SSH connection. The source must be
an already-materialized release carrying `VERSION` and a full commit marker;
the marker identifies the release, and is not a cryptographic authenticity check.
The operator still obtains that release through the normal reviewed/tagged path.
Every result carries `Status` (`Planned`, `Installed`, `Current`) and `Action`
(`FirstInstall`, `Upgrade`, `None`).

When neither wrapper file exists, the plan reports first install. Apply creates
the JavaScript and then the launcher using exclusive, create-new handles. It
keeps those handles through both readbacks. The files inherit the directory ACL.
On failure, Windows marks only the files owned by the open handles for deletion.
If that rollback fails, the installer reports the error and leaves the remaining
files for inspection. It never deletes a file by reopening its name.
`BinDirectory` must already exist. Pointing `core.sshCommand` at the launcher stays
a separate step for the operator. Before this, a host with no wrapper failed on the
missing target and was copied by hand (2026-12-11).

The script refuses a single wrapper file (a partial install), links, an altered
launcher, or JavaScript other than the exact known predecessor bytes or its own
installed source bytes. There is no general replacement of custom or older
unrelated wrappers.

The [CMD launcher](../tools/windows/git-ssh-wrapper.cmd) is byte-identical to the
observed legacy launcher (SHA256
`A7C81A417092D46D2F4F56F57E36B679B15A451F6C0A44F973A66DAA96ED542B`).
The accepted legacy JavaScript SHA256 is
`46D2615192CB8EBAADBF2FA43DAB8B1C93FEFE79260F61FB8571FDBAFE7A2EF1`.
The quoting-preserving predecessor with the former 5min push timeout is also
accepted, pinned at SHA256
`27758C691F894F76EEFCFC59ED2939E90D15993682C872F1F464B0195B678183`.
Its byte-authentic [fixture](../tests/fixtures/windows-ssh-wrapper-push-baseline.js)
comes from commit `8a9fe8e0c0844edb09fabb7efb1725b269348ba4`.
The 60min-push predecessor that bounded only `GIT_TERMINAL_PROMPT=0` callers is
also accepted, pinned at SHA256
`0B718434D540C476C5581BD8354E4D5A6D1A67EB2E8AD06FC5541F2238FBFA82`. Its
byte-authentic [fixture](../tests/fixtures/windows-ssh-wrapper-batch-baseline.js)
comes from commit `70946f0` (#84).
The predecessor that bounded every call but always ran Windows OpenSSH (#112) is
also accepted, pinned at SHA256
`86C729FBEE1CA7F8D2A6A394FF95D086EB9931E8426F7C1E9FC3781162781E5C`. Its
byte-authentic [fixture](../tests/fixtures/windows-ssh-wrapper-keepalive-baseline.js)
comes from commit `72afac0`.
The script checks source syntax in a hidden, shell-free Node child with a 10s
execution limit, at most 1s for post-kill reaping and at most 1s for output drain,
before opening targets. Cleanup and pipe reads never use an unbounded wait.
It locks both existing wrapper files
against concurrent writers while validating the predecessor pins, writes only the
existing JavaScript file and verifies readback. Its ACL survives an in-place
write. A caught write/readback failure restores known bytes from memory; there
are no redundant backup files. This does not claim atomic recovery from a host
power loss during that in-place write.

The [JavaScript adapter](../tools/windows/git-ssh-wrapper.js) preserves Git's
already encoded remote-shell command. A combined command passes through
unchanged; a split pack verb and encoded path fragment are joined verbatim with
one space. Quotes are never stripped or interpreted as local path decoration:
doing so splits spaced paths and can expose shell metacharacters. Other arguments,
inherited terminal streams and exit-code handling retain their existing behavior.
Its SSH child always requests `windowsHide:true`. This closes
a missing child-launch option; it does not establish that this wrapper caused
the fleet's reported Git Bash popups or hide a console created by its caller.
The option follows Node's
[child-process contract](https://nodejs.org/api/child_process.html#child_processspawnsynccommand-args-options).
Every call gets `ConnectTimeout=15`, `ServerAliveInterval=30` and
`ServerAliveCountMax=3`. They end only a dead connect or a peer that stops answering,
never a live transfer or a prompt; without them a stalled link hung an interactive
fetch forever (dtm-p1gen7, 2026-11-11). Interactive calls, meaning stderr is a terminal
and `GIT_TERMINAL_PROMPT` is not `0`, otherwise retain prompts and have no added
timeout. `CI` alone does not change this behavior.

The wrapper runs Git for Windows' bundled OpenSSH (`<git-root>\usr\bin\ssh.exe`) when
it exists. It finds `<git-root>` from the `GIT_EXEC_PATH` that Git sets for the
child (`<git-root>/<mingw64|ucrt64|clangarm64>/libexec/git-core`), then tries
`C:\Program Files\Git`, and falls back to Windows OpenSSH
(`C:\Windows\System32\OpenSSH\ssh.exe`). From an sshd session, Windows OpenSSH
9.5p2 and 10.4.0.0p1 both left `git ls-remote` hanging after upload-pack until it
was killed at 45s, while the bundled OpenSSH 10.6p1 returned in about 1s
(dtm-p1gen7 and dtm-super-nuc, 2026-11-11). The bundled client cannot use the
Windows `ssh-agent` named pipe. For a remote that needs that agent, list its host
in `GIT_GUARD_WINDOWS_SSH_HOSTS` (separated by commas, semicolons or spaces,
case-insensitive; `*` selects every host) to keep Windows OpenSSH for it. The
host is the first argument that is neither an option nor an option's value,
without any `user@` prefix. A Git for Windows install that chose the external
OpenSSH option has no bundled client, so it keeps using Windows OpenSSH.

Git always pipes the SSH child's stdin and stdout, so stderr is the only stream
that can be a terminal. When stderr is not a terminal (a scheduler, an agent's
sshd session, a GUI client, Git Bash's mintty) and `GIT_TERMINAL_PROMPT` is not
`0`, the wrapper still never adds `BatchMode`, so askpass and passphrase prompts
keep working. For a pack command (`git-upload-pack`, `git-upload-archive`,
`git-receive-pack`) it also bounds the wait for the server's first byte at
300000ms (5min). A Git server always speaks first: upload-pack and
receive-pack send their ref or capability advertisement before anything else,
and receive-pack does so before pre-push runs. The bound therefore covers
connect, authentication, an askpass prompt and a pre-connect stall such as the
one in #90, and nothing else. Once the first byte arrives, no wrapper limit
applies: a long clone, or a push whose pre-push gates run for an hour, is never
cut. `ServerAlive` ends a connection whose peer stops answering. To see that
first byte, the wrapper runs ssh asynchronously with stdout piped through
itself; stdin and stderr stay inherited. A spawn error, signal or kill is
reported as failure, never as success. Other commands get only the SSH options.
`GIT_TERMINAL_PROMPT=1` does not remove the bound. Before #90, a missing terminal
alone added nothing, and on dtm-p1gen7 a plain `git fetch` child stayed blocked
for two days.

Git for Windows recognizes mintty by the msys/cygwin pty pipe name behind a
handle. Node has no API for that name, and `TERM_PROGRAM=mintty` is inherited by
background and agent processes started from that shell, which would leave them
unbounded again. So the wrapper does not special-case mintty: a mintty session
counts as having no terminal, keeps its prompts, and loses only a prompt left
unanswered for 5min.

Only the explicit value `GIT_TERMINAL_PROMPT=0` opts into `BatchMode=yes`, the
same connect/keepalive options and a finite total child timeout, as before #90.
Explicit `git-receive-pack` commands receive
3600000ms (60min), in both combined and split transport forms. Classification
checks the final remote command's exact verb followed by a space or tab, after
the existing verbatim split-form join; a verb occurring only inside a path or
another command does not qualify. All other commands retain 300000ms (5min).
Connect/keepalive values match the existing fleet SSH
[qualification](https://github.com/David-Martel/vigil-utils/blob/main/docs/fleet-ssh-performance-2026-07-30.md);
the non-push 5min lifetime matches the existing automation budgets in
[clone_git](https://github.com/David-Martel/vigil-utils/blob/main/tools/merge-autopilot/autopilot.py)
and the explicit fetch in
[hygiene_report](https://github.com/David-Martel/vigil-utils/blob/main/tools/merge-autopilot/hygiene_report.py).
A caller can end the whole operation sooner as before. Push SSH remains open
while local pre-push QA runs. Two actual Windows pushes finished all normal QA
gates in 718.75s and 384.03s, but the previous wrapper emitted `ETIMEDOUT` during
both runs because their 5min total transport lifetime expired first. The 60min
push allowance is provisional operational policy, not a measured upper bound
or a guarantee that every repository fits it. Both budgets include connection,
local gate time and transfer; they are not inactivity timeouts. A transfer that
outlives its applicable total budget still fails even while active.
BatchMode suppresses authentication prompts. GUI callers that combine this
explicit trigger with an askpass dependency can fail fast and need assessment
before migration, even though interactive calls without the trigger are unchanged.
The installer adds no environment or timeout configuration steps.

The [category 33 tests](../tests/33-windows-ssh-adapter.t.sh) run through the
[canonical suite runner](../tests/run.sh), including its orphan guard. The Node
group executes real inert children for exact argument/exit propagation and a
finite timeout. It asserts production 300000ms and 3600000ms values, then shortens
only the test executable boundary to 80ms for generic and push children; a 1s
self-exiting child bounds each RED control. Combined/split push probes verify
the unchanged SSH options, and fetch/generic probes reject verb-prefix and
path-content false positives. This qualifies timeout wiring without waiting
5min or 60min or opening an SSH session.
The no-terminal selectors drive the asynchronous path with real inert Node
children in place of ssh.exe and shorten only the 300000ms first-response timer
to 80ms, at the sandbox timer boundary. They cover a silent child that is
stopped (it self-exits 0 after 1s, so a removed kill fails), a child that answers
and then stays silent past the shortened bound and still completes, exit-status
propagation, a spawn error, and mintty or `GIT_TERMINAL_PROMPT=1` sessions that
never receive `BatchMode`.
Two remote-command selectors also run real hidden POSIX shell probes, each
bounded to 2s. They replace only the fixed pack executable with the `set` builtin
and use inert `printf` to observe argument count and bytes. Six literal fixtures
cover spaces, semicolons, command substitutions, backticks, apostrophes and
backslashes/double quotes across all three pack verbs and both transport forms.
These probes parse the adapter's actual headless output and check the applicable
budget; no SSH or Git server is started.
The installer group uses a temporary release and wrapper pair on native Windows,
with actual writes, ACL/readback/config preservation, idempotency, and rejection
controls. Both exact predecessor fixtures receive real plan/apply/readback,
ACL/config-preservation and idempotency checks. The exact private production lifecycle helper also runs a short
inert Node child: its timeout must terminate that child. The production drain
helper consumes real pending StreamReader tasks from a held local named pipe;
a 1.2s writer closure bounds the old unbounded-read RED control using .NET APIs
available on the installer's supported PowerShell versions.
The tests pass internal short wait budgets to these helpers; public installer
parameters and environment configuration are unchanged. Linux runs the Node group
and reports the Windows installer as skipped.
Neither group qualifies a physical SSH connection or an installed fleet rollout.
The first-install race fixture injects a competing writer immediately before the
second create. It attempts to write and rename the first file, then creates the
launcher itself. The installer must reject the second create, roll back its
JavaScript file and preserve the other writer's launcher bytes. The original
installer allowed both operations on the first file and then deleted the foreign
replacement. The fixture exercises native file sharing and rollback on Windows
without timing or a live SSH configuration. Write/readback failure, failure of
the native rollback itself and process termination are outside this control.

### Adapter test review register

For the first-install race selector, independent review remains pending. The
record uses SHA256 of UTF-8 text with LF endings. The selector starts at the
first_install_keeps_ownership_through_second_open comment and includes its
PASS line and closing LF.

| Source | SHA256 |
| --- | --- |
| installer | `c19400cd187c37b3d226b7a8c5e698bca86b44105ffa526a4f225f96accb52e7` |
| 33 test file | `01ad75990239924f8dddefacc27af507853ccbb8bd6ae933a6d4a1099cb16559` |
| race selector | `b645d273e4d53cc70c75b9f9c892d25c19600851b72b9a147faf657456905d87` |

The review bindings and hashes below are historical snapshots. They do not
approve the later push-budget or predecessor-upgrade changes; fresh independent
review of those changes is pending.

The two explicit selector groups below cover only category 33. Existing tests are
outside this new review scope. Independent reviewer `/root` (Codex; did not author
these tests) recorded KEEP on 2026-10-21 for the exact source snapshot committed as
[`c0123722dde76bcd9e77ec70ed0333e29c4c13b9`](https://github.com/David-Martel/git-guard/commit/c0123722dde76bcd9e77ec70ed0333e29c4c13b9).
The metadata author is `codex-gen9-runner-reliability`. Root's historical replay
`5ae4f5` covered installer SHA256
`BD25FEB9824A1859D42C648310D89FE86A4FAC5D6C58CB1636FEE4B133683A1F`.
Root then independently reviewed KEEP for the compatibility-only successor
[`eba7172d01d1f6fc598e826149bf391820cc5570`](https://github.com/David-Martel/git-guard/commit/eba7172d01d1f6fc598e826149bf391820cc5570):
disposable `SHA256.Create().ComputeHash(Stream)` replaces three stream calls,
because the official [.NET5 SHA256 source](https://github.com/dotnet/runtime/blob/v5.0.0/src/libraries/System.Security.Cryptography.Algorithms/src/System/Security/Cryptography/SHA256.cs)
has no `HashData(Stream)` overload. The [.NET5 HashAlgorithm source](https://github.com/dotnet/runtime/blob/v5.0.0/src/libraries/System.Security.Cryptography.Primitives/src/System/Security/Cryptography/HashAlgorithm.cs)
provides `ComputeHash(Stream)`. Historical replay `766663` covered installer
`9E01AC345BF4EFC0D1A8CC2704F10A79EC75874EF0BDD0BBC2FDB5C7FD214969`:
2 passed, 0 failed, 0 skipped in 2949ms on Windows with PowerShell 7.6.7.
This is an API compatibility correction, not an executed PowerShell 7.1 qualification.

The genuine outside-Claude review at `235e4848` returned
[REQUEST_CHANGES](https://github.com/David-Martel/git-guard/pull/80#issuecomment-6310319307)
for two test gaps: an inherited-only ACL fixture could miss recreate drift, and
a generic timeout-message match could accept failure to terminate the child.
That actual verdict remains historical; it is not converted into an approval.
The successor source
[`05c39b5181e4cdcfec0b512f3a9d35e8b39e9d06`](https://github.com/David-Martel/git-guard/commit/05c39b5181e4cdcfec0b512f3a9d35e8b39e9d06)
gives only the temporary fixture a protected explicit ACL and matches the exact
successful child-termination disposition. It also uses three-argument stream
writes and resolves native `node.exe` explicitly. Root independently reviewed
KEEP and actually replayed both groups in receipt `810cab`: 2 passed, 0 failed,
0 skipped in 3301ms, PowerShell 7.6.7. That historical replay covered JavaScript
`5A1E7889C812F38E409F15AB4166AE5607ABA42B8ACCAF293C9943E169CA6500`
and test file `64553C1BF70C5057E52213AAADB8C9855AB0EADFAFA0146E9D828468581516DE`.
For that quoting successor, the installer selector group and production installer
remained byte-identical; the quoting successor needed its own review binding.

The autopilot's actual [current-head P1 review](https://github.com/David-Martel/git-guard/pull/80#issuecomment-6310497619)
at `f1c6d5ce` correctly identified unsafe apostrophe removal inherited from the
external legacy wrapper. It supersedes the earlier instruction to retain that
normalization. Two actual failing-first runs against unchanged `f1c6` production
source recorded four named failures and five passing controls: spaced paths split
into two arguments, and a quoted semicolon executed an inert `printf` in both
combined and split forms. Logs are `git-ssh-adapter-quoting-red.log` (SHA256
`BA57191C6EDB71B1016FB69ABC7F1898FA2689AB3CAB47A574409F386F53DAD7`)
and `git-ssh-adapter-quoting-metachar-red.log`
(`A1F2173843AD0D7E9DCBDF3A7BB347C9D2D2952CB45571025B6DDBD24A32BBFE`)
in the preparer's Windows TEMP directory.
The minimal successor removes combined-command rewriting and preserves the
encoded fragment when joining split commands. Preparer replay `ed8f9c` passed
both groups, 2 passed/0 failed/0 skipped on PowerShell 7.6.7; its log SHA256 is
`DF0EAC321E95A64858C9E23B6C8FD565C552B686388CCEFE2CC2382315BD56F3`.
The canonical Windows runner also emitted a post-suite temporary-directory
cleanup lock warning; this is disclosed separately from its test assertions and
exit code. The old head's now-green Linux CI does not qualify this successor.
Root independently reviewed the exact JavaScript/test delta and recorded KEEP
for the changed Node selectors. Actual independent replay `79ef3b` ran both
canonical groups through a hidden native shell on PowerShell 7.6.7: 2 passed,
0 failed, 0 skipped in 4581ms, exit 0, with all three production/test pins below
stable before and after. That independent run emitted no cleanup warning.
The metadata author is the preparer; Root did not author these tests.
Genuine outside-family review and current-head CI remain separate gates.

| Selectors | Protects / weakening permits | Reviewer / disposition |
| --- | --- | --- |
| `interactive_hides_without_restricting_prompt_or_lifetime`, `ci_alone_retains_interactive_options`, `explicit_noninteractive_has_existing_fleet_bounds`, `real_child_roundtrips_arguments_and_exit_status`, `split_pack_command_preserves_git_encoded_fragment`, `combined_remote_shell_paths_are_literal`, `split_remote_shell_paths_are_literal`, `real_child_timeout_is_finite_and_reports_failure`, `spawn_error_and_signal_do_not_become_success` | Child launch/argument/exit and remote-shell contract; weakening admits visible children, split paths, shell execution, broken interactive convenience or unbounded headless children. | Root independent review: KEEP; actual replay `79ef3b`; group SHA256 `7E9ECE45F8158E6B796F25E918C194E98FAFCCF809A5DD2C9B50D3A1524A7646`. Historical `810cab` covered the prior seven-selector group only. |
| `plan_only_retains_legacy_bytes`, `apply_promotes_validated_source_without_config_or_acl_change`, `idempotent_install_has_no_redundant_backup`, `unknown_launcher_is_preserved_and_refused`, `invalid_javascript_fails_before_target_writes`, `unknown_work_is_preserved_and_refused`, `invalid_release_marker_does_not_touch_targets`, `timeout_cleanup_terminates_real_owned_child`, `held_pipe_drain_is_bounded` | Opt-in migration and target preservation; weakening permits unknown-content replacement, configuration/ACL drift or unbounded validation cleanup. | Root independent review: KEEP; final replay `810cab`; group SHA256 `F2C84516919DC57C980A8CB05D7789AB6846C2530598F1DDF14C27FEA7A471FB`. |
| `first_install_plan_writes_nothing`, `first_install_apply_creates_both_files_without_config_change`, `partial_install_is_refused_without_writes`, `missing_bin_directory_is_refused_without_creation` | First install on a host with no wrapper; weakening permits a plan that writes, a Git config change, completing a partial install over unknown local state, or creating directories. RED before the change: the plan step failed with "Cannot find path ... fresh-bin\git-ssh-wrapper.cmd". | Pending independent review on the introducing PR. |

Group hashes cover the exact UTF-8 source from each group's `Protects` comment
through the byte preceding the next group's comment (or EOF for the final group).
At that reviewed snapshot, the full test file SHA256 was
`E6E340CC46ECDAC28587FE48DD90E0E1D5F6DEE7F68C648FCA306389C905660D`.
The historical raw and LF-normalized production SHA256 values were identical:

| Code under test | SHA256 |
| --- | --- |
| [JavaScript](../tools/windows/git-ssh-wrapper.js) | `27758C691F894F76EEFCFC59ED2939E90D15993682C872F1F464B0195B678183` |
| [Installer](../tools/windows/install-git-ssh-wrapper.ps1) | `65D496BED7B17A5C4FF25CA6F4170CF82AC3D391B70540634A4B545B7C20412E` |
| [Legacy launcher](../tools/windows/git-ssh-wrapper.cmd) | `A7C81A417092D46D2F4F56F57E36B679B15A451F6C0A44F973A66DAA96ED542B` |

The actual original-wrapper RED had four named Node failures and three passing
compatibility controls; an initial malformed legacy fixture was corrected before
counting that result. The final compatible held-pipe fixture also rejected an
isolated mutation removing only the finite drain: the old read waited 1218ms for
the writer closure and failed the expected finite-drain disposition. The earlier
Node-descendant inheritance experiment did not retain pipes on this Windows host
and is not counted as a valid RED control.
Two actual private follow-up controls qualify the new assertions: deleting and
recreating the installed fixture fails its protected SDDL comparison (receipt
SHA256 `A5D37C4577BE95FAB86B04A86CA1942C62C8FFDF327E1E38D85AF6E2097537F9`);
removing the child-kill call fails the exact successful-termination assertion
(`51C1552F833D611C9F1F219B372288EE509646D3C5905C545D93550CBB192C44`).
These controls change only private fixture/mutant files, never live ACLs or
canonical production source. The canonical successor passes both groups.

The broad Windows run reported 1040 passed, 43 failed and 39 skipped. A clean
baseline at `bf6258594973a404e93ad21b91cce66f715dd564` reran the three failing
groups: 241 passed, 43 failed and 4 skipped. Both have 16 quality-mandate failures,
24 native-link installer failures and 3 provider-dispatch failures. After fixture
path normalization, 42 failure labels match; one native installer failure appears
at a different cascading seed/reproduction stage. These are unresolved Windows
baseline failures, not a full-suite pass or a waiver. The broad run loaded the
earlier adapter test body; the final adapter snapshot is qualified by the focused
replays above and its own current-head CI. This register does not certify legacy
selectors, an SSH connection, or fleet deployment.

### Push-budget and predecessor-upgrade successor

The preparer's genuine failing-first run used the unchanged JavaScript pinned
at `27758C691F894F76EEFCFC59ED2939E90D15993682C872F1F464B0195B678183`.
It failed four named Node controls: the push allowance, combined and split
quoted-path budgets, and the push real-child timeout contract. Seven Node
controls and the installer group passed. `red.log` SHA256 is
`9D9D77FF3456ADBF95589F250158F7D9476D1B25B3B98E24CCFA8DE06A033B0F`.
After the JavaScript correction, `installer-red.log` (SHA256
`A0344DECF90165D7461666A70A9E1067ADB250412703DDC195A1711A8202FC53`)
passed all eleven Node controls but rejected the exact predecessor fixture as
unknown under the unchanged installer. The successor installer accepts only
that additional exact predecessor hash, retaining the unknown-content refusal.

The preparer's canonical replay `sh tests/run.sh windows_ssh_adapter windows_ssh_adapter_install`
then passed both groups: 2 passed, 0 failed, 0 skipped, exit 0. The eleven named
Node controls and actual predecessor plan/apply/ACL/config/idempotency checks
passed. `green.log` SHA256 is
`B52E0AA5670BFE1038F9C279DB3EE1DA463E30006AD53D137F2DA65DC8EF722A`.
These are scoped preparer results, not fresh independent review or approval.

| Successor source or group | SHA256 | Review state |
| --- | --- | --- |
| JavaScript | `0B718434D540C476C5581BD8354E4D5A6D1A67EB2E8AD06FC5541F2238FBFA82` | Pending independent review |
| Installer | `B34560E41F07FD86CD7EBB7BDDEF2331F597B148EF2B0AD1C2DFE52E3058A862` | Pending independent review |
| Full category 33 test file | `751CC4D34686EF75D02ACC6C1767436ADB640503F7AF045BEA095888C5DA4C5E` | Pending independent review |
| Node selector group | `59696838CBFC98F5CEDBDBBBC1C16E40DCD0FEA627C0B5DD1FCDD1984741B39B` | Pending independent review |
| Installer selector group | `7310DC6C766C5139DB0406CE6C497CBD1C8826D9DACB8BD436F25A372AC06B84` | Pending independent review |

No live wrapper, global Git configuration or hook was changed. No physical SSH
connection, fleet rollout, full legacy suite or real 60min lifetime was qualified.
The known baseline fixture is pinned to LF in `.gitattributes` so Windows
autocrlf does not change its exact migration hash.

### Missing-terminal bound successor (#90)

On dtm-p1gen7 (2026-10-30), Windows OpenSSH 9.5p2 children started from a
non-interactive sshd session stalled with no bound. The stall does not need Git,
msys `sh` or the SSH config: a bare `ssh.exe -T git@github.com` given .NET pipes
stalled too, and so did one run under `-F NUL`. The same command started through
`Start-Process` with file redirects authenticated in about 0.5s. A `cmd.exe` parent
created with no console window stalled even with file redirects. `ssh -v` output
on a non-console stderr is buffered, so the earlier "stalls after the banner"
reading shows where output stopped, not where ssh stopped. The underlying cause
is not localized; this wrapper change bounds the wait and does not cure the
stall. Probe log SHA256 is
`855C37759BB79C6AAF7B2A263E33F37AAF2CFB044D6A23B09EB444C8410E8D87`.

A first revision of this change gave every caller without a terminal the total
5min/60min lifetime. Review rejected that: mintty and long non-interactive clones
would lose legitimate long transfers. The successor bounds only the wait for the
server's first byte. Against that first revision (wrapper SHA256
`F0069BFB5980C33F6D45A953D3E7F96CA3F0046DE1C5FB1495A5FA9FBB8EADA6`), the final
category 33 Node group failed five selectors: the non-pack control and all four
asynchronous selectors (`red-v2-against-total-cap.log` SHA256
`45C90E03B95648738A5B58BEB8C50E61040B9210E22AAFB69242E70E4F1C123A`). Against
the main wrapper
`0B718434D540C476C5581BD8354E4D5A6D1A67EB2E8AD06FC5541F2238FBFA82` the same five
failed (`red-v2-against-main.log` SHA256
`F785FA5A2F48CCB3E5CF2D0810273E8AD4FE5DA47478D78AABB865D57CC02C6B`). Three
mutations of the successor each fail a selector: removing the kill, not disarming
the timer on the first byte, and mapping a killed child's missing status to
success. The installer was unchanged by the successor. Its earlier native-Windows
RED stands: the main installer rejected the new exact predecessor fixture as
unknown bytes (`windows-installer-red.log` SHA256
`361CD0F06CF83211C2FE71E5E87C23B8DDB72FE2CA6AFD3E39B6B8AA2165B902`).

On native Windows (dtm-p1gen7, Git for Windows 2.55.0, Node 24.12.0, scratch
clone at `196dc62`), `sh tests/run.sh windows_ssh_adapter windows_ssh_adapter_install`
passed both groups, all seventeen Node selectors and the installer group. In the
same session, a real `git ls-remote` against GitHub through the scratch clone's
`git-ssh-wrapper.cmd`, with no `GIT_TERMINAL_PROMPT` set, hit the stall. The
wrapper stopped ssh after 300s, printed its #90 message, and Git exited 128;
the live `~/bin` wrapper is the pre-#84 copy and would have waited indefinitely
(`windows-qual-v2.log` SHA256
`16D25664AA3029A23BB111C8F18E4F2D6BEE8BFFD29F21EDCEA90ECB19589A52`).
Linux `green-v2.log` SHA256 is
`53CA91FB0E85D4E6192247BDD0F36EE8E6812689C71FEC497A68349082A81FB8`.
These are scoped preparer results, not independent review or approval.

| Successor source or group | SHA256 | Review state |
| --- | --- | --- |
| JavaScript | `9BE9F01293F3C52A0313770C29DB59FA0ECB37302F2B3341A72B5392C449977A` | Pending independent review |
| Installer | `AB0DDBF4D249339B37DF3E135D0E5D8C66CED381932FDF9D483A6097B77504C6` | Pending independent review |
| Full category 33 test file | `925EA0D0DF1D5670B3E5E446C836A3D07C6438BA996DCAFEE22B43BE702C7157` | Pending independent review |
| Node selector group | `62477D0D5E7CB32FE5EF45EB6458A68B763F448DFD2D211D540AF1869B4FFC2B` | Pending independent review |
| Installer selector group | `6897EFAE5D1DF852D24240DC31D93C03EF4E0AAC9DAD21429F8DDE89526157B5` | Pending independent review |

No live wrapper, global Git configuration or hook was changed, and the stalled
dtm-p1gen7 processes were left to their owner. Upgrading an installed wrapper is
the operator's `-Apply` step above.

## Windows global configuration

The [native installer](../install.sh) uses
[set-hooks-config.ps1](../tools/windows/set-hooks-config.ps1) for Windows global
`core.hooksPath` publication. Windows installation requires PowerShell 7.1+,
Git Bash `cygpath`, and the existing symlink capability described in the
[README](../README.md). The helper does not require elevation; it refuses before
publication if the caller cannot preserve the existing owner, group and DACL.
The security fixture needs an elevated token only to create deliberately distinct
owner/group values. A missing fixture prerequisite produces an explicit skip.

An equivalent absolute hooks path with no missing requested defaults leaves the
config bytes, timestamp and security untouched. Otherwise native Git serializes
the payload inside a private staging
directory. The helper acquires Git's ordinary exclusive `.lock`, qualifies the
stage's owner/group/DACL, checks the captured preimage, and atomically replaces the
config. Its unpredictable sibling original stays in the original inheritance
context: moving that original into the private staging directory changes legacy
inheritance flags on Windows. Actual displaced bytes and descriptor must match
the captured preimage exactly before cleanup, including a second check immediately
before deletion. Unexpected displaced data is retained and the operation fails.
Validated successful transactions retain no original or staging copy.
The intended hooks value is recomputed from the captured serialized preimage
under the lock; an earlier global read cannot suppress a required update.

Windows can add `SE_DACL_AUTO_INHERITED` when assigning a stage descriptor or
publishing a replacement. At those copy boundaries only, the full returned binary
descriptor must be identical or differ solely by forward addition of that bit.
Owner, group, ACE order, opaque data, null versus empty DACL and all other flags
remain significant. The captured scope is owner/group/DACL from ordinary
`Get-Acl`; no privileged audit/SACL inspection is claimed or required. In-memory
represented-SACL controls protect the generic comparer from discarding fields
that are present. The displaced-original check permits no normalization.

Run the maintained controls through the [canonical suite](../tests/run.sh):

```sh
sh tests/run.sh install_native_links install_native_config_acl
```

The [category 27 fixture](../tests/27-install-native-links.t.sh) performs real
native Git serialization and actual temporary Windows file operations. The
legacy fixture clears AI only on its temporary parent with a test-only native
API; production has no obsolete API or post-publication ACL rewrite. Two exact
private source copies inject a real noncooperating edit immediately before the
actual replacement. This bounds and reproduces the race without a production
test switch, mock filesystem, timing sleeps or a live configuration write.
Hidden native children have finite execution and output-drain bounds. Normal
Windows installation runs the existing `hygiene.sh defaults` against the private
serialized global file in the same transaction; it does not duplicate the
defaults or write them individually to the live config. Only that child's
`GIT_CONFIG_GLOBAL` and native-tool PATH binding change. Choices read by the
unchanged defaults command remain authoritative; its native Git global-file
selection is preserved, rather than redefined by this publisher.
`--no-git-defaults` omits that call; Linux and dry-run behavior stay
unchanged. Uninstall configuration behavior is outside this review scope.

### Config publication review register

Metadata author: `codex-gen9-runner-reliability`. Independent reviewer
`rootcodex-gen9-fleet` (Codex; did not author this source or metadata) reviewed
the initial frozen source/test snapshot below and recorded APPROVE. The register
covers the two named category 27 groups;
other legacy suite selectors and fleet deployment are outside this review scope.

| Selectors / controls | Protects; weakening permits | Hash-bound review |
| --- | --- | --- |
| `t_case_install_native_links` | Existing native links, failure rollback and immutable releases; weakening can hide copied directories or loss of the previous installation. The only production-integration fixture change copies the maintained helper into the historical clone. | Root APPROVE; group `606085F527BEC0C006F746EFB65C4CF5577DC6E6C647E9A1B7E5ABFAC0976284`. |
| `unchanged-protected`, `unchanged-inherited` | Exact config bytes, modification time and owner/group/DACL; weakening permits gratuitous Git rewrites or descriptor loss on an already equivalent value. | Root APPROVE; config group binding below. |
| `changed-protected`, `changed-inherited`, `changed-legacy-no-ai` | Intended Git value, unrelated content, original security and successful transaction removal; weakening permits custom ACL loss or false refusal on a real legacy descriptor. | Root APPROVE; config group binding below. |
| `changed-xdg-only`, `absent-default`, `foreign-lock` | Supported global config routing, first creation and another writer's lock; weakening permits writes to the wrong file or deletion of foreign work. | Root APPROVE; config group binding below. |
| `default-missing`, `default-kept`, opt-out and private binding | Normal/default and repeated installation retain security and unchanged bytes/mtime; existing boolean, numeric and multi-value choices win; an actual child observation proves the maintained defaults use only the private global file. Weakening permits live defaults writes to recreate the same ACL bug. | Root APPROVE; config group binding below. |
| Binary descriptor controls | Exact/forward-AI positives; reverse AI, another flag, owner, group, ordered ACEs, opaque bytes, represented SACL and null-to-empty DACL negatives. Weakening permits unrelated security changes under an AI exception. | Root APPROVE; config group binding below. |
| Trailing-space/dot destinations | Refusal before normalization with canonical bytes/security and no stage/lock; weakening permits an ambiguous path to modify its canonical neighbor. | Root APPROVE; config group binding below. |
| Actual displaced bytes/descriptor races | Exact-source instrumented real replacement preserves unique displaced data and fails explicitly; weakening permits concurrent work to be deleted after a stale precheck. | Root APPROVE; config group binding below. |
| Cooperative pre-lock hooks change | A real native Git writer between the early read and lock acquisition cannot cause successful publication of stale hooksPath; weakening trusts an obsolete equality decision. | Root APPROVE; config group binding below. |
| Relative-include baseline equivalence | An actual `--includes` positive proves the relative fixture resolves; ordinary global reads at the original/private locations must agree, and included bytes stay untouched. Weakening can change the maintained defaults policy or hide a future Git include-default change. | Root APPROVE; config group binding below. |

Group hashes cover each complete function body, UTF-8/LF, trailing whitespace
removed followed by one LF. The config group SHA256 is
`C44390B031DE77541F1AF755824052C3F344760F2CFA21FA04177FB92142E8BB`.
Initial raw and LF-normalized production/test SHA256 values are identical;
the later dual-global test-only successor is bound separately below:

| Source | SHA256 |
| --- | --- |
| `install.sh` | `4F5EAAF555E4C59B34A010DC62DC397159FBEF504B517BE8CE3DC5B1719A6B8D` |
| `tools/windows/set-hooks-config.ps1` | `F2BFAC4EB591A58C073BE6459F8EEA7B14FC68AD196F45E9792B50F6FA408731` |
| `tests/27-install-native-links.t.sh` | `01A6575C8F8CF442A37461A711FA5743A2C4202F070D436D9EB4A047790F2053` |
| `tests/run.sh` | `EFB5FD149DDD59C89D66F3413D6C04ECC8A7384A8EE91B6A1D805581DC4E1627` |
| Unchanged `hooks/common/hygiene.sh` | `572362FE1B254A11FFA23F3A09A1C307B076C9BE60337379C8E0879EF7BCC848` |

The actual initial RED against the unchanged installer produced four descriptor
losses and two equivalent-path rewrite failures. Receipt SHA256:
`576BB9848CCD8C06D86E06306DB90E5E1B24DD24CE1AECC717A24B890762E337`.
The later controls were validated by an actual source mutation removing the
new displaced, ambiguous-path and AI defenses: 11 named failures, exit 1 in
18056ms, production restored byte-exact in `finally`; receipt
`20E334082FF82BAB98E832FDBB13BED38CC6031ECC57198481FA02A9AE165679`.
That is a mutation RED, not a claim that those controls preceded all new code.
The historical hooks-path-only snapshot passed 44 suite checks, 0 failed, 0 skipped in 40055ms
on Windows/PowerShell 7.6.7/.NET 10.0.13, source pins stable before/after, no
cleanup warning; receipt
`EDB0F0CC258B4E958E78DDA3180E01DF77073B4209615FA4B23AE02CF71DDE04`.
The later normal-default controls then reproduced two genuine descriptor losses
against that unchanged source, including already-canonical hooksPath; receipt
`45B88FB467E39464D8F15CBE731693D918DE3C89BF115DA84DA0148C66588759`.
The historical first integrated default-path successor passed both groups: 44 suite checks,
0 failed, 0 skipped in 43868ms, including 116 internal native assertions;
receipt `A3865692E94676A957D3B5A4DBA96972950AC93643F8099EB0E0CD7BE65CA3A8`.
Its source pins above were measured after that run, not retroactively recorded
as before/after pins. An initial direct-shell run inherited home tool shadows
and skipped; it is not counted as a RED or qualification. The qualified run uses
native Git tool directories before inherited PATH, matching the production
defaults child's binding. PowerShell parsing/PSScriptAnalyzer and ShellCheck
reported no findings.

Independent review then identified the pre-lock stale equality race. The new
actual cooperative-writer control reproduced one named failure before the fix,
receipt `F999984B23279AD46DFB10821D3C471CEFA09A3AEE30E14C2E1136FC561FF9E1`.
The pre-lock successor recomputes hooksPath from the captured file under lock and
names the actual sibling original in failure diagnostics. Both canonical groups
pass: 44 suite checks, 0 failed, 0 skipped in 49328ms, including 128 internal
native assertions and absent-config normal-default installation. All five source
pins above are stable before and after; no cleanup warning was emitted. Receipt:
`2E556F4430517E47CF624F81EADAEC17DF0769A33D0A1A6743564ACD2D7ACE86`.
PSScriptAnalyzer, ShellCheck and whitespace checks are clean for this snapshot.
This is not an executed PowerShell 7.1 qualification.

A subsequent relative-include concern was withdrawn after actual native Git
2.55.0.windows.5 controls showed ordinary `--global` and `--file` reads both
exclude includes, while explicit `--includes` resolves the fixture. The installed
Git manual documents this specific-file default. Production semantics and the
private directory remain unchanged. The final maintained control compares actual
original/private ordinary-read exit codes and output instead of making includes
OFF a future policy. Final exact-source replay passed 44 suite checks, 0 failed,
0 skipped in 49889ms, including 131 internal assertions; all five pins were stable
before/after and no cleanup warning was emitted. Receipt:
`A028DC7F19803E6B54FE221FC692BF3757CB06C83F90F08ED1C1C09B185B4FD8`.

The hooks-path-only broad Windows attempt reached its 600000ms harness bound
before completion. The owned test tree was terminated; the original harness did
not retain partial stdout/stderr. Timeout receipt:
`6D0ECA864C6D54D6683EBF51536313E6C1CEC396026252E70AB9973676301814`.
The prior full Windows log took approximately 930s, so that incomplete run
cannot classify current baseline failures or establish a full-suite pass.
The shared Markdown link check examined seven files with zero broken links or
anchor warnings. Its test-rationale scanner discovered zero `t_case_*` selectors
and failed its zero-files guard; no automated rationale coverage is claimed.
The named controls above require actual independent review against their hash.

The first combined run's 24 native-link failures came from absent historical
objects in this partial clone, before the unchanged v0.2.7 seed installer could
run. Bounded hydration of only v0.2.7/v0.2.8 restored the missing tree/blob;
the clone configuration was byte-identical afterward. Hydration receipt:
`32FFE1B2425DF216D91A4DF66012CA2269557C4934C07C08E89C21B38DB37039`.
The successor actually passes the 43 legacy checks plus the new aggregate group.
The earlier adapter register's Windows baseline is historical, not a current
classification of these resolved historical-object failures.

Root independently replayed the two maintained groups at these exact five pins
in actual run `d2fabc`: 44 passed, 0 failed, 0 skipped, including 131 internal
assertions, 48862ms, no cleanup warning. Source pins were stable and the real
global config bytes and SDDL were unchanged. Independent receipt SHA256:
`784B18228272934CD4379FF8F8A87688ED201654CDF33F03ABD3C9E6996B5D30`.
The outside-family review, current-head CI, full Windows suite disposition and
supported tagged fleet rollout remain separate gates; this source/selector
approval does not certify them.

The final full Windows run completed in 909048ms: 1056 passed, 28 failed,
39 skipped, exit 1, no timeout. Receipt SHA256:
`642A3B92092FA9DD35BB75ACBAF7D6F81B16373D028D114A40AC92EB99D66B66`.
Nineteen failure labels match the original baseline log byte-for-byte, without
normalization: 16 quality-mandate and three provider-dispatch failures. The
original log SHA256 is
`25A6FAD22F527F3CB641E7D848F5E2A6D6C1F0C653703491DD5B080A9E2CE9DB`;
the exact comparison receipt is
`A1F31B57CBD0207D02D3D726A52BA51137A73C77760C080E1FB9204178FCE269`.
The old 24 native-link failures no longer occur.

Nine additional labels occurred in the direct native-shell caller: seven
configured-lefthook and two stale-branch controls. Under the original Git
`bin/sh.exe` launcher with identical inherited environments, selected downstream
and hygiene tests passed 109/0/6 on both baseline and current source. All 145
baseline archive files were authenticated against the original
`bf6258594973a404e93ad21b91cce66f715dd564` Git blobs, with no extra overlay files;
the archive is not described as a clean Git checkout. Binding receipt:
`66B67F4F308103F04C4DB9AFB9843B45ABEE28F373309C8C69AF300C94B5C761`.
Paired replay receipt:
`A69E252418DC05800A7E91B6AC440786652BE45C4307CABEF1EBAD80B9A1D9AC`.
All 145 archive files were unchanged afterward; postcheck:
`D3CA7FF3E055DF06FCB9238B1452F17693A0C51FFDBB6C48E284B0E29CAA662C`.

One bounded real precommit/stale-branch fixture varied only `MSYSTEM`. The inert
precommit hook ran and refused in both contexts, and its unhooked positive
committed in both. With `MSYSTEM` unset, the stale-branch push succeeded and
reached the remote; with `MINGW64`, it was correctly refused. This establishes
the two stale labels' caller dependence, not a general hook-dispatch failure or
the cause of all seven lefthook labels. Receipt:
`C2329E77670267A80F7C0140091DF41777B185CF6CAEAD1E7A10BAE4BEFA57F5`.
These are disclosed local limitations, not a full Windows pass or weakened
assertions. The installer source and selected tests remained frozen throughout
the full run and paired controls; both required current-head CI jobs passed.
The stale-branch fail-open can matter to native PowerShell callers, where
`MSYSTEM` is commonly unset. It is a separate real reliability follow-up; this
ACL qualification is not general acceptance of Windows fleet hygiene.

### Dual-global review successor

The genuine autopilot Claude review of `ceb1148bbc104b467b2042f74638e7b114df6469`
requested changes because it inferred that staging only the home file newly
ignored XDG choices. The finding was verified against actual native Git before
changing production. The qualified runtime is Git `2.55.0.windows.5`, PowerShell
7.6.7 and .NET 10.0.13. With both real global files present, native
`git config --global --get fetch.prune` returned 1 when the home file lacked the
key, and `--global --show-origin --list` showed only the home file. In the same
inert directory/environment, `git config --show-origin --get fetch.prune`
returned the XDG choice. Home precedence and explicit-global isolation also
passed their positive controls. This distinction matters because the unchanged
maintained defaults use `--global`; a normal all-scope read is not their baseline.
The [Git documentation](https://git-scm.com/docs/git-config) describes both global
files, so the test records actual command equivalence rather than declaring the
observed one-file selection a permanent policy.

The first new controls used a POSIX HOME for native Git launched directly from
PowerShell, overlooking MSYS's child-environment translation. That fixture error
was corrected before interpreting the result. The subsequent scope capture is
receipt `E0E9F76CB4F3AC9A6034D5A7DD4548DFDD4D543C8F708EACBBF5D91E020C81FC`.
Its failed expectations assumed both files participated in `--global`; they are
not an installer-regression RED. No production source changed in this successor.

The maintained dual-file controls now execute the unchanged `hygiene.sh defaults`
directly against a private duplicate with the original HOME/XDG/global binding.
They compare its actual exit codes, all six default-key outputs and ordered Git
serialization with the publisher's result. Real all-scope origins prove that
both files are functional; multi-value order, a literal `~/` value, home choice,
explicit override and explicit empty-override refusal are detecting controls.
The XDG bytes and descriptor must remain unchanged, and repeated installation
must not rewrite the resulting home config. A runtime whose global selection
differs must still produce equivalent original/publisher results; the test does
not hardcode that XDG is always excluded. This preserves baseline behavior and
does not certify all global-file semantics or resolve a pre-existing Git/defaults
policy concern.

The actual maintained config group passed 1 aggregate check, 0 failed, 0 skipped,
including 190 inner native assertions, in 41534ms. All five source pins stayed
unchanged, with no cleanup warning. Receipt SHA256:
`56226BC8BBB259EADFC9E9125300CDE630F9768E9CFAAAC482B79D31A89F7FCC`.
The successor test-file raw/LF SHA256 is
`203750E10C332A8660135E1BC6032C467856864D38EB74DE7FD7B81525264002`;
config-group SHA256 is
`E4098BA785DBC92885097B1E9DD07E780CE3468CAAE50D51D74583F24575B5B1`.
The legacy group and all production/runner pins above are unchanged.

| Successor controls | Protects; weakening permits | Hash-bound review |
| --- | --- | --- |
| `default-dual-xdg`, `default-dual-home-wins`, `default-explicit-over-xdg`, `empty-global-refused` | Original defaults read/write semantics, functional XDG/home origins, ordered multi-values, literal tilde, explicit override isolation/refusal and repeat-install identity. Requires actual native Git, Windows and the fixture token described above. Weakening can invent a regression from a different Git scope, hide an actual selection regression or mutate operator XDG data. | Root component APPROVE; test `203750E10C332A8660135E1BC6032C467856864D38EB74DE7FD7B81525264002`, config group `E4098BA785DBC92885097B1E9DD07E780CE3468CAAE50D51D74583F24575B5B1`. |

Independent reviewer `rootcodex-gen9-fleet` read the complete test-only diff and
successor documentation, then actually replayed the canonical config group in
41505ms: 1 aggregate passed, 0 failed, 0 skipped and 190 inner native assertions
passed. All five source pins were stable, and the real global config bytes and
SDDL stayed unchanged. Root recorded component APPROVE for this exact test/group
binding; no production source changed. Independent receipt SHA256:
`42CE2E0084A0DBDFABE1D56F575AA08A54679E3D97A4E0E5C774D0D6848D34A4`.
Normal new-head CI and full-PR autopilot disposition remain pending. Neither
component approval is relabeled as an outside-family or full-PR approval, and
the broader Windows run above remains 1056/28/39 with its stated limitations.

### Bounded signature worker review

Independent agent `rootcodex-gen9-fleet` reviewed the final source at commit
`5e3e114c90bdee48f2c18891e45c167968e7146c` on 2026-10-21 and recorded
**APPROVE / keep** for each selector below. Scope: finite verification,
owned-process cleanup, offline installation readiness and hidden Windows
fixtures. Weakening these controls permits indefinite hooks, surviving child
processes, accepted partial results or activation without a working runtime.
This component review does not replace outside-family PR approval or current-head CI.
Root independently ran the Windows controls: 9 passed and the POSIX-only signal
injection was explicitly skipped, including a passing native console-absence
positive control (receipt `397b7f`). Native Linux execution is recorded separately
by the author; no Linux execution is attributed to this review.

Selectors are in [test_identity_worker.py](../tests/test_identity_worker.py).
Hashes below are the shared doc-checker's AST selector hashes and normalized
target hashes. Targets: **W** = [identity_worker.py](../hooks/common/identity_worker.py),
`fd1d1735192f0200aa0d34fbd0cc2a3dc9da9eb5772f31bd859cde840f76f1c2`;
**I** = [identity.sh](../hooks/common/identity.sh),
`4fc270867d25f490037798da97af86682940fdedefc804dd039f83aa478986a1`;
**P** = [install.sh](../install.sh),
`d0c0c23b0bf53d6d70474e1e560f9ebec11b6a01d91ea47c6c1d3c3920800f12`.
Worker/test raw Windows SHA256 bindings are respectively
`3258664CB41F2622E7D303D4C8E5A797E245F65C15955952136E3D729EF7563A`
and `ADFAD3C2455179CE7097A06DD950B45E12C5C562488E22BBB6D2818A72774CE9`.

| Selector (`WorkerTests`) | Selector SHA256 | Target | Disposition |
| --- | --- | --- | --- |
| `test_descendant_is_retired_after_leader_exit` | `7baf0c227859c306fd5621e0ea6b4b523e8b8cea4cee9697f85b87666b68d587` | W | keep |
| `test_failure_does_not_become_success` | `a1f2876c3d522e58bc1e4dde27620cb9f9cc812859b4ae58fc0d17f74516d9f8` | W | keep |
| `test_hang_fails_finitely` | `32bcffb8b2a3ade6ac9afd6a4c4ffe8ecaa9ab52671e9426fa09482953bafeab` | W | keep |
| `test_identity_deadline_discards_partial_attestation` | `c79d1156c9dab6265b0d5a5d401ddda811737ace22750f3c40180babf02ec642` | I | keep |
| `test_install_runtime_failure_prevents_promotion_gate` | `7aeeb2f36120786466918794ffe4c672cebfce059916c453a5f3e99f03b0e93d` | P | keep |
| `test_invalid_budget_is_rejected` | `69bd1bf4ec86f9e4349eb58a4d89008e5c35d77c020381ec18d7726e0cdfe8e5` | W | keep |
| `test_output_overflow_fails_closed` | `0f5d34b58ee1e4e9d75188d6371210a1b090701ddad01f21400a5e5782dd835c` | W | keep |
| `test_positive_preserves_binary_output_and_argv` | `888a82da5bb8d829e21c1531fa2f8476a5b4f7b744e8b1850a18ebfa53847504` | W | keep |
| `test_signal_during_launch_still_reaps_child` | `d28d6428867790b231bdbf7432a2c4c45030fe9cf997681e8cf23acc6d0be058` | W | keep |
| `test_timeout_also_retires_descendant` | `f2ca811722bcb52e4fbf55ac56bc9a65cf6a5d9300b851e7a7d47b95e6b7f8c6` | W | keep |

### Repository-independent signature runtime correction

The correction at commit `64226a55e0894d56b3ce3a2d74b19fbf8e0275dc`
supersedes the identity and installer target bindings above. Independent agent
`rootcodex-gen9-fleet` reviewed its six-file source/test/documentation diff on
2026-10-21 (`2a0888`, `80c2ec`) and kept the final rationale-only docstring binding
`7112B2D5C5963F4FE36A2A2047C55AF069FF9BE190BC4F50A49EE650BA22560D`
after reading it separately (`3bc336`). No worker implementation changed.

The new assertions protect real signature verification and the actual installer
readiness gate from an unavailable caller `.python-version` and invalid `uv.toml`.
Weakening them permits attestation to be skipped in warn mode, rejected in enforce
mode, or a compatible installation to fail because of its caller's directory.
The author ran these assertions before the correction: two real-verification
controls and the installer's positive readiness control failed (`169362`).
Afterward, the maintained Windows and Linux identity suites each passed 56 outer
controls (`6be535`, `37ea5c`). Windows worker execution passed nine tests with its
one explicit POSIX-only skip; Linux passed all ten. Ruff and ShellCheck passed.
These are author executions, not independent reviewer executions.

Root independently executed the worker suite before the rationale-only change:
nine passed and the POSIX-only case skipped (`14254c`, `e53165`), including the
actual install gate under the hostile caller files. Root did not repeat the real
SSH-signature controls for this correction. Outside-family PR review, exact-head
CI and fleet installation remain separate gates.

| Reviewed selector or group | Selector SHA256 | Target binding | Disposition |
| --- | --- | --- | --- |
| `WorkerTests::test_install_runtime_failure_prevents_promotion_gate` | `e6ecb9a342b12a460f49c6dee12f766321aace7ade08a45869128071fb31309a` | normalized installer target `e9afedd44b6babb0e74f11a8b5e78401a2b0daa2f30b0a31960ad19230e7739d` | keep |
| `WorkerTests::test_identity_deadline_discards_partial_attestation` | `c79d1156c9dab6265b0d5a5d401ddda811737ace22750f3c40180babf02ec642` | normalized identity target `38ba5ef05b0fd298e3134a5213d357653549982704e6a841cda0c1b64a4ee52b` | keep |
| `t_case_identity_verify`, including both caller-isolation assertions | `47AADF3250214C77510E0CEE382F93F4EAAE30436E338BC51481B7E636C3E109` | identity raw file `42ACE5A5810CF888B7C840FD1905D2B25B5992D53FBA4BB195D8F321E5EDDB10` | keep |
| `t_case_identity_worker`, runtime-selection launcher | `007BBC52EF7E156E3E21B55F3B1964578C31242C7E779F84AD27B56B97634D86` | Python test raw file `7112B2D5C5963F4FE36A2A2047C55AF069FF9BE190BC4F50A49EE650BA22560D` | keep |

The first two rows use the shared doc-checker's AST/target hashes (`ce4436`).
The manually registered shell selectors bind their function text with CRLF
normalized to LF, from the function declaration through its closing brace
(`56e3f2`). Full shell test file pins are respectively
`D734DC3E508841FF28381BA1E0873D37484428A221ED5E9B2EA6C62CB9510483`
and `7A1D59EF7BDC1ABE8DC9F65488FCAAFBB994E1B1854BD01062A2786B910E0157`;
the installer raw file pin is
`9E430B7B3F19E150614BD36F1E7AA057D8060D7D27D95CA403E26A9BB78BB442`.
The unchanged worker-only selector/target bindings above remain applicable.

### Native POSIX route (git-guard #118)

With the native runner, POSIX hosts no longer use the worker or uv for signature
verification, so two bindings above changed and await an independent review:

- `WorkerTests::test_install_runtime_failure_prevents_promotion_gate` now extracts
  `verify_native_containment` with the gate. On POSIX it asserts the gate admits a
  candidate with no uv and no `identity_worker.py`, run from a directory with hostile
  `.python-version` and `uv.toml`, and refuses (`VERIFY FAILED`, `timeout(1) with -k`)
  when `timeout` cannot bound a process tree. The Windows assertions are unchanged.
- `test_identity_deadline_discards_partial_attestation` is unchanged. The native
  route's timeout message now reads "signature query exceeded its Ns deadline", so the
  test's `deadline` assertion holds on both routes.

Author execution, not an independent review: on Linux (GNU timeout 9.1, uv container)
the unfixed head failed both tests exactly as CI did (`deadline` missing;
`verify_native_containment: not found`), and the fixed head passed all 10 worker
tests. On Windows the worker suite passed with its one POSIX-only skip.

### Standalone Rust identity worker (PR 1)

[`tools/git-guard-identity-worker`](../tools/git-guard-identity-worker/README.md)
ports [`identity_worker.py`](../hooks/common/identity_worker.py) into a
zero-dependency standalone Rust binary while keeping `identity_worker.py` and
`tests/test_identity_worker.py` intact for side-by-side differential parity.
[`tests/48-identity-worker-rust.t.sh`](../tests/48-identity-worker-rust.t.sh)
(`t_case_identity_worker_rust`, registered in [`tests/run.sh`](../tests/run.sh))
checks formatting (when `rustfmt` is present), runs `cargo test --locked`,
verifies differential parity against `identity_worker.py` (`--check-runtime`,
stdout/stderr capture, exit code propagation, 124 timeout, 125 >1 MiB cap, and
exit 2 CLI validation), and exercises real `hooks/common/identity.sh verify`
via `GIT_GUARD_IDENTITY_WORKER_BIN` with `uv`/`python` tripwire shims and a
missing-binary fail-closed control.

## Workflow fork guards (category 37)

Run `sh tests/run.sh workflow_fork_guard` with Python and PyYAML to exercise the
[actual checker and its boundary controls](../tests/37-workflow-fork-guard.t.sh).
The existing [suite runner](../tests/run.sh) also selects this category in CI.
Without PyYAML the category reports a skip; that is not executed qualification.

For `pull_request` and `workflow_call`, every self-hosted job, secret-reading
job and reusable-workflow call requires the exact job-level fork guard in the
test header. Reusable calls are treated as potentially privileged even without
`runs-on` or explicit secrets. Their descendants are not downloaded or resolved.
Locally scanned called workflows are checked independently because their `github` context comes
from the caller, as documented by [GitHub's reusable-workflow reference](https://docs.github.com/en/actions/reference/workflows-and-actions/reusing-workflow-configurations#github-context).
`issue_comment`, `workflow_run`, `pull_request_review` and
`pull_request_review_comment` are refused when either self-hosted jobs or reusable
calls are present; the PR-only guard cannot restrict those events. GitHub documents
both [review events](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#pull_request_review)
and [review-comment events](https://docs.github.com/en/actions/reference/workflows-and-actions/events-that-trigger-workflows#pull_request_review_comment)
on PR merge refs, including fork events delivered to the base repository.

Secret expressions in the workflow's own `env` count for each runnable job.
This conservatively ignores job/step overrides rather than attempting expression
or dataflow evaluation. The caller's workflow environment is not propagated to
the callee. Ordinary hosted jobs without secret expressions remain unguarded;
push-only workflows retain their existing behavior. See GitHub's
[workflow environment reference](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#env).

Secret detection scans actual scalar strings recursively, preserving their
boundaries rather than joining serialized YAML fields. A `secrets` token outside
expression literals is matched case-insensitively, following the official
[context-name parser](https://github.com/actions/languageservices/blob/4043eda158e16579cc5fb1b0b07a4bce2a76f0b5/expressions/src/parser.ts#L242).
Single-quoted literals and doubled apostrophe escapes follow GitHub's
[expression literal syntax](https://docs.github.com/en/actions/reference/workflows-and-actions/expressions#literals);
`}}` inside a literal does not end the expression. Quoted words such as
`${{ 'secrets' }}` are deliberately accepted because they read no context.

In the scanned PR/workflow-call jobs, missing delimiters, unterminated literals,
double-quoted literals, nested openers outside literals and empty expressions
are policy errors, including in already-guarded jobs or after an earlier secret
read. All scalar strings and expressions are consumed before deciding guards.
This bounded lexical check does not evaluate expressions or validate their full
grammar. Other bare-token false positives, such as `${{ inputs.secrets }}`, remain
conservative; structural YAML keys retain their existing case-sensitive handling.

Tuple members produced by PyYAML's `!!pairs`/`!!omap` constructors are inspected
like lists. Uninspectable non-JSON values, including sets that have discarded
mapping values, bytes and date objects, are refused; `None`, booleans, integers
and floats contain no expression text. Whether GitHub accepts these tagged
workflow forms is unverified. The fixtures protect this checker's inspection and
fail-closed contract, not GitHub schema acceptance. A job-level `secrets:` key
cannot bypass scanning of malformed inputs, and workflow-call environment
templates receive the same validation before job guards.

The [hash-bound review register](WORKFLOW_FORK_GUARD_REVIEW.json) records the new
selector groups, failing-first evidence and mutation results. This static test
does not qualify a deployed runner, dispatch workflows or replace required CI.

## Compiler and installer pins (category 23)

[Native QA](../.github/workflows/qa.yml) qualifies the inventory with Rust 1.100.1
and rustfmt. Update the compiler explicitly through the `toolchain` input after
confirming that Rust publishes the release for Linux x64. A branch in the
installer repository can precede that release. [PR #174](https://github.com/David-Martel/git-guard/pull/174)
selected such a branch and rustup received HTTP 404 for Rust 1.120.0.

Keep the action pinned to a full commit from
[upstream master](https://github.com/dtolnay/rust-toolchain#readme).
Run `sh tests/run.sh reserved_path_inventory` on a Linux filesystem to check
[both pins and the native fixtures](../tests/23-reserved-path-inventory.t.sh).

## Push runs are keyed by commit (category 51)

Run `sh tests/run.sh workflow_push_concurrency` to exercise the
[checker and its controls](../tests/51-workflow-push-concurrency.t.sh); it needs only `awk`, so it never skips.

A workflow that runs on `push` to `main` must not let one main run cancel another. A `concurrency` group keyed by
`github.ref` puts every main push in one group; with `cancel-in-progress: true` each merge cancels the previous main
commit's run, whose required check then reads cancelled, so the merge autopilot's main-health breaker sees main as red
and holds every pending PR. Even with a pull_request-only cancel, a newer pending run replaces an older pending one in
the same group. The workflows therefore key the group by PR number or commit SHA and cancel only on pull requests:

```yaml
concurrency:
  group: qa-${{ github.workflow }}-${{ github.event.pull_request.number || github.sha }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
```

Superseded PR runs still cancel, which matters because the self-hosted runner serves one job at a time. The category
checks only the top-level `concurrency:` block of workflows that trigger on `push`, and each fixture control names the
rule it breaks. Precedent: the PC-AI fix in David-Martel/PC-AI#585.
