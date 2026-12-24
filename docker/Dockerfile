# git-guard containerized QA toolchain.
#
# A small Debian-slim image carrying the full git-guard QA toolchain so the gate
# can run identically in CI, locally, or on a "naked" machine that lacks the
# tools. Build once, then run `bin/git-guard verify` (or the gate) against a
# repo MOUNTED at /work.
#
# Build:
#   docker build -t git-guard:local -f docker/Dockerfile .
#
# Self-test (runs the bundled verify against the image's own copy):
#   docker run --rm git-guard:local verify
#
# Run the gate against a mounted target repo:
#   docker run --rm -v "$PWD:/work" -w /work git-guard:local \
#       sh /opt/git-guard/hooks/common/qa_gate.sh
#
# Overlay a private rules dir (also mounted):
#   docker run --rm -v "$PWD:/work" -v "$RULES:/rules:ro" \
#       -e GIT_GUARD_RULES_DIR=/rules -w /work git-guard:local verify
#
# Match actions/setup-node in .github/workflows/qa.yml. The disposable CI
# engine rebuilds from scratch, so use the Bookworm image with npm included.
FROM node:22-bookworm-slim

# Tool versions are pinned to "reasonable" floors; apt pins to the bookworm
# channel, the ast-grep CLI is pinned exactly. uv installs ruff into a venv-free
# global location so `ruff` is on PATH.
ARG ASTGREP_VERSION=0.39.5
ENV DEBIAN_FRONTEND=noninteractive \
    PATH=/root/.local/bin:/usr/local/bin:$PATH \
    PYTHONDONTWRITEBYTECODE=1

# Core OS toolchain: git, a POSIX sh (dash is /bin/sh on Debian) + bash,
# shellcheck, jq, openssh-client (ssh-keygen: SSH commit signing and the
# identity suite's throwaway keys), python3, ca-certs and curl (for uv).
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        git \
        bash \
        shellcheck \
        jq \
        openssh-client \
        python3 \
        python3-yaml \
 && rm -rf /var/lib/apt/lists/* \
 # The gate calls `python` (not `python3`) for JSON/YAML validation; Debian ships
 # only python3, so provide a `python` shim on PATH for the toolchain image.
 && ln -sf /usr/bin/python3 /usr/local/bin/python

# ruff via uv (fast, self-contained). uv installs to /root/.local/bin.
RUN curl -LsSf https://astral.sh/uv/install.sh | sh \
 && /root/.local/bin/uv tool install "ruff" \
 && ln -sf /root/.local/share/uv/tools/ruff/bin/ruff /usr/local/bin/ruff || true

# Match the native QA job's Node major. Check the installed CLI itself so a
# missing platform binary or a different version fails during the build.
RUN node_major="$(node -p 'process.versions.node.split(".")[0]')" \
 && test "$node_major" = 22 \
 && npm install -g "@ast-grep/cli@${ASTGREP_VERSION}" \
 && cli_version="$(ast-grep --version)" \
 && test "$cli_version" = "ast-grep ${ASTGREP_VERSION}" \
 && npm cache clean --force

# Ship git-guard itself inside the image at /opt/git-guard so the container is
# self-contained (can verify without a mounted repo). The build context is the
# repo root.
COPY . /opt/git-guard
ENV PATH=/opt/git-guard/bin:$PATH

# A scratch repo for git operations the gate may make; the gate is given a clean
# global git identity so its internal scratch commits never prompt.
RUN git config --global user.email "git-guard@localhost" \
 && git config --global user.name  "git-guard" \
 && git config --global commit.gpgsign false \
 && git config --global --add safe.directory '*'

# Host .git stays excluded by .dockerignore. Tests 16-19 need Git worktrees and
# archives, so give the bundled source its own fixture-only history: no host
# commits, remotes, signing keys or credentials. Fixed dates identify this as a
# reproducible source snapshot, never an upstream release/provenance assertion.
RUN git -C /opt/git-guard init -q --initial-branch=container-fixture \
 && git -C /opt/git-guard add --all \
 && GIT_AUTHOR_DATE=2000-01-01T00:00:00Z GIT_COMMITTER_DATE=2000-01-01T00:00:00Z \
    git -C /opt/git-guard commit -q -m "test: bundled container source snapshot"

WORKDIR /work

# Default: run the git-guard CLI. `docker run … git-guard:local verify` works
# because git-guard is on PATH; with no args it prints help.
ENTRYPOINT ["git-guard"]
CMD ["verify"]
