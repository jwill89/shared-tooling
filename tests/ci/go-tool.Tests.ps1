#Requires -Version 7.4
# ci/go-tool.sh, run by the bash a check runs in (Find-Bash) with stand-ins in a scratch
# folder whose path holds a space: a runner image's build of the tool under a scratch
# CI_GO_TOOLS, which prints each argument it was given and exits with BAKED_EXIT, and a go
# first on a PATH of its own, which answers `go version <file>` with STANDIN_BUILT,
# `go env GOVERSION` with STANDIN_JOB, and prints each argument of `go run`. Without bash
# the suite is skipped; CI's tests job has it.

BeforeDiscovery {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $missing = -not (Find-Bash)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $script = (Join-Path $PSScriptRoot '../../ci/go-tool.sh') -replace '\\', '/'
    $scratch = Get-ScratchFolder -Name 'go tool test'
    $saved = Save-Environment -Name 'PATH', 'CI_GO_TOOLS', 'BAKED_EXIT', 'STANDIN_BUILT', 'STANDIN_JOB'
    $bash = Find-Bash
    # Git's own tools beside its bash on Windows; the system's elsewhere. No Go in either.
    $tools = if ($IsWindows) { Split-Path -Parent $bash } else { '/usr/bin:/bin' }
    $separator = [IO.Path]::PathSeparator

    $tool = 'example.com/lint/cmd/linter'
    $goTools = (Join-Path $scratch 'go tools') -replace '\\', '/'
    $baked = "$goTools/$tool@v1.2.3/linter"
    $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $baked)
    Set-Content -LiteralPath $baked -NoNewline -Value (@'
#!/usr/bin/env bash
echo 'the baked build, with:'
for arg in "$@"; do echo "[$arg]"; done
exit "${BAKED_EXIT:-0}"
'@ -replace "`r`n", "`n")

    $goFolder = Join-Path $scratch 'go stand-in'
    $null = New-Item -ItemType Directory -Force -Path $goFolder
    Set-Content -LiteralPath (Join-Path $goFolder 'go') -NoNewline -Value (@'
#!/usr/bin/env bash
case $1 in
  version) echo "$2: $STANDIN_BUILT" ;;
  env) echo "$STANDIN_JOB" ;;
  run)
    shift
    echo 'go run, with:'
    for arg in "$@"; do echo "[$arg]"; done
    ;;
esac
'@ -replace "`r`n", "`n")
    if (-not $IsWindows) {
        Invoke-Checked { chmod +x $baked (Join-Path $goFolder 'go') }
    }

    # Runs the script with the arguments given, with or without the go stand-in; returns
    # its exit code and the lines it wrote to either stream.
    function Invoke-GoTool {
        param([string[]] $ArgumentList, [switch] $NoGo)
        $env:PATH = if ($NoGo) { $tools } else { "$goFolder$separator$tools" }
        $lines = @(& $bash $script @ArgumentList 2>&1 | ForEach-Object { "$_" })
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines }
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'go-tool.sh' -Skip:$missing {
    BeforeEach {
        $env:CI_GO_TOOLS = $goTools
        $env:BAKED_EXIT = '0'
        $env:STANDIN_BUILT = 'go1.27.5'
        $env:STANDIN_JOB = 'go1.27.3'
    }

    It 'runs the image''s build of the version asked for, with each argument as given, and exits as it does' {
        $env:BAKED_EXIT = '3'
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.3", 'run', '-v', '--timeout', '5m', 'a b'
        $run.Lines | Should -Be @('the baked build, with:', '[run]', '[-v]', '[--timeout]', '[5m]', '[a b]')
        $run.Code | Should -Be 3
    }

    It 'runs it with no Go on PATH' {
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.3", './...' -NoGo
        $run.Lines | Should -Be @('the baked build, with:', '[./...]')
        $run.Code | Should -Be 0
    }

    It 'runs it while the job''s Go is of the same line as the one that built it' {
        $env:STANDIN_JOB = 'go1.27'
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.3"
        $run.Lines | Should -Be @('the baked build, with:')
    }

    It 'builds it with go run when the job''s Go is newer than the one that built it, saying so' {
        $env:STANDIN_JOB = 'go1.28.0'
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.3", 'run'
        $run.Lines | Should -Be @(
            "go-tool.sh: the runner image's $tool@v1.2.3 was built by an older Go than the job's, so go run builds it."
            'go run, with:', "[$tool@v1.2.3]", '[run]'
        )
    }

    It 'finds the build of a package that ends in a major version under the element before it, as go install names it' {
        $scanner = 'example.com/owner/scanner/v8'
        $path = "$goTools/$scanner@v8.1.0/scanner"
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $path)
        Copy-Item -LiteralPath $baked -Destination $path
        $run = Invoke-GoTool -ArgumentList "$scanner@v8.1.0", 'git'
        $run.Lines | Should -Be @('the baked build, with:', '[git]')
    }

    It 'builds it with go run when the image holds another version' {
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.4", '-x'
        $run.Lines | Should -Be @('go run, with:', "[$tool@v1.2.4]", '[-x]')
    }

    It 'builds it with go run where no image holds Go tools' {
        $env:CI_GO_TOOLS = $null
        $run = Invoke-GoTool -ArgumentList "$tool@v1.2.3"
        $run.Lines | Should -Be @('go run, with:', "[$tool@v1.2.3]")
    }

    It 'refuses a first argument that isn''t a package at a version' -ForEach @(
        @{ Given = $tool }
        @{ Given = "$tool@latest" }
        @{ Given = '' }
    ) {
        $run = Invoke-GoTool -ArgumentList $Given
        $run.Code | Should -Be 2
        $run.Lines | Should -Be "go-tool.sh: '$Given' isn't a package at a version, such as example.com/cmd/tool@v1.2.3"
    }
}
