#!/usr/bin/env bash
# Runs a Go tool at a pinned version, with the arguments after it, and exits as it does:
#
#   bash "$CI_TOOLS/go-tool.sh" github.com/rhysd/actionlint/cmd/actionlint@v1.7.12 -color
#
# The self-hosted runners' job image holds a build of each Go tool the shared workflows
# pin, under CI_GO_TOOLS, made from source that Go checked against its checksum database,
# where no job can change it. This runs that build when the image has the package at that
# version and the build's Go is no older than the job's, since a linter built by an older
# Go can't read code written for a newer one. Otherwise, as on GitHub's runners, go run
# builds the tool into the job's own Go caches.
set -euo pipefail

tool=${1:-}
[[ $tool =~ ^[^@[:space:]]+@v[0-9][^@[:space:]]*$ ]] || {
  echo "go-tool.sh: '$tool' isn't a package at a version, such as example.com/cmd/tool@v1.2.3" >&2
  exit 2
}
shift
package=${tool%@*}

# The Go line a `go version <binary>` or `go env GOVERSION` answer names, as one number
# (1.27 is 1027), or nothing.
go_line() {
  [[ $1 =~ (^|[[:space:]])go([0-9]+)\.([0-9]+) ]] || return 0
  echo $((BASH_REMATCH[2] * 1000 + BASH_REMATCH[3]))
}

# The build's name, as go install gives it: the package's last element, or the one before
# it when that is a major version (example.com/tool/v8 builds tool).
name=${package##*/}
if [[ $name =~ ^v([2-9][0-9]*|1[0-9]+)$ && $package == */*/* ]]; then
  name=${package%/*}
  name=${name##*/}
fi

baked=${CI_GO_TOOLS:+$CI_GO_TOOLS/$tool/$name}
if [ -n "$baked" ] && [ -x "$baked" ]; then
  built='' job=''
  if command -v go >/dev/null; then
    built=$(go_line "$(go version "$baked" 2>/dev/null || true)")
    job=$(go_line "$(go env GOVERSION 2>/dev/null || true)")
  fi
  if [ -z "$built" ] || [ -z "$job" ] || [ "$job" -le "$built" ]; then
    exec "$baked" "$@"
  fi
  echo "go-tool.sh: the runner image's $tool was built by an older Go than the job's, so go run builds it." >&2
fi
exec go run "$tool" "$@"
