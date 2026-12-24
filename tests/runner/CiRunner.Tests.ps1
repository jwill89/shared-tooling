#Requires -Version 7.6
# runner/CiRunner.psm1's limits and its calls into WSL, imported into this process with its
# state folder in a scratch folder, and checked inside the module's scope:
#
#   Get-CiLimit    the limits the jobs share and each job's share of the CPUs, from a config
#                  and a distro's processors and memory: the defaults, and each setting
#                  given, too large or too small for the distro
#   Read-CiConfig  the settings it refuses: Cpus, MaxJobs and JobCpus must each be a whole
#                  number of 1 or more, IdleMinutes one of 0 or more, and Name at most 32
#                  long with WindowsRepos and 33 with DockerRepos
#   Remove-CiGitHubRunner
#                  with gh mocked: it deregisters only this machine's runners, lists the
#                  ones GitHub keeps as running a job in one warning, and warns apart for
#                  any other refusal
#   Set-CiToken, Get-CiToken, Get-CiTokenNote
#                  with gh mocked: a token GitHub takes for every repo is kept, not as it
#                  is written, and is what the scalers get; one it refuses for a repo isn't;
#                  one that has ended stops a start; and without one gh's is used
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
#                  and one when WSL doesn't answer; past CacheSize, the largest repos'
#                  cache volumes go until the rest fit, and the one the repos shared goes
#                  whatever its size, a stopped job's container first, and a volume Docker
#                  keeps is noted; a stop shuts the
#                  distro down when GitHub can't be reached; a public repo that doesn't hold
#                  outside contributors' runs for approval is named, a private one isn't
#                  asked about; and the Windows scaler restarts on a new runner only once no
#                  Windows job runs, and the older runner and build go after it
#   Set-CiFirewall with WSL mocked the same way: firewall.sh goes to the distro, where it is
#                  installed and run; rules a check doesn't find fail it, saying why
#   Get-CiSourceDigest
#                  a build's digest is its files' in name order, CRs taken out, then its
#                  build arguments
#   Build-CiImage  with WSL and Docker mocked the same way: a new image is built under a
#                  scratch tag and checked with no network before it takes its tag and
#                  the alias; one that fails its check is removed and the alias stays; one
#                  built already is only aliased
#   Read-CiToolchain, Join-CiToolchain, Get-CiToolchainArgument
#                  runner/toolchains.txt reads clean, and bakes the version of each Go tool
#                  the workflows pin; each malformed line is refused, naming the file and
#                  line; a found release is baked beside the recorded versions only where
#                  newer, of a line still recorded; each kind is a build argument of its own
#   Find-CiNewestToolchain, Find-CiToolchain, Get-CiToolchain, Update-CiToolchain
#                  with the publishers' answers mocked: each tool's newest release of its
#                  line and the sum for the Linux x64 archive, a .NET SDK's SHA-512
#                  checked on its download, a pinned line asking nothing; the refresh
#                  writes what it found only after the image is built, and notes what
#                  moved
#   Get-CiUpkeepSchedule
#                  the upkeep six hours after the last, the refresh at once with no
#                  record, a week after one that passed, and six hours after an upkeep
#                  that failed anywhere, the refresh among it
#   Start-CiRunner's loop
#                  with everything it calls mocked and a clock each pass moves on: an
#                  upkeep that fails before a due refresh tries neither again for six
#                  hours, a refresh that fails is tried again six hours later, one that
#                  passes isn't tried again that week, and a start asked for while it runs
#                  keeps it up another IdleMinutes
#   Wait-CiIdleStop
#                  with the loop's files written by hand and the task mocked: runners that
#                  are up stay up, a stop that has begun is waited out until its task ends,
#                  one called off counts as running, and one that never ends fails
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
        @{ Name = 'a name of 34 is refused with Docker repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz01234567'`n    DockerRepos = @('app')"; Refusal = 'at most 33 long with DockerRepos' }
        @{ Name = 'a name of 33 is taken with Docker repos'; Lines = "Name = 'abcdefghijklmnopqrstuvwxyz0123456'`n    DockerRepos = @('app')"; Refusal = '' }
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

Describe 'Set-CiToken' {
    BeforeAll {
        $tokenPath = & $module { $script:TokenPath }
        $asked = [System.Collections.Generic.List[string]]::new()
        $github = @{ Refuse = ''; Ends = '2099-05-06 07:08:09 UTC' }
        # gh as GitHub answers: a registration for each repo the token reaches, with the
        # token's end among the headers. It notes which repo was asked about, and as whom.
        Mock gh -ModuleName CiRunner {
            $code = 0
            if ($args[0] -eq 'auth') {
                'gho_everything'
            } else {
                $repo = ($args[-1] -split '/')[2]
                $asked.Add("$repo $env:GH_TOKEN")
                if ($repo -eq $github.Refuse) {
                    $code = 1
                    'gh: Resource not accessible by personal access token (HTTP 403)'
                } else {
                    'HTTP/2.0 201 Created'
                    if ($github.Ends) { "Github-Authentication-Token-Expiration: $($github.Ends)" }
                    ''
                    '{"token":"AREGISTRATION"}'
                }
            }
            Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
        }
        $tokenConfig = Join-Path $scratch 'token.psd1'
        Set-Content -LiteralPath $tokenConfig -Value "@{`n    Owner = 'owner'`n    Repos = @('app', 'site')`n    WindowsRepos = @('app')`n}"
        $savedToken = $env:GH_TOKEN

        function Save-Token {
            # As pasted, with a space caught at the end.
            $typed = [securestring]::new()
            'github_pat_limited '.ToCharArray() | ForEach-Object { $typed.AppendChar($_) }
            Get-Thrown { Set-CiToken -Token $Token -ConfigPath $Config } @{ Token = $typed; Config = $tokenConfig }
        }
        function Get-Used { InModuleScope CiRunner { Get-CiToken } }
        function Get-Note { InModuleScope CiRunner { Get-CiTokenNote } }
    }

    BeforeEach {
        $asked.Clear()
        $github.Refuse = ''
        $github.Ends = '2099-05-06 07:08:09 UTC'
        $env:GH_TOKEN = 'mine'
        Remove-Item -LiteralPath $tokenPath -ErrorAction SilentlyContinue
    }

    AfterAll {
        $env:GH_TOKEN = $savedToken
        if (-not $savedToken) { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue }
        Remove-Item -LiteralPath $tokenPath -ErrorAction SilentlyContinue
    }

    It 'keeps one that reaches every repo, which the scalers then get' {
        Save-Token | Should -BeNullOrEmpty
        $asked | Should -Be 'app github_pat_limited', 'site github_pat_limited'
        $env:GH_TOKEN | Should -Be 'mine'
        Get-Content -Raw -LiteralPath $tokenPath | Should -Not -Match 'github_pat|AREGISTRATION'
        Get-Used | Should -Be 'github_pat_limited'
        Get-Note | Should -Be "GitHub token: the runners' own, until 2099-05-06."
    }

    It 'keeps none that a repo refuses' {
        $github.Refuse = 'site'
        Save-Token | Should -BeLike 'GitHub refused the token for site, *Administration*'
        Test-Path -LiteralPath $tokenPath | Should -BeFalse
        Get-Used | Should -Be 'gho_everything'
        Get-Note | Should -BeLike "GitHub token: gh's,*"
    }

    It 'stops a start on one that has ended' {
        $github.Ends = '2020-01-02 00:00:00 UTC'
        $null = Save-Token
        Get-Thrown { Get-CiToken } | Should -BeLike "*ended on 2020-01-02*runner:token*"
        Get-Note | Should -BeLike '*ended on 2020-01-02: make another.'
    }

    It 'takes one with no end, and forgets one' {
        $github.Ends = ''
        Save-Token | Should -BeNullOrEmpty
        Get-Note | Should -Be "GitHub token: the runners' own."
        Get-Thrown { Set-CiToken -Remove } | Should -BeNullOrEmpty
        Get-Used | Should -Be 'gho_everything'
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
            # Past the 30 GB limit by 10 GB, npm's store counted with the repos' volumes: the
            # largest repo's volume is enough to go, and the one the repos shared before goes
            # too.
            Use-Scene -Rules ($listed + @(
                    , @('du -sb', 0, @(
                            "5000000000`t/var/lib/docker/volumes/ci-cache/_data"
                            "25000000000`t/var/lib/docker/volumes/ci-cache-app/_data"
                            "12000000000`t/var/lib/docker/volumes/ci-cache-site/_data"
                            "3000000000`t/var/lib/docker/volumes/ci-npm/_data"
                        ))
                    , @('status=exited', 0, 'dead1')
                    , @('docker ps --quiet --filter label=ci-runner\.job$', 0, @())
                    , @('docker volume rm ci-cache-app$', 1, 'Error response from daemon: remove ci-cache-app: volume is in use')
                ))
            $said = Get-Thrown { Limit-CiCache -Config $Config } @{ Config = $config }
            $made = $calls.ToArray()
            $removed = [array]::IndexOf($made, @($made | Where-Object { $_ -match 'docker rm --force dead1 ' })[0])
            $volume = [array]::IndexOf($made, @($made | Where-Object { $_ -match 'docker volume rm' })[0])
            $volumes = @($made | Where-Object { $_ -match 'docker volume rm \S+ ' } | ForEach-Object { $_ -replace '^.*docker volume rm (\S+) .*$', '$1' })
            $noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue)
        }

        It 'empties the largest repo''s volume until the rest fit, and the one the repos shared' {
            $volumes | Should -Be @('ci-cache', 'ci-cache-app') -Because "it called: $($made -join '; ')"
        }

        It 'removes a stopped job''s container before the volumes' {
            $removed | Should -BeGreaterOrEqual 0 -Because "it called: $($made -join '; ')"
            $volume | Should -BeGreaterThan $removed -Because "it called: $($made -join '; ')"
        }

        It 'notes a volume Docker keeps, and goes on' {
            $said | Should -BeNullOrEmpty
            @($noted | Where-Object { $_ -match "Couldn't empty the ci-cache-app cache.*volume is in use" }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
            @($noted | Where-Object { $_ -match 'Emptied the cache all the repos shared before each had its own, at 4\.7 GB' }) | Should -HaveCount 1 -Because "supervisor.log holds: $($noted -join ' | ')"
        }
    }

    Context 'Set-CiFirewall' {
        It 'sends firewall.sh to the distro, where it is installed and run' {
            Use-Scene
            Get-Thrown { Set-CiFirewall -Distro 'ci-runner' } | Should -BeNullOrEmpty
            $calls | Should -HaveCount 1
            $calls[0] | Should -Match '^wsl\.exe -d ci-runner -u root --exec sh -c .*"\$0" install /usr/local/sbin/ci-firewall \[60 s\] with input$'
        }

        It 'fails when the rules aren''t in place, saying why' {
            Use-Scene -Rules (, @('ci-firewall', 1, "The CI-PRIVATE chain doesn't hold the rules that keep the jobs off the private networks."))
            Get-Thrown { Set-CiFirewall -Distro 'ci-runner' } | Should -Match "CI-PRIVATE chain doesn't hold the rules"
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

Describe 'Build-CiImage, with WSL and Docker played by mocks' {
    BeforeAll {
        $null = New-Item -ItemType Directory -Force -Path $logDir
        $calls = [System.Collections.Generic.List[string]]::new()
        $scene = @{ Rules = @() }
        # Each call is noted by its arguments after --exec; the first of the scene's rules
        # whose pattern matches them answers it, and exit 0 with no output when none does.
        Mock Invoke-CiProcess -ModuleName CiRunner {
            $line = ($ArgumentList -join ' ') -replace '^-d ci-runner -u root --exec '
            $calls.Add($line)
            foreach ($rule in $scene.Rules) {
                if ($line -match $rule[0]) {
                    Set-Variable -Name LASTEXITCODE -Value $rule[1] -Scope Global
                    return $rule[2]
                }
            }
            Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        }

        $files = @{ Dockerfile = "FROM ubuntu:24.04`r`n"; 'toolchains.sh' = "#!/bin/sh`n" }
        $digest = InModuleScope CiRunner -Parameters @{ Files = $files } { Get-CiSourceDigest -Files $Files -Extra 'ARG=1' }
        $scratch = "ci-test:scratch-$digest"
        $tag = "ci-test:1.0-$digest"

        # Builds the scene's image and returns what it threw, '' when nothing.
        function Invoke-Build {
            param([object[]] $Rules)
            $calls.Clear()
            $scene.Rules = $Rules
            Get-Thrown {
                Build-CiImage -Distro 'ci-runner' -Name 'ci-test' -Files $Files -BuildArgument 'ARG=1' -TagPrefix '1.0-' -Alias 'current' -Check '/opt/check.sh', 'check', '1.0'
            } @{ Files = $files }
        }

        # The index of the first call that matches a pattern, -1 for none.
        function Find-Call {
            param([string] $Pattern)
            for ($i = 0; $i -lt $calls.Count; $i++) {
                if ($calls[$i] -match $Pattern) {
                    return $i
                }
            }
            return -1
        }
    }

    Context 'a new image that passes its check' {
        BeforeAll {
            $said = Invoke-Build -Rules @(
                , @('^docker image inspect', 1, 'Error: No such image')
                , @('^docker run', 0, @('ok go 1.27.4', 'ok runner 1.0'))
                , @('^docker image ls', 0, @($tag, 'ci-test:current', 'ci-test:0.9-old'))
            )
        }

        It 'builds under the scratch tag' {
            $said | Should -BeNullOrEmpty
            Find-Call "docker build --pull --progress=plain --tag .* $([regex]::Escape($scratch)) --build-arg ARG=1$" | Should -BeGreaterOrEqual 0 -Because "it called: $($calls -join ' | ')"
        }

        It 'checks it as its own user, with no network, before it takes its tag' {
            $check = Find-Call "^docker run --rm --network none --entrypoint /opt/check\.sh $([regex]::Escape($scratch)) check 1\.0$"
            $check | Should -BeGreaterOrEqual 0 -Because "it called: $($calls -join ' | ')"
            Find-Call "^docker tag $([regex]::Escape($scratch)) $([regex]::Escape($tag))$" | Should -BeGreaterThan $check
        }

        It 'takes the scratch tag off, and points the alias at the new tag' {
            $untag = Find-Call "^docker image rm $([regex]::Escape($scratch))$"
            $untag | Should -BeGreaterThan (Find-Call "^docker tag $([regex]::Escape($scratch))")
            Find-Call "^docker tag $([regex]::Escape($tag)) ci-test:current$" | Should -BeGreaterThan $untag
        }

        It 'removes the older image, and neither the new tag nor the alias' {
            Find-Call '^docker image rm ci-test:0\.9-old$' | Should -BeGreaterOrEqual 0
            $calls -match "^docker image rm ($([regex]::Escape($tag))|ci-test:current)$" | Should -BeNullOrEmpty
        }
    }

    Context 'a new image that fails its check' {
        BeforeAll {
            $said = Invoke-Build -Rules @(
                , @('^docker image inspect', 1, 'Error: No such image')
                , @('^docker run', 1, @('ok go 1.27.4', 'toolchains.sh: node 26.14.0 has no .complete marker'))
            )
        }

        It 'throws with what the check said' {
            $said | Should -Match "The new $([regex]::Escape($tag)) failed its check \(exit 1\)"
            $said | Should -Match 'node 26\.14\.0 has no \.complete marker'
        }

        It 'removes it, and leaves the alias where it was' {
            Find-Call "^docker image rm $([regex]::Escape($scratch))$" | Should -BeGreaterOrEqual 0 -Because "it called: $($calls -join ' | ')"
            $said | Should -Match 'ci-test:current stays on the image it was'
            $calls -match '^docker tag ' | Should -BeNullOrEmpty
        }
    }

    It 'throws with the end of the build''s log when the build fails, checking and tagging nothing' {
        $log = @(1..40 | ForEach-Object { "#$_ a step" }) + 'toolchains.sh: https://example.com/go.tar.gz has the SHA-256 1, not the 2 recorded for it'
        $said = Invoke-Build -Rules @(
            , @('^docker image inspect', 1, 'Error: No such image')
            , @('docker build', 1, $log)
        )
        $said | Should -Match "^The build of $([regex]::Escape($tag)) failed \(exit 1\), so nothing takes it"
        $said | Should -Match 'not the 2 recorded for it'
        $said | Should -Not -Match '#10 a step' -Because 'only the end of a long log is kept'
        $calls -match '^docker (run|tag) ' | Should -BeNullOrEmpty
    }

    It 'builds nothing when the image is built already, and points the alias at it' {
        $said = Invoke-Build -Rules (, @('^docker image inspect', 0, 'sha256:f00d'))
        $said | Should -BeNullOrEmpty
        $calls -match '^(sh -c|docker run)' | Should -BeNullOrEmpty -Because "it called: $($calls -join ' | ')"
        Find-Call "^docker tag $([regex]::Escape($tag)) ci-test:current$" | Should -BeGreaterOrEqual 0
    }
}

Describe 'The toolchains' {
    BeforeAll {
        $sum = 'a' * 64
        $h1 = 'h1:' + ('A' * 43) + '='
        # An entry as Read-CiToolchain gives one, from its tool, line and version.
        function ConvertTo-Entry {
            param([string] $Spec)
            $tool, $line, $version = $Spec -split ' '
            [pscustomobject]@{ Tool = $tool; Line = $line; Version = $version; Sha256 = $sum; Url = "https://example.com/$tool-$version.tar.gz" }
        }
        # Entries as 'tool version' words, in order.
        function Format-Entry {
            param([object[]] $Entry)
            @($Entry | ForEach-Object { "$($_.Tool) $($_.Version)" }) -join ', '
        }
        $toolchainFile = Join-Path $scratch 'toolchains.txt'
    }

    Context 'Read-CiToolchain' {
        It 'reads runner/toolchains.txt, the one the image bakes' {
            $read = @(InModuleScope CiRunner { Read-CiToolchain -Path $script:ToolchainPath })
            Format-Entry $read | Should -Match '^go \S+, node \S+, uv \S+, (python \S+, )+dotnet \S+, module:Pester \S+, module:PSScriptAnalyzer \S+, go:golangci-lint \S+, go:govulncheck \S+, go:osv-scanner \S+, go:actionlint \S+, go:gitleaks \S+$'
            $read | Where-Object { $_.Tool -notlike 'go:*' -and $_.Url -notmatch '^https://' } | Should -BeNullOrEmpty
        }

        It 'bakes the version of each Go tool the workflows pin' {
            $root = Join-Path $PSScriptRoot '../..'
            $goYml = Get-Content -Raw -LiteralPath (Join-Path $root '.github/workflows/go.yml')
            $pinned = [ordered]@{
                'go:golangci-lint' = [regex]::Match($goYml, '(?m)^\s+golangci-lint-version:(?:\r?\n\s+(?!default:)\S.*)*\r?\n\s+default:\s*v(\S+)').Groups[1].Value
                'go:govulncheck'   = [regex]::Match($goYml, '(?m)^\s+govulncheck-version:(?:\r?\n\s+(?!default:)\S.*)*\r?\n\s+default:\s*v(\S+)').Groups[1].Value
                'go:osv-scanner'   = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $root 'repo/Invoke-VulnerabilityScan.ps1')), '\$scannerVersion = ''v(\S+)''').Groups[1].Value
                'go:actionlint'    = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $root '.github/workflows/ci.yml')), 'ACTIONLINT_VERSION: v(\S+)').Groups[1].Value
                'go:gitleaks'      = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $root '.github/workflows/docs.yml')), '(?m)^\s+gitleaks-version:(?:\r?\n\s+(?!default:)\S.*)*\r?\n\s+default:\s*(\S+)').Groups[1].Value
            }
            $read = @(InModuleScope CiRunner { Read-CiToolchain -Path $script:ToolchainPath })
            foreach ($tool in $pinned.Keys) {
                $pinned[$tool] | Should -Not -BeNullOrEmpty -Because "the pin of $tool should be found"
                @($read | Where-Object { $_.Tool -eq $tool } | ForEach-Object Version) | Should -Contain $pinned[$tool] -Because "$tool is pinned at $($pinned[$tool])"
            }
        }

        It 'reads a Go tool''s module checksum and package' {
            Set-Content -LiteralPath $toolchainFile -Value "go:linter 1.2.3 1.2.3 $h1 example.com/lint/cmd/linter"
            $read = @(InModuleScope CiRunner -Parameters @{ File = $toolchainFile } { Read-CiToolchain -Path $File })
            Format-Entry $read | Should -Be 'go:linter 1.2.3'
            $read[0].Sha256 | Should -BeExactly $h1
            $read[0].Url | Should -BeExactly 'example.com/lint/cmd/linter'
        }

        It 'names a Go tool whose package ends in a major version for the element before it, as go install does' {
            Set-Content -LiteralPath $toolchainFile -Value "go:scanner 8.1.0 8.1.0 $h1 example.com/owner/scanner/v8"
            $read = @(InModuleScope CiRunner -Parameters @{ File = $toolchainFile } { Read-CiToolchain -Path $File })
            Format-Entry $read | Should -Be 'go:scanner 8.1.0'
        }

        It 'passes over comments and blank lines' {
            Set-Content -LiteralPath $toolchainFile -Value "# tool line version sha256 url`n`ngo 1.27 1.27.4 $sum https://example.com/go.tar.gz  # the newest`n"
            $read = @(InModuleScope CiRunner -Parameters @{ File = $toolchainFile } { Read-CiToolchain -Path $File })
            Format-Entry $read | Should -Be 'go 1.27.4'
            $read[0].Url | Should -Be 'https://example.com/go.tar.gz'
        }

        It 'refuses <Name>' -ForEach @(
            @{ Name = 'a line short of a field'; Lines = "go 1.27 1.27.4 {sum}"; Refusal = 'line 1, isn''t a tool, line, version, SHA-256 and URL' }
            @{ Name = 'a tool it can''t bake'; Lines = "ruby 3.4 3.4.1 {sum} https://example.com/r"; Refusal = 'line 1, names a tool the image can''t bake, ''ruby''' }
            @{ Name = 'a line that isn''t one'; Lines = "go latest 1.27.4 {sum} https://example.com/g"; Refusal = 'gives go the line ''latest''' }
            @{ Name = 'a version outside its line'; Lines = "go 1.27 1.26.4 {sum} https://example.com/g"; Refusal = 'gives go the version ''1.26.4'', which isn''t one of its line, 1.27' }
            @{ Name = 'a version that is a prefix of another line'; Lines = "node 2 26.1.0 {sum} https://example.com/n"; Refusal = 'isn''t one of its line, 2' }
            @{ Name = 'uv following a line'; Lines = "uv 0.13 0.13.5 {sum} https://example.com/u"; Refusal = 'has uv follow the line 0.13' }
            @{ Name = 'a module following a line'; Lines = "module:Pester 5 5.9.1 {sum} https://example.com/p"; Refusal = 'has module:Pester follow the line 5' }
            @{ Name = 'a short SHA-256'; Lines = "go 1.27 1.27.4 abc123 https://example.com/g"; Refusal = 'the SHA-256 ''abc123''' }
            @{ Name = 'a URL that isn''t https'; Lines = "go 1.27 1.27.4 {sum} http://example.com/g"; Refusal = 'the URL ''http://example.com/g''' }
            @{ Name = 'a version twice'; Lines = "go 1.27 1.27.4 {sum} https://example.com/g`ngo 1.27 1.27.4 {sum} https://example.com/h"; Refusal = 'line 2, lists go 1.27.4 a second time' }
            @{ Name = 'a Python with no uv'; Lines = "python 3.14 3.14.9 {sum} https://example.com/p"; Refusal = 'lists a Python but no uv' }
            @{ Name = 'a Go tool following a line'; Lines = "go:linter 1 1.2.3 {h1} example.com/cmd/linter"; Refusal = 'has go:linter follow the line 1' }
            @{ Name = 'a Go tool with a SHA-256'; Lines = "go:linter 1.2.3 1.2.3 {sum} example.com/cmd/linter"; Refusal = 'gives go:linter 1.2.3 the checksum ''aaaa' }
            @{ Name = 'a Go tool with a URL'; Lines = "go:linter 1.2.3 1.2.3 {h1} https://example.com/cmd/linter"; Refusal = 'the package ''https://example.com/cmd/linter'', which isn''t a Go package' }
            @{ Name = 'a Go tool named for another build'; Lines = "go:lint 1.2.3 1.2.3 {h1} example.com/cmd/linter"; Refusal = 'names go:lint, but go install names the build of example.com/cmd/linter linter' }
            @{ Name = 'a Go tool named for its major version'; Lines = "go:v8 8.1.0 8.1.0 {h1} example.com/owner/scanner/v8"; Refusal = 'names go:v8, but go install names the build of example.com/owner/scanner/v8 scanner' }
            @{ Name = 'a Go tool named for the element before a v1'; Lines = "go:tools 1.2.3 1.2.3 {h1} example.com/tools/v1"; Refusal = 'names go:tools, but go install names the build of example.com/tools/v1 v1' }
        ) {
            Set-Content -LiteralPath $toolchainFile -Value $Lines.Replace('{sum}', $sum).Replace('{h1}', $h1)
            Get-Thrown { Read-CiToolchain -Path $File } @{ File = $toolchainFile } | Should -BeLikeExactly "*$([WildcardPattern]::Escape($Refusal))*"
        }
    }

    Context 'Join-CiToolchain' {
        It '<Name>' -ForEach @(
            @{ Name = 'bakes a newer release found beside the recorded version'; Found = @('go 1.27 1.27.5'); Want = 'go 1.27.4, go 1.27.5, node 26.14.0, node 24.11.0' }
            @{ Name = 'leaves out a release found no newer than the recorded'; Found = @('go 1.27 1.27.4', 'node 26 26.13.0'); Want = 'go 1.27.4, node 26.14.0, node 24.11.0' }
            @{ Name = 'leaves out a release of a line no longer recorded'; Found = @('dotnet 10.0 10.0.405'); Want = 'go 1.27.4, node 26.14.0, node 24.11.0' }
            @{ Name = 'puts each line''s found release after its recorded one'; Found = @('node 24 24.12.0', 'node 26 26.15.0'); Want = 'go 1.27.4, node 26.14.0, node 26.15.0, node 24.11.0, node 24.12.0' }
        ) {
            $recorded = @((ConvertTo-Entry 'go 1.27 1.27.4'), (ConvertTo-Entry 'node 26 26.14.0'), (ConvertTo-Entry 'node 24 24.11.0'))
            $foundEntries = @($Found | ForEach-Object { ConvertTo-Entry $_ })
            $baked = InModuleScope CiRunner -Parameters @{ Recorded = $recorded; Found = $foundEntries } { Join-CiToolchain -Recorded $Recorded -Found $Found }
            Format-Entry $baked | Should -Be $Want
        }

        It 'compares a found release with the newest of two recorded versions of its line' {
            $recorded = @((ConvertTo-Entry 'go 1.27 1.27.4'), (ConvertTo-Entry 'go 1.27 1.27.2'))
            $baked = InModuleScope CiRunner -Parameters @{ Recorded = $recorded; Found = @(ConvertTo-Entry 'go 1.27 1.27.3') } { Join-CiToolchain -Recorded $Recorded -Found $Found }
            Format-Entry $baked | Should -Be 'go 1.27.4, go 1.27.2'
        }
    }

    Context 'Get-CiToolchainArgument' {
        It 'gives each kind a build argument of its own, in the Dockerfile''s order' {
            $linter = [pscustomobject]@{ Tool = 'go:linter'; Line = '1.2.3'; Version = '1.2.3'; Sha256 = $h1; Url = 'example.com/cmd/linter' }
            $arguments = @(InModuleScope CiRunner -Parameters @{ Toolchain = @((ConvertTo-Entry 'go 1.27 1.27.4'), (ConvertTo-Entry 'go 1.27 1.27.5'), (ConvertTo-Entry 'module:Pester 5.9.1 5.9.1'), $linter) } {
                    Get-CiToolchainArgument -Toolchain $Toolchain
                })
            ($arguments | ForEach-Object { ($_ -split '=')[0] }) -join ',' | Should -Be 'TOOLCHAINS_MODULES,TOOLCHAINS_UV,TOOLCHAINS_PYTHON,TOOLCHAINS_DOTNET,TOOLCHAINS_GO,TOOLCHAINS_GOTOOLS,TOOLCHAINS_NODE'
            $arguments[0] | Should -Be "TOOLCHAINS_MODULES=module:Pester 5.9.1 5.9.1 $sum https://example.com/module:Pester-5.9.1.tar.gz"
            $arguments[4] | Should -Be "TOOLCHAINS_GO=go 1.27 1.27.4 $sum https://example.com/go-1.27.4.tar.gz;go 1.27 1.27.5 $sum https://example.com/go-1.27.5.tar.gz"
            $arguments[5] | Should -Be "TOOLCHAINS_GOTOOLS=go:linter 1.2.3 1.2.3 $h1 example.com/cmd/linter"
            $arguments[6] | Should -Be 'TOOLCHAINS_NODE='
        }
    }

    Context 'Find-CiNewestToolchain, with the publishers mocked' {
        BeforeAll {
            $web = @{}
            $webCalls = [System.Collections.Generic.List[string]]::new()
            $sdkBytes = [Text.Encoding]::UTF8.GetBytes('the SDK archive')
            Mock Invoke-CiWeb -ModuleName CiRunner {
                $webCalls.Add("$Uri$(if ($OutFile) { ' to a file' })")
                if ($OutFile) {
                    [IO.File]::WriteAllBytes($OutFile, $sdkBytes)
                    return
                }
                if (-not $web.ContainsKey($Uri)) {
                    throw "No answer for $Uri here."
                }
                $web[$Uri]
            }

            $web['https://go.dev/dl/?mode=json&include=all'] = ConvertTo-Json -Depth 5 @(
                @{ version = 'go1.28rc1'; stable = $false; files = @() }
                @{ version = 'go1.27.10'; stable = $true; files = @(
                        @{ filename = 'go1.27.10.src.tar.gz'; os = ''; arch = ''; kind = 'source'; sha256 = 'b' * 64 }
                        @{ filename = 'go1.27.10.darwin-amd64.tar.gz'; os = 'darwin'; arch = 'amd64'; kind = 'archive'; sha256 = 'c' * 64 }
                        @{ filename = 'go1.27.10.linux-amd64.tar.gz'; os = 'linux'; arch = 'amd64'; kind = 'archive'; sha256 = 'd' * 64 }
                    )
                }
                @{ version = 'go1.27.9'; stable = $true; files = @() }
                @{ version = 'go1.26.20'; stable = $true; files = @() }
            )
            $web['https://nodejs.org/dist/index.json'] = ConvertTo-Json @(
                @{ version = 'v27.0.0' }, @{ version = 'v26.15.0' }, @{ version = 'v26.9.1' }, @{ version = 'v26.14.0' }
            )
            $web['https://nodejs.org/dist/v26.15.0/SHASUMS256.txt'] = "$('e' * 64)  node-v26.15.0-linux-x64.tar.gz`n$('f' * 64)  node-v26.15.0-linux-x64.tar.xz`n"
            $pbs = 'https://github.com/astral-sh/python-build-standalone/releases/download/20261201'
            $web['https://raw.githubusercontent.com/astral-sh/uv/0.13.5/crates/uv-python-managed/download-metadata.json'] = ConvertTo-Json @{
                'cpython-3.14.10-linux-x86_64-gnu'              = @{ url = "$pbs/cpython-3.14.10%2B20261201-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz"; sha256 = '1' * 64 }
                'cpython-3.14.11+freethreaded-linux-x86_64-gnu' = @{ url = "$pbs/freethreaded.tar.gz"; sha256 = '2' * 64 }
                'cpython-3.14.11-linux-aarch64-gnu'             = @{ url = "$pbs/aarch64.tar.gz"; sha256 = '3' * 64 }
                'cpython-3.15.0-linux-x86_64-gnu'               = @{ url = "$pbs/3.15.tar.gz"; sha256 = '4' * 64 }
                'cpython-3.14.9-linux-x86_64-gnu'               = @{ url = "$pbs/3.14.9.tar.gz"; sha256 = '5' * 64 }
            }
            $sdkSha512 = [Convert]::ToHexString([Security.Cryptography.SHA512]::HashData($sdkBytes)).ToLowerInvariant()
            $sdkSha256 = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($sdkBytes)).ToLowerInvariant()
            $dotnetNotes = 'https://builds.dotnet.microsoft.com/dotnet/release-metadata/10.0/releases.json'
            # Microsoft's notes for a channel, the SDK's x64 archive with the given SHA-512.
            function Use-DotnetNote {
                param([string] $Sha512)
                $web[$dotnetNotes] = ConvertTo-Json -Depth 6 @{
                    'latest-sdk' = '10.0.405'
                    releases     = @(@{
                            sdks = @(@{
                                    version = '10.0.405'
                                    files   = @(
                                        @{ name = 'dotnet-sdk-linux-arm64.tar.gz'; rid = 'linux-arm64'; url = 'https://example.com/arm64.tar.gz'; hash = '0' * 128 }
                                        @{ name = 'dotnet-sdk-linux-x64.tar.gz'; rid = 'linux-x64'; url = 'https://example.com/dotnet-sdk-10.0.405-linux-x64.tar.gz'; hash = $Sha512 }
                                    )
                                })
                        })
                }
            }

            # The entry found for one recorded, or what it threw.
            function Find-Newest {
                param([pscustomobject] $Entry)
                $webCalls.Clear()
                try {
                    InModuleScope CiRunner -Parameters @{ Entry = $Entry } { Find-CiNewestToolchain -Entry $Entry -UvVersion '0.13.5' }
                } catch {
                    "$_"
                }
            }
        }

        It 'finds Go''s newest stable release of the line, and its Linux x64 archive' {
            $found = Find-Newest (ConvertTo-Entry 'go 1.27 1.27.4')
            "$($found.Version) $($found.Sha256) $($found.Url)" | Should -Be "1.27.10 $('d' * 64) https://go.dev/dl/go1.27.10.linux-amd64.tar.gz"
        }

        It 'finds Node''s newest release of the line, and its .tar.xz''s sum' {
            $found = Find-Newest (ConvertTo-Entry 'node 26 26.14.0')
            "$($found.Version) $($found.Sha256) $($found.Url)" | Should -Be "26.15.0 $('f' * 64) https://nodejs.org/dist/v26.15.0/node-v26.15.0-linux-x64.tar.xz"
        }

        It 'finds the newest Python of the line the recorded uv installs, no free-threaded or other build' {
            $found = Find-Newest (ConvertTo-Entry 'python 3.14 3.14.9')
            "$($found.Version) $($found.Sha256)" | Should -Be "3.14.10 $('1' * 64)"
            $found.Url | Should -BeLike '*/cpython-3.14.10%2B20261201-x86_64-unknown-linux-gnu-install_only_stripped.tar.gz'
        }

        It 'checks a newer .NET SDK''s SHA-512 on its download, and records its SHA-256' {
            Use-DotnetNote -Sha512 $sdkSha512
            $found = Find-Newest (ConvertTo-Entry 'dotnet 10.0 10.0.404')
            "$($found.Version) $($found.Sha256) $($found.Url)" | Should -Be "10.0.405 $sdkSha256 https://example.com/dotnet-sdk-10.0.405-linux-x64.tar.gz"
            $webCalls -join ' | ' | Should -Be "$dotnetNotes | https://example.com/dotnet-sdk-10.0.405-linux-x64.tar.gz to a file"
        }

        It 'refuses a .NET SDK whose download has another SHA-512, and leaves no download behind' {
            Use-DotnetNote -Sha512 ('9' * 128)
            Find-Newest (ConvertTo-Entry 'dotnet 10.0 10.0.404') | Should -Match "The \.NET SDK 10\.0\.405's archive has the SHA-512 $sdkSha512, not the 9{128}"
            Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'dotnet-sdk-10.0.405-*' | Should -BeNullOrEmpty
        }

        It 'gives the recorded entry, downloading nothing, when the newest is no newer' {
            Use-DotnetNote -Sha512 $sdkSha512
            $entry = ConvertTo-Entry 'dotnet 10.0 10.0.405'
            Find-Newest $entry | Should -Be $entry
            $webCalls -join ' | ' | Should -Be $dotnetNotes
        }

        It 'gives a pinned line''s entry, asking nothing' {
            $entry = ConvertTo-Entry 'uv 0.13.5 0.13.5'
            Find-Newest $entry | Should -Be $entry
            $webCalls | Should -BeNullOrEmpty
        }

        It 'fails for a line with no release' {
            Find-Newest (ConvertTo-Entry 'go 1.29 1.29.0') | Should -Match 'go\.dev lists no stable Go of the 1\.29 line'
        }

        It 'refuses a newest release whose <What> ends in a newline' -ForEach @(
            @{ What = 'URL'; Url = "{pbs}/3.14.12.tar.gz`n"; Sha256 = '6' * 64 }
            @{ What = 'SHA-256'; Url = '{pbs}/3.14.12.tar.gz'; Sha256 = "$('6' * 64)`n" }
        ) {
            $listUrl = 'https://raw.githubusercontent.com/astral-sh/uv/0.13.5/crates/uv-python-managed/download-metadata.json'
            $list = $web[$listUrl]
            try {
                $web[$listUrl] = ConvertTo-Json @{ 'cpython-3.14.12-linux-x86_64-gnu' = @{ url = $Url -replace '\{pbs\}', $pbs; sha256 = $Sha256 } }
                Find-Newest (ConvertTo-Entry 'python 3.14 3.14.9') | Should -Match "(?s)The newest python, 3\.14\.12, comes with the SHA-256 .* which aren't one"
            } finally {
                $web[$listUrl] = $list
            }
        }

        It 'finds one entry a line, from its newest recorded version, a Python by the recorded uv' {
            $asked = [System.Collections.Generic.List[string]]::new()
            Mock Find-CiNewestToolchain -ModuleName CiRunner { $asked.Add("$($Entry.Tool) $($Entry.Version) uv=$UvVersion"); $Entry }
            $recorded = @((ConvertTo-Entry 'go 1.27 1.27.2'), (ConvertTo-Entry 'go 1.27 1.27.4'), (ConvertTo-Entry 'uv 0.13.5 0.13.5'), (ConvertTo-Entry 'python 3.14 3.14.9'))
            $found = @(InModuleScope CiRunner -Parameters @{ Recorded = $recorded } { Find-CiToolchain -Recorded $Recorded })
            $asked -join ', ' | Should -Be 'go 1.27.4 uv=0.13.5, uv 0.13.5 uv=0.13.5, python 3.14.9 uv=0.13.5'
            $found | Should -HaveCount 3
        }
    }

    Context 'Get-CiToolchain and Update-CiToolchain, with the refresh''s finds and the build mocked' {
        BeforeAll {
            $recordedPath = Join-Path $scratch 'recorded-toolchains.txt'
            $foundPath = Join-Path $scratch 'found-toolchains.txt'
            $paths = InModuleScope CiRunner { @($script:ToolchainPath, $script:FoundPath) }
            InModuleScope CiRunner -Parameters @{ Recorded = $recordedPath; Found = $foundPath } {
                $script:ToolchainPath = $Recorded
                $script:FoundPath = $Found
            }
            Set-Content -LiteralPath $recordedPath -Value "go 1.27 1.27.4 $sum https://example.com/go-1.27.4.tar.gz`nnode 26 26.14.0 $sum https://example.com/node-26.14.0.tar.gz"
            $log = Join-Path $logDir 'supervisor.log'
            $scene = @{ Found = @(); BuildFails = $false }
            $built = [System.Collections.Generic.List[string]]::new()
            Mock Find-CiToolchain -ModuleName CiRunner { $scene.Found }
            Mock Update-CiImage -ModuleName CiRunner {
                $built.Add((Format-Entry $Toolchain))
                if ($scene.BuildFails) {
                    throw 'The new ci-runner:2.0-abc failed its check (exit 1).'
                }
                [pscustomobject]@{ Job = 'ci-runner:2.0-abc'; Scaler = 'ci-scaler:def' }
            }
            $release = [pscustomobject]@{ Version = '2.0'; Sha256 = $sum }

            # Refreshes with the scene's finds from what Get-CiToolchain gives now; returns
            # the result, or what it threw, and what supervisor.log took.
            function Invoke-Refresh {
                param([object[]] $Found, [switch] $BuildFails)
                $built.Clear()
                $scene.Found = $Found
                $scene.BuildFails = [bool] $BuildFails
                Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
                $result = try {
                    InModuleScope CiRunner -Parameters @{ Release = $release } {
                        Update-CiToolchain -Distro 'ci-runner' -Release $Release -Current (Get-CiToolchain)
                    } 6>$null
                } catch {
                    "$_"
                }
                [pscustomobject]@{ Result = $result; Noted = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue) -join ' | ' }
            }
        }

        AfterAll {
            InModuleScope CiRunner -Parameters @{ Paths = $paths } {
                $script:ToolchainPath, $script:FoundPath = $Paths
            }
        }

        BeforeEach {
            Remove-Item -LiteralPath $foundPath -ErrorAction SilentlyContinue
        }

        It 'bakes the recorded versions alone before any refresh' {
            $toolchain = InModuleScope CiRunner { Get-CiToolchain }
            Format-Entry $toolchain.Baked | Should -Be 'go 1.27.4, node 26.14.0'
            $toolchain.Refreshed | Should -BeNullOrEmpty
        }

        It 'builds with a newer release beside the recorded, then records it and notes what moved' {
            $run = Invoke-Refresh -Found @((ConvertTo-Entry 'go 1.27 1.27.5'), (ConvertTo-Entry 'node 26 26.14.0'))
            $built -join ' / ' | Should -Be 'go 1.27.4, go 1.27.5, node 26.14.0'
            Format-Entry $run.Result.Toolchain.Baked | Should -Be 'go 1.27.4, go 1.27.5, node 26.14.0'
            $run.Result.Images.Job | Should -Be 'ci-runner:2.0-abc'
            $run.Noted | Should -Match 'The toolchain refresh moved go 1\.27\.4 to 1\.27\.5; new jobs start on ci-runner:2\.0-abc\.'
            $toolchain = InModuleScope CiRunner { Get-CiToolchain }
            Format-Entry $toolchain.Found | Should -Be 'go 1.27.5, node 26.14.0'
            Format-Entry $toolchain.Baked | Should -Be 'go 1.27.4, go 1.27.5, node 26.14.0'
            $toolchain.Refreshed | Should -Not -BeNullOrEmpty
        }

        It 'notes a refresh that found nothing newer, and records it' {
            $run = Invoke-Refresh -Found @((ConvertTo-Entry 'go 1.27 1.27.4'), (ConvertTo-Entry 'node 26 26.14.0'))
            $run.Noted | Should -Match 'found no newer release of any line'
            $foundPath | Should -Exist
        }

        It 'records nothing when the build fails, and throws' {
            $run = Invoke-Refresh -Found @((ConvertTo-Entry 'go 1.27 1.27.5'), (ConvertTo-Entry 'node 26 26.14.0')) -BuildFails
            $run.Result | Should -Match 'failed its check'
            $foundPath | Should -Not -Exist
            $run.Noted | Should -Not -Match 'moved'
        }

        It 'passes over a record of the refresh it can''t read, noting it' {
            Set-Content -LiteralPath $foundPath -Value 'go 1.27 not-a-version'
            Remove-Item -LiteralPath $log -ErrorAction SilentlyContinue
            $toolchain = InModuleScope CiRunner { Get-CiToolchain } 6>$null
            Format-Entry $toolchain.Baked | Should -Be 'go 1.27.4, node 26.14.0'
            (Get-Content -LiteralPath $log -Raw) | Should -Match 'Passing over the toolchains the last refresh found'
        }
    }
}

Describe 'The upkeep''s schedule' {
    BeforeAll {
        # The last upkeep began at $t0, and each case's times are hours after it.
        $t0 = [datetime]::new(2026, 12, 1, 9, 0, 0)
    }

    Context 'Get-CiUpkeepSchedule' {
        It '<Name>' -ForEach @(
            @{
                Name = 'a start with no record refreshes at once, with the first upkeep'
                Refreshed = $null; Failed = $false; At = 0
                Want = @{ Upkeep = $true; Refresh = $true; RefreshAt = 0 }
            }
            @{
                Name = 'a start a week after the last refresh refreshes at once'
                Refreshed = -170; Failed = $false; At = 0
                Want = @{ Upkeep = $true; Refresh = $true; RefreshAt = -2 }
            }
            @{
                Name = 'a start a day after the last refresh waits six hours for the upkeep and six days for the refresh'
                Refreshed = -24; Failed = $false; At = 0
                Want = @{ Upkeep = $false; Refresh = $false; UpkeepAt = 6; RefreshAt = 144 }
            }
            @{
                Name = 'the next upkeep comes six hours after the last, without the refresh'
                Refreshed = -24; Failed = $false; At = 6
                Want = @{ Upkeep = $true; Refresh = $false }
            }
            @{
                Name = 'a refresh that comes due between two upkeeps brings one'
                Refreshed = -166; Failed = $false; At = 2
                Want = @{ Upkeep = $true; Refresh = $true; UpkeepAt = 2; RefreshAt = 2 }
            }
            @{
                Name = 'a refresh that passed moves to the next week'
                Refreshed = 0.5; Failed = $false; At = 6
                Want = @{ Upkeep = $true; Refresh = $false; RefreshAt = 168.5 }
            }
            @{
                Name = 'a refresh that passed moves to the next week, though the upkeep failed after it'
                Refreshed = 0.5; Failed = $true; At = 6
                Want = @{ Upkeep = $true; Refresh = $false; RefreshAt = 168.5 }
            }
            @{
                Name = 'a refresh that failed waits six hours, not a week'
                Refreshed = -200; Failed = $true; At = 5.9
                Want = @{ Upkeep = $false; Refresh = $false; UpkeepAt = 6; RefreshAt = 6 }
            }
            @{
                Name = 'a refresh that failed is tried again six hours later'
                Refreshed = -200; Failed = $true; At = 6
                Want = @{ Upkeep = $true; Refresh = $true }
            }
            @{
                Name = 'a first run whose upkeep failed before the refresh tries neither again within six hours'
                Refreshed = $null; Failed = $true; At = 0.01
                Want = @{ Upkeep = $false; Refresh = $false; UpkeepAt = 6; RefreshAt = 6 }
            }
            @{
                Name = 'an upkeep that failed holds back a refresh that comes due before the next'
                Refreshed = -166; Failed = $true; At = 2
                Want = @{ Upkeep = $false; Refresh = $false; RefreshAt = 6 }
            }
        ) {
            $refreshedAt = if ($null -ne $Refreshed) { $t0.AddHours($Refreshed) }
            $schedule = InModuleScope CiRunner -Parameters @{ Now = $t0.AddHours($At); LastUpkeep = $t0; RefreshedAt = $refreshedAt; Failed = $Failed } {
                Get-CiUpkeepSchedule -Now $Now -LastUpkeep $LastUpkeep -Refreshed $RefreshedAt -Failed:$Failed
            }
            $got = @{
                Upkeep    = $schedule.Upkeep
                Refresh   = $schedule.Refresh
                UpkeepAt  = ($schedule.UpkeepAt - $t0).TotalHours
                RefreshAt = ($schedule.RefreshAt - $t0).TotalHours
            }
            $keys = $Want.Keys | Sort-Object
            ($keys | ForEach-Object { "$_=$($got[$_])" }) -join ' ' | Should -Be (($keys | ForEach-Object { "$_=$($Want[$_])" }) -join ' ')
        }
    }

    Context 'Start-CiRunner''s loop, with everything it calls mocked and a clock each pass moves on' {
        BeforeAll {
            $loopConfig = Join-Path $scratch 'loop-runners.psd1'
            Set-Content -LiteralPath $loopConfig -Value "@{`n    Owner = 'owner'`n    Repos = @('app')`n    IdleMinutes = 10`n}"
            $log = Join-Path $logDir 'supervisor.log'
            $wantedFile = & $module { $script:WantedPath }
            $stopping = & $module { $script:StoppingPath }
            $clock = @{ Now = $t0 }
            $scene = @{ Refreshed = $null; Until = $t0; CacheFails = $false; RefreshFails = $false }
            $upkeeps = [System.Collections.Generic.List[datetime]]::new()
            $refreshes = [System.Collections.Generic.List[datetime]]::new()
            $loopImages = [pscustomobject]@{ Job = 'ci-runner:2.0-abc'; Scaler = 'ci-scaler:def' }

            # The clock stands still within a pass and moves ten minutes on with the sleep
            # after it. A job runs until the scene's Until, and the loop stops itself ten idle
            # minutes later.
            Mock Get-Date -ModuleName CiRunner { $clock.Now }
            Mock Start-Sleep -ModuleName CiRunner { $clock.Now = $clock.Now.AddMinutes(10) }
            Mock Test-CiJobRunning -ModuleName CiRunner { $clock.Now -lt $scene.Until }
            # The start and each upkeep begin with Limit-CiCache; with CacheFails, every
            # upkeep fails there, but not the start.
            Mock Limit-CiCache -ModuleName CiRunner {
                $upkeeps.Add($clock.Now)
                if ($scene.CacheFails -and $upkeeps.Count -gt 1) {
                    throw 'du timed out.'
                }
            }
            Mock Update-CiToolchain -ModuleName CiRunner {
                $refreshes.Add($clock.Now)
                if ($scene.RefreshFails) {
                    throw 'go.dev didn''t answer.'
                }
                [pscustomobject]@{ Toolchain = [pscustomobject]@{ Baked = @('go 1.27.5'); Refreshed = $clock.Now }; Images = $loopImages }
            }
            Mock Get-CiToolchain -ModuleName CiRunner { [pscustomobject]@{ Baked = @('go 1.27.4'); Refreshed = $scene.Refreshed } }
            Mock Get-CiRunnerRelease -ModuleName CiRunner { [pscustomobject]@{ Version = '2.0'; Sha256 = 'a' * 64 } }
            Mock Update-CiImage -ModuleName CiRunner { $loopImages }
            Mock Set-CiLimit -ModuleName CiRunner { [pscustomobject]@{ MaxJobs = 1; Cpus = 2; AllowedCpus = '0-1'; Memory = 2GB; JobCpus = 2 } }
            Mock Start-ThreadJob -ModuleName CiRunner { [pscustomobject]@{ State = 'Running' } }
            Mock Remove-Job -ModuleName CiRunner -RemoveParameterType Job { }
            foreach ($name in 'Get-CiLoop', 'Get-CiUnsafeRepo', 'Wait-CiDocker', 'Set-CiFirewall', 'Remove-CiGitHubRunner', 'Get-CiScalerSetting', 'Invoke-CiDistro', 'Limit-CiPageCache', 'Stop-CiScaler') {
                Mock $name -ModuleName CiRunner { }
            }

            # Whether the mark of an idle stop was there as the stop ran.
            $marked = [System.Collections.Generic.List[bool]]::new()
            Mock Stop-CiStack -ModuleName CiRunner { $marked.Add((Test-Path -LiteralPath $stopping)) }

            # Runs the loop from $t0, with a job running until -Until hours and a start asked
            # for at -Wanted, until it stops itself; returns the hours at which each upkeep
            # after the start's own and each refresh began, the hour it ended, and what
            # supervisor.log took.
            function Invoke-Loop {
                param([double] $Until, [AllowNull()] $Refreshed, [switch] $CacheFails, [switch] $RefreshFails, [AllowNull()] $Wanted)
                $clock.Now = $t0
                $scene.Until = $t0.AddHours($Until)
                $scene.Refreshed = if ($null -ne $Refreshed) { $t0.AddHours($Refreshed) }
                $scene.CacheFails = [bool] $CacheFails
                $scene.RefreshFails = [bool] $RefreshFails
                $upkeeps.Clear()
                $refreshes.Clear()
                $marked.Clear()
                Remove-Item -LiteralPath $log, $wantedFile -ErrorAction SilentlyContinue
                if ($null -ne $Wanted) {
                    Set-Content -LiteralPath $wantedFile -Value 'a start'
                    (Get-Item -LiteralPath $wantedFile).LastWriteTime = $t0.AddHours($Wanted)
                }
                # The loop sets the console's output encoding, for the scaler's log.
                $encoding = [Console]::OutputEncoding
                try {
                    Start-CiRunner -ConfigPath $loopConfig 6>$null
                } finally {
                    [Console]::OutputEncoding = $encoding
                }
                $hours = { param($Times) @($Times | ForEach-Object { ($_ - $t0).TotalHours }) -join ', ' }
                [pscustomobject]@{
                    Upkeeps   = & $hours @($upkeeps | Select-Object -Skip 1)
                    Refreshes = & $hours $refreshes
                    Ended     = [math]::Round(($clock.Now - $t0).TotalHours, 2)
                    Noted     = @(Get-Content -LiteralPath $log -ErrorAction SilentlyContinue) -join ' | '
                }
            }
        }

        It 'tries neither again for six hours after an upkeep that failed before a due refresh' {
            $run = Invoke-Loop -Until 12.1 -CacheFails
            $run.Upkeeps | Should -Be '0, 6, 12'
            $run.Refreshes | Should -BeNullOrEmpty
            $run.Noted | Should -Match 'Upkeep failed, trying again in six hours: du timed out'
        }

        It 'tries a refresh that failed again six hours later' {
            $run = Invoke-Loop -Until 12.1 -RefreshFails
            $run.Refreshes | Should -Be '0, 6, 12'
            $run.Upkeeps | Should -Be '0, 6, 12'
            $run.Noted | Should -Match 'The toolchain refresh failed, so the image keeps the toolchains it has; trying again in six hours: go\.dev'
        }

        It 'refreshes once that week, with an upkeep every six hours' {
            $run = Invoke-Loop -Until 12.1
            $run.Refreshes | Should -Be '0'
            $run.Upkeeps | Should -Be '0, 6, 12'
        }

        It 'brings an upkeep with a refresh that comes due between two' {
            $run = Invoke-Loop -Until 12.1 -Refreshed (3 - 168)
            $run.Refreshes | Should -Be '3'
            $run.Upkeeps | Should -Be '3, 9'
        }

        It 'stops itself ten idle minutes after the last job, marking the stop while it runs' {
            # A mark a killed loop left is cleared as this one starts.
            Set-Content -LiteralPath $stopping -Value '1'
            $run = Invoke-Loop -Until 1
            $run.Ended | Should -Be 1
            $run.Noted | Should -Match 'No job has run for 10 minutes, so the runners are stopping'
            $marked | Should -Be $true
            Test-Path -LiteralPath $stopping | Should -BeFalse
        }

        It 'stays up another ten minutes after a start asked for while it runs' {
            (Invoke-Loop -Until 1 -Wanted 2).Ended | Should -Be 2.17
        }

        It 'passes over a start asked for before the last job' {
            (Invoke-Loop -Until 1 -Wanted 0.5).Ended | Should -Be 1
        }
    }
}

Describe 'Wait-CiIdleStop' {
    BeforeAll {
        # The task is never this machine's own, and Linux has no such command to mock.
        & $module { function script:Get-ScheduledTask { throw 'Get-ScheduledTask has no mock here.' } }
        $wantedFile = & $module { $script:WantedPath }
        $stopping = & $module { $script:StoppingPath }
        # What each second waited does, in turn: the last answer holds for every one after.
        $scene = @{ Steps = @(); At = 0; Now = [datetime]::new(2026, 12, 1, 10, 0, 0); Loop = $null; Task = 'Running' }
        Mock Get-Date -ModuleName CiRunner { $scene.Now }
        Mock Start-Sleep -ModuleName CiRunner {
            $scene.Now = $scene.Now.AddSeconds($Seconds)
            if ($scene.At -lt $scene.Steps.Count) {
                & $scene.Steps[$scene.At]
            }
            $scene.At++
        }
        Mock Get-CiLoop -ModuleName CiRunner { $scene.Loop }
        Mock Get-ScheduledTask -ModuleName CiRunner { [pscustomobject]@{ State = $scene.Task } }
    }

    BeforeEach {
        Remove-Item -LiteralPath $wantedFile, $stopping -ErrorAction SilentlyContinue
        $scene.Steps = @()
        $scene.At = 0
        $scene.Loop = [pscustomobject]@{ Id = 1 }
        $scene.Task = 'Running'
    }

    AfterAll {
        Remove-Item -LiteralPath $wantedFile, $stopping -ErrorAction SilentlyContinue
        & $module { Remove-Item -LiteralPath Function:script:Get-ScheduledTask -ErrorAction SilentlyContinue }
    }

    It 'notes the start and says the runners are running, waiting for nothing' {
        Wait-CiIdleStop | Should -BeTrue
        Test-Path -LiteralPath $wantedFile | Should -BeTrue
        $scene.At | Should -Be 0
    }

    It 'waits out a stop that has begun until its task has ended, and says they stopped' {
        Set-Content -LiteralPath $stopping -Value '1'
        $scene.Steps = { }, { $scene.Loop = $null; Remove-Item -LiteralPath $stopping }, { $scene.Task = 'Ready' }
        Wait-CiIdleStop 6>$null | Should -BeFalse
        $scene.At | Should -Be 3
    }

    It 'says they are running when the loop calls the stop off' {
        Set-Content -LiteralPath $stopping -Value '1'
        $scene.Steps = , { Remove-Item -LiteralPath $stopping }
        Wait-CiIdleStop 6>$null | Should -BeTrue
        $scene.At | Should -Be 1
    }

    It 'fails when the stop never ends' {
        Set-Content -LiteralPath $stopping -Value '1'
        { Wait-CiIdleStop -TimeoutSeconds 5 6>$null } | Should -Throw 'The runners were still stopping after 5 s; task shared:runner:stop ends them*'
        $scene.At | Should -Be 5
    }
}
