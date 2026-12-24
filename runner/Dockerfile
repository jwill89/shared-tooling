# syntax=docker/dockerfile:1
# The image a self-hosted CI job runs in: Ubuntu 26.04, laid out as GitHub's images are,
# with what the shared workflows and the projects' scripts expect to find rather than set
# up (PowerShell, Google Chrome, the GitHub CLI, Docker's command line, yq, PHP from the
# repository setup-php uses, zstd for actions/cache's format, sudo for apt), the toolchains their
# setup steps would otherwise download and the Go tools they would otherwise build
# (toolchains.txt), and the Actions runner. Each
# container takes one job and is removed, so every job starts from this image as it was
# built.
#
# CiRunner.psm1 builds it, passing the runner's newest release and its checksum and each
# kind of toolchain's entries, checks it with toolchains.sh before giving it a tag a job
# can start on, and the scaler (scaler/) starts a container of it for each job.

FROM ubuntu:26.04

ARG POWERSHELL_VERSION=7.6.11
ARG POWERSHELL_SHA256=dba28fb5352c8f4a305ef5bdcbfac321419adb11183197e8a33b5aaf0b75c6e2
ARG YQ_VERSION=4.55.1
ARG YQ_SHA256=6e92be74575f4a03255b0aff9f7fcba37071a26c955387d4f62ca21ed4e190e9
# The first is the one plain `php` runs.
ARG PHP_VERSIONS="8.5 8.6"

# The tool cache where the hosted image keeps it, so the setup actions share one layout;
# `runner` tells setup-php it is on a self-hosted machine.
ENV DEBIAN_FRONTEND=noninteractive \
    LANG=C.UTF-8 \
    ImageOS=ubuntu26 \
    AGENT_TOOLSDIRECTORY=/opt/hostedtoolcache \
    RUNNER_TOOL_CACHE=/opt/hostedtoolcache \
    runner=self-hosted

# The download and build caches, on the repo's own volume, which the scaler mounts at
# /ci-cache, so a job starts warm and the shared workflows send nothing to GitHub's cache
# from these runners. Each tool here locks or writes its cache atomically, so a repo's jobs
# running side by side can share it. npm's lockfile installs read and fill the store at
# CI_NPM_STORE instead, the one volume every repo's jobs share, since npm checks each
# package it takes from there against the lockfile's hash. The Go tools the image builds
# are at CI_GO_TOOLS.
ENV CI_NPM_STORE=/ci-npm \
    CI_GO_TOOLS=/opt/ci-tools \
    GOMODCACHE=/ci-cache/go/mod \
    GOCACHE=/ci-cache/go/build \
    GOLANGCI_LINT_CACHE=/ci-cache/golangci-lint \
    npm_config_cache=/ci-cache/npm \
    COMPOSER_CACHE_DIR=/ci-cache/composer \
    NUGET_PACKAGES=/ci-cache/nuget \
    UV_CACHE_DIR=/ci-cache/uv

# Build tools for cgo and the race detector, git, archives, and zstd, without which
# actions/cache writes another format and misses every cache a hosted run saved.
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      build-essential ca-certificates curl file git gnupg jq lsb-release pkg-config \
      python3 python3-venv software-properties-common sudo tzdata unzip wget xz-utils zip zstd \
 && rm -rf /var/lib/apt/lists/*

RUN curl -fsSL -o /tmp/pwsh.deb \
      "https://github.com/PowerShell/PowerShell/releases/download/v${POWERSHELL_VERSION}/powershell_${POWERSHELL_VERSION}-1.deb_amd64.deb" \
 && echo "${POWERSHELL_SHA256}  /tmp/pwsh.deb" | sha256sum -c - \
 && apt-get update \
 && apt-get install -y --no-install-recommends /tmp/pwsh.deb \
 && rm -rf /tmp/pwsh.deb /var/lib/apt/lists/*

# yq (mikefarah's, as on the hosted image), which a release script reads YAML with.
RUN curl -fsSL -o /usr/local/bin/yq \
      "https://github.com/mikefarah/yq/releases/download/v${YQ_VERSION}/yq_linux_amd64" \
 && echo "${YQ_SHA256}  /usr/local/bin/yq" | sha256sum -c - \
 && chmod 0755 /usr/local/bin/yq

# Chrome for the end-to-end suites, which run in the machine's own Chrome. Its package
# adds an apt source of its own, removed so a job's apt-get update reads only Ubuntu's.
RUN install -d -m 0755 /etc/apt/keyrings \
 && curl -fsSL https://dl.google.com/linux/linux_signing_key.pub | gpg --dearmor -o /etc/apt/keyrings/google-chrome.gpg \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/google-chrome.gpg] https://dl.google.com/linux/chrome/deb/ stable main" \
      > /etc/apt/sources.list.d/google-chrome.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends google-chrome-stable \
 && rm -rf /etc/apt/sources.list.d/google-chrome.list* /var/lib/apt/lists/*

# The GitHub CLI, as on the hosted image, for the release jobs' `gh release`; its current
# release when the image is built.
RUN curl -fsSL https://cli.github.com/packages/githubcli-archive-keyring.gpg -o /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && chmod a+r /etc/apt/keyrings/githubcli-archive-keyring.gpg \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
      > /etc/apt/sources.list.d/github-cli.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends gh \
 && rm -rf /etc/apt/sources.list.d/github-cli.list /var/lib/apt/lists/*

# Docker's command line and buildx, as on the hosted image, for a job whose repo the
# runners' config lets use the distro's Docker (DockerRepos); other jobs have no daemon to
# reach.
RUN curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
 && chmod a+r /etc/apt/keyrings/docker.asc \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu resolute stable" \
      > /etc/apt/sources.list.d/docker.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends docker-ce-cli docker-buildx-plugin \
 && rm -rf /etc/apt/sources.list.d/docker.list /var/lib/apt/lists/*

# Each PHP a project may run and the extensions callers ask for, so setup-php switches to the
# one a job names instead of installing it on every job; it takes a PHP as installed only with
# its php-config, which is in the dev package. From Sury's own repository, since the ondrej/php
# PPA has no packages for 26.04 and Ubuntu's PHP stays at the version the release came with.
RUN curl -fsSL https://packages.sury.org/php/apt.gpg -o /etc/apt/keyrings/sury-php.gpg \
 && chmod a+r /etc/apt/keyrings/sury-php.gpg \
 && echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/sury-php.gpg] https://packages.sury.org/php/ resolute main" \
      > /etc/apt/sources.list.d/sury-php.list \
 && apt-get update \
 && for v in $PHP_VERSIONS; do \
      apt-get install -y --no-install-recommends "php$v-cli" "php$v-curl" "php$v-dev" "php$v-gd" "php$v-gmp" \
        "php$v-mbstring" "php$v-sqlite3" "php$v-xml" "php$v-zip" || exit 1; \
    done \
 && for tool in php php-config phpize phar phar.phar; do \
      update-alternatives --set "$tool" "/usr/bin/$tool${PHP_VERSIONS%% *}" || exit 1; \
    done \
 && rm -rf /var/lib/apt/lists/*

# The job's user, as on the hosted image: uid 1001 and sudo without a password, which
# setup-php and the workflows' apt steps need.
RUN groupadd --gid 1001 runner \
 && useradd --uid 1001 --gid runner --shell /bin/bash --create-home runner \
 && echo 'runner ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/runner \
 && chmod 0440 /etc/sudoers.d/runner \
 && install -d -o runner -g runner /opt/hostedtoolcache /usr/share/dotnet /ci-cache /ci-npm

# PowerShell's startup file, written once here, then read-only. Every pwsh writes it again,
# and two that overlap can leave it corrupt, after which each later start in the job crashes
# (https://github.com/PowerShell/PowerShell/issues/26528). One that can't write it still
# reads it. The chmod fails the build if PowerShell stops writing the file under this name.
RUN runuser -u runner -- env HOME=/home/runner pwsh -NoProfile -NonInteractive -Command 'exit 0' \
 && chmod 0444 /home/runner/.cache/powershell/StartupProfileData-NonInteractive

# The toolchains the workflows set up, each where its setup action looks before it
# downloads (toolchains.sh says where), so a job finds them in place. Each build argument
# holds a kind's entries, from toolchains.txt and the runner loop's weekly refresh; for
# each, toolchains.sh checks the archive's SHA-256, then that the tool runs and reports
# its version, before marking it complete. A step for each kind, those that move least
# first, so a refresh that moves one rebuilds only the steps from it on. setup-dotnet
# takes a baked SDK that satisfies the request rather than asking online for a newer one,
# as the other setup actions take what the tool cache holds.
ENV DOTNET_CHECK_LATEST=false
COPY --chmod=0755 toolchains.sh /opt/ci-runner/toolchains.sh
ARG TOOLCHAINS_MODULES=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_MODULES"
ARG TOOLCHAINS_UV=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_UV"
ARG TOOLCHAINS_PYTHON=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_PYTHON"
ARG TOOLCHAINS_DOTNET=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_DOTNET"
ARG TOOLCHAINS_GO=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_GO"
ARG TOOLCHAINS_GOTOOLS=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_GOTOOLS"
ARG TOOLCHAINS_NODE=
RUN /opt/ci-runner/toolchains.sh install "$TOOLCHAINS_NODE"

# The runner's release comes last: every RUN after an ARG is built again when its value
# changes, so a new runner release rebuilds this layer alone.
ARG RUNNER_VERSION
ARG RUNNER_SHA256
WORKDIR /home/runner/actions-runner
RUN test -n "$RUNNER_VERSION" && test -n "$RUNNER_SHA256" \
 && curl -fsSL -o /tmp/runner.tar.gz \
      "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz" \
 && echo "${RUNNER_SHA256}  /tmp/runner.tar.gz" | sha256sum -c - \
 && tar -xzf /tmp/runner.tar.gz \
 && rm /tmp/runner.tar.gz \
 && ./bin/installdependencies.sh \
 && rm -rf /var/lib/apt/lists/* \
 && chown -R runner:runner /home/runner

# The runner reads its single-use configuration from ACTIONS_RUNNER_INPUT_JITCONFIG,
# which the scaler sets, and clears it from its environment before any step runs; it
# takes one job and exits.
USER runner
ENTRYPOINT ["/home/runner/actions-runner/run.sh"]
