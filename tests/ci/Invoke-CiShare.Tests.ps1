#Requires -Version 7.4
# ci/Invoke-CiShare.ps1, run in a pwsh of its own for each case, since it holds its own
# process to some of the processors and exits with the command's code. USERPROFILE and HOME
# point at a scratch folder that holds a limits.json or none, and the command is a pwsh that
# prints the processors its affinity allows and the three variables it was given. Checks the
# share each case should give: CI_CPUS's, else the runners' JobCpus, else 2, and no more
# than the processors there are; that the command's exit code comes back; and that a command
# with one argument gets it whole and one with none gets none.

BeforeAll {
    $share = Join-Path $PSScriptRoot '../../ci/Invoke-CiShare.ps1'
    $pwsh = (Get-Process -Id $PID).Path
    $allowed = [long] [Diagnostics.Process]::GetCurrentProcess().ProcessorAffinity
    $available = @(0..63 | Where-Object { $allowed -band (1L -shl $_) }).Count
    # What the command prints: the processors it may use, then the three variables.
    $report = '$a = [long] [Diagnostics.Process]::GetCurrentProcess().ProcessorAffinity; ' +
    '"$(@(0..63 | Where-Object { $a -band (1L -shl $_) }).Count) $env:CI_CPUS $env:GOMAXPROCS $env:DOTNET_PROCESSOR_COUNT"'

    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('ci-share-test-{0}' -f [guid]::NewGuid())
    $limits = Join-Path $scratch '.ci-runner/limits.json'
    $saved = @{}
    foreach ($name in 'USERPROFILE', 'HOME', 'CI_CPUS') {
        $saved[$name] = [Environment]::GetEnvironmentVariable($name)
    }
    $null = New-Item -ItemType Directory -Path (Split-Path -Parent $limits)
    $env:USERPROFILE = $scratch
    $env:HOME = $scratch
}

AfterAll {
    foreach ($name in $saved.Keys) {
        [Environment]::SetEnvironmentVariable($name, $saved[$name])
    }
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-CiShare.ps1' {
    It '<Name>' -ForEach @(
        @{ Name = 'CI_CPUS gives the share'; CiCpus = '2'; JobCpus = 3; Want = 2 }
        @{ Name = 'without CI_CPUS, the runners'' JobCpus'; CiCpus = ''; JobCpus = 3; Want = 3 }
        @{ Name = 'without either, 2'; CiCpus = ''; JobCpus = 0; Want = 2 }
        @{ Name = 'a CI_CPUS that isn''t a number is passed over'; CiCpus = 'two'; JobCpus = 0; Want = 2 }
        @{ Name = 'no more than the processors there are'; CiCpus = '999'; JobCpus = 0; Want = 999 }
    ) {
        Remove-Item -LiteralPath $limits -ErrorAction SilentlyContinue
        if ($JobCpus) {
            @{ JobCpus = $JobCpus } | ConvertTo-Json | Set-Content -LiteralPath $limits
        }
        $env:CI_CPUS = $CiCpus
        $cpus = [Math]::Min($Want, $available)
        $out = & $pwsh -NoProfile -File $share $pwsh -NoProfile -Command $report 2>&1 | Select-Object -Last 1
        $LASTEXITCODE | Should -Be 0 -Because "it printed '$out'"
        "$out" | Should -Be "$cpus $cpus $cpus $cpus"
    }

    It 'the command''s exit code comes back' {
        $env:CI_CPUS = '1'
        $null = & $pwsh -NoProfile -File $share $pwsh -NoProfile -Command 'exit 7'
        $LASTEXITCODE | Should -Be 7
    }

    # One argument, as the default `task test` has, reaches the command whole, not a
    # character at a time.
    It 'a command with one argument gets it whole' {
        $env:CI_CPUS = '1'
        $version = & $pwsh -Version
        $out = & $pwsh -NoProfile -File $share $pwsh -Version 2>&1 | Select-Object -Last 1
        $LASTEXITCODE | Should -Be 0 -Because "it printed '$out'"
        "$out" | Should -Be "$version"
    }

    It 'a command with no arguments gets none' {
        $env:CI_CPUS = '1'
        $hostName = & hostname
        $out = & $pwsh -NoProfile -File $share hostname 2>&1 | Select-Object -Last 1
        $LASTEXITCODE | Should -Be 0 -Because "it printed '$out'"
        "$out" | Should -Be "$hostName"
    }
}
