#!/usr/bin/env bash
# Bakes toolchains into the job image where each setup action looks before it downloads,
# and checks them. The Dockerfile runs it as root, once for each kind of tool:
#
#   toolchains.sh install 'go 1.27 1.27.4 <sha256> <url>;go 1.27 1.27.5 <sha256> <url>'
#
# Each entry is a line of toolchains.txt: tool, line, version, SHA-256 and URL. For each,
# it fetches the URL, checks the SHA-256, puts the tool in place, checks the tool runs
# and reports that version, and only then writes its .complete marker and adds the entry
# to /opt/ci-runner/toolchains.txt. A Go tool's entry gives its module's h1: checksum and
# its package in their place: it is built from source by the newest Go baked, which
# checks every module it fetches against Go's checksum database, and its build's record
# is then checked to name that package, version and checksum.
#
#   go, node, uv  RUNNER_TOOL_CACHE/<tool>/<version>/<arch>, with <arch>.complete beside
#                 it, as @actions/tool-cache's find() takes it (x64 for go and node,
#                 x86_64 for uv)
#   python        uv's own folder of Pythons in the job's home, where setup-uv points
#                 UV_PYTHON_INSTALL_DIR on a self-hosted runner, installed by the newest
#                 uv baked from the checked archive
#   dotnet        /usr/share/dotnet, the folder setup-dotnet installs into and reuses an
#                 SDK from
#   module:<name> PowerShell's modules for all users, from the checked package
#   go:<name>     CI_GO_TOOLS/<package>@v<version>/<name>, which ci/go-tool.sh and
#                 OSV-Scanner's script run in place of building the tool
#
# The job's user owns what it may add to beside them (the tool cache and .NET's folder),
# as on a hosted runner. Run as the job's user, with no network,
#
#   toolchains.sh check [runner-version]
#
# checks each tool that file records again, its marker too, and that the Actions runner
# reports runner-version.
set -euo pipefail

record=/opt/ci-runner/toolchains.txt
cache=${RUNNER_TOOL_CACHE:?RUNNER_TOOL_CACHE is not set}
gotools=${CI_GO_TOOLS:?CI_GO_TOOLS is not set}
dotnet_root=/usr/share/dotnet
home=/home/runner
user=runner
pbs=https://github.com/astral-sh/python-build-standalone/releases/download

fail() {
  echo "toolchains.sh: $*" >&2
  exit 1
}

# The tool cache folder setup-go, setup-node and setup-uv look in for a version.
folder() {
  case $1 in
    go | node) echo "$cache/$1/$2/x64" ;;
    uv) echo "$cache/uv/$2/x86_64" ;;
    *) fail "$1 has no tool cache folder" ;;
  esac
}

# The newest uv in the tool cache, which installs and finds the Pythons.
newest_uv() {
  local found
  found=$(find "$cache/uv" -mindepth 2 -maxdepth 2 -name x86_64 -type d 2>/dev/null | sort -V | tail -n 1)
  [ -n "$found" ] || fail 'a Python needs a uv baked before it, which installs it'
  echo "$found/uv"
}

# The newest Go in the tool cache, which builds the Go tools and reads their builds.
newest_go() {
  local found
  found=$(find "$cache/go" -mindepth 2 -maxdepth 2 -name x64 -type d 2>/dev/null | sort -V | tail -n 1)
  [ -n "$found" ] || fail 'a Go tool needs a Go baked before it, which builds it'
  echo "$found/bin/go"
}

# The name go install gives a package's build: its last element, or the one before it
# when that is a major version (example.com/tool/v8 builds tool).
gobin() {
  local name=${1##*/} rest
  if [[ $name =~ ^v([2-9][0-9]*|1[0-9]+)$ && $1 == */*/* ]]; then
    rest=${1%/*}
    name=${rest##*/}
  fi
  echo "$name"
}

# Where a Go tool's build goes: its package and version, then the binary.
gotool() {
  echo "$gotools/$1@v$2/$(gobin "$1")"
}

# Fetches a URL to a file and checks its SHA-256.
fetch() {
  local url=$1 sum=$2 file=$3
  curl -fsSL --retry 3 -o "$file" "$url" || fail "couldn't fetch $url"
  echo "$sum  $file" | sha256sum -c --quiet - >/dev/null 2>&1 ||
    fail "$url has the SHA-256 $(sha256sum "$file" | cut -d' ' -f1), not the $sum recorded for it"
}

# Checks that a tool runs and reports its version; a Go tool, that its build's record
# names its package, version and checksum.
verify() {
  local tool=$1 version=$2 sum=${3:-} url=${4:-} said want path uv
  case $tool in
    go)
      path=$(folder go "$version")/bin/go
      said=$(cd / && GOTOOLCHAIN=local "$path" version 2>&1) || fail "go $version doesn't run: $said"
      want="go version go$version linux/amd64"
      ;;
    node)
      path=$(folder node "$version")/bin/node
      said=$("$path" --version 2>&1) || fail "node $version doesn't run: $said"
      want="v$version"
      ;;
    uv)
      path=$(folder uv "$version")/uv
      said=$("$path" --version 2>&1) || fail "uv $version doesn't run: $said"
      said=${said%% (*}
      want="uv $version"
      ;;
    python)
      uv=$(newest_uv)
      path=$(HOME=$home UV_PYTHON_DOWNLOADS=never UV_NO_CACHE=1 "$uv" python find --managed-python "$version" 2>&1) ||
        fail "uv finds no Python $version: $path"
      said=$("$path" --version 2>&1) || fail "Python $version doesn't run: $said"
      want="Python $version"
      ;;
    dotnet)
      said=$(DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 "$dotnet_root/dotnet" --list-sdks 2>&1) ||
        fail ".NET doesn't run: $said"
      said=$(grep -Fx "$version [$dotnet_root/sdk]" <<<"$said" || echo "SDKs $(tr '\n' ' ' <<<"$said")")
      want="$version [$dotnet_root/sdk]"
      ;;
    module:*)
      said=$(NAME=${tool#module:} VERSION=$version pwsh -NoProfile -NonInteractive -Command \
        '(Import-Module $env:NAME -RequiredVersion $env:VERSION -PassThru).Version.ToString()' 2>&1) ||
        fail "$tool $version doesn't import: $said"
      want=$version
      ;;
    go:*)
      path=$(gotool "$url" "$version")
      [ -x "$path" ] || fail "$tool $version isn't at $path"
      said=$(cd / && GOTOOLCHAIN=local "$(newest_go)" version -m "$path" 2>&1) || fail "$tool $version's build can't be read: $said"
      said=$(awk '$1 == "path" { p = $2 } $1 == "mod" { m = $3 " " $4 } END { print p " " m }' <<<"$said")
      want="$url v$version $sum"
      ;;
    *) fail "unknown tool '$tool'" ;;
  esac
  [ "$said" = "$want" ] || fail "$tool $version reports '$said', not '$want'"
}

# Puts one tool in place, checks it, then marks it complete and records it.
install_one() {
  local tool=$1 line=$2 version=$3 sum=$4 url=$5 work dest name file uv
  work=$(mktemp -d)
  chmod 0755 "$work"
  case $tool in
    go | node | uv)
      dest=$(folder "$tool" "$version")
      fetch "$url" "$sum" "$work/archive"
      chmod 0644 "$work/archive"
      rm -rf "$dest" "$dest.complete"
      runuser -u "$user" -- mkdir -p "$dest"
      # Each archive holds one folder, whose contents are the tool's.
      runuser -u "$user" -- tar -xf "$work/archive" -C "$dest" --strip-components=1
      verify "$tool" "$version"
      runuser -u "$user" -- touch "$dest.complete"
      ;;
    python)
      [[ $url == "$pbs"/* ]] || fail "a Python comes from $pbs, not $url"
      # uv fetches from the mirror the archive's path below the releases, '+' unescaped.
      file=${url#"$pbs"/}
      file="$work/mirror/${file//%2B/+}"
      mkdir -p "$(dirname "$file")"
      fetch "$url" "$sum" "$file"
      chmod -R a+rX "$work"
      uv=$(newest_uv)
      # No executables in ~/.local/bin, which a fresh runner doesn't have either.
      runuser -u "$user" -- env HOME="$home" UV_NO_CACHE=1 UV_PYTHON_INSTALL_MIRROR="file://$work/mirror" \
        "$uv" python install --no-bin --quiet "$version"
      verify python "$version"
      ;;
    dotnet)
      fetch "$url" "$sum" "$work/archive"
      chmod 0644 "$work/archive"
      runuser -u "$user" -- tar -xzf "$work/archive" -C "$dotnet_root"
      verify dotnet "$version"
      ;;
    module:*)
      name=${tool#module:}
      mkdir "$work/repo"
      fetch "$url" "$sum" "$work/repo/$name.$version.nupkg"
      # Installed from a repository of the one checked package, never the gallery.
      REPO="$work/repo" NAME=$name VERSION=$version pwsh -NoProfile -NonInteractive -Command '
        $ErrorActionPreference = "Stop"
        Register-PSResourceRepository -Name baked -Uri $env:REPO -Trusted
        try {
          Install-PSResource -Name $env:NAME -Version $env:VERSION -Repository baked -Scope AllUsers -TrustRepository -Quiet
        } finally {
          Unregister-PSResourceRepository -Name baked
        }'
      verify "$tool" "$version"
      ;;
    go:*)
      path=$(gotool "$url" "$version")
      rm -rf "$(dirname "$path")"
      # A clean environment, so nothing set for the image turns off Go's checksum database
      # or sends the build elsewhere; its caches are thrown away with the work folder.
      env -i PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin HOME="$work" \
        GOMODCACHE="$work/mod" GOCACHE="$work/build" GOBIN="$(dirname "$path")" GOTOOLCHAIN=local \
        "$(newest_go)" install "$url@v$version" || fail "go install couldn't build $url@v$version"
      verify "$tool" "$version" "$sum" "$url"
      ;;
    *) fail "unknown tool '$tool'" ;;
  esac
  rm -rf "$work"
  printf '%s %s %s %s %s\n' "$tool" "$line" "$version" "$sum" "$url" >>"$record"
  echo "Baked $tool $version."
}

install() {
  local entries entry tool line version sum url extra
  IFS=';' read -ra entries <<<"${1:-}"
  mkdir -p "$(dirname "$record")"
  touch "$record"
  for entry in "${entries[@]}"; do
    [ -n "${entry// /}" ] || continue
    read -r tool line version sum url extra <<<"$entry"
    [ -z "${extra:-}" ] && [ -n "${url:-}" ] || fail "'$entry' isn't tool, line, version, SHA-256 and URL"
    [[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "$tool's version '$version' isn't a version"
    case $tool in
      go:*)
        [[ $sum =~ ^h1:[A-Za-z0-9+/]{43}=$ ]] || fail "$tool $version's checksum '$sum' isn't a module's h1: checksum"
        [[ $url =~ ^[a-z0-9.-]+\.[a-z]+(/[A-Za-z0-9._~+-]+)+$ ]] || fail "$tool $version's package '$url' isn't a Go package"
        [ "$tool" = "go:$(gobin "$url")" ] || fail "$tool is built from $url, whose build go install names $(gobin "$url")"
        ;;
      *)
        [[ $sum =~ ^[0-9a-f]{64}$ ]] || fail "$tool $version's SHA-256 '$sum' isn't one"
        [[ $url == https://* ]] || fail "$tool $version's URL '$url' isn't https"
        ;;
    esac
    install_one "$tool" "$line" "$version" "$sum" "$url"
  done
}

check() {
  local runner=${1:-} tool line version sum url said
  [ -s "$record" ] || fail "$record records no toolchains"
  while read -r tool line version sum url; do
    case $tool in
      go | node | uv) [ -f "$(folder "$tool" "$version").complete" ] || fail "$tool $version has no .complete marker" ;;
    esac
    verify "$tool" "$version" "$sum" "$url"
    echo "ok $tool $version"
  done <"$record"
  if [ -n "$runner" ]; then
    said=$("$home/actions-runner/config.sh" --version)
    [ "$said" = "$runner" ] || fail "the runner reports '$said', not '$runner'"
    echo "ok runner $runner"
  fi
}

case ${1:-} in
  install) install "${2:-}" ;;
  check) check "${2:-}" ;;
  *) fail "usage: toolchains.sh install '<entries>' | check [runner-version]" ;;
esac
