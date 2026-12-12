# Per-agent authorship attestation

Every agent on a host (Claude Code, Codex) commits as the same human author, and
today they all sign with one shared host SSH key. The `Agent:` trailer that
`prepare-commit-msg` writes says who made a commit, but nothing checks it. The
signature cannot back it up, because every signature is made with the same key.

`git-guard identity` gives each (agent, host) pair its own SSH signing key. A
versioned `allowed_signers` file maps every key to one **principal**: the agent
id (`claude`, `codex`, ...) for an agent key, or a human principal for the
owner's keys. Git then reports the principal as `%GS`, and git-guard checks that
it agrees with the `Agent:` trailer:

| Signing key's principal | `Agent:` trailer | Verdict |
|---|---|---|
| an agent (`claude`, `codex`, `jules`, `gemini`) | the same agent | ok |
| an agent | another agent, or none | mismatch |
| a human (any other principal) | none | ok |
| a human | any agent | mismatch |
| not in `allowed_signers` (`%G?` = `U`) | anything | unknown key |
| unsigned or unverifiable (`%G?` = `N`, `B`, `E`, ...) | anything | mismatch |

Design and measurements: `agent-identity-attestation-20261002.md` (lane I1,
2026-10-02), which carries the evidence for every claim below that is not
re-tested here.

> **Phase 1 is report-only (TPM #1587).** The hooks WARN and never block unless
> `GIT_GUARD_IDENTITY=enforce` is set. Nothing is deployed, no key is generated
> on a real host and no key is registered on GitHub by this change.

## What this proves, and what it does not

- **It is attribution, not isolation.** All agents run as one Unix user, so any
  of them can read any other agent's key file and sign as that agent. Per-agent
  keys make honest attribution deterministic and catch mistakes such as a wrong
  trailer, a shared key or a missing launcher variable. They do not stop a hostile
  agent. Real isolation needs a separate Unix user per agent, which is an owner
  tradeoff.
- Keys do **not** establish an independent GitHub review, and they do not
  authenticate an agent-bus identity. Those need separate mechanisms, such as
  per-agent GitHub Apps.
- GitHub shows "Verified" for every key registered on the account, and does not
  say which key signed. Locally, `git log --format='%G? %GS'` names the agent.

## Commands

```sh
git-guard identity keygen <agent> [--dir D] [--host H]
git-guard identity env <agent> [--format sh|json|toml] [--allowed-signers F] [--allow-missing]
git-guard identity status
git-guard identity allowed-signers path|show|check|add <principal> <pubkey> [--file F]
git-guard identity verify [--allowed-signers F] [--quiet] [--] <rev-args...>
```

### `keygen`

This command creates `~/.ssh/agent-signing/<agent>@<host>`, an ed25519 key with
no passphrase so that unattended agents can sign. The key file is mode 0600 and
the directory 0700. It never overwrites an existing key. Stdout carries **only**
the public key and the registration command:

```sh
gh api -X POST user/ssh_signing_keys -f title=agent-<agent>@<host> -F key=@<path>.pub
```

`-F` (not `-f`) is required. `gh api -F key=@file` sends the file's contents,
while `-f key=@file` sends the literal string `@file`. Registration needs the
`admin:ssh_signing_key` token scope, and it is an **owner** step.

### `env`

`env` prints the identity block for a launcher:

```sh
export GIT_CONFIG_COUNT='4'
export GIT_CONFIG_KEY_0='user.signingkey'
export GIT_CONFIG_VALUE_0='/home/<user>/.ssh/agent-signing/claude@<host>'
export GIT_CONFIG_KEY_1='gpg.format'
export GIT_CONFIG_VALUE_1='ssh'
export GIT_CONFIG_KEY_2='commit.gpgsign'
export GIT_CONFIG_VALUE_2='true'
export GIT_CONFIG_KEY_3='gpg.ssh.allowedSignersFile'
export GIT_CONFIG_VALUE_3='<allowed_signers>'
export GIT_GUARD_AGENT='claude'
```

Some properties of this block, each of them deliberate and tested:

- **`GIT_CONFIG_COUNT`, not `GIT_CONFIG_GLOBAL`.** `GIT_CONFIG_COUNT` sets
  *command*-scope config. It beats a repo-local `user.signingkey`, while
  `GIT_CONFIG_GLOBAL` loses to one: vigil-spark pins identity in `.git/config`.
  It also layers on top of `~/.gitconfig`, which `GIT_CONFIG_GLOBAL` replaces
  (dropping `core.hooksPath`, which turns git-guard off). Hooks and child
  `git` processes inherit it.
- **`user.signingkey` is the private key path.** Git then signs straight from
  the file, so no `SSH_AUTH_SOCK` is needed. That matters for both launchers
  (see below).
- **Windows paths** for `user.signingkey` and `gpg.ssh.allowedSignersFile`
  use absolute Windows form with forward slashes, such as
  `C:/Users/<user>/.ssh/agent-signing/claude@<host>`. This lets native Git
  resolve the same values from Git Bash, PowerShell, and launcher settings.
  The [identity CLI tests](../tests/22-identity.t.sh) check the emitted shell
  and TOML values and load the JSON values in native PowerShell.
- **`GIT_GUARD_AGENT`** is the explicit selector `prepare-commit-msg` prefers
  over `CODEX_THREAD_ID` / `CLAUDECODE` detection. It accepts `claude`, `codex`,
  `gemini` and `copilot`; Antigravity and Copilot export no marker, so their
  sessions set it. Any other value refuses the commit. Outside an agent shell,
  an `Agent:` trailer must name a known agent (`claude`, `codex`, `gemini`,
  `copilot`, `jules`), optionally with a lane suffix such as
  `gemini-dtm-oto-mesh`; a commit with no trailer passes untouched.
- `env` refuses (exit 1) when the key does not exist. A block naming a missing
  key would make **every** commit fail to sign. Pass `--allow-missing` to draft a
  snippet before `keygen`.
- `--allowed-signers` defaults to this release's `identity/allowed_signers`. That
  file is empty until the owner decides to publish keys there (see the next
  section). Until then, point it at the host's own file, for example
  `~/.config/git/allowed_signers`, after adding the agent's key to that file with
  `allowed-signers add ... --file`.
- If a launcher already exports other `GIT_CONFIG_*` entries, merge them by hand:
  the block sets `GIT_CONFIG_COUNT=4`.
- **`commit.gpgsign=true` at command scope reaches every repo the agent
  touches**, including temp repos that test fixtures create with a local
  `commit.gpgsign false`: local config loses to command scope. Inside an agent
  shell, such fixtures in vigil-utils, vigil-spark, clarius and other repos start
  SSH-signing with the agent key. That is slower, and it fails where the fixture
  environment has no `ssh-keygen`. A later `git -c commit.gpgsign=false` still
  wins. git-guard's own `tests/run.sh` unsets `GIT_CONFIG_COUNT` for this reason,
  and other suites may need the same line.

### `verify` (CI and manual)

The query in [`gg_verify_rows`](../hooks/common/identity.sh) preserves Git's
`%G?`, `%GS` and `%GF` signature checks. The decision for each commit (signer,
principal, Agent trailer) is made in sh and awk on every platform. Only the
bounded run of the query differs:

- **Linux and other POSIX hosts** use `gg_verify_native`: `timeout -k 2 <deadline>`
  around the one `git log`, stdin from `/dev/null`, `ulimit -f` capping each output
  stream just above 1 MiB while it runs (both are checked again afterwards), git's own
  temporary files in a private directory, and the query's process group killed when it
  returns, fails or is cancelled. Any nonzero exit, overflow or cancellation fails
  closed (exit 3). GNU and uutils `timeout` run the command in its own process group
  and signal the whole group at the deadline, so git and the `ssh-keygen` it starts are
  stopped together; `-k` escalates to KILL. No Python, uv or interpreter probe runs on
  this route, which is what repositories that forbid executing Python (clarius,
  git-guard #118) need. The [installer](../install.sh) proves this before promoting a
  release: `timeout` must accept `-k` and stop a child together with its background
  grandchild (a zombie left by a non-reaping PID 1 counts as stopped).
- **Windows** prefers the compiled zero-dependency Rust supervisor
  [`tools/git-guard-identity-worker`](../tools/git-guard-identity-worker/README.md)
  when present (`$GIT_GUARD_IDENTITY_WORKER_BIN`, the repository release build
  `tools/git-guard-identity-worker/target/release/git-guard-identity-worker.exe`,
  or `~/.local/share/git-guard/bin/git-guard-identity-worker.exe`), invoking it
  directly with no `uv` or Python runtime. An explicit
  `GIT_GUARD_IDENTITY_WORKER_BIN` that is missing or non-executable fails closed
  (exit 3) and never falls back. The [installer](../install.sh) promotion gate
  (`qa_verify_materialized_tree`) mirrors this exact worker selection: when a
  Rust worker is selected, it runs `--check-runtime` on that binary directly
  (admitting Rust-only hosts with no `uv`/Python and refusing promotion if the
  selected Rust binary is missing or fails `--check-runtime`, even when Python
  is installed). When no compiled Rust binary is installed (or
  when `GIT_GUARD_IDENTITY_WORKER_MODE=python` is set), Windows retains
  [`identity_worker.py`](../hooks/common/identity_worker.py), because an MSYS
  signal does not reach native descendants and a Job object needs its Win32
  calls; that fallback needs **uv and an already installed Python 3.10+**.
  Explicitly setting `GIT_GUARD_IDENTITY_WORKER_BIN` also lets POSIX hosts test
  or select the compiled Rust supervisor (and validates that binary during
  install) while leaving the default POSIX route on `gg_verify_native`.

#### Native route parity with the worker

Each guarantee the worker (rows 1-14) and the mandate scanner (rows 15-18) enforce, and where the native route enforces and tests it
([test 41](../tests/41-native-no-interpreter.t.sh) unless named).

| # | Guarantee | Worker (`identity_worker.py`) | Native (`gg_verify_native`) | Test |
| --- | --- | --- | --- | --- |
| 1 | Deadline 1-300 s, then failure naming it | poll loop, exit 124, "deadline exceeded" | `gitGuard.identityTimeoutSeconds` checked 1-300 in `gg_verify_rows`; `timeout -k 2`; 124/137 reported as "exceeded its Ns deadline", exit 3 | hanging verifier stopped at the deadline; `test_identity_deadline_discards_partial_attestation` |
| 2 | The whole process group stops at the deadline | `killpg(SIGKILL)` | `timeout` signals its group, `-k` escalates to KILL | hanging verifier; installer `verify_native_containment` |
| 3 | 1 MiB cap per stream, enforced while the query runs | `exceeded()` polled every 25 ms, then kill | `ulimit -f 2049` (512-byte blocks) stops any writer at 1,049,088 bytes (SIGXFSZ) | 50 MiB on stdout, and on stderr: exit 3 and "exceeds 1 MiB" |
| 4 | Both streams checked after the query | `exceeded((out, err))` | `wc -c` of both after `wait`; either over 1 MiB fails closed | same |
| 5 | Temporary storage stays bounded | the cap, while writing | the `ulimit` bound, and git's temp files in a private directory removed on every path | stream file "stopped near the cap"; cancellation leaves no temp file |
| 6 | Descendants killed when the query returns | `finally: killpg` | `gvn_stop` kills the group after `wait` | no verifier descendant survives a successful query |
| 7 | Cancellation (INT, TERM) cleans up, then fails | handler flag, kill, reap, exit 125 | HUP/INT/TERM trap armed before launch: kill the group, remove temp files, exit 3 | SIGTERM mid-query: exit 3, no descendant, no temp file |
| 8 | A descendant that leaves the group | Linux: child subreaper; adopted descendants must exit within 2 s or the run fails; documented scope "ordinary descendants, not escaped sessions" | not covered: sh cannot become a subreaper. Same documented scope (ordinary descendants). Known limitation | none |
| 9 | Failure mapping | child status passed through; signal or out of range is 125 | any nonzero status fails closed with exit 3, as `gg_verify_worker` does with any worker failure | native runner error and missing `timeout` both exit 3, no Python |
| 10 | stdin is not the caller's | `/dev/null` | `</dev/null` (pre-push reads its ref list on stdin) | pre-push cases verify after reading refs |
| 11 | Runtime proven before an install is promoted | `--check-runtime` | `verify_native_containment` (tree kill; a grandchild in state Z, X or x counts as stopped, an unreadable state as running) | `test_install_runtime_failure_prevents_promotion_gate`; `vnc_alive` cases; `vnc_dead_state` table (S, R, D, Z, X, x, empty) |
| 12 | Signature, principal and trailer policy | shared `gg_verify_parse` | the same `gg_verify_parse` | identity_verify suite; clean passes, mismatch fails |
| 13 | Result over a multi-ref push | (sets no shell status) | runner variables are `gvn_`-prefixed so `cmd_pre_push`'s status survives | [mismatched, clean], [clean, mismatched], [unlistable, clean], [clean, clean] |
| 14 | Error output surfaced, bounded | first 4096 bytes of the worker's stderr and the query's | first 4096 bytes of the query's stderr | native runner error reports its exit status |
| 15 | Mandate pre-push: every git the selection runs is bounded by `GIT_GUARD_MANDATE_TIMEOUT` (default 300 s) | `mandate_scan.py` `run()`: timeout is a TOOL ERROR | [`mandate_scan.sh`](../hooks/common/mandate_scan.sh) `mandate_git` under `timeout -k 2`; a timeout, an invalid override or no usable `timeout` is a TOOL ERROR (2) | hung `git rev-list` and hung `git cat-file` with a 1 s override; invalid override |
| 16 | Mandate pre-push: an unreadable ref list never passes | the scanner reads stdin and fails | `cat` failure is a TOOL ERROR (2) | failing `cat` on a push carrying a register |
| 17 | Mandate pre-commit (native staged Rust scan): every git, `qa_gate.sh`, ast-grep and `sg` probe run bounded by `GIT_GUARD_MANDATE_TIMEOUT` | `mandate_scan.py` `run()`: timeout is a TOOL ERROR | [`mandate_native.sh`](../hooks/common/mandate_native.sh) `nm_b`, the `sg` fallback's `--version` probe and the `--staged` dispatch's `mandate_git`, under `timeout -k 2`; a timeout, an invalid override or no usable `timeout` is a TOOL ERROR (2) | [test 42](../tests/42-native-staged-mandate.t.sh): hung `git diff`, hung `git ls-files`, hung `ast-grep scan` and a hung `sg` fallback probe with a 1 s override; invalid override |
| 18 | Mandate pre-commit (native staged Rust scan): every staged Rust file is scanned with its full comment text | the scanner reads names and comment lines as Python strings | comments carried as the last field, so tabs survive; a staged name with a tab or newline that could be a Rust file is a TOOL ERROR (2), a deliberate difference, since the records cannot carry it | test 42: `//<TAB>ast-grep-ignore` blocks; a tab before `// SAFETY:` passes; tab and newline names refused; a non-Rust odd name does not refuse a clean commit |

One difference is deliberate: `ulimit -f` also bounds git's own temporary files, so a
commit object larger than about 1 MiB cannot be verified on the native route and fails
closed; the worker has no such bound.

The rest of this section describes the worker. macOS needs Python 3.13+
for `os.waitid` and remains unqualified by native execution here. The invocation
is offline and disables Python
downloads. An explicit minimum-version request (`--python '>=3.10'`, or
`'>=3.13'` on macOS) and `--no-config` keep repository `.python-version` pins and
uv configuration from selecting this tool's interpreter. An absent compatible
runtime is a configuration error, never an unbounded fallback.
The [installer](../install.sh) runs the worker's offline `--check-runtime` probe
before promoting a candidate release, reusing an installed candidate or linking
a development checkout. Failed readiness leaves the active links untouched; it
does not install a runtime or alter host configuration.

The default query deadline is 30 seconds. A repository can set
`git config gitGuard.identityTimeoutSeconds 60` (integer 1–300).
The default and range are adjustable operator policy; the small regression
fixtures do not establish throughput for the maximum 500-commit pre-push range.
Choose the repository setting from representative workload measurements.
Deadline, startup, cleanup or output-limit failures discard partial rows and
return exit 3. Output
is captured into regular temporary files with a 1 MiB rejection threshold per
stream; diagnostics printed on failure are capped at 4096 bytes per stream. The
threshold is checked periodically, rather than being a disk quota. Existing
pre-push warn/enforce policy still determines whether that error blocks a push.

On Windows 10+ the worker assigns Git to an unnamed Job **during process
creation**, inherits only its three stdio handles and requests no console. It
terminates that Job and checks zero active members before success. POSIX retains
the leader with `waitid(WNOWAIT)` until its new process group is killed; Linux
also adopts and reaps orphan descendants. Unsupported containment fails closed.
This covers ordinary Git/verifier descendants, not programs deliberately escaping
their session on POSIX. The deadline begins after process creation; uv startup,
uninterruptible OS calls and externally killed workers are outside a hard wall
clock guarantee. Catchable SIGINT/SIGTERM cancellation is deferred until owned
cleanup is armed; uncatchable termination such as POSIX SIGKILL cannot run that
cleanup. Each cleanup wait has a two-second budget.

Run `sh tests/run.sh identity_verify identity_hooks identity_worker identity_worker_rust native_no_interpreter`. The
[`worker selector`](../tests/34-identity-worker.t.sh) and its
[`stdlib controls`](../tests/test_identity_worker.py) protect deadlines, partial
results, binary/argument preservation, output overflow and descendant cleanup;
[`48-identity-worker-rust.t.sh`](../tests/48-identity-worker-rust.t.sh) runs the
Rust crate's unit/containment tests, side-by-side differential parity against
`identity_worker.py`, interpreter-free `identity.sh` integration via
`GIT_GUARD_IDENTITY_WORKER_BIN`, and `install.sh` promotion-gate controls
(Rust-only host admission and broken-Rust fail-closed rejection).
Its synthetic signature backend proves orchestration only; `identity_verify`
uses real throwaway SSH signatures for cryptographic positive/negative controls.
Native Windows and Linux exercise their different containment implementations.
The [maintained review register](QA_TOOLING.md#bounded-signature-worker-review)
binds independent source reviews to selector and target hashes. Combine platform
coverage only from the same source snapshot; shifted line numbers from older
revisions can falsely increase measured coverage.
API contracts: [Windows process attributes](https://learn.microsoft.com/en-us/windows/win32/api/processthreadsapi/nf-processthreadsapi-updateprocthreadattribute),
[Job objects](https://learn.microsoft.com/en-us/windows/win32/procthread/job-objects),
and [Python waitid](https://docs.python.org/3/library/os.html#os.waitid).

`verify` checks the **real** signatures of a range:

| Exit | Meaning |
|---|---|
| 0 | every commit is attested |
| 1 | at least one mismatch (wins over 2) |
| 2 | no mismatch, but at least one key is not in `allowed_signers` |
| 3 | usage or configuration error, including **no `allowed_signers` file** |

Exit 3 for a missing file is deliberate. Without `gpg.ssh.allowedSignersFile`,
git reports every SSH-signed commit as `N`, which looks exactly like unsigned,
so a bare CI runner would otherwise produce a false verdict. In CI, pass the
file explicitly and verify the **PR head range**:

```sh
git-guard identity verify --allowed-signers identity/allowed_signers "$BASE_SHA..$HEAD_SHA"
```

Do not verify `main` itself. Squash merges are committed and PGP-signed by
GitHub (`%G?` = `E` locally), which drops the per-agent signature. See
"Merge-train squash trailers" below.

`allowed-signers check` lints the file. Every entry must parse, must carry
`namespaces="git"` and must have a valid principal, and no key may appear twice.

## Hooks (WARN-ONLY by default)

`GIT_GUARD_IDENTITY=off|warn|enforce` controls both hooks. The default is
`warn`. `GIT_GUARD=0` bypasses both, as it does for every git-guard hook.

- **`commit-msg`** (new) checks *intent* before signing. It resolves
  `user.signingkey` to a principal and compares that with the trailer. It is a
  **silent no-op** unless the commit will be SSH-signed (`commit.gpgsign=true`,
  `gpg.format=ssh`, a `user.signingkey` is set) **and** an `allowed_signers` file
  is configured (`GIT_GUARD_ALLOWED_SIGNERS` or `gpg.ssh.allowedSignersFile`).
  So installing it changes nothing on a host without signing. It also chains a
  repo's own commit-msg hook, which `core.hooksPath` otherwise silently shadows:
  `$GIT_GUARD_DOWNSTREAM_COMMIT_MSG` > `.git-guard/commit-msg.local` >
  `lefthook run commit-msg`. The lefthook step runs when the repo has a root
  lefthook config. Configured-but-unrunnable is an error: a
  `$GIT_GUARD_DOWNSTREAM_COMMIT_MSG` that is set but missing or not executable
  blocks the commit, and so does a root lefthook config without the lefthook
  binary, the same lefthook rule `pre-commit` and `pre-push` apply
  (`GIT_GUARD_ALLOW_MISSING_LEFTHOOK=1` opts out; `LEFTHOOK=0` still disables
  lefthook). agent-hub's advisory `conventional`
  commit-msg check starts running under this rule.
- **`pre-push`** checks the *real* signatures of every pushed range. That is
  `remote..local`, or `local --not --remotes=<that remote>` for a new ref or an
  unfetched remote tip. Only the destination's own tracking refs are excluded,
  so pushing the same history to a second remote (a mirror) is still checked.
  A push to a bare URL has no tracking refs, so the whole reachable history
  counts. A range above `GIT_GUARD_IDENTITY_MAX_COMMITS` (default 500) is not
  checked: it is reported as unknown, which blocks under `enforce`.
  It buffers the ref list and replays it, so LFS and downstream hooks still
  receive it. If the buffer cannot be created (an unwritable `TMPDIR`), the
  check is skipped with a warning and the push proceeds; under `enforce` the
  push is refused with that reason.

Repos that set their own `core.hooksPath` (vigil-spark, vigil-utils:
`.githooks`) only get these checks if their hooks delegate to git-guard's.
The CI `verify` step covers them either way.

**What to expect on today's fleet in `warn` mode.** Every agent commit is signed
with the shared host key, whose principal is the owner's email. So it is
reported as "human principal ... but the Agent trailer is 'claude'". That
report is the phase-1 measurement. It goes to zero as each launcher gets its
own key.

## Where `allowed_signers` lives: `identity/allowed_signers` in this repo

`install.sh` materializes a release with `git archive <tag> | tar -x` and swaps
`current` atomically. Any tracked file therefore lands at
`~/.local/share/git-guard/current/identity/allowed_signers` on every host,
**versioned with the signed release tag** and updated in the same atomic step
as the hooks that read it. So:

- one reviewed source of truth, changed only by PR;
- no second deployment mechanism and no per-host drift;
- `env` names the file through the stable `current` path, so a launcher set up
  once follows `git-guard update`;
- old keys are kept with `valid-before=` so that history still verifies.

Two caveats apply:

1. **This repository is public.** Public keys are not secret, but the file would
   also publish host names and the agent roster. The shipped file is
   intentionally empty, and publishing keys in it is an owner decision.
   Until then, each host keeps its own `~/.config/git/allowed_signers`. That is
   what `gpg.ssh.allowedSignersFile` already points at, and the checks prefer it.
   A private companion repo is the alternative if the roster must not be public.
2. `allowed-signers add` refuses to edit an installed release. Edit
   `identity/allowed_signers` in a checkout and open a PR, or pass `--file`.

## Launcher integration (snippets, NOT applied)

Applying any of these to `~/.claude/settings.json`, `~/.codex/config.toml` or a
launcher is a separate step that needs the owner's and codex's approval.

### Claude Code

Two options exist:

- **`settings.json` `env`.** This reaches the Bash tool, hooks, MCP servers and
  subprocesses. Two limits apply. A **shell export of the same variable wins**
  over a non-managed settings value. And values are static strings, while the
  key path differs per host (`claude@asuspro13`, `claude@spark-0060`, ...), so
  one shared `settings.json` (dtm-claude) cannot carry it.
- **A SessionStart hook writing `$CLAUDE_ENV_FILE`** (recommended). It computes
  the host-specific block at session start, and the Bash tool sources it before
  each command:

```json
{
  "hooks": {
    "SessionStart": [
      { "hooks": [ { "type": "command",
        "command": "[ -n \"$CLAUDE_ENV_FILE\" ] && command -v git-guard >/dev/null && git-guard identity env claude --allowed-signers \"$HOME/.config/git/allowed_signers\" >> \"$CLAUDE_ENV_FILE\" 2>/dev/null || true" } ] }
    ]
  }
}
```

The hook fails open: with no key or no git-guard, the session keeps today's
shared-key behavior. `git-guard identity env claude --format json` prints the
equivalent static `env` object for a single host. Because signing reads the key
file, no `SSH_AUTH_SOCK` is involved; a settings value for that variable would
silently lose to the shell's export anyway.

### Codex

Codex reads `[shell_environment_policy]` in `~/.codex/config.toml` (or
`$CODEX_HOME/<profile>.config.toml`). It applies `inherit`, then the default
`*KEY*`/`*SECRET*`/`*TOKEN*` excludes, then `exclude`, then **`set`**. So the
identity must go in `set`. An *inherited* `GIT_CONFIG_KEY_0` matches `*KEY*` and
is stripped, while `GIT_CONFIG_COUNT` survives, and git then fails on the
missing key. The current `inherit = "core"` also drops `SSH_AUTH_SOCK`, which is
the second reason the private key path is used:

```sh
git-guard identity env codex --format toml \
  --allowed-signers "$HOME/.config/git/allowed_signers"
```

```toml
[shell_environment_policy.set]
GIT_CONFIG_COUNT = "4"
GIT_CONFIG_KEY_0 = "user.signingkey"
GIT_CONFIG_VALUE_0 = "/home/<user>/.ssh/agent-signing/codex@<host>"
# ... KEY_1..3 / VALUE_1..3 as printed ...
GIT_GUARD_AGENT = "codex"
```

The block is host-specific, so generate it on each host. Whether the default
Codex Linux sandbox lets a shell read `~/.ssh/agent-signing/` is untested; the
first commit after rollout shows it (`git log -1 --format='%G? %GS'`).

### Jules

Jules commits as `google-labs-jules[bot]`, **unsigned**, and cannot hold our keys,
so `verify` reports its commits as `N` (exit 1). The `jules` principal is
reserved, and `prepare-commit-msg` cannot write `Agent: jules` yet. Re-commit
Jules output under the reviewing agent's or the owner's key before merge, or
exclude those commits from the verified range. That is an owner policy decision.

### Human

No change. Keep `id_ed25519` in `~/.gitconfig`, and list its public key under a
human principal (today `davidmartel07@gmail.com`, which keeps `%GS` backward
compatible). Do not export `GIT_GUARD_AGENT`. A human key with an `Agent:`
trailer is a mismatch.

## Merge-train squash trailers (proposal for vigil-utils)

Squash merges are committed by GitHub, so the agent's signature does not reach
`main`. On vigil-utils only 15 of the last 200 `main` commits kept an `Agent:`
trailer. `tools/merge-train/merge_train.sh` calls
`gh pr merge "$pr" -R "$R" --squash --match-head-commit "${H[$pr]}"` with no
body (about line 1050), so GitHub writes its default body: the concatenated
head commit messages. The proposal is to pass `--body-file` instead, built from
the PR **at the matched head**:

```sh
head="${H[$pr]}"
base="$(gh api "repos/$R/pulls/$pr" --jq .base.sha)"   # REST, not GraphQL
git fetch -q origin "$head" "$base"
body_file="$(mktemp)"
{
  # Keep GitHub's default content: one line per head commit.
  git log --reverse --format='* %s' "$base..$head"
  printf '\n'
  # Union of the head commits' Agent and Co-authored-by trailers, de-duplicated.
  git log --format='%(trailers:key=Agent)%(trailers:key=Co-authored-by)' "$base..$head" |
    sed '/^$/d' | sort -u
  # Every review is posted by the one account, so the reviewing LANE comes from
  # a `Reviewed-by-lane:` line in a review body, counted only when the review
  # was made at exactly this head.
  gh api "repos/$R/pulls/$pr/reviews" --jq \
    ".[] | select(.commit_id == \"$head\") | .body | capture(\"(?m)^Reviewed-by-lane: *(?<l>[^\\\\r\\\\n]+)\") | \"Reviewed-by-lane: \\(.l)\"" |
    sort -u
  printf 'PR-Head: %s\n' "$head"
} > "$body_file"
gh pr merge "$pr" -R "$R" --squash --match-head-commit "$head" --body-file "$body_file"
```

Rules for the trailer block (it must be the message's LAST paragraph, so
`git interpret-trailers --parse` finds it):

- `Agent:` lists every distinct agent among the head commits, one line each.
  It is the trailer, not a key, because GitHub signs the squash commit.
- `Co-authored-by:` is the de-duplicated union, so GitHub's co-author display
  survives the squash.
- `Reviewed-by-lane: <agent>/<lane>` is copied only from review bodies whose
  `commit_id` is the merged head. It is never typed into the squash by hand.
  Reviewers adopt the convention of putting that line in their review body.
- `PR-Head: <sha>` pins the signed head that GitHub keeps at
  `refs/pull/<n>/head`. Later, `git-guard identity verify <base>..<PR-Head>`
  re-checks the original per-agent signatures behind any squash on `main`.
- With `--match-head-commit`, the trailers describe exactly the commits that
  merged. If the head moves, the merge is refused, as it is today.

This is a proposal for a different repository (vigil-utils). It is not
implemented here.

## Rollout (owner and codex actions)

1. The owner approves `admin:ssh_signing_key` for the gh token (a pending
   device-flow refresh), or registers keys in the web UI.
2. On each host, for each agent, run `git-guard identity keygen <agent>`, and
   have the owner run the printed `gh api` command. No agent registers keys.
3. Add each public key to `~/.config/git/allowed_signers` (or, if the owner
   approves publishing, to `identity/allowed_signers` by PR) with
   `allowed-signers add`.
4. Apply the launcher snippets above: Claude Code SessionStart, and Codex
   `shell_environment_policy.set`. This needs owner and codex approval.
5. Watch `warn` output and `git-guard identity verify` for a week. Then make a
   non-required CI `verify` step required, and later consider
   `GIT_GUARD_IDENTITY=enforce`.
