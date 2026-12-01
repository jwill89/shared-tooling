#Requires -Version 7.4
# runner/CiRunner.psm1's limits and its calls into WSL, imported into this process with its
# state folder in a scratch folder, and checked inside the module's scope:
#
#   Get-CiLimit    the limits the jobs share and each job's share of the CPUs, from a config
#                  and a distro's processors and memory: the defaults, and each setting
#                  given, too large or too small for the distro
#   Read-CiConfig  the settings it refuses: Cpus, MaxJobs and JobCpus must each be a whole
#                  number of 1 or more, IdleMinutes one of 0 or more, and Name at most 32
#                  long with WindowsRepos
#   Remove-CiGitHubRunner
#                  with gh mocked: it deregisters only this machine's runners, lists the
#                  ones GitHub keeps as running a job in one warning, and warns apart for
#                  any other refusal
#   Invoke-CiProcess
#                  on this PowerShell as the program: output, standard input and the exit
#                  code come through, and a program past its time limit is killed with its
#                  child, also one that never reads its input
#   Invoke-CiDistro, Wait-CiDistro, Wait-CiRunner, Get-CiRunnerStatus, Stop-CiStack
#                  with Invoke-CiProcess and Test-CiDistro mocked to play the distro: a call
#                  past its time limit fails, a running distro that doesn't answer is shut
#                  down once and started again, a wait ends by its -TimeoutSeconds when
#                  every call hangs, and neither the status nor a stop asks Docker in a
#                  distro that doesn't answer
#   Test-CiDistro, Test-CiJobRunning, Limit-CiCache, Stop-CiStack, Get-CiUnsafeRepo,
#   Step-CiWindowsUpdate
#                  with WSL, Docker, gh and the Windows scaler's stop mocked the same way:
#                  WSL's list is read and its hang fails; a job counts from a Windows job's
#                  folder or a Linux job's container, none in a distro that isn't running
#                  and one when WSL doesn't answer; a stopped job's container goes before
#                  the cache volume, and a volume Docker keeps is noted; a stop shuts the
#                  distro down when GitHub can't be reached; a public repo that doesn't hold
#                  outside contributors' runs for approval is named, a private one isn't
#                  asked about; and the Windows scaler restarts on a new runner only once no
#                  Windows job runs, and the older runner and build go after it
#   Get-CiSourceDigest
#                  a build's digest is its files' in name order, CRs taken out, then its
#                  build arguments
#
# Nothing here starts WSL, Docker or gh, and gh need not be installed: the module's calls to
# it reach a function in the module's scope, which the tests that make them mock.

BeforeAll {
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('ci-runner-test-{0}' -f [guid]::NewGuid())
    $null = New-Item -ItemType Directory -Path $scratch
    # The module reads its state folder from USERPROFILE as it is imported; Linux doesn't
    # set it.
    $userProfile = $env:USERPROFILE
    $env:USERPROFILE = $scratch
    $module = Import-Module (Join-Path $PSScriptRoot '../../runner/CiRunner.psm1') -PassThru -Force
    & $module { function script:gh { throw "gh $args has no mock here." } }
    $logDir = & $module { $script:LogDir }
    $windowsDir = & $module { $script:WindowsDir }
    $timeoutExit = & $module { $script:TimeoutExit }

    # The config the scenes below run with.
    $configPath = Join-Path $scratch 'runners.psd1'
    Set-Content -LiteralPath $configPath -Value "@{`n    Owner = 'owner'`n    Repos = @('app')`n}"

    # Runs a block in the module's scope, with -With's values as its variables and what it
    # logs left out; returns the error it threw, or '' when it threw none.
    function Get-Thrown {
        param([scriptblock] $Run, [hashtable] $With = @{})
        try {
            $null = InModuleScope CiRunner $Run -Parameters $With 6>$null
            ''
        } catch {
            "$_"
        }
    }
}

AfterAll {
    Remove-Module CiRunner -Force -ErrorAction SilentlyContinue
    $env:USERPROFILE = $userProfile
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-CiLimit' {
    It '<Name>' -ForEach @(
        @{
            Name = 'by default, half the processors, two CPUs a job at least, and memory for 1.5 GB a job'
            Config = @{}; Processors = 32; MemoryTotal = 15GB
            Want = @{ Cpus = 16; AllowedCpus = '16-31'; MaxJobs = 7; JobCpus = 2 }
        }
        @{
            Name = 'by default with memory to spare, as many jobs as give each two CPUs'
            Config = @{}; Processors = 8; MemoryTotal = 64GB
            Want = @{ Cpus = 4; AllowedCpus = '4-7'; MaxJobs = 2; JobCpus = 2 }
        }
        @{
            Name = 'by default on two processors, one job on the last'
            Config = @{}; Processors = 2; MemoryTotal = 8GB
            Want = @{ Cpus = 1; AllowedCpus = '1-1'; MaxJobs = 1; JobCpus = 1 }
        }
        @{
            Name = 'Cpus above the processors is held to them'
            Config = @{ Cpus = 40 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 32; AllowedCpus = '0-31'; MaxJobs = 16; JobCpus = 2 }
        }
        @{
            Name = 'Memory given sets MaxJobs'
            Config = @{ Memory = '6g' }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 16; MaxJobs = 4; JobCpus = 4 }
        }
        @{
            Name = 'more jobs than CPUs gives each one'
            Config = @{ Cpus = 16; MaxJobs = 20 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 16; MaxJobs = 20; JobCpus = 1 }
        }
        @{
            Name = 'JobCpus given is each job''s share'
            Config = @{ JobCpus = 3 }; Processors = 32; MemoryTotal = 15GB
            Want = @{ Cpus = 16; MaxJobs = 7; JobCpus = 3 }
        }
        @{
            Name = 'JobCpus above Cpus is held to them'
            Config = @{ Cpus = 4; JobCpus = 8 }; Processors = 32; MemoryTotal = 64GB
            Want = @{ Cpus = 4; AllowedCpus = '28-31'; MaxJobs = 2; JobCpus = 4 }
        }
    ) {
        $limits = InModuleScope CiRunner -Parameters $_ { Get-CiLimit -Config $Config -Processors $Processors -MemoryTotal $MemoryTotal }
        $keys = $Want.Keys | Sort-Object
        ($keys | ForEach-Object { "$_=$($limits.$_)" }) -join ' ' | Should -Be (($keys | ForEach-Object { "$_=$($Want[$_])" }) -join ' ')
    }
}

Describe 'Read-CiConfig' {
    BeforeAll {
        $path = Join-Path $scratch 'read-config.psd1'
    }

    It '<Name>' -ForEach @(
        @{ Name = 'a whole number of CPUs is taken'; Lines = 'Cpus = 8'; Refusal = '' }
        @{ Name = 'a share of the CPUs is taken'; Lines = 'JobCpus = 2'; Refusal = '' }
        @{ Name = 'a fraction of a CPU is refused'; Lines = 'Cpus = 2.5'; Refusal = "Cpus '2.5' isn't a whole number" }
        @{ Name = 'no CPUs is refused'; Lines = 'Cpus = 0'; Refusal = "Cpus '0' isn't a whole number" }
        @{ Name = 'a share of no CPUs is refused'; Lines = 'JobCpus = 0'; Refusal = "JobCpus '0' isn't a whole number" }
        @{ Name = 'a share in words is refused'; Lines = "JobCpus = 'two'"; Refusal = "JobCpus 'two' isn't a whole number" }
        @{ Name = 'no jobs is refused'; Lines = 'MaxJobs = 0'; Refusal = "MaxJobs '0' isn't a whole number" }
        @{ Name = 'an idle stop in minutes is taken'; Lines = 'IdleMinutes = 30'; Refusal = '' }
        @{ Name = 'no idle stop is taken'; Lines = 'IdleMinutes = 0'; Refusal = '' }
        @{ Name = 'a fraction of a minute idle is refused'; Lines = 'IdleMinutes = 1.5'; Refusal = "IdleMinutes '1.5' isn't a whole number of 0 or more" }
        @{ Name = 'an idle stop below 0 is refused'; Lines = 'IdleMinutes = -5'; Refusal = "IdleMinutes '-5' isn't a whole number of 0 or more" }
        @{ Name = 'an idle stop in words is refused'; Lines = "IdleMinutes = 'an hour'"; Refusal = "IdleMinutes 'an hour' isn't a whole number of 0 or more" }
        @{ Name = 'a name of 33 is taken without Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz0123456'"; Refusal = '' }
        @{ Name = 'a name of 33 is refused with Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz0123456'`n    WindowsRepos = @('app')"; Refusal = 'at most 32 long with WindowsRepos' }
        @{ Name = 'a name of 32 is taken with Windows repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz012345'`n    WindowsRepos = @('app')"; Refusal = '' }
    ) {
        Set-Content -LiteralPath $path -Value "@{`n    Owner = 'owner'`n    Repos = @('app')`n    $Lines`n}"
        $said = Get-Thrown { Read-CiConfig -Path $File } @{ File = $path }
        if ($Refusal) {
            $said | Should -BeLikeExactly "*$([WildcardPattern]::Escape($Refusal))*"
        } else {
            $said | Should -BeNullOrEmpty
        }
    }
}

Describe 'Remove-CiGitHubRunner' {
    BeforeAll {
        # GitHub's answers for one repo: runner 1 still running a job, 2 removed, 3 refused
        # for another reason, and 4 another machine's.
        $ghCalls = [System.Collections.Generic.List[string]]::new()
        Mock gh -ModuleName CiRunner {
            $line = $args -join ' '
            $ghCalls.Add($line)
            $code = 0
            $output = @()
            if ($line -match '^api repos/owner/app/actions/runners ') {
                $output = "1`twsl-busy`toffline`ttrue", "2`twsl-idle`toffline`tfalse", "3`twsl-down`toffline`tfalse", "4`tother-1`toffline`tfalse"
            } elseif ($line -match 'DELETE repos/owner/app/actions/runners/1$') {
                $code = 1
                $output = 'gh: Bad request - Runner wsl-busy is currently running a job and cannot be deleted. (HTTP 422)'
            } elseif ($line -match 'DELETE repos/owner/app/actions/runners/3$') {
                $code = 1
                $output = 'gh: Server Error (HTTP 500)'
            }
            Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
            $output
        }
        $warnings = @(InModuleScope CiRunner {
                $warnings = $null
                Remove-CiGitHubRunner -Config @{ Owner = 'owner'; Repos = @('app'); Name = 'wsl' } -All -WarningVariable warnings -WarningAction SilentlyContinue
                $warnings | ForEach-Object { "$_" }
            })
        $deletes = @($ghCalls | Where-Object { $_ -match 'DELETE' } | ForEach-Object { ($_ -split '/')[-1] })
    }

    It 'deletes this machine''s runners only' {
        $deletes -join ',' | Should -Be '1,2,3'
    }

    It 'lists the runners GitHub keeps in one warning' {
        @($warnings | Where-Object { $_ -match 'kept 1 runner\(s\).*app/wsl-busy' }) | Should -HaveCount 1 -Because "it warned: $($warnings -join ' | ')"
    }

    It 'warns apart for any other refusal' {
        @($warnings | Where-Object { $_ -match "Couldn't deregister app/wsl-down: .*HTTP 500" }) | Should -HaveCount 1 -Because "it warned: $($warnings -join ' | ')"
    }

    It 'warns nothing else' {
        $warnings | Should -HaveCount 2
    }
}

Describe 'Invoke-CiProcess' {
    BeforeAll {
        $pwsh = [Environment]::ProcessPath
    }

    Context 'with a program that reads its input, writes to both streams and exits 3' {
        BeforeAll {
            $run = InModuleScope CiRunner -Parameters @{ Pwsh = $pwsh } {
                $output = @(Invoke-CiProcess -FilePath $Pwsh -TimeoutSeconds 60 -InputText "one`ntwo" -ArgumentList @(
                        '-NoProfile', '-Command', '[Console]::In.ReadToEnd().Trim(); [Console]::Error.WriteLine("on stderr"); exit 3'
                    ))
                [pscustomobject]@{ Output = $output; Exit = $LASTEXITCODE }
            }
        }

        It 'returns standard output, then standard error, as lines' {
            $run.Output -join '|' | Should -Be 'one|two|on stderr'
        }

        It 'sets the exit code' {
            $run.Exit | Should -Be 3
        }
    }

    # The program starts a child first and notes its process id, so the kill can be seen
    # to reach it.
    Context 'with a program past its time limit that has started a child' {
        BeforeAll {
            $childFile = Join-Path $scratch 'child.pid'
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $run = InModuleScope CiRunner -Parameters @{ Pwsh = $pwsh; ChildFile = $childFile } {
                $output = @(Invoke-CiProcess -FilePath $Pwsh -TimeoutSeconds 10 -ArgumentList @(
                        '-NoProfile', '-Command', (
                            "`$child = Start-Process -FilePath '$Pwsh' -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120' -NoNewWindow -PassThru; " +
                            "Set-Content -LiteralPath '$ChildFile' -Value `$child.Id; 'started'; Start-Sleep 120")
                    ))
                [pscustomobject]@{ Output = $output; Exit = $LASTEXITCODE }
            }
            $seconds = $clock.Elapsed.TotalSeconds
            # The child, looked for until it is gone, for up to five seconds.
            $child = $null
            $childId = $null
            if (Test-Path -LiteralPath $childFile) {
                $childId = [int] (Get-Content -LiteralPath $childFile -Raw)
                foreach ($look in 1..10) {
                    $child = Get-Process -Id $childId -ErrorAction SilentlyContinue
                    if (-not $child) {
                        break
                    }
                    Start-Sleep -Milliseconds 500
                }
            }
        }

        AfterAll {
            # One the kill missed doesn't outlive the test.
            if ($child) {
                $child | Stop-Process -Force -ErrorAction SilentlyContinue
            }
        }

        It 'kills a program past its time limit, by the limit' {
            $run.Exit | Should -Be 124
            $seconds | Should -BeLessThan 20
            $run.Output -join '|' | Should -Be 'started'
        }

        It 'kills the program''s child with it' {
            $childFile | Should -Exist -Because 'the program should have started its child'
            $child | Should -BeNullOrEmpty -Because "its child, process $childId, should be gone"
        }
    }

    It 'kills one that doesn''t read its input, by the limit' {
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $exit = InModuleScope CiRunner -Parameters @{ Pwsh = $pwsh } {
            $null = Invoke-CiProcess -FilePath $Pwsh -TimeoutSeconds 3 -InputText ('x' * 4MB) -ArgumentList '-NoProfile', '-Command', 'Start-Sleep 120'
            $LASTEXITCODE
        }
        $seconds = $clock.Elapsed.TotalSeconds
        $exit | Should -Be 124
        $seconds | Should -BeLessThan 13
    }
}

Describe 'A distro played by mocks of Invoke-CiProcess and Test-CiDistro' {
    BeforeAll {
        $null = New-Item -ItemType Directory -Force -Path $logDir
        # The real Stop-CiWindowsScaler runs here, and finds no Windows runners to stop.
        Remove-Item -LiteralPath $windowsDir -Recurse -Force -ErrorAction SilentlyContinue
        $log = Join-Path $logDir 'supervisor.log'
        $calls = [System.Collections.Generic.List[string]]::new()
        $replies = [System.Collections.Generic.Queue[int]]::new()
        $scene = @{}

        # Each call is noted; `true` ends with the next of the scene's answers, 0 once they
        # run out; a docker command with the scene's exit code, after its whole time limit
        # when the scene hangs; the distro is listed as running when the scene says so; and
        # gh lists no runners.
        Mock Invoke-CiProcess -ModuleName CiRunner {
            $calls.Add("$FilePath $($ArgumentList -join ' ') [$TimeoutSeconds s]")
            $code = 0
            $output = @()
            if ($ArgumentList -contains 'docker') {
                if ($scene.Hang) {
                    Start-Sleep -Seconds $TimeoutSeconds
                }
                $code = $scene.Docker
            } elseif ($ArgumentList[-1] -eq 'true' -and $replies.Count) {
                $code = $replies.Dequeue()
                if ($code -notin 0, $timeoutExit) {
                    $output = 'There is no distribution with the supplied name.'
                }
            }
            Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
            $output
        }
        Mock Test-CiDistro -ModuleName CiRunner { $scene.Listed }
        Mock Get-CiLoop -ModuleName CiRunner { [pscustomobject]@{ Id = 4242 } }
        Mock gh -ModuleName CiRunner { Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global }

        function Use-Scene {
            param([int[]] $Answers = @(), [bool] $Listed = $true, [int] $Docker = 0, [switch] $Hang)
            $calls.Clear()
            $replies.Clear()
            $Answers | ForEach-Object { $replies.Enqueue($_) }
            $scene.Listed = $Listed
            $scene.Docker = $Docker
            $scene.Hang = [bool] $Hang
            Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
        }

        $terminate = 'wsl.exe --terminate ci-runner [60 s]'
        $config = InModuleScope CiRunner -Parameters @{ File = $configPath } { Read-CiConfig -Path $File }
    }

    Context 'Invoke-CiDistro' {
        It 'runs the command as root, with two minutes by default' {
            Use-Scene -Docker 124
            $null = Get-Thrown { Invoke-CiDistro -Distro 'ci-runner' -Command 'docker', 'ps' }
            $calls -join ';' | Should -Be 'wsl.exe -d ci-runner -u root --exec docker ps [120 s]'
        }

        It 'fails a call past its time limit, saying so' {
            Use-Scene -Docker 124
            Get-Thrown { Invoke-CiDistro -Distro 'ci-runner' -Command 'docker', 'ps' } |
                Should -Match "'docker ps' didn't finish within 120 s in the ci-runner distro"
        }

        It 'with -AllowFailure, leaves it to the caller''s exit code' {
            Use-Scene -Docker 124
            $said = Get-Thrown { Invoke-CiDistro -Distro 'ci-runner' -Command 'docker', 'ps' -TimeoutSeconds 5 -AllowFailure }
            $exit = $LASTEXITCODE
            $said | Should -BeNullOrEmpty
            $exit | Should -Be 124
            @($calls)[0] | Should -Match '\[5 s\]$'
        }
    }

    Context 'Wait-CiDistro' {
        BeforeAll {
            $answered = 'wsl.exe -d ci-runner -u root --exec true [60 s]'
            $restarting = "The ci-runner distro is running but didn't answer within 60 s, so it is being shut down and started again\.$"
        }

        It 'returns once the distro answers, shutting nothing down' {
            Use-Scene
            Get-Thrown { Wait-CiDistro -Distro 'ci-runner' } | Should -BeNullOrEmpty
            $calls -join ';' | Should -Be $answered
        }

        It 'shuts a running distro that doesn''t answer down and starts it again' {
            Use-Scene -Answers 124, 0
            Get-Thrown { Wait-CiDistro -Distro 'ci-runner' } | Should -BeNullOrEmpty
            $calls -join ';' | Should -Be "$answered;$terminate;$answered"
        }

        It 'notes the shutdown in supervisor.log' {
            Use-Scene -Answers 124, 0
            $null = Get-Thrown { Wait-CiDistro -Distro 'ci-runner' }
            $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
            @($noted | Where-Object { $_ -match $restarting }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
        }

        It 'fails when it still doesn''t answer, after one shutdown' {
            Use-Scene -Answers 124, 124
            Get-Thrown { Wait-CiDistro -Distro 'ci-runner' } | Should -Match "didn't answer within 60 s"
            @($calls | Where-Object { $_ -eq $terminate }) | Should -HaveCount 1
        }

        It 'fails with WSL''s words for a distro that isn''t running, shutting nothing down' {
            Use-Scene -Answers (-1) -Listed $false
            Get-Thrown { Wait-CiDistro -Distro 'ci-runner' } | Should -Match 'There is no distribution'
            $calls | Should -Not -Contain $terminate
        }
    }

    Context 'Wait-CiRunner' {
        BeforeAll {
            Use-Scene -Docker 124 -Hang
            $clock = [Diagnostics.Stopwatch]::StartNew()
            $said = Get-Thrown { Wait-CiRunner -ConfigPath $File -TimeoutSeconds 3 } @{ File = $configPath }
            $seconds = $clock.Elapsed.TotalSeconds
            $limits = @($calls | ForEach-Object { [int] ($_ -replace '^.*\[(\d+) s\]$', '$1') })
        }

        It 'ends by its -TimeoutSeconds when every call hangs' {
            $seconds | Should -BeLessThan 6 -Because "it said: $said"
            $limits.Count | Should -BeGreaterOrEqual 1
            $limits | Where-Object { $_ -gt 3 } | Should -BeNullOrEmpty -Because 'no call may run past the wait''s own limit'
        }

        It 'says the distro doesn''t answer' {
            $said | Should -Match "The scaler wasn't up after 3 s\. The ci-runner distro doesn't answer"
        }
    }

    Context 'Get-CiRunnerStatus' {
        It 'says the distro doesn''t answer, asking Docker nothing' {
            Use-Scene -Answers 124
            $shown = @(Get-CiRunnerStatus -ConfigPath $configPath 6>&1 | ForEach-Object { "$_" })
            @($shown | Where-Object { $_ -match "The ci-runner distro is running but doesn't answer" }) | Should -HaveCount 1 -Because "it showed: $($shown -join ' | ')"
            $calls -match 'docker' | Should -BeNullOrEmpty
        }
    }

    Context 'Stop-CiStack' {
        It 'shuts a distro that doesn''t answer down, asking Docker nothing' {
            Use-Scene -Answers 124
            Get-Thrown { Stop-CiStack -Config $Config } @{ Config = $config } | Should -BeNullOrEmpty
            $calls -match 'docker' | Should -BeNullOrEmpty
            @($calls)[-1] | Should -Be $terminate
        }

        It 'notes it in supervisor.log' {
            Use-Scene -Answers 124
            $null = Get-Thrown { Stop-CiStack -Config $Config } @{ Config = $config }
            $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
            @($noted | Where-Object { $_ -match "The ci-runner distro doesn't answer, so it is shut down" }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
        }

        It 'stops the scaler and the containers first in a distro that answers' {
            Use-Scene
            Get-Thrown { Stop-CiStack -Config $Config } @{ Config = $config } | Should -BeNullOrEmpty
            $calls -match 'docker stop' | Should -Not -BeNullOrEmpty -Because "it called: $($calls -join '; ')"
            $calls -match 'docker ps' | Should -Not -BeNullOrEmpty -Because "it called: $($calls -join '; ')"
            @($calls)[-1] | Should -Be $terminate
        }
    }
}

Describe 'WSL, Docker, gh and the Windows scaler''s stop, played by mocks' {
    BeforeAll {
        $null = New-Item -ItemType Directory -Force -Path $logDir
        $log = Join-Path $logDir 'supervisor.log'
        $jobs = Join-Path $windowsDir 'jobs'
        $calls = [System.Collections.Generic.List[string]]::new()
        $scene = @{ Rules = @(); Gh = @() }

        # Invoke-CiProcess answers each call with the first of the scene's rules whose
        # pattern matches its arguments (exit 0 and no output when none does), and gh with
        # the scene's answers by the start of its arguments.
        Mock Invoke-CiProcess -ModuleName CiRunner {
            $line = $ArgumentList -join ' '
            $calls.Add("$FilePath $line [$TimeoutSeconds s]$(if ($InputText) { ' with input' })")
            foreach ($rule in $scene.Rules) {
                if ($line -match $rule[0]) {
                    Set-Variable -Name LASTEXITCODE -Value $rule[1] -Scope Global
                    return $rule[2]
                }
            }
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        }
        Mock gh -ModuleName CiRunner {
            $line = $args -join ' '
            $calls.Add("gh $line")
            foreach ($answer in $scene.Gh) {
                if ($line.StartsWith($answer[0])) {
                    Set-Variable -Name LASTEXITCODE -Value $answer[1] -Scope Global
                    return $answer[2]
                }
            }
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        }
        Mock Stop-CiWindowsScaler -ModuleName CiRunner { $calls.Add('stop the windows scaler') }

        function Use-Scene {
            param([object[]] $Rules = @(), [object[]] $Gh = @())
            $calls.Clear()
            $scene.Rules = $Rules
            $scene.Gh = $Gh
            Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
        }

        $listed = , @('--list --running --quiet', 0, @('Ubuntu', 'ci-runner', ''))
        $config = InModuleScope CiRunner -Parameters @{ File = $configPath } { Read-CiConfig -Path $File }
    }

    AfterEach {
        Get-ChildItem -LiteralPath $jobs -Directory -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force
    }

    Context 'Test-CiDistro' {
        It 'finds a distro in the list WSL gives' {
            Use-Scene -Rules (, @('--list --quiet', 0, @('Ubuntu', 'ci-runner', '')))
            InModuleScope CiRunner { Test-CiDistro -Distro 'ci-runner' } | Should -BeTrue
            InModuleScope CiRunner { Test-CiDistro -Distro 'other' } | Should -BeFalse
        }

        It 'finds none when WSL has no distros' {
            Use-Scene -Rules (, @('--list', 255, 'Windows Subsystem for Linux has no installed distributions.'))
            InModuleScope CiRunner { Test-CiDistro -Distro 'ci-runner' } | Should -BeFalse
        }

        It 'fails when WSL doesn''t list its distros in time' {
            Use-Scene -Rules (, @('--list', 124, @()))
            Get-Thrown { Test-CiDistro -Distro 'ci-runner' -Running } | Should -Match "WSL didn't list its distros within 30 s"
        }
    }

    Context 'Test-CiJobRunning' {
        It 'counts a Windows job''s folder, asking WSL nothing' {
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $jobs 'wsl-windows-1')
            Use-Scene
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config -Kind Windows } | Should -BeTrue
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config } | Should -BeTrue
            $calls | Should -BeNullOrEmpty
        }

        It 'counts none in a distro that isn''t running, without starting it' {
            Use-Scene -Rules (, @('--list --running --quiet', 0, @('Ubuntu')))
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config } | Should -BeFalse
            $calls -match 'docker|--exec' | Should -BeNullOrEmpty
        }

        It 'counts a Linux job''s container' {
            Use-Scene -Rules ($listed + , @('docker ps', 0, 'f00d'))
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config -Kind Linux } | Should -BeTrue
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config -Kind Windows } | Should -BeFalse
        }

        It 'counts one when WSL doesn''t answer' {
            Use-Scene -Rules (, @('--list', 124, @()))
            InModuleScope CiRunner -Parameters @{ Config = $config } { Test-CiJobRunning -Config $Config } | Should -BeTrue
        }
    }

    Context 'Limit-CiCache' {
        BeforeAll {
            Use-Scene -Rules ($listed + @(
                    , @('du -sb', 0, '40000000000')
                    , @('status=exited', 0, 'dead1')
                    , @('docker ps --quiet --filter label=ci-runner\.job$', 0, @())
                    , @('docker volume rm', 1, 'Error response from daemon: remove ci-cache: volume is in use')
                ))
            $said = Get-Thrown { Limit-CiCache -Config $Config } @{ Config = $config }
            $made = $calls.ToArray()
            $removed = [array]::IndexOf($made, @($made | Where-Object { $_ -match 'docker rm --force dead1 ' })[0])
            $volume = [array]::IndexOf($made, @($made | Where-Object { $_ -match 'docker volume rm' })[0])
            $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
        }

        It 'removes a stopped job''s container before the volume' {
            $removed | Should -BeGreaterOrEqual 0 -Because "it called: $($made -join '; ')"
            $volume | Should -BeGreaterThan $removed -Because "it called: $($made -join '; ')"
        }

        It 'notes a volume Docker keeps, and goes on' {
            $said | Should -BeNullOrEmpty
            @($noted | Where-Object { $_ -match "Couldn't empty the Linux jobs' cache.*volume is in use" }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
        }
    }

    Context 'Stop-CiStack' {
        BeforeAll {
            Use-Scene -Rules $listed -Gh (, @('api repos/owner/app/actions/runners', 1, 'error connecting to api.github.com'))
            $said = Get-Thrown { Stop-CiStack -Config $Config } @{ Config = $config }
            $made = $calls.ToArray()
            $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
        }

        It 'shuts the distro down when GitHub can''t be reached' {
            $said | Should -BeNullOrEmpty
            $made[-1] | Should -Match '--terminate ci-runner'
        }

        It 'notes the registrations left in supervisor.log' {
            @($noted | Where-Object { $_ -match "Couldn't deregister this machine's runners.*error connecting" }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
        }
    }

    Context 'Get-CiUnsafeRepo' {
        BeforeAll {
            $owned = @{ Owner = 'owner'; Repos = @('open', 'weak', 'closed'); Name = 'wsl' }
            Use-Scene -Gh @(
                , @('api repos/owner/open/actions', 0, 'all_external_contributors')
                , @('api repos/owner/open', 0, 'public')
                , @('api repos/owner/weak/actions', 0, 'first_time_contributors')
                , @('api repos/owner/weak', 0, 'public')
                , @('api repos/owner/closed', 0, 'private')
            )
            $unsafe = @(InModuleScope CiRunner -Parameters @{ Config = $owned } { Get-CiUnsafeRepo -Config $Config })
            $made = $calls.ToArray()
        }

        It 'lists a public repo that doesn''t hold every outside contributor''s runs' {
            $unsafe -join ',' | Should -Be 'weak (first_time_contributors)'
        }

        It 'asks nothing more of a private repo' {
            $made -match 'closed/actions' | Should -BeNullOrEmpty
        }

        It 'names the setting that fixes it' {
            InModuleScope CiRunner -Parameters @{ Config = $owned; Unsafe = $unsafe } { Get-CiRefusal -Config $Config -Unsafe $Unsafe } |
                Should -Match 'approval_policy=all_external_contributors.*step 5'
        }

        It 'fails when GitHub can''t say' {
            Use-Scene -Gh (, @('api repos/owner/open', 1, 'HTTP 502'))
            Get-Thrown { Get-CiUnsafeRepo -Config $Config } @{ Config = $owned } | Should -Match "Couldn't read whether open is public: HTTP 502"
        }
    }

    Context 'Step-CiWindowsUpdate' {
        BeforeAll {
            $bin = Join-Path $windowsDir 'bin'
            $older = Join-Path $windowsDir 'runner-1.0.0'
            $newer = Join-Path $windowsDir 'runner-2.0.0'
            $next = [pscustomobject]@{ RunnerDir = $newer; Scaler = Join-Path $bin 'scaler-bbb.exe' }
        }

        BeforeEach {
            $null = New-Item -ItemType Directory -Force -Path $older, $newer, $bin
            Set-Content -LiteralPath (Join-Path $bin 'scaler-aaa.exe'), (Join-Path $bin 'scaler-bbb.exe') -Value 'exe'
        }

        It 'waits while a Windows job runs' {
            $null = New-Item -ItemType Directory -Force -Path (Join-Path $jobs 'wsl-windows-2')
            Use-Scene
            $moved = InModuleScope CiRunner -Parameters @{ Config = $config; Next = $next } { Step-CiWindowsUpdate -Config $Config -Next $Next }
            $moved | Should -BeFalse
            $calls | Should -BeNullOrEmpty
            $older | Should -Exist
        }

        It 'restarts the scaler once none runs, then removes the older runner and build' {
            Use-Scene
            $moved = InModuleScope CiRunner -Parameters @{ Config = $config; Next = $next } { Step-CiWindowsUpdate -Config $Config -Next $Next } 6>$null
            $left = @(Get-ChildItem -LiteralPath $windowsDir -Directory -Filter 'runner-*') + @(Get-ChildItem -LiteralPath $bin -File) | ForEach-Object Name
            $moved | Should -BeTrue
            $calls -join ';' | Should -Be 'stop the windows scaler'
            $left -join ',' | Should -Be 'runner-2.0.0,scaler-bbb.exe'
        }
    }
}

Describe 'Get-CiSourceDigest' {
    It 'digests the files in name order, CRs out, then the extras' {
        $expected = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("a.go`ny`0b.go`nx`n`0ARG=1"))).Substring(0, 12).ToLowerInvariant()
        InModuleScope CiRunner { Get-CiSourceDigest -Files @{ 'b.go' = "x`r`n"; 'a.go' = 'y' } -Extra 'ARG=1' } | Should -Be $expected
    }
}
