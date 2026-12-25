# git-guard

**Account-wide git-safety + language-gated commit QA — one engine, every repo, never bricks a commit.**

git-guard is a small, dependency-light set of POSIX-`sh` git hooks that compose a
*safety* layer (secret scanning, reserved-filename hygiene, landed-commit
feedback, branch & partial-staging warnings, backlog limits and an optional
fast-forward-only sync of clean checkouts) with a *language-gated quality* gate
(ast-grep structural rules, `ruff`, `shellcheck`, JSON validation, …). It is
designed to run **globally across dozens of repos at once** without blocking
work-in-progress, by following a strict anti-brick policy: **block only on real,
fast, near-zero-false-positive errors; warn on everything else.**

It works on Git-Bash (Windows), WSL, Linux, and macOS, and is **severable**: it
ships standalone with a bundled example rule set, and optionally overlays a
larger private rule corpus on machines that have one.

Signature attestation and the quality mandate on Linux and other POSIX hosts need only
`timeout(1)` with `-k` (GNU or uutils coreutils), and run no interpreter. A host
without it, such as stock macOS, gets a documented TOOL ERROR rather than an unbounded
run ([prerequisite](docs/QA_TOOLING.md)). Windows additionally needs uv and an
existing Python 3.10+ for its contained worker. Its
[finite verifier and platform containment contract](docs/IDENTITY.md#verify-ci-and-manual)
fails closed without downloading software. Test it with
`sh tests/run.sh identity_verify identity_hooks identity_worker native_no_interpreter`.

---

## Why

Two recurring failure modes motivated this:

1. **Lost work from unsafe git recovery.** Chaining `git reset --hard` after a
   commit that *silently failed a pre-commit hook* permanently destroys
   `git add`-ed-but-uncommitted work. git-guard makes commit success/failure
   **un-missable** (post-commit prints the landed SHA; a blocked commit prints an
   explicit "STAGED but UNCOMMITTED — do NOT reset --hard" message). See
   [`docs/GIT_COMMIT_SAFETY.md`](docs/GIT_COMMIT_SAFETY.md).
2. **No QA on "naked" repos.** Most repos have no pre-commit tooling at all. A
   single global hook path gives every repo a baseline of secret-scanning and
   fast structural linting — *without* forcing a heavy, slow, false-positive-prone
   gate onto work-in-progress.

## The anti-brick policy

A check may **BLOCK** a commit only if **(a)** its tool is present, **and**
**(b)** the repo is actually configured for it *or* the check is
near-zero-false-positive, **and** **(c)** it is fast. Otherwise it **WARNs** and
the commit proceeds. This is what makes it safe to enable account-wide. Any repo
can soften or disable any check with a per-repo `.qa-gate.conf`.

| Layer | Default | Notes |
| --- | --- | --- |
| Secret scan (added lines) | **block** | generic high-entropy / known-token patterns |
| Private values (added lines) | **block** when the per-host list exists | exact host IPs / MACs / host-key fingerprints from a local denylist ([Private values](#private-values)) |
| Reserved-filename (NUL/CON/…) cleanup | **block** | filesystem hygiene, PII-safe |
| ast-grep BLOCK trio (`avoid-static-mut`, `no-glob-reexport`, `unsafe-with-panic`) | **block** | narrow, high-signal |
| `shellcheck` (staged `*.sh`) | **block** | fast, high-signal |
| `ruff check` (staged `*.py`) | **block** | repo config if present, else minimal `E,F` |
| JSON parse (staged `*.json`) | **block** | cheap, real |
| Quality mandate (staged `*.py` / `*.rs`) | **block on changed lines; ambiguous heuristics warn** | pydantic v2, no `Any`, no silent excepts, typed errors, no Rust panics; old debt in a touched file does not block ([QA_TOOLING.md §13](docs/QA_TOOLING.md#13-quality-mandate)) |
| ast-grep (everything else), `ruff format`, `cargo fmt`, `clippy`, `mypy`, panic-set, large-file | **warn** / opt-in | never blocks WIP by default; Python type checks honor configured project scope |

Full schema, precedence, and the rule catalog: [`docs/QA_TOOLING.md`](docs/QA_TOOLING.md).
Every rule, its rationale and the tests that feed it a failing and a passing
input: [`docs/RULES.md`](docs/RULES.md).

### Reserved-path hygiene

Only owned, regular, single-link, zero-byte reserved-name files in the active
worktree may be removed. Git metadata, linked worktree containers and nested
repositories are pruned; nonempty, symlinked, foreign-owned or changed matches,
and reserved-name directories, are preserved with a diagnostic. A preserved
path **blocks only when it is tracked or staged** (it is in the index, so it
could reach the commit). Untracked and ignored content, including unreadable
subtrees, is reported as a warning and never blocks. Inspect and rename a
conflicting path outside the hook; it never applies unsafe chmod or deletes
meaningful content to proceed. A work tree rooted at `/` or at `$HOME` (a
dotfiles repo) is not scanned: the hook prints `SKIPPED_CLEANUP` and the commit
proceeds.

On Linux x64/ARM64 with Rust available, the bundled read-only
[`reserved_path_inventory.rs`](hooks/common/reserved_path_inventory.rs) replaces
per-directory shell subprocesses. A complete successful NUL-delimited inventory
precedes the existing removal checks. Toolchain trouble never blocks: the
hook's runtime build caps lints at warn (CI compiles the same source with
`-D warnings`), and a failed native build or run prints `WARN_INVENTORY_BUILD`
/ `WARN_INVENTORY_RUN`, discards any partial output and uses the physical POSIX
scan, as does a host without Rust or `/proc`. This is a full metadata scan, with no cache or
atomic-unlink guarantee: availability and cost depend on the complete eligible
tree, not just staged changes. The Linux compiler runs from `/` with absolute
source/output paths and Rustup auto-install disabled. Repository-local
`rust-toolchain` files cannot select it; trusted host/user Rustup defaults and
explicit `RUSTUP_TOOLCHAIN` / `RUSTUP_HOME` remain authoritative. On Windows
the hook that runs is this shell script under Git Bash, MSYS2 or Cygwin
(`uname -s` `MINGW*`/`MSYS*`/`CYGWIN*`, or `MSYSTEM` set), and there it is
**audit-only**: it prints `WOULD_REMOVE_ZERO_BYTE` and never deletes, pending
Windows qualification. Because it only reports there, it lists the paths Git can
see (`git ls-files --cached --others --exclude-standard`) instead of walking the
disk, so ignored build output costs nothing; tracked and staged paths, the only
ones that can block, are all in that listing
([docs/QA_TOOLING.md](docs/QA_TOOLING.md), tests/46). `nul-cleanup.ps1` is not
wired into any hook. External `NUKENUL_BIN` tools are never executed.

The physical POSIX scan makes two walks and a constant number of processes,
not one shell per directory. A pre-pass lists nested Git scopes (a non-root
directory with a `.git` entry, or a `HEAD` file beside `objects/` and `refs/`;
marker names are matched in any letter case, as NTFS/APFS resolve them). The
candidate walk then prunes exactly those directories by glob-escaped literal
path. If a scope path contains a newline, the probe cannot write its list, or
the list exceeds 512 scopes or 64 KiB, the hook prints `WARN_SCOPE_FALLBACK`
and checks each directory individually instead. An unreadable or vanished
entry met by the pre-pass (which also enters nested repositories) only makes
the list partial; a partial list prunes less, never more, so the hook keeps it
and prints `WARN_SCOPE_PREPASS_INCOMPLETE`. Output is otherwise the same either
way; only the cost differs (seconds rather than minutes on a large tree under
Git Bash).

### Private values

Real home and fleet network values (host IPs, MAC addresses, SSH host-key
fingerprints) must never be committed: code reads them from local config, and
repositories carry example files with documentation values (RFC 5737
`192.0.2.0/24`, `198.51.100.0/24`, `203.0.113.0/24`; RFC 7042 MACs
`00:00:5E:00:53:00`–`FF`). These values have no structural shape a pattern
could recognise, so `secret_scan.sh` also checks every added line against a
per-host denylist that is never in a repository. It is the first of:

1. `GIT_GUARD_PRIVATE_VALUES_FILE` (the test suite pins it to a missing file),
2. `git config gitGuard.privateValuesFile` (`~` is expanded),
3. `${XDG_CONFIG_HOME:-$HOME/.config}/git-guard/private-values`.

A missing file skips the check silently. A path that exists but cannot be read as
a file (a directory, a dangling symlink, no read permission) blocks. The format
is one `label<TAB>value` per line; `#` comments, blank lines
and CRLF endings are allowed, and a line without a TAB is a bare value labelled
`private-values line N`:

```text
# LOCAL ONLY: never commit, print or share this file.
lab-gateway	192.0.2.10
lab-router-mac	00:00:5E:00:53:01
lab-hostkey	SHA256:dGVzdC1vbmx5LWZha2UtZmluZ2VycHJpbnQtMDAwMDA
```

Matching is fixed-string, case-insensitive and whole-token: where a value
starts or ends with a letter, digit or `_`, the text must not continue with
another one there, so `192.0.2.1` does not match inside `192.0.2.10`. A MAC
listed in any of `aa:bb:cc:dd:ee:ff`, `aa-bb-cc-dd-ee-ff`, `aabb.ccdd.eeff` or
`aabbccddeeff` matches all four spellings, and its bare hex form also matches
inside a longer token, such as a Linux interface name `enxaabbccddeeff`.
The scanner keeps literal matches on the original line, including alternatives
beyond the expansion cap. It also checks address-shaped brace groups after expansion
(`198.51.10{0,1}.0/24` is checked as `198.51.100.0/24` and `198.51.101.0/24`;
numeric ranges `{99..101}` too; at most 8 groups and 256 expansions per line;
JSON or code braces are left alone). List any other spelling (for example a
host-key fingerprint with and without its `SHA256:` prefix) as its own line.
Entries must be concrete host values:
a generic well-known address or prefix (`::`, `::1`, `0.0.0.0`, `127.0.0.1`,
`255.255.255.255`, `fe80::`, `fc00::`, `fd00::`, with or without a `/len`) is
skipped with a warning that names its line and label, because it would block
any document that merely discusses it. A hit blocks the commit and prints the
path, line and **label only**, never the value, because agent transcripts
capture hook output. The `# pragma: allowlist secret` line pragma does not
exempt a private value; `GIT_GUARD=0` skips it with the rest of the hook. The
same check runs at pre-push over every commit the push publishes (the
`--commits` scan), and the denylist values are read only by the matcher itself:
never passed on a command line, in the environment, or through a temporary file.

Added lines that match no entry are also checked for private-network
**shapes**: RFC 1918 and CGNAT/tailnet (`100.64.0.0/10`) IPv4, ULA IPv6,
link-local IPv6 with an interface ID (including compressed or full host
addresses), MAC addresses and `enx`/`wlx` MAC-named interfaces. Documentation
values (RFC 5737, RFC 3849, `00:00:5E:00:53:xx`) and the bare network addresses
of those ranges never count. A report names `path:line` and the kind of value,
never the value. `git config gitGuard.privateShapes` sets the mode.
`GIT_GUARD_PRIVATE_SHAPES` wins over it, and any other value blocks:

| Mode | Effect |
|---|---|
| `warn` (default) | Where a private-values list exists, each shape gets a **warning**, up to 10 lines plus a count. A real value may be missing from your list: move it to local config and add it to the list. |
| `block` | With or without a list, an RFC 1918, CGNAT or ULA address **blocks** the commit, and the pushed range at pre-push. MACs and link-local addresses still only warn. |
| `off` | No shape check. The private-values list still applies. |

Use `block` in a repository that should never hold such an address, for example
a public one: `git config gitGuard.privateShapes block`. Git does not carry
this setting to other clones. An address that names no real host goes into the
tracked `.git-guard/private-shapes-allow`, one IP address, CIDR range or MAC per
line, with `#` comments:

```text
100.64.0.0/10   # the tailnet range itself, in the ACL examples
```

The exception counts only once it is staged. At pre-push each commit is checked
against its own copy of the file, so an exception that a commit removes no
longer covers that commit or later ones.

### Backlog hygiene limits

A push that creates a new remote branch warns above `hygiene.maxWorktrees`
(default 3 linked worktrees), so an existing checkout can be published for
review. It is refused above `hygiene.maxStaleBranches` (default 5 merged or
upstream-gone local branches) or, when set, `hygiene.maxOpenPRs`.
`git-guard hygiene report` shows the counts, and
`git-guard hygiene drain [--apply]` removes only clean, merged, unlocked work,
bundling anything unique first. `GIT_GUARD_HYGIENE=warn|off` softens it. See
[`docs/QA_TOOLING.md` §12](docs/QA_TOOLING.md#12-backlog-hygiene-limits).

`git-guard sync` (alias of `hygiene sync`) keeps checkouts current so that
drain has less to judge. It walks `hygiene.syncRoots` (default `~/dev/repos`
and `~/.claude/repos`), fetches each repository with a bound and no prompts,
and fast-forwards a checkout only when it is on its default branch (a primary)
or its own branch (a linked worktree), has nothing ahead, is clean including
untracked files, has no hidden index entries, no operation in progress, no
`index.lock`, and no other process working inside it. Everything else is a
logged skip, and nothing is ever deleted. A host keeps `sync` off a checkout
it must not write to with a line in `~/.config/git-guard/sync.exclude` (or a
global `hygiene.syncExclude`), without touching that repository. Removal is
opt-in: with a global `hygiene.syncRemove=true`, sync also removes what
`drain --unattended` proves integrated and `~/.config/git-guard/custody.grants`
grants, unless an agent-bus claim names the item. Each pass writes every repository's
`drain --dry-run` to `~/.local/state/git-guard/sync-report.json`.
`git-guard sync install-timer` runs it every 30 minutes under systemd
`--user`; `git config hygiene.sync false` keeps a repository out. See
[§12](docs/QA_TOOLING.md#sync-fast-forward-clean-checkouts).

### Fleet version minimums

`git-guard versions` delegates to the canonical `vigil-utils` checker and policy;
it carries no second list of minimums. Use it in a clean, isolated CI checkout:

```sh
git-guard versions --repo "$TARGET_CHECKOUT" --commit "$TARGET_SHA" \
  --checker-root "$UTILS_CHECKOUT" --checker-commit "$UTILS_SHA" --report --json "$EVIDENCE_DIR/versions.json"
# After reviewing compatibility lanes, select --enforce instead of --report.
```

Both SHAs must be reviewed full commit IDs. Both checkouts must match their
committed bytes, without staged, untracked or ignored additions. `--enforce`
propagates checker failures; a missing or mismatched checker fails in either
mode. This is an explicit CI/review command, not an automatically installed hook
or an assessment of installed fleet software. See the
[contract and current checker limits](docs/QA_TOOLING.md#fleet-version-minimums).

## Quick start

Existing Windows `~/bin/git-ssh-wrapper.cmd` users can opt into the
[hidden, bounded SSH adapter](docs/QA_TOOLING.md#optional-windows-git-ssh-adapter).
It preserves interactive behavior and does not enable or change `core.sshCommand`.

```sh
git clone https://github.com/<owner>/git-guard ~/git-guard
sh ~/git-guard/install.sh                 # materializes v<VERSION> into
                                           #   ~/.local/share/git-guard/, symlinks
                                           #   ~/.git-hooks -> .../current/hooks,
                                           #   sets core.hooksPath
sh ~/git-guard/bin/git-guard status       # confirm (shows the installed version)
sh ~/git-guard/bin/git-guard verify       # self-test: trio blocks, clean commit passes
```

**Hooks are installed from an immutable, versioned copy, not the live
checkout.** `install.sh` (with no `--to`) materializes `v<VERSION>` (the tag
matching this checkout's own `VERSION` file — it must exist; cut it with
`git tag v<VERSION>` first if it doesn't) via `git archive` into
`~/.local/share/git-guard/<tag>/`, then atomically points
`~/.local/share/git-guard/current` at it and `~/.git-hooks` through `current`.
Because the archive is a snapshot of the TAGGED commit, **a later `git
checkout`/`git pull`/WIP edit in this checkout has no effect on any installed
hook** — that used to be the failure mode (`~/.git-hooks` was a symlink
straight into the live working tree). To move every consuming repo onto a new
release at once, cut a new tag and run:

```sh
sh ~/git-guard/bin/git-guard update --to v<NEW-VERSION>
```

which materializes the new tag and flips `current` in one atomic rename — no
commit, anywhere, ever observes a half-installed hook set (`hooks/pre-commit`
resolves its own directory physically, once, at entry, so an in-flight commit
stays pinned to whichever version it started with even if `update` runs while
it's paused mid-invocation). `update --to <tag>` must be run from an actual
git-guard git checkout (e.g. `~/dev/repos/git-guard`), not from an already-
installed archive — running it from `~/.local/share/git-guard/current/bin/
git-guard` fails with a clear error explaining why and how to fix it.

`install.sh` is **idempotent and reversible** (`install.sh --uninstall` restores
the prior state from an automatic backup; materialized versions under the store
are left in place). It is intentionally *not* auto-run on clone — the
global-hooks change is deliberate.

For git-guard's OWN development loop (iterating on `hooks/`/`qa_gate.sh` and
wanting immediate effect without a tag+install round-trip), opt back into the
pre-versioned behavior explicitly: `sh ~/git-guard/install.sh --dev-symlink`
symlinks `~/.git-hooks` straight at this checkout, same as before. Never use
this on a host whose other repos you don't want re-hooked on every branch
switch here — that is exactly the footgun the default now closes.

An emergency human bypass is unchanged: `GIT_GUARD=0 git commit …` skips the
hooks for one commit, regardless of install mode.

### Use a private rule overlay

git-guard ships a curated **example** rule set in `rules-examples/`. To overlay a
larger private corpus on this machine (without touching the public-safe committed
config):

```sh
sh ~/git-guard/install.sh --rules-dir /path/to/private/rules
```

In the default (versioned) mode this writes `rules_dir=…` into a **persistent**
overlay at `~/.local/share/git-guard/qa-gate.conf.local` (outside any version
dir, so it survives every future `update --to`) and copies it into the
just-installed version immediately. Under `--dev-symlink` it writes straight
into the live checkout's **gitignored** `hooks/common/qa-gate.conf.local`, as
before. Resolution precedence: `$GIT_GUARD_RULES_DIR` env → `rules_dir` conf
key → bundled `rules-examples/`.

## CLI

```
git-guard status     install state (this checkout AND what's actually installed), resolved rules dir
git-guard doctor     prerequisite check (git, ast-grep, shellcheck, ruff, cygpath…) + installed version
git-guard rules      rule manifest (categories, counts, the BLOCK trio)
git-guard verify     self-test (BLOCK trio fires, clean commit passes)
git-guard identity   per-agent signing keys + authorship attestation
                      (keygen | env | status | allowed-signers | verify) — docs/IDENTITY.md
git-guard install    materialize + install a versioned release (delegates to install.sh;
                      default --to v$(cat VERSION); accepts --to/--store/--rules-dir/--dev-symlink)
git-guard update      --to <tag>  re-point the installed `current` release at another tag (atomic)
git-guard uninstall   remove hooks (delegates to install.sh --uninstall)
git-guard hygiene     backlog limits: report | check | drain [--dry-run|--apply] [--unattended] | defaults
git-guard sync        fast-forward clean checkouts under hygiene.syncRoots + drain report:
                      [--dry-run] [--no-drain] | install-timer | uninstall-timer
```

## Per-repo overrides

Drop a `.qa-gate.conf` (or `.git-guard/qa-gate.conf`) at a repo root to override
any default — e.g. a sensitive repo that wants only NUL + secret scanning:

```ini
astgrep=off
python.ruff_check=off
shell.shellcheck=off
# secret scan + nul cleanup still run (they live in the hook, not the gate)
```

A malformed line (no `=`, an empty key) or an unrecognized key (a typo, or a
name from a different tool) **blocks the commit**, naming the exact
`file:line` and, for an unrecognized key, every valid key — see
[`docs/QA_TOOLING.md`](docs/QA_TOOLING.md) §5. Both used to be silently
ignored, which is how a repo can carry an override that has done nothing for
weeks with no output anywhere.

## Layout

```
git-guard/
├── hooks/                 drop-in for a global core.hooksPath
│   ├── pre-commit         compose: secret-scan → nul → preserve/* exemption → qa_gate → warnings → downstream
│   ├── prepare-commit-msg deterministic agent attribution trailers (Codex, Claude)
│   ├── commit-msg         Agent trailer vs signing key (warn-only) + preserve/* Preserve-Of: check + downstream chaining
│   ├── post-commit        landed-SHA feedback (verify before any reset)
│   ├── pre-push           git-lfs upload + pushed-range attestation (warn-only) + new-branch hygiene limit + mandate debt register + downstream chaining
│   ├── post-checkout      backlog hygiene warning after `git worktree add` (never fails)
│   └── common/            the engine
│       ├── qa_gate.sh         language-gated, configurable QA gate
│       ├── secret_scan.sh     added-lines secret scanner + private-values denylist
│       ├── identity.sh        per-agent signing identity + attestation (git-guard identity)
│       ├── nul-cleanup.{sh,ps1}  reserved-filename hygiene
│       ├── preserve.sh        preserve/* structural-only exemption (docs/QA_TOOLING.md §11)
│       ├── mandate_scan.{sh,py}  owner quality mandate: changed-line rules + debt register (docs/QA_TOOLING.md §13)
│       ├── qa-gate.conf       global defaults (block|warn|off per check)
│       └── qa-sgconfig.yml    ast-grep rule-category reference
├── identity/allowed_signers  versioned key -> principal map (ships empty; see docs/IDENTITY.md)
├── rules-examples/        curated, public example ast-grep rules (incl. the BLOCK trio; mandate/ = quality-mandate rules)
├── bin/git-guard          the CLI
├── install.sh             idempotent, reversible installer (symlinks + overlay)
├── tools/posix-tool-path.sh  Git Bash: prefer /usr/bin over shadowing native coreutils (install.sh, tests/run.sh)
├── branch-protection.sh   optional GitHub ruleset applier
├── docs/                  RULES.md, QA_TOOLING.md, GIT_COMMIT_SAFETY.md, IDENTITY.md
└── .github/workflows/qa.yml   self-hosted QA on every PR and push to main: git-guard self-tests itself
```

## Requirements

`git` and a POSIX `sh`. Everything else is **optional** and self-skips when
absent: [`ast-grep`](https://ast-grep.github.io/) (structural rules),
`shellcheck`, `ruff`, `python`, `pwsh`, `dotnet`, `cargo`. On Git-Bash/MSYS,
`cygpath` is used to hand native paths to ast-grep.

Native Windows installation also requires PowerShell7.1+ and Git Bash's
`cygpath` for [atomic global-config publication](docs/QA_TOOLING.md#windows-global-configuration).
Existing equivalent hook paths leave the config untouched. Changed paths retain
its original owner, group and DACL. The installed hooks continue to run in POSIX
`sh`.

`install.sh` and `tests/run.sh` need Git Bash's own POSIX tools. A Windows PATH
may list native coreutils builds (for example uutils `mv`, `mktemp`, `uname`)
ahead of `/usr/bin`. Such an `mv` rejects the `-T` that the atomic `current` swap
uses, and such a `mktemp` returns a `C:/...` path whose drive colon splits PATH
lists in the test suite. On Git Bash, MSYS2 and Cygwin both scripts therefore
put `/usr/bin` first, default an unset `TMPDIR` to `/tmp` and convert a
drive-letter `TMPDIR` with `cygpath -u`, for their own
process only ([`tools/posix-tool-path.sh`](tools/posix-tool-path.sh)). Your
shell's PATH is not changed, and nothing changes on Linux, WSL or macOS. The
installed hooks keep the PATH they are given.

## Containerized / cross-backend runs

`bin/git-guard-run` runs the gate or self-test through the best available
backend, falling through automatically: **Docker → WSL → native shell**. This
lets a "naked" machine (or CI) run the QA toolchain without installing
`ast-grep`/`shellcheck`/`ruff` locally — the Docker image (`docker/Dockerfile`)
carries the pinned toolchain.

```sh
sh bin/git-guard-run verify              # self-test via best backend
sh bin/git-guard-run gate /path/to/repo  # run the gate against a repo's staged files
```

**Backend knobs** (env vars):

| Var | Effect |
| --- | --- |
| `GIT_GUARD_BACKEND` | force `docker` \| `wsl` \| `native` (skips auto-detection) |
| `GIT_GUARD_RULES_DIR` | overlay a private rules dir (mounted `:ro` at `/rules` for Docker) |
| `GIT_GUARD_IMAGE` | Docker image tag to build/use (default `git-guard:local`) |
| `GIT_GUARD_AGENT` | explicit commit agent (`claude`, `codex`, `gemini` or `copilot`); any other non-empty value refuses the commit, and an `Agent:` trailer, from `-m` or typed in the editor, must name a known agent (`commit-msg` re-checks the final message) |

The `prepare-commit-msg` hook also detects Codex through `CODEX_THREAD_ID` and
adds `Agent: codex` plus `Co-authored-by: Codex <noreply@openai.com>` (the address
the Codex CLI itself writes) to Git's final parsed trailer block. When it
re-attributes a message, the earlier generated `codex@users.noreply.github.com`
trailer is collapsed into that one line rather than duplicated.
It detects Claude Code through `CLAUDECODE=1` or `CLAUDE_CODE_ENTRYPOINT` and adds only `Agent: claude` (Claude writes its own
model-specific co-author line). `CODEX_THREAD_ID` outranks the Claude markers,
because a Codex process started inside Claude Code inherits `CLAUDECODE`. Human
commits get no trailer. An earlier matching body paragraph is preserved and does
not suppress attribution. Existing matching trailers are not multiplied, other
co-authors are preserved, and a conflicting `Agent:` line anywhere blocks
the commit. `GIT_GUARD=0` is the hook's explicit emergency-human bypass; routine
agent work must not use it.

The trailer is only a claim while every agent signs with one shared host key.
`git-guard identity` gives each (agent, host) its own SSH signing key, injected
per process with `GIT_CONFIG_COUNT` (`git-guard identity env <agent>`), and maps
each key to a principal in a versioned `allowed_signers` file. `commit-msg` then
checks the configured key against the trailer before signing, `pre-push` checks
the real signatures of the pushed range, and `git-guard identity verify <range>`
is the CI form (exit 0 ok, 1 mismatch, 2 unknown key, 3 usage). The hooks are
**warn-only** and a silent no-op on a host without SSH signing configured;
`GIT_GUARD_IDENTITY=enforce` blocks, `off` disables. See
[`docs/IDENTITY.md`](docs/IDENTITY.md) for launcher snippets (Claude Code,
Codex), the custody limits and the rollout steps.

Post-commit chaining selects the first runnable hook from
`GIT_GUARD_DOWNSTREAM_POST_COMMIT`, repository `.git-guard/post-commit.local`,
then the Git path setting `gitGuard.downstreamPostCommit`. The setting can be
repository-local or global; use an absolute executable path. Arguments are
forwarded unchanged, and downstream failures remain non-fatal.

Auto-detection: Docker is used when `docker info` succeeds; otherwise on Windows
WSL is tried (`wsl.exe bash …`); otherwise the local POSIX shell runs it. The
chosen backend is printed to stderr. Build the image directly with
`docker build -t git-guard:local -f docker/Dockerfile .`.

The [self-hosted QA workflow](.github/workflows/qa.yml) runs this image in
`self-test-docker` alongside `self-test-native`. The [Dockerfile](docker/Dockerfile)
uses the slim Node 22 Bookworm image to match the native job without installing
Debian's npm dependency tree on each clean build. The image build checks the
Node major and runs the pinned ast-grep executable. When changing the toolchain,
update both jobs together and repeat the [cold-build checks](docs/IMAGE_TOOLCHAIN_REVIEW.json).

## License

MIT — see [`LICENSE`](LICENSE).
