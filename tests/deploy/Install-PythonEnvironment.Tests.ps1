#Requires -Version 7.4
# Install-PythonEnvironment's shell, replayed as root on a Linux host with a stand-in for uv at
# <app>/bin/uv, which logs each call, makes an environment on the host's own python3, and
# fails a pip install whose requirements say so: an environment built, reused, replaced and
# removed, the refusals before anything is built, a failed or cut-off build, the lock files uv
# leaves open closed, and the bytecode compiled as -Owner. One case runs it as
# Switch-RemoteDirectory's -BeforeSwap.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'python'
    $app = "$root/app"
    $live = "$app/current"
    $new = "$live.new"

    $uv = @'
#!/bin/sh
# A stand-in for uv: python install and venv as uv would leave them, on the host's python3,
# each leaving a lock file writable by every account as uv does; pip install fails when the
# requirements hold fail-me.
app=$(dirname "$(dirname "$0")")
echo "$1 $2" >> "$app/uv.log"
last() { for a in "$@"; do :; done; printf '%s' "$a"; }
lock() { mkdir -p "$(dirname "$1")"; touch "$1"; chmod 666 "$1"; }
case "$1" in
  python) lock "$UV_PYTHON_INSTALL_DIR/.lock" ;;
  venv) env=$(last "$@"); mkdir -p "$env/bin"; ln -sf "$(command -v python3)" "$env/bin/python"; lock "$env/.lock" ;;
  pip)
    req=
    while [ $# -gt 0 ]; do if [ "$1" = -r ]; then req=$2; fi; shift; done
    lock "$UV_CACHE_DIR/wheels-v7/pypi/flask/3.1.3-py3-none-any.lock"
    if grep -q fail-me "$req"; then echo 'no wheel for fail-me' >&2; exit 1; fi ;;
esac
'@
    # The app folder with uv, and a new folder holding the Python version, the requirements and
    # a module; prints nothing.
    function Initialize-App {
        param([string]$Version = '3.12.4', [string]$Requirements = 'flask==3.1.3 --hash=sha256:aa', [string]$Code = 'print("hello")')
        $r = Invoke-LinuxHost @"
set -e
rm -rf '$app' "`$HOME/.shared-deploy"
rm -f '$root'/killed-*
mkdir -p '$app/bin' '$new'
cat > '$app/bin/uv' <<'UV'
$uv
UV
chmod 755 '$app/bin/uv'
printf '%s\n' '$Version' > '$new/.python-version'
printf '%s\n' '$Requirements' > '$new/requirements.txt'
printf '%s\n' '$Code' > '$new/main.py'
"@
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    # The step as Switch-RemoteDirectory's -BeforeSwap runs it, with $new and $live set.
    function Invoke-Environment {
        param([string]$Owner, [string]$KillBefore)
        $body = Install-PythonEnvironment -AppDir $app -Owner $Owner
        $script = "set -e`nnew='$new'`nlive='$live'`n$body"
        if ($KillBefore) { Invoke-LinuxHost $script -KillBefore $KillBefore } else { Invoke-LinuxHost $script }
    }
    function Get-VenvName { @((Invoke-LinuxHost "ls '$app/venvs' 2>/dev/null; true").Lines | Where-Object { $_ }) }
    function Get-UvLog { (Invoke-LinuxHost "tr '\n' , < '$app/uv.log' 2>/dev/null; true").Output.Trim() }
}

AfterAll {
    Close-LinuxHost
}

Describe 'Install-PythonEnvironment' -Tag RemoteShell {
    It 'builds the environment the version and requirements name, links it as .venv, and compiles the folder' {
        Initialize-App
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Building Python environment [0-9a-f]{16} \(Python 3\.12\.4\)'
        Get-UvLog | Should -Be 'python install,venv --quiet,pip install,'
        $venv = @(Get-VenvName)[0]
        $venv | Should -Match '^[0-9a-f]{16}$'
        $lines = (Invoke-LinuxHost "readlink '$new/.venv'; test -f '$app/venvs/$venv/.shared-deploy-complete' && echo marked; ls '$new/__pycache__'").Lines
        $lines[0] | Should -Be "$app/venvs/$venv"
        $lines[1] | Should -Be 'marked'
        $lines[2] | Should -BeLike 'main.cpython-*.pyc'
    }

    It 'leaves nothing uv made writable by group or others, <Case>' -ForEach @(
        @{ Case = 'built'; Runs = 1 }
        @{ Case = 'reused'; Runs = 2 }
    ) {
        Initialize-App
        foreach ($run in 1..$Runs) {
            $r = Invoke-Environment
            $r.ExitCode | Should -Be 0 -Because $r.Output
        }
        $lines = (Invoke-LinuxHost "find '$app/python' '$app/cache' '$app/venvs' -name '*.lock' -printf '%m\n' | sort -u; find '$app/python' '$app/cache' '$app/venvs' ! -type l -perm /022").Lines | Where-Object { $_ }
        $lines | Should -Be '644' -Because 'each lock file uv left open is closed, and nothing else is open'
    }

    It 'reuses the environment while the version and requirements stay the same' {
        Initialize-App
        $null = Invoke-Environment
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Reusing Python environment'
        Get-UvLog | Should -Be 'python install,venv --quiet,pip install,python install,'
        @(Get-VenvName).Count | Should -Be 1
    }

    It 'builds a new environment for new requirements, and removes one no folder links to' {
        Initialize-App
        $null = Invoke-Environment
        $first = @(Get-VenvName)[0]
        # The folder that used the first environment is now live; one before it, unlinked.
        $null = Invoke-LinuxHost "mv '$new' '$live' && mkdir -p '$new' '$app/venvs/0000000000000000' && cp '$live/.python-version' '$live/main.py' '$new/' && printf 'flask==3.1.4 --hash=sha256:bb\n' > '$new/requirements.txt'"
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Removed Python environment 0000000000000000, which no folder uses'
        $envs = Get-VenvName
        $envs | Should -Contain $first -Because 'the live folder still links to it'
        @($envs).Count | Should -Be 2
    }

    It 'refuses, building nothing, when <Case>' -ForEach @(
        @{ Case = 'the version is not exact'; Setup = "printf '3.12\n' > '{new}/.python-version'"; Says = 'not an exact Python' }
        @{ Case = 'the requirements are missing'; Setup = "rm '{new}/requirements.txt'"; Says = 'The new folder has no requirements.txt' }
        @{ Case = 'uv is missing'; Setup = "rm '{app}/bin/uv'"; Says = 'uv is not at' }
    ) {
        Initialize-App
        $null = Invoke-LinuxHost $Setup.Replace('{new}', $new).Replace('{app}', $app)
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match $Says
        Get-VenvName | Should -BeNullOrEmpty
    }

    It 'removes a failed build and leaves the live folder untouched' {
        Initialize-App -Requirements 'fail-me==1.0 --hash=sha256:cc'
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 4
        $r.Output | Should -Match 'Installing requirements.txt failed, so the live folder is untouched'
        Get-VenvName | Should -BeNullOrEmpty
    }

    It 'builds again from nothing after a build cut off before it was marked complete' {
        Initialize-App
        (Invoke-Environment -KillBefore '  touch "$py_mark"').ExitCode | Should -Be 137
        $r = Invoke-Environment -KillBefore '  touch "$py_mark"'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Building Python environment'
        Get-UvLog | Should -Be 'python install,venv --quiet,pip install,python install,venv --quiet,pip install,'
    }

    It 'fails, leaving the live folder untouched, when the folder''s Python does not compile' {
        Initialize-App -Code 'def broken(:'
        $r = Invoke-Environment
        $r.ExitCode | Should -Be 4
        $r.Output | Should -Match 'does not compile'
    }

    It 'gives the environment to -Owner and compiles as that user' {
        Initialize-App
        $null = Invoke-LinuxHost "chown -R www-data:www-data '$new'"
        $r = Invoke-Environment -Owner 'www-data'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $venv = @(Get-VenvName)[0]
        (Invoke-LinuxHost "stat -c '%U' '$app/venvs/$venv' '$new/__pycache__' && stat -c '%U' '$new'/__pycache__/*").Lines | Should -Be 'www-data', 'www-data', 'www-data'
    }

    It 'runs as Switch-RemoteDirectory''s -BeforeSwap, and the swapped folder keeps its .venv' {
        Initialize-App
        $sha = (Invoke-LinuxHost "mkdir -p '$root/up' && rm -rf '$root/up/current' && mv '$new' '$root/up/current' && cd '$root/up' && tar -czf `"`$HOME/py.tgz`" current && sha256sum `"`$HOME/py.tgz`" | cut -d' ' -f1").Lines[-1]
        $s = Switch-RemoteDirectory -Archive 'py.tgz' -Sha256 $sha -ExpectedFileCount 3 -Live $live -BeforeSwap (Install-PythonEnvironment -AppDir $app) -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        (Invoke-LinuxHost "readlink -f '$live/.venv'").Lines[0] | Should -Match "^$([regex]::Escape($app))/venvs/[0-9a-f]{16}$"
    }
}
