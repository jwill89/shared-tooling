#Requires -Version 7.6

# Self-hosted GitHub Actions runners on this Windows machine: each job of each repo in the
# config runs in a fresh container in a WSL distro of its own, started when GitHub assigns
# the job and removed when it ends. runner/README.md says how the parts fit.

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

Add-Type -AssemblyName System.Formats.Tar

# Not under AppData: a packaged app's processes (a terminal inside one, say) read and write
# their own copy of AppData, so the sign-in task and such a terminal would each see files
# the other can't.
$script:StateDir = Join-Path $env:USERPROFILE '.ci-runner'
$script:DefaultConfigPath = Join-Path $script:StateDir 'runners.psd1'
$script:PidPath = Join-Path $script:StateDir 'supervisor.pid'
# Written by each start asked for while the runners run (Wait-CiIdleStop), whose time the
# loop counts as a job's; and there while the loop is stopping itself for want of jobs.
$script:WantedPath = Join-Path $script:StateDir 'supervisor.wanted'
$script:StoppingPath = Join-Path $script:StateDir 'supervisor.stopping'
# The limits the last start set (Set-CiLimit), which task shared:ci:share reads.
$script:LimitsPath = Join-Path $script:StateDir 'limits.json'
$script:LogDir = Join-Path $script:StateDir 'logs'
# The scalers' own GitHub token, encrypted for this Windows account (Set-CiToken).
$script:TokenPath = Join-Path $script:StateDir 'github-token.json'
$script:TaskName = 'CI runners'
$script:JobImage = 'ci-runner'
$script:ScalerImage = 'ci-scaler'
$script:ScalerContainer = 'ci-scaler'
# The label the scaler puts on every job container (scaler/repo.go).
$script:JobLabel = 'ci-runner.job'
# The systemd slice every job's container runs in, whose limits the jobs share.
$script:Slice = 'ci.slice'
# Where a job with Docker access keeps its work folder in the distro, at the same path in
# its container, so a path it hands `docker run -v` means the same to Docker.
$script:WorkRoot = '/var/lib/ci-work'
# The start of each repo's Docker volume of download and build caches, ci-cache-<repo>,
# which its Linux jobs mount at /ci-cache; and the one volume all the repos shared before.
$script:CacheVolume = 'ci-cache'
# The Docker volume of npm's downloads, which every repo's lockfile installs share (/ci-npm).
$script:NpmVolume = 'ci-npm'
# Where firewall.sh is in the distro, which keeps every container off the private networks.
$script:FirewallPath = '/usr/local/sbin/ci-firewall'
# The Windows runners: the runner release they copy for each job, each job's copy, their
# own Go and tool caches, the scaler's build, and the file that stops it.
$script:WindowsDir = Join-Path $script:StateDir 'windows'
$script:WindowsStop = Join-Path $script:StateDir 'windows.stop'
# The exit code of a command killed for running past its time limit, as timeout(1) has it.
$script:TimeoutExit = 124
# The toolchains the job image bakes (toolchains.txt); the newest release of each of their
# lines that the refresh last found, which the image bakes beside them; and how many days
# pass before the refresh looks again.
$script:ToolchainPath = Join-Path $PSScriptRoot 'toolchains.txt'
$script:FoundPath = Join-Path $script:StateDir 'toolchains.txt'
$script:RefreshDays = 7
# How many hours pass from one of the loop's upkeeps to the next, whether it passed or
# failed, the refresh's failure included (Get-CiUpkeepSchedule).
$script:UpkeepHours = 6
# Where toolchains.sh is in the job image, which checks a new image before any job gets it.
$script:ToolchainScript = '/opt/ci-runner/toolchains.sh'

#region Private helpers

function Write-CiLog {
    param([Parameter(Mandatory)] [string] $Message)
    $line = '{0:yyyy-MM-dd HH:mm:ss} {1}' -f (Get-Date), $Message
    Add-Content -LiteralPath (Join-Path $script:LogDir 'supervisor.log') -Value $line
    Write-Information $line -InformationAction Continue
}

function Read-CiConfig {
    param([Parameter(Mandatory)] [string] $Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        throw "No runner config at $Path. Copy runner/runners.example.psd1 there and list the repos."
    }
    $config = Import-PowerShellDataFile -LiteralPath $Path
    foreach ($key in 'Owner', 'Repos') {
        if (-not $config[$key]) {
            throw "The runner config at $Path has no $key."
        }
    }
    if ($config.Repos -is [System.Collections.IDictionary]) {
        throw "The runner config at $Path gives Repos as a table of slots. It is a list of names now, such as @('app', 'site'): a repo runs as many jobs at once as MaxJobs allows."
    }
    $defaults = @{
        Distro         = 'ci-runner'
        Name           = 'wsl'
        JobMemory      = '8g'
        DockerRepos    = @()
        WindowsRepos   = @()
        WindowsMaxJobs = 1
        CacheSize      = '30g'
        IdleMinutes    = 60
    }
    foreach ($key in $defaults.Keys) {
        if (-not $config.ContainsKey($key)) {
            $config[$key] = $defaults[$key]
        }
    }
    $config.Repos = @($config.Repos)
    $config.DockerRepos = @($config.DockerRepos)
    $config.WindowsRepos = @($config.WindowsRepos)
    foreach ($key in 'DockerRepos', 'WindowsRepos') {
        foreach ($repo in $config[$key]) {
            if ($repo -notin $config.Repos) { throw "The config's $key names '$repo', which isn't in its Repos." }
        }
    }
    if ($config.WindowsMaxJobs -isnot [int] -or $config.WindowsMaxJobs -lt 1) { throw "The config's WindowsMaxJobs '$($config.WindowsMaxJobs)' isn't a whole number of 1 or more." }
    if ($config.IdleMinutes -isnot [int] -or $config.IdleMinutes -lt 0) { throw "The config's IdleMinutes '$($config.IdleMinutes)' isn't a whole number of 0 or more." }
    # Every value reaches a command line, an API path or a limit, so each is held to a plain shape.
    if ($config.Owner -notmatch '^[A-Za-z0-9-]+$') { throw "The config's Owner '$($config.Owner)' isn't an account name." }
    if ($config.Distro -notmatch '^[A-Za-z0-9._-]+$') { throw "The config's Distro '$($config.Distro)' isn't a distro name." }
    if ($config.Name -notmatch '^[a-z0-9][a-z0-9-]{0,39}$') { throw "The config's Name '$($config.Name)' may hold only a-z, 0-9 and -, up to 40 of them." }
    # The Windows scale set's name is Name-windows, which the scaler holds to 40 too.
    if ($config.WindowsRepos -and $config.Name.Length -gt 32) { throw "The config's Name '$($config.Name)' may be at most 32 long with WindowsRepos, since the Windows runners' name adds -windows to it." }
    # So is the Docker jobs' scale set's, Name-docker.
    if ($config.DockerRepos -and $config.Name.Length -gt 33) { throw "The config's Name '$($config.Name)' may be at most 33 long with DockerRepos, since the Docker jobs' runners' name adds -docker to it." }
    if ($config.JobMemory -notmatch '^\d+[mg]$') { throw "The config's JobMemory '$($config.JobMemory)' isn't a size such as 8g." }
    if ($config.CacheSize -notmatch '^\d+[mg]$') { throw "The config's CacheSize '$($config.CacheSize)' isn't a size such as 30g." }
    if ($config.ContainsKey('Memory') -and $config.Memory -notmatch '^\d+[mg]$') { throw "The config's Memory '$($config.Memory)' isn't a size such as 12g." }
    foreach ($key in 'MaxJobs', 'Cpus', 'JobCpus') {
        if ($config.ContainsKey($key) -and ($config[$key] -isnot [int] -or $config[$key] -lt 1)) { throw "The config's $key '$($config[$key])' isn't a whole number of 1 or more." }
    }
    foreach ($repo in $config.Repos) {
        if ($repo -notmatch '^[A-Za-z0-9._-]+$') { throw "The config's repo '$repo' isn't a repo name." }
    }
    if (@($config.Repos | Sort-Object -Unique).Count -ne $config.Repos.Count) {
        throw 'The config lists a repo twice.'
    }
    return $config
}

function ConvertTo-CiByte {
    param([Parameter(Mandatory)] [string] $Size)
    $number = [long] $Size.Substring(0, $Size.Length - 1)
    if ($Size.EndsWith('g')) {
        return $number * 1GB
    }
    return $number * 1MB
}

function Invoke-CiProcess {
    # Runs a program with each argument passed as it is, and returns its output as lines,
    # standard error's after standard output's, with $LASTEXITCODE set to its exit code.
    # -InputText goes to its standard input, which is otherwise closed at once. One still
    # running after -TimeoutSeconds is killed with every process it started, and ends with
    # $LASTEXITCODE $script:TimeoutExit.
    param(
        [Parameter(Mandatory)] [string] $FilePath,
        [string[]] $ArgumentList = @(),
        [string] $InputText,
        [Parameter(Mandatory)] [ValidateRange(1, 86400)] [int] $TimeoutSeconds
    )
    $utf8 = [Text.UTF8Encoding]::new($false)
    $start = [Diagnostics.ProcessStartInfo]::new($FilePath)
    foreach ($argument in $ArgumentList) {
        $start.ArgumentList.Add($argument)
    }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardInputEncoding = $utf8
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    $limit = [long] $TimeoutSeconds * 1000
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $process = [Diagnostics.Process]::Start($start)
    try {
        # Both read as they come, so a full pipe never stalls the program.
        $reads = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
        $fed = $true
        if ($PSBoundParameters.ContainsKey('InputText')) {
            # Written in the background: a program that doesn't read would otherwise hold
            # this write, and the time limit with it, once the pipe's buffer is full.
            $bytes = $utf8.GetBytes($InputText + "`n")
            $write = $process.StandardInput.BaseStream.WriteAsync($bytes, 0, $bytes.Length)
            try {
                $fed = $write.Wait([Math]::Max(0, $limit - $clock.ElapsedMilliseconds))
            } catch {
                Write-Verbose "$FilePath closed its input before reading all of it: $_"
            }
        }
        if ($fed) {
            try {
                $process.StandardInput.Close()
            } catch {
                Write-Verbose "$FilePath closed its input first: $_"
            }
        }
        $exited = $fed -and $process.WaitForExit([int] [Math]::Max(0, $limit - $clock.ElapsedMilliseconds))
        if (-not $exited) {
            try {
                $process.Kill($true)
            } catch {
                Write-Verbose "$FilePath ended as its time ran out: $_"
            }
            $process.WaitForExit(10000) | Out-Null
        }
        # A process that outlived the kill can hold the pipes open; its output is then lost.
        $texts = foreach ($read in $reads) {
            if ($read.Wait(5000)) { $read.Result }
        }
        $code = if ($exited) { $process.ExitCode } else { $script:TimeoutExit }
    } finally {
        $process.Dispose()
    }
    # As PowerShell runs a native command, so the callers read it the same way.
    Set-Variable -Name LASTEXITCODE -Value $code -Scope Global
    foreach ($text in $texts) {
        if ($text) {
            # wsl.exe writes its own messages in UTF-16, whose NULs go.
            ($text -replace '\r?\n\z', '' -replace "`0", '') -split '\r?\n'
        }
    }
}

function Invoke-CiDistro {
    # Runs a command as root in the distro, with no shell between, and returns its output;
    # throws with that output when it fails. -InputText goes to its standard input. A call
    # still running after -TimeoutSeconds is killed and fails, with $LASTEXITCODE
    # $script:TimeoutExit: a distro WSL lists as running can stop answering, and nothing
    # sent to it would then ever return.
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [Parameter(Mandatory)] [string[]] $Command,
        [string] $InputText,
        [ValidateRange(1, 86400)] [int] $TimeoutSeconds = 120,
        [switch] $AllowFailure
    )
    $run = @{ FilePath = 'wsl.exe'; ArgumentList = @('-d', $Distro, '-u', 'root', '--exec') + $Command; TimeoutSeconds = $TimeoutSeconds }
    if ($PSBoundParameters.ContainsKey('InputText')) {
        $run.InputText = $InputText
    }
    $output = Invoke-CiProcess @run
    if ($LASTEXITCODE -ne 0 -and -not $AllowFailure) {
        if ($LASTEXITCODE -eq $script:TimeoutExit) {
            $said = if ($output) { ":`n$($output -join "`n")" } else { '.' }
            throw "'$($Command -join ' ')' didn't finish within $TimeoutSeconds s in the $Distro distro, so it was stopped$said"
        }
        throw "'$($Command -join ' ')' failed in the $Distro distro (exit $LASTEXITCODE):`n$($output -join "`n")"
    }
    return $output
}

function Test-CiDistroAnswer {
    # Whether the distro runs a command within -TimeoutSeconds, starting it if it isn't
    # running. WSL can list a distro as running that never ran its init, and nothing sent
    # to it then returns.
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [int] $TimeoutSeconds = 30
    )
    Invoke-CiDistro -Distro $Distro -Command 'true' -TimeoutSeconds $TimeoutSeconds -AllowFailure | Out-Null
    return $LASTEXITCODE -eq 0
}

function Stop-CiDistro {
    # Shuts the distro down, ending everything running in it.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string] $Distro)
    if ($PSCmdlet.ShouldProcess($Distro, 'Shut the distro down')) {
        $output = Invoke-CiProcess -FilePath 'wsl.exe' -ArgumentList '--terminate', $Distro -TimeoutSeconds 60
        if ($LASTEXITCODE -ne 0) {
            throw "Couldn't shut the $Distro distro down (exit $LASTEXITCODE): $($output -join ' ')"
        }
    }
}

function Wait-CiDistro {
    # Starts the distro if it isn't running and returns once it runs a command. One WSL
    # lists as running that doesn't answer within -TimeoutSeconds is shut down, which
    # supervisor.log notes, and started again; throws if it still doesn't answer.
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [int] $TimeoutSeconds = 60
    )
    foreach ($round in 1, 2) {
        $output = Invoke-CiDistro -Distro $Distro -Command 'true' -TimeoutSeconds $TimeoutSeconds -AllowFailure
        if ($LASTEXITCODE -eq 0) {
            return
        }
        $why = if ($LASTEXITCODE -eq $script:TimeoutExit) { "didn't answer within $TimeoutSeconds s" } else { "couldn't run a command (exit $LASTEXITCODE): $($output -join ' ')" }
        if ($round -eq 2 -or -not (Test-CiDistro -Distro $Distro -Running)) {
            throw "The $Distro distro $why."
        }
        Write-CiLog "The $Distro distro is running but $why, so it is being shut down and started again."
        Stop-CiDistro -Distro $Distro
    }
}

function Test-CiDistro {
    # Whether the distro is installed, or with -Running, running: asking it anything else
    # through wsl.exe would start it. Throws when WSL doesn't list its distros within 30
    # seconds, rather than wait on it forever. With no distro at all, wsl.exe says so and
    # fails, which is a no here.
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [switch] $Running
    )
    $arguments = if ($Running) { '--list', '--running', '--quiet' } else { '--list', '--quiet' }
    # Invoke-CiProcess takes out the NULs of wsl.exe's UTF-16.
    $list = Invoke-CiProcess -FilePath 'wsl.exe' -ArgumentList $arguments -TimeoutSeconds 30
    if ($LASTEXITCODE -eq $script:TimeoutExit) {
        throw "WSL didn't list its distros within 30 s."
    }
    $names = $list | ForEach-Object { $_.Trim() }
    return $names -contains $Distro
}

function Get-CiLoop {
    # The running Start-CiRunner process that supervisor.pid names, or nothing. The file
    # outlives a reboot, after which its number may belong to another process, so the
    # process must be PowerShell and older than the file.
    if (-not (Test-Path -LiteralPath $script:PidPath)) {
        return
    }
    $file = Get-Item -LiteralPath $script:PidPath
    if ((Get-Content -LiteralPath $file.FullName -Raw) -notmatch '^\d+') {
        return
    }
    $process = Get-Process -Id ([int] $Matches[0]) -ErrorAction SilentlyContinue
    if ($process -and $process.Name -eq 'pwsh' -and $process.StartTime -le $file.LastWriteTime) {
        return $process
    }
}

function Wait-CiDocker {
    # Starts the distro (Wait-CiDistro) and returns once its Docker answers.
    param([Parameter(Mandatory)] [string] $Distro)
    Wait-CiDistro -Distro $Distro
    foreach ($attempt in 1..30) {
        Invoke-CiDistro -Distro $Distro -Command 'docker', 'info', '--format', '{{.ServerVersion}}' -TimeoutSeconds 30 -AllowFailure | Out-Null
        if ($LASTEXITCODE -eq 0) {
            return
        }
        Write-Verbose "Docker isn't answering yet (attempt $attempt)."
        Start-Sleep -Seconds 2
    }
    throw "Docker isn't answering in the $Distro distro. Look at: wsl -d $Distro -u root -- systemctl status docker ci-firewall"
}

function Set-CiFirewall {
    # Keeps every container in the distro off the private networks, so a job reaches the
    # internet and nothing at home (firewall.sh): installs the script and its unit, which
    # runs it before Docker starts at each boot and which Docker requires, applies the rules
    # now, and throws unless every one is in place. Each start runs it before the scaler,
    # and each upkeep again, which puts back rules a job with Docker access took away.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string] $Distro)
    if ($PSCmdlet.ShouldProcess($Distro, 'Keep the jobs off the private networks')) {
        $text = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'firewall.sh')
        Invoke-CiDistro -Distro $Distro -InputText $text -TimeoutSeconds 60 -Command @(
            'sh', '-c', 'tr -d "\r" > "$0.new" && chmod 0755 "$0.new" && mv -f "$0.new" "$0" && "$0" install', $script:FirewallPath
        ) | Out-Null
    }
}

function Get-CiLimit {
    # The limits the jobs share, from the config and the distro's size: Cpus defaults to
    # half the distro's processors, leaving the rest to whatever else the machine is doing;
    # Memory to three quarters of the distro's memory; MaxJobs to as many jobs as Memory
    # holds at 1.5 GB each (about what a front end's build and tests peak at with their
    # file cache), and no more than gives each two of the CPUs; and JobCpus, what each job
    # is told it has, to its even share of the CPUs. Pure, so its arithmetic is testable.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [int] $Processors,
        [Parameter(Mandatory)] [long] $MemoryTotal
    )
    $cpus = if ($Config.ContainsKey('Cpus')) { [Math]::Min($Config.Cpus, $Processors) } else { [Math]::Max(1, [Math]::Floor($Processors / 2)) }
    $memory = if ($Config.ContainsKey('Memory')) { ConvertTo-CiByte $Config.Memory } else { [long] ($MemoryTotal * 0.75) }
    $maxJobs = if ($Config.ContainsKey('MaxJobs')) { $Config.MaxJobs } else { [Math]::Max(1, [Math]::Min([Math]::Floor($cpus / 2), [Math]::Floor($memory / 1.5GB))) }
    $jobCpus = if ($Config.ContainsKey('JobCpus')) { [Math]::Min($Config.JobCpus, $cpus) } else { [Math]::Max(1, [Math]::Floor($cpus / $maxJobs)) }
    return [pscustomobject]@{
        Cpus        = [int] $cpus
        # The last of the distro's processors, so the first stay with its own services.
        AllowedCpus = '{0}-{1}' -f ($Processors - $cpus), ($Processors - 1)
        Memory      = $memory
        MaxJobs     = [int] $maxJobs
        JobCpus     = [int] $jobCpus
    }
}

function Set-CiLimit {
    # Writes the systemd slice every job's container runs in, so the jobs together use at
    # most the config's Cpus and Memory (Get-CiLimit), and returns the limits. The CPUs are
    # a cpuset (AllowedCPUs), not a quota: a container can't see a quota on its slice, so
    # its tools sized their workers from every processor, and once the jobs together spent
    # the quota it froze the whole slice, every job's tests with it, for the rest of each
    # 100 ms period. nproc, Node and Go see a cpuset, and it only shares the processors
    # out. A slice that is running takes the new limits at the daemon-reload.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [hashtable] $Config)
    $size = @(Invoke-CiDistro -Distro $Config.Distro -Command 'sh', '-c', 'nproc && sed -n "s/^MemTotal: *\([0-9]*\) kB$/\1/p" /proc/meminfo')
    $limits = Get-CiLimit -Config $Config -Processors ([int] $size[0]) -MemoryTotal ([long] $size[1] * 1KB)
    $unit = "[Unit]`nDescription=CI jobs, which share these limits`n`n[Slice]`nAllowedCPUs=$($limits.AllowedCpus)`nMemoryMax=$($limits.Memory)`n"
    if ($PSCmdlet.ShouldProcess($script:Slice, 'Set the jobs'' limits')) {
        Invoke-CiDistro -Distro $Config.Distro -InputText $unit -Command @(
            'sh', '-c', 'tr -d "\r" > "/etc/systemd/system/$0" && systemctl daemon-reload', $script:Slice
        ) | Out-Null
        # For task shared:ci:share, which runs a repo's checks with a job's share.
        $limits | ConvertTo-Json | Set-Content -LiteralPath $script:LimitsPath
    }
    return $limits
}

function Get-CiRunnerRelease {
    # The runner's newest release and the checksums its notes give for the Linux and Windows
    # x64 archives. GitHub stops sending jobs to a runner that falls too far behind, so the
    # runners follow the newest release rather than a pinned one.
    $json = gh api repos/actions/runner/releases/latest 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Couldn't read the runner's newest release: $json"
    }
    $release = ($json -join "`n") | ConvertFrom-Json
    if ($release.tag_name -notmatch '^v(\d+\.\d+\.\d+)$') {
        throw "The runner's newest release has an unexpected tag, '$($release.tag_name)'."
    }
    $version = $Matches[1]
    $sums = @{}
    foreach ($platform in 'linux-x64', 'win-x64') {
        if ($release.body -notmatch "<!-- BEGIN SHA $platform -->([0-9a-f]{64})<!-- END SHA $platform -->") {
            throw "The runner's release $version lists no checksum for $platform."
        }
        $sums[$platform] = $Matches[1]
    }
    return [pscustomobject]@{ Version = $version; Sha256 = $sums['linux-x64']; WindowsSha256 = $sums['win-x64'] }
}

function Invoke-CiWeb {
    # The text at a URL, or with -OutFile the file saved there, each with a time limit and
    # two retries.
    param(
        [Parameter(Mandatory)] [string] $Uri,
        [string] $OutFile
    )
    $request = @{ Uri = $Uri; TimeoutSec = 600; MaximumRetryCount = 2; RetryIntervalSec = 5 }
    if ($OutFile) {
        Invoke-WebRequest @request -OutFile $OutFile | Out-Null
        return
    }
    $content = (Invoke-WebRequest @request).Content
    if ($content -is [byte[]]) {
        return [Text.Encoding]::UTF8.GetString($content)
    }
    return $content
}

function Read-CiToolchain {
    # The toolchains a file in toolchains.txt's shape lists, each as an object: on each line
    # the tool, the line it follows, the version, its archive's SHA-256 and its URL, with #
    # starting a comment; a Go tool gives its module's h1: checksum and its package in
    # place of the SHA-256 and URL. Throws, naming the file and line, at one that isn't in
    # that shape: an unknown tool, a version outside its line, uv, a module or a Go tool not
    # held to one version (the workflows pin them), a Go tool not named for the binary its
    # package builds, a version listed twice, or a Python with no uv to install it.
    param([Parameter(Mandatory)] [string] $Path)
    $entries = [System.Collections.Generic.List[object]]::new()
    $number = 0
    foreach ($text in Get-Content -LiteralPath $Path) {
        $number++
        $text = ($text -replace '#.*$', '').Trim()
        if (-not $text) {
            continue
        }
        $where = "$Path, line $number,"
        $fields = @($text -split '\s+')
        if ($fields.Count -ne 5) {
            throw "$where isn't a tool, line, version, SHA-256 and URL: $text"
        }
        $tool, $line, $version, $sha256, $url = $fields
        if ($tool -notmatch '^(go|node|uv|python|dotnet|module:[A-Za-z][A-Za-z0-9.]*|go:[a-z0-9][a-z0-9._-]*)$') {
            throw "$where names a tool the image can't bake, '$tool'."
        }
        if ($line -notmatch '^\d+(\.\d+){0,2}$') {
            throw "$where gives $tool the line '$line', which isn't one such as 1.27."
        }
        if ($version -notmatch '^\d+\.\d+\.\d+$' -or ($version -ne $line -and -not $version.StartsWith("$line."))) {
            throw "$where gives $tool the version '$version', which isn't one of its line, $line."
        }
        if (($tool -eq 'uv' -or $tool -like 'module:*' -or $tool -like 'go:*') -and $version -ne $line) {
            throw "$where has $tool follow the line $line, but the workflows pin it, so its line is its version."
        }
        if ($tool -like 'go:*') {
            if ($sha256 -cnotmatch '^h1:[A-Za-z0-9+/]{43}=$') {
                throw "$where gives $tool $version the checksum '$sha256', which isn't a module's h1: checksum."
            }
            if ($url -cnotmatch '^[a-z0-9.-]+\.[a-z]+(/[A-Za-z0-9._~+-]+)+$') {
                throw "$where gives $tool $version the package '$url', which isn't a Go package."
            }
            # go install names the build for the package's last element, or the one before it
            # when that is a major version (example.com/tool/v8 builds tool).
            $parts = $url -split '/'
            $name = $parts[-1] -cmatch '^v([2-9][0-9]*|1[0-9]+)$' -and $parts.Count -gt 2 ? $parts[-2] : $parts[-1]
            if ($tool -cne "go:$name") {
                throw "$where names $tool, but go install names the build of $url $name."
            }
        } else {
            if ($sha256 -notmatch '^[0-9a-f]{64}$') {
                throw "$where gives $tool $version the SHA-256 '$sha256', which isn't 64 hex digits."
            }
            if ($url -notmatch '^https://\S+$') {
                throw "$where gives $tool $version the URL '$url', which isn't https."
            }
        }
        if ($entries | Where-Object { $_.Tool -eq $tool -and $_.Version -eq $version }) {
            throw "$where lists $tool $version a second time."
        }
        $entries.Add([pscustomobject]@{ Tool = $tool; Line = $line; Version = $version; Sha256 = $sha256; Url = $url })
    }
    if ($entries.Tool -contains 'python' -and $entries.Tool -notcontains 'uv') {
        throw "$Path lists a Python but no uv, which installs it."
    }
    return $entries.ToArray()
}

function ConvertTo-CiToolchainText {
    # Toolchains as lines in toolchains.txt's shape, after -Header as comment lines.
    param(
        [object[]] $Toolchain = @(),
        [string[]] $Header = @()
    )
    $lines = @($Header | ForEach-Object { "# $_" }) +
    @($Toolchain | ForEach-Object { '{0} {1} {2} {3} {4}' -f $_.Tool, $_.Line, $_.Version, $_.Sha256, $_.Url })
    return ($lines -join "`n") + "`n"
}

function Join-CiToolchain {
    # What the image bakes: every version -Recorded lists, and after each line's, the one
    # -Found gives for that line where it is newer than all of them. A found version of a
    # line no longer recorded is left out, and so is one no newer than the recorded.
    param(
        [Parameter(Mandatory)] [object[]] $Recorded,
        [object[]] $Found = @()
    )
    $lines = [ordered]@{}
    foreach ($entry in $Recorded) {
        $key = "$($entry.Tool) $($entry.Line)"
        if (-not $lines.Contains($key)) {
            $lines[$key] = [System.Collections.Generic.List[object]]::new()
        }
        $lines[$key].Add($entry)
    }
    $baked = [System.Collections.Generic.List[object]]::new()
    foreach ($key in $lines.Keys) {
        $baked.AddRange($lines[$key])
        $newest = ($lines[$key] | ForEach-Object { [version] $_.Version } | Sort-Object | Select-Object -Last 1)
        $Found | Where-Object { "$($_.Tool) $($_.Line)" -eq $key -and [version] $_.Version -gt $newest } |
            Select-Object -First 1 | ForEach-Object { $baked.Add($_) }
    }
    return $baked.ToArray()
}

function Get-CiToolchain {
    # The toolchains the job image bakes: those toolchains.txt records (Recorded), the newest
    # release of their lines the refresh last found (Found), and both as the image takes
    # them (Baked, Join-CiToolchain), with when that refresh ran (Refreshed, or nothing).
    # A record of the refresh that can't be read is noted in supervisor.log and passed
    # over, so the image bakes the recorded versions until the next refresh.
    $recorded = @(Read-CiToolchain -Path $script:ToolchainPath)
    $found = @()
    $refreshed = $null
    if (Test-Path -LiteralPath $script:FoundPath) {
        try {
            $found = @(Read-CiToolchain -Path $script:FoundPath)
            $refreshed = (Get-Item -LiteralPath $script:FoundPath).LastWriteTime
        } catch {
            Write-CiLog "Passing over the toolchains the last refresh found, which can't be read, until the next refresh: $_"
        }
    }
    return [pscustomobject]@{
        Recorded  = $recorded
        Found     = $found
        Baked     = @(Join-CiToolchain -Recorded $recorded -Found $found)
        Refreshed = $refreshed
    }
}

function Get-CiUpkeepSchedule {
    # When the loop's upkeep and the toolchain refresh run next, and whether each is due at
    # -Now. The upkeep comes UpkeepHours after the last began (-LastUpkeep; a start's own
    # steps count as one). The refresh comes RefreshDays after the last that passed
    # (-Refreshed), at once when none has, and brings an upkeep with it. After an upkeep
    # that -Failed anywhere, the refresh among it, neither comes before the next upkeep,
    # so a failure ahead of a due refresh doesn't bring it back on every pass.
    param(
        [Parameter(Mandatory)] [datetime] $Now,
        [Parameter(Mandatory)] [datetime] $LastUpkeep,
        [AllowNull()] [Nullable[datetime]] $Refreshed,
        [switch] $Failed
    )
    $next = $LastUpkeep.AddHours($script:UpkeepHours)
    $refreshAt = if ($Refreshed) { $Refreshed.AddDays($script:RefreshDays) } else { $Now }
    if ($Failed -and $refreshAt -lt $next) {
        $refreshAt = $next
    }
    $upkeepAt = if ($refreshAt -lt $next) { $refreshAt } else { $next }
    return [pscustomobject]@{
        Upkeep    = $Now -ge $upkeepAt
        Refresh   = $Now -ge $refreshAt
        UpkeepAt  = $upkeepAt
        RefreshAt = $refreshAt
    }
}

function Find-CiNewestToolchain {
    # The newest release of an entry's line, as an entry of its own, with the SHA-256 and
    # URL its publisher gives: Go's from go.dev's list; Node's from nodejs.org's index and
    # the release's SHASUMS256.txt; Python's from the list of Pythons the uv of -UvVersion
    # installs from, so the newest that uv knows; and the newest .NET SDK of the line's
    # channel from Microsoft's release notes, which give a SHA-512, checked on a download
    # whose SHA-256 is then taken. A line that is one version, as uv's and the modules'
    # are, gives the entry itself, as does a release no newer than the entry.
    param(
        [Parameter(Mandatory)] [pscustomobject] $Entry,
        [string] $UvVersion
    )
    if ($Entry.Line -eq $Entry.Version) {
        return $Entry
    }
    # Each release that is a version of the line, newest last.
    $ofLine = { param($Versions) $Versions | Where-Object { $_ -match '^\d+\.\d+\.\d+\z' -and $_.StartsWith("$($Entry.Line).") } | Sort-Object { [version] $_ } }
    switch ($Entry.Tool) {
        'go' {
            $releases = Invoke-CiWeb -Uri 'https://go.dev/dl/?mode=json&include=all' | ConvertFrom-Json
            $version = & $ofLine ($releases | Where-Object stable | ForEach-Object { $_.version -replace '^go' }) | Select-Object -Last 1
            if (-not $version) {
                throw "go.dev lists no stable Go of the $($Entry.Line) line."
            }
            $file = ($releases | Where-Object version -EQ "go$version").files |
                Where-Object { $_.os -eq 'linux' -and $_.arch -eq 'amd64' -and $_.kind -eq 'archive' } | Select-Object -First 1
            if (-not $file) {
                throw "go.dev lists no Linux x64 archive of Go $version."
            }
            $sha256 = $file.sha256
            $url = "https://go.dev/dl/$($file.filename)"
        }
        'node' {
            $releases = Invoke-CiWeb -Uri 'https://nodejs.org/dist/index.json' | ConvertFrom-Json
            $version = & $ofLine ($releases | ForEach-Object { $_.version -replace '^v' }) | Select-Object -Last 1
            if (-not $version) {
                throw "nodejs.org lists no Node of the $($Entry.Line) line."
            }
            $name = "node-v$version-linux-x64.tar.xz"
            $sums = Invoke-CiWeb -Uri "https://nodejs.org/dist/v$version/SHASUMS256.txt"
            $sha256 = ($sums -split '\r?\n' | Where-Object { $_ -match "^([0-9a-f]{64})\s+$([regex]::Escape($name))$" } | ForEach-Object { $Matches[1] }) | Select-Object -First 1
            if (-not $sha256) {
                throw "Node $version's SHASUMS256.txt gives no SHA-256 for $name."
            }
            $url = "https://nodejs.org/dist/v$version/$name"
        }
        'python' {
            if (-not $UvVersion) {
                throw "A Python of the $($Entry.Line) line needs the version of the uv that installs it."
            }
            $listUrl = "https://raw.githubusercontent.com/astral-sh/uv/$UvVersion/crates/uv-python-managed/download-metadata.json"
            $list = Invoke-CiWeb -Uri $listUrl | ConvertFrom-Json -AsHashtable
            $builds = @{}
            foreach ($key in $list.Keys) {
                if ($key -match '^cpython-(\d+\.\d+\.\d+)-linux-x86_64-gnu\z') {
                    $builds[$Matches[1]] = $list[$key]
                }
            }
            $version = & $ofLine $builds.Keys | Select-Object -Last 1
            if (-not $version) {
                throw "uv $UvVersion installs no Python of the $($Entry.Line) line ($listUrl)."
            }
            $sha256 = $builds[$version].sha256
            $url = $builds[$version].url
        }
        'dotnet' {
            $notes = Invoke-CiWeb -Uri "https://builds.dotnet.microsoft.com/dotnet/release-metadata/$($Entry.Line)/releases.json" | ConvertFrom-Json
            $version = $notes.'latest-sdk'
            $sdk = $notes.releases | ForEach-Object { $_.sdks } | Where-Object version -EQ $version | Select-Object -First 1
            $file = $sdk.files | Where-Object { $_.rid -eq 'linux-x64' -and $_.name -like '*.tar.gz' } | Select-Object -First 1
            if (-not $file -or "$version" -notmatch '^\d+\.\d+\.\d+\z') {
                throw "Microsoft's release notes for .NET $($Entry.Line) give no Linux x64 archive of the newest SDK, '$version'."
            }
            $url = $file.url
            if ([version] $version -gt [version] $Entry.Version) {
                $archive = Join-Path ([IO.Path]::GetTempPath()) "dotnet-sdk-$version-$([guid]::NewGuid()).tar.gz"
                try {
                    Invoke-CiWeb -Uri $url -OutFile $archive
                    $sha512 = (Get-FileHash -LiteralPath $archive -Algorithm SHA512).Hash.ToLowerInvariant()
                    if ($sha512 -ne "$($file.hash)".ToLowerInvariant()) {
                        throw "The .NET SDK $version's archive has the SHA-512 $sha512, not the $($file.hash) its release notes give."
                    }
                    $sha256 = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
                } finally {
                    Remove-Item -LiteralPath $archive -ErrorAction SilentlyContinue
                }
            }
        }
        default {
            throw "There is no newest release to find for $($Entry.Tool), only the version pinned."
        }
    }
    if ([version] $version -le [version] $Entry.Version) {
        return $Entry
    }
    # \z, not $, which a value ending in a newline would pass.
    if ($sha256 -notmatch '^[0-9a-f]{64}\z' -or $url -notmatch '^https://\S+\z') {
        throw "The newest $($Entry.Tool), $version, comes with the SHA-256 '$sha256' and URL '$url', which aren't one."
    }
    return [pscustomobject]@{ Tool = $Entry.Tool; Line = $Entry.Line; Version = $version; Sha256 = $sha256; Url = $url }
}

function Find-CiToolchain {
    # The newest release of each line -Recorded lists (Find-CiNewestToolchain), one entry a
    # line, a Python's by the newest uv recorded, since that uv installs it.
    param([Parameter(Mandatory)] [object[]] $Recorded)
    $uv = $Recorded | Where-Object Tool -EQ 'uv' | Sort-Object { [version] $_.Version } | Select-Object -Last 1
    $lines = [ordered]@{}
    foreach ($entry in $Recorded) {
        $key = "$($entry.Tool) $($entry.Line)"
        if (-not $lines.Contains($key) -or [version] $entry.Version -gt [version] $lines[$key].Version) {
            $lines[$key] = $entry
        }
    }
    foreach ($entry in $lines.Values) {
        Find-CiNewestToolchain -Entry $entry -UvVersion $uv.Version
    }
}

function Get-CiToolchainArgument {
    # The job image's build arguments for the toolchains: one for each kind the Dockerfile
    # bakes in a step of its own, holding that kind's entries as toolchains.sh takes them,
    # each a line of toolchains.txt and ; between them. A kind with none is empty.
    param([object[]] $Toolchain = @())
    $kinds = [ordered]@{ MODULES = 'module:*'; UV = 'uv'; PYTHON = 'python'; DOTNET = 'dotnet'; GO = 'go'; GOTOOLS = 'go:*'; NODE = 'node' }
    foreach ($kind in $kinds.Keys) {
        $entries = $Toolchain | Where-Object { $_.Tool -like $kinds[$kind] } |
            ForEach-Object { '{0} {1} {2} {3} {4}' -f $_.Tool, $_.Line, $_.Version, $_.Sha256, $_.Url }
        "TOOLCHAINS_$kind=$(@($entries) -join ';')"
    }
}

function Get-CiScalerSource {
    # The scaler's source files, name to text: go.mod, go.sum and every Go file but the
    # tests', with -Dockerfile its Dockerfile too.
    param([switch] $Dockerfile)
    $source = [ordered]@{}
    Get-ChildItem -LiteralPath (Join-Path $PSScriptRoot 'scaler') -File | Sort-Object Name |
        Where-Object { $_.Name -in 'go.mod', 'go.sum' -or ($Dockerfile -and $_.Name -eq 'Dockerfile') -or ($_.Extension -eq '.go' -and $_.Name -notlike '*_test.go') } |
        ForEach-Object { $source[$_.Name] = Get-Content -Raw -LiteralPath $_.FullName }
    return $source
}

function Get-CiSourceDigest {
    # The first 12 hex digits of the SHA-256 of the files (name to text, with CRs taken out)
    # in name order, and of -Extra after them: the same files and extras give the same
    # digest on any checkout, so a build is named by what it was built from.
    param(
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Files,
        [string[]] $Extra = @()
    )
    $parts = foreach ($name in $Files.Keys | Sort-Object) { "$name`n$(([string] $Files[$name]).Replace("`r", ''))" }
    $identity = (@($parts) + $Extra) -join "`0"
    $digest = [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($identity))
    return [Convert]::ToHexString($digest).Substring(0, 12).ToLowerInvariant()
}

function Build-CiImage {
    # Builds an image in the distro from the given files (name to text), unless one of the
    # same files and build arguments is built already, points the -Alias tag at it, then
    # removes the older ones of that name no container uses. Returns the image's tag. A
    # build pulls its base images afresh, so a rebuild takes their fixes. It builds under
    # a scratch tag, runs -Check (a command and its arguments) in a container of it with no
    # network, as the image's own user, and gives it its tag only once that passes: one
    # that fails is removed, and throws with what the check said, so the alias stays on
    # the image it named and no job ever starts on a broken build. A scaler that names the
    # alias rather than the tag takes the new image at its next container, and never names
    # one this removed. The files reach the distro on standard input, as a tar in base64:
    # the distro can't read the Windows drive, and a PowerShell pipe carries only text.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [Parameter(Mandatory)] [string] $Name,
        [Parameter(Mandatory)] [System.Collections.IDictionary] $Files,
        [string[]] $BuildArgument = @(),
        [string] $TagPrefix = '',
        [string] $Alias = '',
        [string[]] $Check = @()
    )
    $texts = [ordered]@{}
    foreach ($path in $Files.Keys | Sort-Object) {
        $texts[$path] = ([string] $Files[$path]).Replace("`r", '')
    }
    $digest = Get-CiSourceDigest -Files $texts -Extra $BuildArgument
    $tag = '{0}:{1}{2}' -f $Name, $TagPrefix, $digest
    $scratch = '{0}:scratch-{1}' -f $Name, $digest

    Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'inspect', '--format', '{{.Id}}', $tag -AllowFailure | Out-Null
    if ($LASTEXITCODE -ne 0 -and $PSCmdlet.ShouldProcess($tag, 'Build the image')) {
        Write-CiLog "Building $tag; this takes a few minutes."
        $buffer = [IO.MemoryStream]::new()
        # Ustar, not pax: docker build tells a tar on standard input from a Dockerfile by its
        # first 1 KB, which a pax tar fills with an extended header before the first file's.
        $writer = [Formats.Tar.TarWriter]::new($buffer, [Formats.Tar.TarEntryFormat]::Ustar, $true)
        try {
            foreach ($path in $texts.Keys) {
                $entry = [Formats.Tar.UstarTarEntry]::new([Formats.Tar.TarEntryType]::RegularFile, $path)
                $entry.Mode = [IO.UnixFileMode] 'UserRead, UserWrite, GroupRead, OtherRead'
                $entry.DataStream = [IO.MemoryStream]::new([Text.Encoding]::UTF8.GetBytes($texts[$path]))
                $writer.WriteEntry($entry)
            }
        } finally {
            $writer.Dispose()
        }
        $context = [Convert]::ToBase64String($buffer.ToArray(), [Base64FormattingOptions]::InsertLineBreaks)
        $arguments = foreach ($argument in $BuildArgument) { '--build-arg'; $argument }
        # The plain log, not --quiet, which leaves out the failing step's own words.
        $log = Invoke-CiDistro -Distro $Distro -InputText $context -TimeoutSeconds 3600 -AllowFailure -Command (@(
                'sh', '-c', 'tr -d "\r" | base64 -d | docker build --pull --progress=plain --tag "$0" "$@" - 2>&1', $scratch
            ) + @($arguments))
        if ($LASTEXITCODE -ne 0) {
            $why = if ($LASTEXITCODE -eq $script:TimeoutExit) { 'didn''t finish within an hour' } else { "failed (exit $LASTEXITCODE)" }
            throw "The build of $tag $why, so nothing takes it. The end of its log:`n$(@($log | Select-Object -Last 30) -join "`n")"
        }
        if ($Check) {
            $said = Invoke-CiDistro -Distro $Distro -AllowFailure -TimeoutSeconds 600 -Command (@(
                    'docker', 'run', '--rm', '--network', 'none', '--entrypoint', $Check[0], $scratch
                ) + @($Check | Select-Object -Skip 1))
            if ($LASTEXITCODE -ne 0) {
                $code = $LASTEXITCODE
                Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'rm', $scratch -AllowFailure | Out-Null
                $kept = if ($Alias) { "${Name}:$Alias stays on the image it was" } else { 'nothing takes it' }
                throw "The new $tag failed its check (exit $code), so it is removed and $kept. The check said:`n$($said -join "`n")"
            }
            Write-CiLog "Checked $tag`: $(@($said | Where-Object { $_ }) -join ', ')."
        }
        # The new tag, then the scratch one taken off the same image.
        Invoke-CiDistro -Distro $Distro -Command 'docker', 'tag', $scratch, $tag | Out-Null
        Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'rm', $scratch | Out-Null
        Write-CiLog "Built $tag."
    }

    $aliasTag = if ($Alias) { "${Name}:$Alias" }
    if ($aliasTag -and $PSCmdlet.ShouldProcess($aliasTag, "Point it at $tag")) {
        Invoke-CiDistro -Distro $Distro -Command 'docker', 'tag', $tag, $aliasTag | Out-Null
    }
    $older = Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'ls', $Name, '--format', '{{.Repository}}:{{.Tag}}' |
        Where-Object { $_ -and $_ -ne $tag -and $_ -ne $aliasTag }
    foreach ($image in $older) {
        if ($PSCmdlet.ShouldProcess($image, 'Remove the older image')) {
            # One a running job still uses stays until the next update.
            Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'rm', $image -AllowFailure | Out-Null
        }
    }
    return $tag
}

function Update-CiImage {
    # Builds the job image for the runner's release (Get-CiRunnerRelease) with -Toolchain
    # baked in (Get-CiToolchain's Baked), checked by toolchains.sh before any job gets it,
    # and the scaler's image from scaler/, each unless it is built already. Returns both
    # tags.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [Parameter(Mandatory)] [pscustomobject] $Release,
        [Parameter(Mandatory)] [object[]] $Toolchain
    )
    $release = $Release
    $files = @{}
    foreach ($name in 'Dockerfile', 'toolchains.sh') {
        $files[$name] = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot $name)
    }
    $job = Build-CiImage -Distro $Distro -Name $script:JobImage -TagPrefix "$($release.Version)-" -Alias 'current' -Files $files `
        -BuildArgument (@("RUNNER_VERSION=$($release.Version)", "RUNNER_SHA256=$($release.Sha256)") + @(Get-CiToolchainArgument -Toolchain $Toolchain)) `
        -Check $script:ToolchainScript, 'check', $release.Version

    $scaler = Build-CiImage -Distro $Distro -Name $script:ScalerImage -Files (Get-CiScalerSource -Dockerfile)

    Invoke-CiDistro -Distro $Distro -Command 'docker', 'image', 'prune', '--force' -AllowFailure | Out-Null
    return [pscustomobject]@{ Job = $job; Scaler = $scaler }
}

function Update-CiToolchain {
    # The weekly refresh: finds the newest release of each line toolchains.txt records
    # (Find-CiToolchain), builds the job image with them beside the recorded versions
    # (Update-CiImage, which checks it before any job gets it), and only then writes what
    # it found to the state folder and notes in supervisor.log what moved since -Current
    # (Get-CiToolchain's result). A failure throws and leaves the image and that record as
    # they were. Returns the toolchains baked now, as Get-CiToolchain does, and the images.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string] $Distro,
        [Parameter(Mandatory)] [pscustomobject] $Release,
        [Parameter(Mandatory)] [pscustomobject] $Current
    )
    $recorded = @(Read-CiToolchain -Path $script:ToolchainPath)
    $found = @(Find-CiToolchain -Recorded $recorded)
    $baked = @(Join-CiToolchain -Recorded $recorded -Found $found)
    $images = Update-CiImage -Distro $Distro -Release $Release -Toolchain $baked
    if ($PSCmdlet.ShouldProcess($script:FoundPath, 'Record the toolchains found')) {
        $text = ConvertTo-CiToolchainText -Toolchain $found -Header @(
            "The newest release of each line of runner/toolchains.txt, found $(Get-Date -Format 'yyyy-MM-dd HH:mm') and baked"
            'beside the versions recorded there. The runner loop writes this file; the next refresh replaces it.'
        )
        Set-Content -LiteralPath $script:FoundPath -Value $text -NoNewline
    }
    $moved = foreach ($entry in $found) {
        $before = $Current.Baked | Where-Object { $_.Tool -eq $entry.Tool -and $_.Line -eq $entry.Line } |
            Sort-Object { [version] $_.Version } | Select-Object -Last 1
        if ($before -and [version] $entry.Version -gt [version] $before.Version) {
            "$($entry.Tool) $($before.Version) to $($entry.Version)"
        } elseif (-not $before) {
            "$($entry.Tool) $($entry.Version), a line new to the image"
        }
    }
    if ($moved) {
        Write-CiLog "The toolchain refresh moved $(@($moved) -join ', '); new jobs start on $($images.Job)."
    } else {
        Write-CiLog 'The toolchain refresh found no newer release of any line.'
    }
    return [pscustomobject]@{
        Toolchain = [pscustomobject]@{ Recorded = $recorded; Found = $found; Baked = $baked; Refreshed = Get-Date }
        Images    = $images
    }
}

function Get-CiToken {
    # The scalers' own token (Set-CiToken), or without one, the token gh holds now, so a
    # sign-in again reaches a scaler at its next start.
    if (Test-Path -LiteralPath $script:TokenPath) {
        $kept = Get-Content -Raw -LiteralPath $script:TokenPath | ConvertFrom-Json
        if ($kept.Ends -and [datetime]::UtcNow -ge $kept.Ends) {
            throw "The runners' GitHub token ended on $($kept.Ends.ToString('yyyy-MM-dd')). Make another and save it with task runner:token (runner/README.md, A token of their own)."
        }
        try {
            return ($kept.Token | ConvertTo-SecureString | ConvertFrom-SecureString -AsPlainText).Trim()
        } catch {
            throw "The runners' GitHub token in $script:TokenPath can't be read by this account; save it again with task runner:token. $_"
        }
    }
    $token = gh auth token 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "gh has no token to give the scaler; sign in with gh auth login. $token"
    }
    return "$token".Trim()
}

<#
.SYNOPSIS
    Saves a GitHub token for the scalers to use in place of gh's, which can do everything
    you can: one limited to the repos the runners serve.

.DESCRIPTION
    Asks for the token without showing it, tries it on each repo of the config by asking
    GitHub for a runner's registration (which lapses unused within the hour), and saves it
    encrypted for this Windows account in %USERPROFILE%\.ci-runner\github-token.json. A
    token GitHub refuses for any of the repos isn't saved. The scalers take it at their
    next start. runner/README.md says how to make one.

.PARAMETER Token
    The token; asked for when left out.

.PARAMETER ConfigPath
    The config; defaults to %USERPROFILE%\.ci-runner\runners.psd1.

.PARAMETER Remove
    Forgets the saved token, so the scalers go back to gh's.

.EXAMPLE
    Import-Module ./runner/CiRunner.psm1; Set-CiToken
#>
function Set-CiToken {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [securestring] $Token,
        [string] $ConfigPath = $script:DefaultConfigPath,
        [switch] $Remove
    )
    if ($Remove) {
        if ((Test-Path -LiteralPath $script:TokenPath) -and $PSCmdlet.ShouldProcess($script:TokenPath, 'Remove the token')) {
            Remove-Item -LiteralPath $script:TokenPath
            Write-Host "Removed. The scalers use gh's token from their next start."
        }
        return
    }
    $config = Read-CiConfig -Path $ConfigPath
    $repos = @(@($config.Repos) + @($config.WindowsRepos) | Where-Object { $_ } | Sort-Object -Unique)
    if (-not $Token) {
        $Token = Read-Host -AsSecureString -Prompt 'Paste the token (it isn''t shown), then press Enter'
    }
    $plain = ($Token | ConvertFrom-SecureString -AsPlainText).Trim()
    if (-not $plain) {
        throw 'No token was given.'
    }

    $ends = ''
    $before = $env:GH_TOKEN
    try {
        $env:GH_TOKEN = $plain
        $refused = foreach ($repo in $repos) {
            # The answer holds the registration's own token, so only its status and date are read.
            $answer = gh api -i -X POST "repos/$($config.Owner)/$repo/actions/runners/registration-token" 2>&1
            if ($LASTEXITCODE -ne 0) {
                $repo
                continue
            }
            if ("$($answer -join "`n")" -match '(?im)^github-authentication-token-expiration:\s*(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d)') {
                $ends = $Matches[1]
            }
        }
    } finally {
        if ($null -eq $before) { Remove-Item Env:GH_TOKEN -ErrorAction SilentlyContinue } else { $env:GH_TOKEN = $before }
    }
    if ($refused) {
        throw ("GitHub refused the token for $(@($refused) -join ', '), so it wasn't saved. It needs Administration, read and write, on each repo " +
            'the runners serve (runner/README.md, A token of their own).')
    }
    if ($PSCmdlet.ShouldProcess($script:TokenPath, 'Save the token, encrypted for this Windows account')) {
        New-Item -ItemType Directory -Force -Path $script:StateDir | Out-Null
        [ordered]@{
            Token = $Token | ConvertFrom-SecureString
            Ends  = if ($ends) { [datetime]::SpecifyKind([datetime]::ParseExact($ends, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture), 'Utc') } else { $null }
        } | ConvertTo-Json | Set-Content -LiteralPath $script:TokenPath
        Write-Host "Saved, and it reaches all $($repos.Count) repos. $(if ($ends) { "It ends on $($ends.Substring(0, 10)). " })Stop and start the runners to use it."
    }
}

function Get-CiTokenNote {
    # What the status says of the token the scalers use.
    if (-not (Test-Path -LiteralPath $script:TokenPath)) {
        return "GitHub token: gh's, which can do everything you can; task runner:token saves a limited one."
    }
    $ends = (Get-Content -Raw -LiteralPath $script:TokenPath | ConvertFrom-Json).Ends
    return "GitHub token: the runners' own$(if (-not $ends) { '' } elseif ($ends -le [datetime]::UtcNow) { ", which ended on $($ends.ToString('yyyy-MM-dd')): make another" } else { ", until $($ends.ToString('yyyy-MM-dd'))" })."
}

function Get-CiScalerSetting {
    # The Linux scaler's settings, as the one line of JSON it reads on standard input.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [pscustomobject] $Limits
    )
    return [ordered]@{
        token        = Get-CiToken
        owner        = $Config.Owner
        repos        = @($Config.Repos)
        name         = $Config.Name
        maxJobs      = $Limits.MaxJobs
        # The alias Build-CiImage moves to each new build, so a rebuild reaches the next job
        # without a restart and never leaves the scaler naming a removed image.
        image        = "$($script:JobImage):current"
        jobMemory    = ConvertTo-CiByte $Config.JobMemory
        jobCpus      = $Limits.JobCpus
        # Chrome needs more /dev/shm than Docker's 64 MB.
        shmSize      = 2GB
        cgroupParent = $script:Slice
        dockerRepos  = @($Config.DockerRepos)
        workRoot     = $script:WorkRoot
        # Each repo's volume is this, a dash and the repo's name.
        cacheVolume  = $script:CacheVolume
        npmVolume    = $script:NpmVolume
    } | ConvertTo-Json -Compress
}

function Get-CiWindowsScalerSetting {
    # The Windows scaler's settings: a process for each job, from a copy of RunnerDir, with
    # Go's caches and the tool cache of the runners' own, so a job neither writes to yours
    # nor downloads its tools afresh.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string] $RunnerDir
    )
    return [ordered]@{
        token     = Get-CiToken
        owner     = $Config.Owner
        repos     = @($Config.WindowsRepos)
        name      = "$($Config.Name)-windows"
        maxJobs   = $Config.WindowsMaxJobs
        backend   = 'process'
        stopFile  = $script:WindowsStop
        runnerDir = $RunnerDir
        jobsDir   = Join-Path $script:WindowsDir 'jobs'
        env       = [ordered]@{
            GOPATH               = Join-Path $script:WindowsDir 'go'
            GOCACHE              = Join-Path $script:WindowsDir 'go-build'
            GOLANGCI_LINT_CACHE  = Join-Path $script:WindowsDir 'golangci-lint'
            RUNNER_TOOL_CACHE    = Join-Path $script:WindowsDir 'toolcache'
            AGENT_TOOLSDIRECTORY = Join-Path $script:WindowsDir 'toolcache'
        }
    } | ConvertTo-Json -Compress
}

function Update-CiWindowsRunner {
    # Makes ready what the Windows runners run, each only where it isn't already: the
    # runner's newest release, extracted once and copied for each job, and the scaler,
    # built from scaler/ with this machine's Go. Returns both paths. The older ones stay,
    # since a running scaler may still copy from them: Remove-CiOldWindowsRunner removes
    # them once it is stopped.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [pscustomobject] $Release)
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw 'The Windows runners need Go on PATH, which builds their scaler.'
    }
    New-Item -ItemType Directory -Force -Path $script:WindowsDir | Out-Null

    $runnerDir = Join-Path $script:WindowsDir "runner-$($Release.Version)"
    if (-not (Test-Path -LiteralPath (Join-Path $runnerDir '.complete')) -and $PSCmdlet.ShouldProcess($runnerDir, 'Extract the Windows runner')) {
        Write-CiLog "Fetching the Windows runner $($Release.Version)."
        $zip = Join-Path $script:WindowsDir "actions-runner-win-x64-$($Release.Version).zip"
        $url = "https://github.com/actions/runner/releases/download/v$($Release.Version)/actions-runner-win-x64-$($Release.Version).zip"
        Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
        $sum = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($sum -ne $Release.WindowsSha256) {
            Remove-Item -LiteralPath $zip
            throw "The Windows runner's archive has the checksum $sum, not the $($Release.WindowsSha256) its release notes give."
        }
        Remove-Item -LiteralPath $runnerDir -Recurse -Force -ErrorAction SilentlyContinue
        Expand-Archive -LiteralPath $zip -DestinationPath $runnerDir
        Remove-Item -LiteralPath $zip
        Set-Content -LiteralPath (Join-Path $runnerDir '.complete') -Value $Release.Version
    }

    $source = Join-Path $PSScriptRoot 'scaler'
    $bin = Join-Path $script:WindowsDir 'bin'
    $exe = Join-Path $bin ('scaler-{0}.exe' -f (Get-CiSourceDigest -Files (Get-CiScalerSource)))
    if (-not (Test-Path -LiteralPath $exe) -and $PSCmdlet.ShouldProcess($exe, 'Build the Windows scaler')) {
        Write-CiLog "Building $exe."
        New-Item -ItemType Directory -Force -Path $bin | Out-Null
        $env:CGO_ENABLED = '0'
        try {
            $output = go build -C $source -trimpath -o $exe . 2>&1
        } finally {
            Remove-Item Env:\CGO_ENABLED
        }
        if ($LASTEXITCODE -ne 0) {
            throw "Couldn't build the Windows scaler: $($output -join "`n")"
        }
    }

    return [pscustomobject]@{ RunnerDir = $runnerDir; Scaler = $exe }
}

function Remove-CiOldWindowsRunner {
    # Removes the runner releases and scaler builds other than -Keep's (Update-CiWindowsRunner's
    # result). Called only while no Windows scaler runs an older one: one copies its
    # runner's folder for each job.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [pscustomobject] $Keep)
    Get-ChildItem -LiteralPath $script:WindowsDir -Directory -Filter 'runner-*' -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $Keep.RunnerDir -and $PSCmdlet.ShouldProcess($_.FullName, 'Remove the older runner') } |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath (Join-Path $script:WindowsDir 'bin') -File -Filter 'scaler-*.exe' -ErrorAction SilentlyContinue |
        Where-Object { $_.FullName -ne $Keep.Scaler -and $PSCmdlet.ShouldProcess($_.FullName, 'Remove the older scaler') } |
        Remove-Item -Force -ErrorAction SilentlyContinue
}

function Limit-CiCache {
    # Empties the jobs' caches once they have grown past the config's CacheSize, while no
    # job is using them. The Linux jobs' volumes, one a repo and npm's store they share,
    # count together, and the largest go first until the rest fit; the volume all the
    # repos shared before each had its own goes whatever its size. The Windows jobs' Go caches and tool cache count
    # apart. Go trims its own build cache; the module and npm caches only grow, and a job
    # after this fetches what it needs again.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [hashtable] $Config)
    $limit = ConvertTo-CiByte $Config.CacheSize
    if (Test-CiDistro -Distro $Config.Distro -Running) {
        $volumes = @(Invoke-CiDistro -Distro $Config.Distro -AllowFailure -Command @(
                'sh', '-c', 'for d in /var/lib/docker/volumes/"$0" /var/lib/docker/volumes/"$0"-* /var/lib/docker/volumes/"$1"; do [ -d "$d/_data" ] && du -sb "$d/_data"; done 2>/dev/null', $script:CacheVolume, $script:NpmVolume
            ) | ForEach-Object {
                if ("$_" -match '^(?<size>\d+)\s+/var/lib/docker/volumes/(?<name>[^/]+)/_data$') {
                    [pscustomobject]@{ Name = $Matches.name; Size = [long] $Matches.size }
                }
            })
        $empty = [System.Collections.Generic.List[object]]::new()
        $volumes | Where-Object Name -EQ $script:CacheVolume | ForEach-Object { $empty.Add($_) }
        $left = ($volumes | Where-Object Name -NE $script:CacheVolume | Measure-Object Size -Sum).Sum
        foreach ($volume in $volumes | Where-Object Name -NE $script:CacheVolume | Sort-Object Size -Descending) {
            if ($left -le $limit) {
                break
            }
            $empty.Add($volume)
            $left -= $volume.Size
        }
        if ($empty.Count -and -not (Test-CiJobRunning -Config $Config -Kind Linux) -and $PSCmdlet.ShouldProcess(($empty.Name -join ', '), 'Empty the Linux jobs'' caches')) {
            # A job container that has stopped but isn't removed yet still holds its volume.
            $stopped = Invoke-CiDistro -Distro $Config.Distro -AllowFailure -Command @(
                'docker', 'ps', '--all', '--quiet', '--filter', "label=$script:JobLabel", '--filter', 'status=exited', '--filter', 'status=created', '--filter', 'status=dead'
            )
            if ($stopped) {
                Invoke-CiDistro -Distro $Config.Distro -AllowFailure -Command (@('docker', 'rm', '--force') + @($stopped)) | Out-Null
            }
            foreach ($volume in $empty) {
                $said = Invoke-CiDistro -Distro $Config.Distro -AllowFailure -Command 'docker', 'volume', 'rm', $volume.Name
                $what = switch ($volume.Name) {
                    $script:CacheVolume { 'the cache all the repos shared before each had its own' }
                    $script:NpmVolume { 'npm''s store the repos share' }
                    default { "the $($volume.Name) cache" }
                }
                if ($LASTEXITCODE -eq 0) {
                    Write-CiLog ('Emptied {0}, at {1:N1} GB.' -f $what, ($volume.Size / 1GB))
                } else {
                    Write-CiLog ("Couldn't empty {0}, at {1:N1} GB, so it stays until the next try: {2}" -f $what, ($volume.Size / 1GB), ($said -join ' '))
                }
            }
        }
    }
    $folders = 'go', 'go-build', 'golangci-lint', 'toolcache' | ForEach-Object { Join-Path $script:WindowsDir $_ } | Where-Object { Test-Path -LiteralPath $_ }
    if ($folders) {
        $size = (Get-ChildItem -LiteralPath $folders -Recurse -File -Force -ErrorAction SilentlyContinue | Measure-Object Length -Sum).Sum
        if ($size -gt $limit -and -not (Test-CiJobRunning -Config $Config -Kind Windows) -and $PSCmdlet.ShouldProcess('the Windows jobs'' caches', 'Empty')) {
            $folders | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
            Write-CiLog ('Emptied the Windows jobs'' caches, which had grown to {0:N1} GB.' -f ($size / 1GB))
        }
    }
}

function Limit-CiPageCache {
    # Hands back to Windows the memory the jobs' file cache holds. Linux keeps the files a
    # job reads in its page cache, charged to the jobs' slice, until the slice reaches its
    # MemoryMax, and WSL returns only memory Linux frees, so after a few jobs the VM would
    # hold the slice's whole limit while the jobs use a fraction of it. This reclaims the
    # slice's inactive file pages, the ones not read again lately, which keeps what the
    # running jobs reuse; with no job running, all its file pages. swappiness=0 holds the
    # reclaim to the cache, so no job's own memory is swapped out. Returns the kernel's
    # refusal, if any; finding less to reclaim than it was asked for isn't one.
    param([Parameter(Mandatory)] [string] $Distro)
    $reclaim = @'
cg=/sys/fs/cgroup/$0
[ -f "$cg/memory.reclaim" ] || exit 0
if ls -d "$cg"/*.scope >/dev/null 2>&1; then key=inactive_file; else key=file; fi
bytes=$(sed -n "s/^$key //p" "$cg/memory.stat")
[ "${bytes:-0}" -ge 67108864 ] || exit 0
/bin/echo "$bytes swappiness=0" 2>&1 >"$cg/memory.reclaim" | grep -v 'Resource temporarily unavailable'
exit 0
'@
    $output = Invoke-CiDistro -Distro $Distro -AllowFailure -Command 'sh', '-c', ($reclaim -replace "`r"), $script:Slice
    return ($output -join "`n").Trim()
}

function Stop-CiWindowsScaler {
    # Stops the Windows scaler through its stop file, which ends its runners: a job running
    # on one fails. Whatever outlives it, a scaler or a runner a crash left, is ended here.
    [CmdletBinding(SupportsShouldProcess)]
    param()
    if (-not (Test-Path -LiteralPath $script:WindowsDir) -or -not $PSCmdlet.ShouldProcess('the Windows scaler', 'Stop')) {
        return
    }
    $mine = { param($p) $p.ExecutablePath -and $p.ExecutablePath.StartsWith($script:WindowsDir, [StringComparison]::OrdinalIgnoreCase) }
    $scalers = @(Get-CimInstance Win32_Process -Filter "Name LIKE 'scaler-%.exe'" | Where-Object { & $mine $_ })
    if ($scalers) {
        Set-Content -LiteralPath $script:WindowsStop -Value 'stop'
        $deadline = (Get-Date).AddSeconds(45)
        while ((Get-Date) -lt $deadline -and ($scalers | Where-Object { Get-Process -Id $_.ProcessId -ErrorAction SilentlyContinue })) {
            Start-Sleep -Seconds 1
        }
    }
    foreach ($process in Get-CimInstance Win32_Process | Where-Object { & $mine $_ }) {
        taskkill.exe /T /F /PID $process.ProcessId 2>&1 | Out-Null
    }
    Remove-Item -LiteralPath $script:WindowsStop -ErrorAction SilentlyContinue
}

function Get-CiUnsafeRepo {
    # The config's public repos whose pull requests from forks don't wait for approval of
    # every outside contributor's workflow runs, each as "repo (policy)". A fork's pull
    # request runs its own copy of the workflows, which could name the runners' label, so
    # Start-CiRunner serves none of the repos while one is listed here. Throws when GitHub
    # can't say.
    param([Parameter(Mandatory)] [hashtable] $Config)
    foreach ($repo in $Config.Repos) {
        $visibility = gh api "repos/$($Config.Owner)/$repo" --jq '.visibility' 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Couldn't read whether $repo is public: $visibility"
        }
        if ("$visibility".Trim() -ne 'public') {
            continue
        }
        $policy = gh api "repos/$($Config.Owner)/$repo/actions/permissions/fork-pr-contributor-approval" --jq '.approval_policy' 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Couldn't read which outside contributors' workflow runs $repo holds for approval: $policy"
        }
        if ("$policy".Trim() -ne 'all_external_contributors') {
            "$repo ($("$policy".Trim()))"
        }
    }
}

function Get-CiRefusal {
    # Why Start-CiRunner won't serve the repos, naming each of Get-CiUnsafeRepo's and the
    # setting that makes it safe.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string[]] $Unsafe
    )
    $many = $Unsafe.Count -gt 1
    return ("Not serving the repos: {0} {1} public and {2} an outside contributor's pull request run its own workflows without approval, " +
        'which could run anything on these runners. For each: gh api -X PUT repos/{3}/<repo>/actions/permissions/fork-pr-contributor-approval ' +
        '-f approval_policy=all_external_contributors (runner/README.md, Setting it up, step 5), or take it out of the config; then start the runners again.') -f
    ($Unsafe -join ', '), $(if ($many) { 'are' } else { 'is' }), $(if ($many) { 'let' } else { 'lets' }), $Config.Owner
}

function Step-CiWindowsUpdate {
    # Moves the Windows runners to -Next (Update-CiWindowsRunner's result) once no Windows
    # job is running, since stopping the scaler ends its runners: stops the scaler, which
    # the loop starts again on Next, then removes the older runner and build. Returns
    # whether it did.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [pscustomobject] $Next
    )
    if (Test-CiJobRunning -Config $Config -Kind Windows) {
        return $false
    }
    Write-CiLog 'Restarting the windows scaler on the new runner or build.'
    Stop-CiWindowsScaler
    Remove-CiOldWindowsRunner -Keep $Next
    return $true
}

function Get-CiGitHubRunner {
    # This machine's runners on one repo, found by their name's start, the config's Name.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [Parameter(Mandatory)] [string] $Repo
    )
    $lines = gh api "repos/$($Config.Owner)/$Repo/actions/runners" --paginate --jq '.runners[] | [.id, .name, .status, .busy] | @tsv' 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "Couldn't list $Repo's runners: $lines"
    }
    foreach ($line in $lines) {
        $id, $name, $status, $busy = $line -split "`t"
        if ($name -like "$($Config.Name)-*") {
            [pscustomobject]@{ Repo = $Repo; Id = [long] $id; Name = $name; Status = $status; Busy = $busy -eq 'true' }
        }
    }
}

function Remove-CiGitHubRunner {
    # Deregisters this machine's offline runners (with -All, every one of them), the ones a
    # stop or a crash left behind. GitHub refuses one it still counts as running a job, as it
    # does for a while after a stop removes the job's container; those go in one warning,
    # and a later start removes them once GitHub has failed their jobs.
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [switch] $All
    )
    $kept = [System.Collections.Generic.List[string]]::new()
    foreach ($repo in $Config.Repos) {
        $runners = @(Get-CiGitHubRunner -Config $Config -Repo $repo | Where-Object { $All -or $_.Status -eq 'offline' })
        foreach ($runner in $runners) {
            if ($PSCmdlet.ShouldProcess("$repo/$($runner.Name)", 'Deregister the runner')) {
                $result = gh api -X DELETE "repos/$($Config.Owner)/$repo/actions/runners/$($runner.Id)" 2>&1
                if ($LASTEXITCODE -ne 0) {
                    if ("$result" -match 'is currently running a job') {
                        $kept.Add("$repo/$($runner.Name)")
                    } else {
                        Write-Warning "Couldn't deregister $repo/$($runner.Name): $result"
                    }
                }
            }
        }
    }
    if ($kept.Count) {
        Write-Warning ("GitHub kept {0} runner(s) it still counts as running a job: {1}. Their jobs fail once GitHub sees the runners gone, and the next start deregisters them." -f
            $kept.Count, ($kept -join ', '))
    }
}

function Stop-CiScaler {
    # Stops the scaler, which closes its sessions with GitHub first; the job containers
    # keep running.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string] $Distro)
    if ($PSCmdlet.ShouldProcess($script:ScalerContainer, 'Stop the scaler')) {
        Invoke-CiDistro -Distro $Distro -Command 'docker', 'stop', '--time', '30', $script:ScalerContainer -AllowFailure | Out-Null
    }
}

function Remove-CiContainer {
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [string] $Distro)
    $ids = Invoke-CiDistro -Distro $Distro -Command 'docker', 'ps', '--all', '--quiet', '--filter', "label=$script:JobLabel"
    if ($ids -and $PSCmdlet.ShouldProcess("$(@($ids).Count) job containers", 'Remove')) {
        Invoke-CiDistro -Distro $Distro -Command (@('docker', 'rm', '--force') + @($ids)) | Out-Null
    }
}

function Get-CiWindowsJob {
    # The Windows runners' folders, one for each job from when GitHub assigns it until its
    # runner exits.
    Get-ChildItem -LiteralPath (Join-Path $script:WindowsDir 'jobs') -Directory -ErrorAction SilentlyContinue
}

function Test-CiJobRunning {
    # Whether a job is running: a Linux job's container, or a Windows job's folder; -Kind
    # asks about one of the two alone. A distro that isn't running runs no job, and isn't
    # started to ask; one that doesn't answer, or a WSL that doesn't list its distros,
    # counts as running one, so nothing is stopped or emptied on a guess.
    param(
        [Parameter(Mandatory)] [hashtable] $Config,
        [ValidateSet('Any', 'Linux', 'Windows')] [string] $Kind = 'Any'
    )
    if ($Kind -ne 'Linux' -and (Get-CiWindowsJob)) {
        return $true
    }
    if ($Kind -eq 'Windows') {
        return $false
    }
    try {
        if (-not (Test-CiDistro -Distro $Config.Distro -Running)) {
            return $false
        }
    } catch {
        Write-Verbose "Counting a job as running: $_"
        return $true
    }
    $ids = Invoke-CiDistro -Distro $Config.Distro -AllowFailure -TimeoutSeconds 30 -Command 'docker', 'ps', '--quiet', '--filter', "label=$script:JobLabel"
    return $LASTEXITCODE -ne 0 -or [bool] $ids
}

function Stop-CiStack {
    # What a stop ends once the runner loop is gone: the scalers, every job container (a job
    # running in one fails), this machine's runner registrations, and the distro, which
    # with no other distro running lets WSL stop its VM. A distro that doesn't answer is
    # shut down without asking its Docker first, which ends the scaler and the jobs with it.
    # When GitHub can't be reached the registrations stay, which supervisor.log notes, and
    # the distro is shut down all the same; the next start deregisters them.
    [CmdletBinding(SupportsShouldProcess)]
    param([Parameter(Mandatory)] [hashtable] $Config)
    Stop-CiWindowsScaler
    if (Test-CiDistro -Distro $Config.Distro -Running) {
        if (Test-CiDistroAnswer -Distro $Config.Distro) {
            Stop-CiScaler -Distro $Config.Distro
            Remove-CiContainer -Distro $Config.Distro
        } else {
            Write-CiLog "The $($Config.Distro) distro doesn't answer, so it is shut down without stopping its scaler and containers first."
        }
    }
    try {
        Remove-CiGitHubRunner -Config $Config -All
    } catch {
        Write-CiLog "Couldn't deregister this machine's runners, which the next start does instead: $_"
    }
    if (Test-CiDistro -Distro $Config.Distro -Running) {
        Stop-CiDistro -Distro $Config.Distro
    }
}

function Move-CiLog {
    # Keeps one older copy of a log that has grown past 10 MB.
    param([Parameter(Mandatory)] [string] $Path)
    try {
        if ((Test-Path -LiteralPath $Path) -and (Get-Item -LiteralPath $Path).Length -gt 10MB) {
            Move-Item -LiteralPath $Path -Destination "$Path.old" -Force
        }
    } catch {
        Write-Verbose "The log at $Path is busy; moving it next time. $_"
    }
}

# The scaler, run in the foreground in a thread job so its output reaches the log as it
# comes. Its settings, the token among them, go to it on standard input. The loop removes
# a container an earlier run left before it starts this.
$script:ScalerRun = {
    param($Distro, $Container, $Image, $Setting, $LogPath, $WorkRoot)
    $PSNativeCommandUseErrorActionPreference = $false
    $Setting | wsl.exe -d $Distro -u root --exec docker run --interactive --rm --init --name $Container `
        --volume /var/run/docker.sock:/var/run/docker.sock --volume "${WorkRoot}:${WorkRoot}" $Image 2>&1 |
        ForEach-Object { Add-Content -LiteralPath $LogPath -Value $_ }
    $LASTEXITCODE
}

# The Windows scaler, run the same way.
$script:WindowsScalerRun = {
    param($Exe, $Setting, $LogPath)
    $PSNativeCommandUseErrorActionPreference = $false
    $Setting | & $Exe 2>&1 | ForEach-Object { Add-Content -LiteralPath $LogPath -Value $_ }
    $LASTEXITCODE
}

#endregion

#region Public functions

<#
.SYNOPSIS
    Sets up this machine for the self-hosted runners: the WSL distro with Docker, the config
    file, and the task that runs them.

.DESCRIPTION
    In order, each step skipped where it's already done:
    1. Installs Ubuntu 24.04 as a WSL distro of its own (-Distro), apart from any other.
    2. Runs setup-host.sh in it as root: systemd, no Windows drives or programs reachable
       from it, Docker Engine.
    3. Restarts the distro so its wsl.conf takes effect.
    4. Copies runners.example.psd1 to %USERPROFILE%\.ci-runner\runners.psd1 if no config
       is there yet; list the repos in it before starting.
    5. Registers the "CI runners" scheduled task, which runs Start-CiRunner, hidden and apart
       from any terminal, when `task shared:runner:start` starts it (skipped with -NoTask).
       Nothing starts it on its own: the runners run only between a start and a stop.
    A failed step throws and leaves the earlier ones done; running it again picks up there.

.PARAMETER Distro
    The WSL distro's name; the config's Distro must match it.

.PARAMETER NoTask
    Leaves out the scheduled task, for runners started by hand with Start-CiRunner.

.EXAMPLE
    Import-Module ./runner/CiRunner.psm1; Install-CiRunner
#>
function Install-CiRunner {
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [ValidatePattern('^[A-Za-z0-9._-]+$')]
        [string] $Distro = 'ci-runner',
        [switch] $NoTask
    )
    if (-not (Get-Command gh -ErrorAction SilentlyContinue)) {
        throw 'The GitHub CLI (gh) is not on PATH; the runners ask GitHub about the repos with it.'
    }

    if (-not (Test-CiDistro -Distro $Distro) -and $PSCmdlet.ShouldProcess($Distro, 'Install Ubuntu 24.04 as a WSL distro')) {
        $output = wsl.exe --install Ubuntu-24.04 --name $Distro --no-launch 2>&1
        if ($LASTEXITCODE -ne 0) {
            throw "Couldn't install the $Distro distro: $(($output -join "`n") -replace "`0", '')"
        }
    }

    # Before Wait-CiDocker, which notes in supervisor.log a distro it had to restart.
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    if ($PSCmdlet.ShouldProcess($Distro, 'Set up systemd and Docker Engine')) {
        # The script goes to a file first and runs with no standard input, so nothing it
        # runs (apt-get, say) can read the rest of it as input.
        $setup = Get-Content -Raw -LiteralPath (Join-Path $PSScriptRoot 'setup-host.sh')
        Invoke-CiDistro -Distro $Distro -InputText $setup -TimeoutSeconds 3600 -Command @(
            'bash', '-c', 'f=$(mktemp) && tr -d "\r" > "$f" && { bash "$f" </dev/null; code=$?; rm -f "$f"; exit "$code"; }'
        ) | Out-Null
        Stop-CiDistro -Distro $Distro
        Wait-CiDocker -Distro $Distro
    }

    if (-not (Test-Path -LiteralPath $script:DefaultConfigPath)) {
        Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'runners.example.psd1') -Destination $script:DefaultConfigPath
        Write-Host "List your repos in $script:DefaultConfigPath before starting the runners."
    }

    if (-not $NoTask -and $PSCmdlet.ShouldProcess($script:TaskName, 'Register the scheduled task')) {
        $module = Join-Path $PSScriptRoot 'CiRunner.psm1'
        if ($module -match "['`"]") {
            throw "The module's path, $module, holds a quote, which the task's command can't carry."
        }
        $pwsh = (Get-Command pwsh).Source
        $user = "$env:USERDOMAIN\$env:USERNAME"
        # conhost --headless keeps a console window from opening. The task has no trigger:
        # Invoke-CiRunner.ps1 starts it, and Stop-CiRunner ends it.
        $action = New-ScheduledTaskAction -Execute 'conhost.exe' `
            -Argument "--headless `"$pwsh`" -NoProfile -NonInteractive -Command `"Import-Module '$module'; Start-CiRunner`""
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
            -ExecutionTimeLimit ([TimeSpan]::Zero) -MultipleInstances IgnoreNew
        $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
        Register-ScheduledTask -TaskName $script:TaskName -Action $action `
            -Settings $settings -Principal $principal -Force | Out-Null
        Write-Host "Registered the '$script:TaskName' task; task shared:runner:start, in any repo, starts the runners."
    }
}

<#
.SYNOPSIS
    Runs the self-hosted runners until stopped: the scaler, which starts a fresh container
    for each job GitHub assigns the repos in the config.

.DESCRIPTION
    What the "CI runners" task runs, which `task shared:runner:start` starts. In order:
    1. Refuses to start while another copy runs (its process id is in
       %USERPROFILE%\.ci-runner\supervisor.pid), and refuses to serve the repos while a
       public one among them lets an outside contributor's pull request run its
       workflows without approval (Get-CiUnsafeRepo), naming each such repo and the
       setting that fixes it.
    2. Starts the distro and waits for Docker in it, keeps every container off the
       private networks (Set-CiFirewall), sets the limits the jobs share
       (Set-CiLimit's slice), empties a cache grown past CacheSize (Limit-CiCache), and
       deregisters the offline runners an earlier run left. A distro WSL lists as running
       that doesn't run a command within a minute is shut down and started again, which
       supervisor.log notes; every call into the distro has a time limit, so none of this
       waits on it forever.
    3. Builds the job image for the runner's newest release, with the toolchains
       toolchains.txt records and the newest of their lines the last refresh found baked
       in, and the scaler's image, where either isn't built yet; a new job image takes its
       tag, and reaches a job, only once toolchains.sh has checked it. With WindowsRepos,
       readies the Windows runner and builds the Windows scaler too.
    4. Runs the scaler (scaler/) in a container with the token Set-CiToken saved, or gh's
       without one, and starts it again if it stops. It holds a long poll open on each repo's scale set and starts a runner's
       container for each job GitHub assigns it, up to MaxJobs at once across the repos.
       With WindowsRepos, runs the Windows scaler beside it the same way.
    5. Every 30 seconds, hands the jobs' file cache back to Windows as it goes unread
       (Limit-CiPageCache), all of it once no job is running.
    6. Every six hours, puts the firewall's rules back where a job took them away,
       empties a cache grown past CacheSize, rebuilds what the runner's
       new release or a change to scaler/ needs, and restarts a scaler on it; running
       Linux jobs finish on the image they started on. The Windows scaler, whose stop
       ends its jobs, restarts once none is running, then the older runner is removed.
       Once a week (with the first upkeep, when a start finds the last refresh a week
       old), finds the newest release of each toolchain line and rebuilds the job image
       with them (Update-CiToolchain); supervisor.log says what moved. An upkeep that
       fails anywhere, the refresh among it, is noted there and tried again six hours
       later (Get-CiUpkeepSchedule).
    7. Once no job has run for IdleMinutes (60), and no start has been asked for either
       (Wait-CiIdleStop), stops everything Stop-CiRunner stops and returns, which ends the
       task; IdleMinutes = 0 leaves the runners running.
    Ctrl+C, or Stop-CiRunner, ends it. Logs go to %USERPROFILE%\.ci-runner\logs:
    supervisor.log for this loop, scaler.log and scaler-windows.log for the scalers.

.PARAMETER ConfigPath
    The config; defaults to %USERPROFILE%\.ci-runner\runners.psd1.

.EXAMPLE
    Import-Module ./runner/CiRunner.psm1; Start-CiRunner
#>
function Start-CiRunner {
    [CmdletBinding(SupportsShouldProcess)]
    param([string] $ConfigPath = $script:DefaultConfigPath)
    New-Item -ItemType Directory -Force -Path $script:LogDir | Out-Null
    # Run hidden by the task, an error has nowhere to show but the log.
    try {
        $config = Read-CiConfig -Path $ConfigPath
        # Read once, before the steps that wait on the network: a record that can't be
        # read fails the start at once.
        $toolchain = Get-CiToolchain

        $running = Get-CiLoop
        if ($running) {
            throw "The runners are already running, as process $($running.Id). Stop them with Stop-CiRunner."
        }
        if (-not $PSCmdlet.ShouldProcess("$($config.Repos.Count) repos", 'Start the runners')) {
            return
        }
        Set-Content -LiteralPath $script:PidPath -Value $PID
        # Left by a loop that was killed as it stopped; gone only once this one's id is there.
        Remove-Item -LiteralPath $script:StoppingPath -ErrorAction SilentlyContinue
        Write-CiLog "The runner loop is starting, as process $PID."
        # The scaler writes UTF-8, which its log keeps as it is.
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

        # A scaler for the Linux containers, and one for the Windows processes when the
        # config names Windows repos; each runs in a thread job and starts again if it stops.
        $scalers = [ordered]@{
            linux = [pscustomobject]@{ Log = Join-Path $script:LogDir 'scaler.log'; Job = $null; Delay = 5; NextStart = Get-Date }
        }
        if ($config.WindowsRepos) {
            $scalers.windows = [pscustomobject]@{ Log = Join-Path $script:LogDir 'scaler-windows.log'; Job = $null; Delay = 5; NextStart = Get-Date }
        }
        $windows = $null
        # The Windows runner or build the scaler moves to once no Windows job is running.
        $windowsNext = $null
        $idle = $false
        try {
            # Just after a reboot or a sleep the network can come up after this starts, so the
            # steps that reach GitHub get ten minutes before the start counts as failed.
            $refusal = $null
            foreach ($attempt in 1..20) {
                try {
                    # First, so a repo that isn't safe to serve stops the start at once.
                    $unsafe = @(Get-CiUnsafeRepo -Config $config)
                    if ($unsafe) {
                        $refusal = Get-CiRefusal -Config $config -Unsafe $unsafe
                        break
                    }
                    Wait-CiDocker -Distro $config.Distro
                    Set-CiFirewall -Distro $config.Distro
                    $limits = Set-CiLimit -Config $config
                    Limit-CiCache -Config $config
                    $release = Get-CiRunnerRelease
                    $images = Update-CiImage -Distro $config.Distro -Release $release -Toolchain $toolchain.Baked
                    if ($config.WindowsRepos) {
                        $windows = Update-CiWindowsRunner -Release $release
                        # No Windows scaler runs yet to copy from an older one.
                        Remove-CiOldWindowsRunner -Keep $windows
                    }
                    Remove-CiGitHubRunner -Config $config
                    break
                } catch {
                    if ($attempt -eq 20) {
                        throw
                    }
                    Write-CiLog "Not ready to start (attempt $attempt), trying again in 30 s: $_"
                    Start-Sleep -Seconds 30
                }
            }
            if ($refusal) {
                throw $refusal
            }
            Write-CiLog ("Serving {0} repos as '{1}': up to {2} jobs at once, sharing {3} CPUs ({4}) and {5:N1} GB, each told it has {6} CPUs." -f
                $config.Repos.Count, $config.Name, $limits.MaxJobs, $limits.Cpus, $limits.AllowedCpus, ($limits.Memory / 1GB), $limits.JobCpus)
            if ($config.DockerRepos) {
                Write-CiLog ("Serving {0} repos' Docker jobs as '{1}-docker', the only jobs given the distro's Docker." -f
                    $config.DockerRepos.Count, $config.Name)
            }
            if ($config.WindowsRepos) {
                Write-CiLog ("Serving {0} repos' Windows jobs as '{1}-windows': up to {2} at once." -f
                    $config.WindowsRepos.Count, $config.Name, $config.WindowsMaxJobs)
            }
            if ($config.IdleMinutes) {
                Write-CiLog "The runners stop themselves once no job has run for $($config.IdleMinutes) minutes."
            }

            # The start's steps count as the first upkeep. A refresh that is due comes with
            # the loop's first pass, once the scaler is started, so a start never waits on it.
            $lastUpkeep = Get-Date
            $upkeepFailed = $false
            $lastJob = Get-Date
            $cacheRefused = $false
            while ($true) {
                foreach ($name in @($scalers.Keys)) {
                    $scaler = $scalers[$name]
                    Move-CiLog -Path $scaler.Log
                    if ($scaler.Job -and $scaler.Job.State -in 'Running', 'NotStarted') {
                        continue
                    }
                    if ($scaler.Job) {
                        $ran = (Get-Date) - $scaler.Job.PSBeginTime
                        Write-CiLog "The $name scaler stopped ($($scaler.Job.State), exit $($scaler.Job | Receive-Job 2>&1 | Select-Object -Last 1)) after $([int] $ran.TotalSeconds) s; the end of $(Split-Path -Leaf $scaler.Log) says why."
                        $scaler.Job | Remove-Job -Force
                        $scaler.Job = $null
                        # One that fails at once waits longer each time, up to five minutes.
                        $scaler.Delay = if ($ran.TotalSeconds -ge 60) { 5 } else { [Math]::Min($scaler.Delay * 2, 300) }
                        $scaler.NextStart = (Get-Date).AddSeconds($scaler.Delay)
                    }
                    if ((Get-Date) -lt $scaler.NextStart) {
                        continue
                    }
                    try {
                        if ($name -eq 'linux') {
                            $setting = Get-CiScalerSetting -Config $config -Limits $limits
                            Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds 60 -Command 'docker', 'rm', '--force', $script:ScalerContainer | Out-Null
                            $scaler.Job = Start-ThreadJob -Name 'scaler' -ScriptBlock $script:ScalerRun -ArgumentList @(
                                $config.Distro, $script:ScalerContainer, $images.Scaler, $setting, $scaler.Log, $script:WorkRoot
                            )
                            Write-CiLog "Started the linux scaler on $($images.Scaler), with jobs on $($images.Job)."
                        } else {
                            $setting = Get-CiWindowsScalerSetting -Config $config -RunnerDir $windows.RunnerDir
                            $scaler.Job = Start-ThreadJob -Name 'scaler-windows' -ScriptBlock $script:WindowsScalerRun -ArgumentList @(
                                $windows.Scaler, $setting, $scaler.Log
                            )
                            Write-CiLog "Started the windows scaler, $($windows.Scaler), with jobs on $($windows.RunnerDir)."
                        }
                    } catch {
                        Write-CiLog "Couldn't start the $name scaler, trying again in $($scaler.Delay) s: $_"
                        $scaler.NextStart = (Get-Date).AddSeconds($scaler.Delay)
                    }
                }
                $schedule = Get-CiUpkeepSchedule -Now (Get-Date) -LastUpkeep $lastUpkeep -Refreshed $toolchain.Refreshed -Failed:$upkeepFailed
                if ($schedule.Upkeep) {
                    $lastUpkeep = Get-Date
                    $upkeepFailed = $false
                    try {
                        Set-CiFirewall -Distro $config.Distro
                        Limit-CiCache -Config $config
                        $release = Get-CiRunnerRelease
                        $newer = $null
                        if ($schedule.Refresh) {
                            try {
                                $refreshed = Update-CiToolchain -Distro $config.Distro -Release $release -Current $toolchain
                                $toolchain = $refreshed.Toolchain
                                $newer = $refreshed.Images
                            } catch {
                                # The rest of the upkeep goes on, and the refresh is tried
                                # again with the next one.
                                $upkeepFailed = $true
                                Write-CiLog "The toolchain refresh failed, so the image keeps the toolchains it has; trying again in six hours: $_"
                            }
                        }
                        if (-not $newer) {
                            $newer = Update-CiImage -Distro $config.Distro -Release $release -Toolchain $toolchain.Baked
                        }
                        if ($newer.Job -ne $images.Job) {
                            Write-CiLog "New jobs start on $($newer.Job)."
                        }
                        if ($newer.Scaler -ne $images.Scaler) {
                            Write-CiLog 'Restarting the linux scaler on its new image.'
                            Stop-CiScaler -Distro $config.Distro
                        }
                        $images = $newer
                        if ($config.WindowsRepos) {
                            $newer = Update-CiWindowsRunner -Release $release
                            if ($newer.RunnerDir -ne $windows.RunnerDir -or $newer.Scaler -ne $windows.Scaler) {
                                if (-not $windowsNext) {
                                    Write-CiLog 'The windows scaler restarts on the new runner or build once no Windows job is running.'
                                }
                                $windowsNext = $newer
                            } else {
                                $windowsNext = $null
                            }
                        }
                    } catch {
                        $upkeepFailed = $true
                        Write-CiLog "Upkeep failed, trying again in six hours: $_"
                    }
                }
                if ($windowsNext) {
                    try {
                        if (Step-CiWindowsUpdate -Config $config -Next $windowsNext) {
                            $windows = $windowsNext
                            $windowsNext = $null
                        }
                    } catch {
                        Write-CiLog "Couldn't restart the windows scaler on the new runner or build, trying again in 30 s: $_"
                    }
                }
                $refused = Limit-CiPageCache -Distro $config.Distro
                if ($refused -and -not $cacheRefused) {
                    $cacheRefused = $true
                    Write-CiLog "The kernel won't reclaim the jobs' file cache, so WSL's VM keeps it until the runners stop: $refused"
                }
                if (Test-CiJobRunning -Config $config) {
                    $lastJob = Get-Date
                } elseif ($config.IdleMinutes -and ((Get-Date) - $lastJob).TotalMinutes -ge $config.IdleMinutes) {
                    # The mark comes before the look. A start writes its time before it looks
                    # for the mark, so one asked for now is seen here, or it sees the mark.
                    Set-Content -LiteralPath $script:StoppingPath -Value $PID
                    $wanted = Get-Item -LiteralPath $script:WantedPath -ErrorAction SilentlyContinue
                    if ($wanted -and $wanted.LastWriteTime -gt $lastJob) {
                        $lastJob = $wanted.LastWriteTime
                        Remove-Item -LiteralPath $script:StoppingPath
                    } else {
                        Write-CiLog "No job has run for $($config.IdleMinutes) minutes, so the runners are stopping; task shared:runner:start starts them again."
                        $idle = $true
                        break
                    }
                }
                Start-Sleep -Seconds 30
            }
        } finally {
            Write-CiLog 'Stopping the scalers; running Linux jobs finish, Windows ones end.'
            try {
                Stop-CiScaler -Distro $config.Distro
                if ($config.WindowsRepos) {
                    Stop-CiWindowsScaler
                }
            } catch {
                Write-CiLog "Couldn't stop the scalers: $_"
            }
            foreach ($scaler in $scalers.Values) {
                if ($scaler.Job) {
                    $scaler.Job | Remove-Job -Force
                }
            }
            # Stopped for want of jobs, the loop stops the rest as Stop-CiRunner would, while
            # its process id still says the runners are running.
            if ($idle) {
                try {
                    Stop-CiStack -Config $config
                    Write-CiLog 'The runners are stopped, and the distro is shut down.'
                } catch {
                    Write-CiLog "Couldn't stop everything: $_"
                }
            }
            # The id first: once the mark is gone too, no loop's id says it has stopped.
            Remove-Item -LiteralPath $script:PidPath -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $script:StoppingPath -ErrorAction SilentlyContinue
        }
    } catch {
        Write-CiLog "The runner loop stopped on an error: $_`n$($_.ScriptStackTrace)"
        throw
    }
}

<#
.SYNOPSIS
    Stops the self-hosted runners: the loop, the scaler, every job container, their
    registrations, and the WSL distro.

.DESCRIPTION
    Ends the "CI runners" task and the Start-CiRunner process named in
    %USERPROFILE%\.ci-runner\supervisor.pid, stops the scaler (which closes its sessions
    with GitHub), removes every job container (a job running in one fails, as on a lost
    runner), deregisters this machine's runners from each repo in the config, and shuts
    the distro down; a distro that doesn't answer is shut down without the first two,
    which end with it. With no other distro running, WSL then stops its VM and gives its
    memory back to Windows. The scale sets stay, so a repo whose CI_RUNNER variable names
    them queues its jobs until the next start, and GitHub cancels a job that has waited 24
    hours; delete the variable to send a repo's jobs to GitHub's runners instead.

.PARAMETER ConfigPath
    The config; defaults to %USERPROFILE%\.ci-runner\runners.psd1.

.EXAMPLE
    Import-Module ./runner/CiRunner.psm1; Stop-CiRunner
#>
function Stop-CiRunner {
    [CmdletBinding(SupportsShouldProcess)]
    param([string] $ConfigPath = $script:DefaultConfigPath)
    $config = Read-CiConfig -Path $ConfigPath
    $task = Get-ScheduledTask -TaskName $script:TaskName -ErrorAction SilentlyContinue
    if ($task.State -eq 'Running' -and $PSCmdlet.ShouldProcess($script:TaskName, 'End the task')) {
        $task | Stop-ScheduledTask
    }
    $loop = Get-CiLoop
    if ($loop -and $PSCmdlet.ShouldProcess("process $($loop.Id)", 'Stop the runner loop')) {
        $loop | Stop-Process -Force
    }
    Remove-Item -LiteralPath $script:PidPath, $script:StoppingPath -ErrorAction SilentlyContinue
    Stop-CiStack -Config $config
}

<#
.SYNOPSIS
    Keeps runners that are up from stopping for want of jobs, and waits out a stop that has
    begun; returns whether they are still running.

.DESCRIPTION
    For a start asked for while the "CI runners" task runs. The loop stops itself once no
    job has run for IdleMinutes, and takes a while over it, through which the task still
    says it is running: jobs pushed then would wait for runners that are going away. This
    first writes the time, which the loop counts as a job's, so runners that are up stay up
    for another IdleMinutes. If the loop is stopping already, it waits until that is done
    and the task has ended, and returns $false: the runners are to be started again.

    Throws when the stop hasn't ended within -TimeoutSeconds.

.PARAMETER TimeoutSeconds
    How long to wait for a stop to end; three minutes by default.

.EXAMPLE
    if (-not (Wait-CiIdleStop)) { Start-ScheduledTask -TaskName 'CI runners'; Wait-CiRunner }
#>
function Wait-CiIdleStop {
    [CmdletBinding()]
    [OutputType([bool])]
    param([int] $TimeoutSeconds = 180)
    try {
        Set-Content -LiteralPath $script:WantedPath -Value $PID
    } catch [IO.IOException] {
        # Another start has the file open, writing the same time to it.
        Write-Verbose "Another start is being asked for: $_"
    }
    if (-not (Test-Path -LiteralPath $script:StoppingPath)) {
        return $true
    }
    Write-Host 'The runners are stopping for want of jobs; waiting for that to end.'
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    $stopped = $false
    while (-not $stopped) {
        if ((Get-Date) -ge $deadline) {
            throw "The runners were still stopping after $TimeoutSeconds s; task shared:runner:stop ends them, and task shared:runner:start then starts them afresh."
        }
        Start-Sleep -Seconds 1
        if (-not (Test-Path -LiteralPath $script:StoppingPath)) {
            # The loop saw this start in time and stays up, or a new one has begun.
            if (Get-CiLoop) {
                return $true
            }
            $stopped = (Get-ScheduledTask -TaskName $script:TaskName).State -ne 'Running'
        }
    }
    return $false
}

<#
.SYNOPSIS
    Waits until the runner loop has the scaler running, after the "CI runners" task starts.

.DESCRIPTION
    Returns once the scaler's container runs, which is when the repos' jobs start reaching
    this machine. Throws if the loop isn't running after its first 30 seconds, with the end
    of its log, or if the scaler isn't up within -TimeoutSeconds: a first start builds the
    images, which takes a few minutes. Each look into the distro ends by then too, so a
    distro that doesn't answer can't hold it past -TimeoutSeconds.

.PARAMETER ConfigPath
    The config; defaults to %USERPROFILE%\.ci-runner\runners.psd1.

.PARAMETER TimeoutSeconds
    How long to wait; ten minutes by default.

.EXAMPLE
    Start-ScheduledTask -TaskName 'CI runners'; Wait-CiRunner
#>
function Wait-CiRunner {
    [CmdletBinding()]
    param(
        [string] $ConfigPath = $script:DefaultConfigPath,
        [int] $TimeoutSeconds = 600
    )
    $config = Read-CiConfig -Path $ConfigPath
    $began = Get-Date
    $deadline = $began.AddSeconds($TimeoutSeconds)
    $silent = $false
    while (($left = ($deadline - (Get-Date)).TotalSeconds) -gt 0) {
        if (Get-CiLoop) {
            # Each look ends by the deadline, even in a distro that doesn't answer.
            $scaler = Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds ([Math]::Clamp([int] [Math]::Ceiling($left), 1, 30)) -Command @(
                'docker', 'ps', '--quiet', '--filter', "name=^$script:ScalerContainer$"
            )
            if ($LASTEXITCODE -eq 0 -and $scaler) {
                return
            }
            $silent = $LASTEXITCODE -eq $script:TimeoutExit
        } elseif (((Get-Date) - $began).TotalSeconds -gt 30) {
            $log = Get-Content -LiteralPath (Join-Path $script:LogDir 'supervisor.log') -Tail 5 -ErrorAction SilentlyContinue
            throw "The runner loop isn't running. The end of supervisor.log:`n$($log -join "`n")"
        }
        $left = ($deadline - (Get-Date)).TotalSeconds
        if ($left -gt 0) {
            Start-Sleep -Milliseconds ([int] ([Math]::Min(3, $left) * 1000))
        }
    }
    $why = if ($silent) { " The $($config.Distro) distro doesn't answer; task shared:runner:stop shuts it down, and task shared:runner:start then starts it afresh." } else { '' }
    throw "The scaler wasn't up after $TimeoutSeconds s.$why supervisor.log and scaler.log in $script:LogDir say why."
}

<#
.SYNOPSIS
    Shows the runners: whether the loop and the scaler are running, the limits the jobs
    share, the scaler's last lines, and a row for each job running now; or that the
    distro doesn't answer, when it runs no command within 30 seconds.

.PARAMETER ConfigPath
    The config; defaults to %USERPROFILE%\.ci-runner\runners.psd1.

.EXAMPLE
    Import-Module ./runner/CiRunner.psm1; Get-CiRunnerStatus
#>
function Get-CiRunnerStatus {
    [CmdletBinding()]
    param([string] $ConfigPath = $script:DefaultConfigPath)
    $config = Read-CiConfig -Path $ConfigPath
    $loop = Get-CiLoop
    Write-Host "Runner loop: $(if ($loop) { "running as process $($loop.Id)" } else { 'not running' }). Logs: $script:LogDir"
    Write-Host (Get-CiTokenNote)
    if ($config.WindowsRepos) {
        $windows = @(Get-Process -Name 'scaler-*' -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith($script:WindowsDir, [StringComparison]::OrdinalIgnoreCase) })
        $jobs = @(Get-CiWindowsJob)
        Write-Host ("Windows scaler: {0}, serving {1} repos as '{2}-windows'; {3} runner(s) up." -f
            $(if ($windows) { "running as process $($windows[0].Id)" } else { 'not running' }), $config.WindowsRepos.Count, $config.Name, $jobs.Count)
        $log = Join-Path $script:LogDir 'scaler-windows.log'
        if (Test-Path -LiteralPath $log) {
            Get-Content -LiteralPath $log -Tail 3 | ForEach-Object { Write-Host "  $_" }
        }
    }
    if (-not (Test-CiDistro -Distro $config.Distro)) {
        Write-Host "The $($config.Distro) distro isn't installed; run Install-CiRunner."
        return
    }
    if (-not (Test-CiDistro -Distro $config.Distro -Running)) {
        Write-Host "The $($config.Distro) distro is shut down; task shared:runner:start starts it."
        return
    }
    if (-not (Test-CiDistroAnswer -Distro $config.Distro)) {
        Write-Host "The $($config.Distro) distro is running but doesn't answer; task shared:runner:stop shuts it down, and task shared:runner:start then starts it afresh."
        return
    }
    $scaler = Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds 30 -Command @(
        'docker', 'ps', '--filter', "name=^$script:ScalerContainer$", '--format', '{{.Status}}'
    )
    Write-Host "Scaler: $(if ($scaler) { $scaler } else { 'not running' }), serving $($config.Repos.Count) repos as '$($config.Name)'$(if ($config.DockerRepos) { ", and $($config.DockerRepos.Count) repos' Docker jobs as '$($config.Name)-docker'" })."
    $limits = Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds 30 -Command @(
        'systemctl', 'show', $script:Slice, '--property', 'AllowedCPUs,MemoryMax,MemoryCurrent'
    )
    $share = if (Test-Path -LiteralPath $script:LimitsPath) { (Get-Content -LiteralPath $script:LimitsPath -Raw | ConvertFrom-Json).JobCpus }
    Write-Host "Jobs' limits and use: $($limits -join ', ')$(if ($share) { "; each job told it has $share CPUs" })"
    $fence = Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds 30 -Command $script:FirewallPath, 'check'
    Write-Host "Private networks: $(if ($LASTEXITCODE -eq 0) { 'closed to every container' } else { "open to the containers, which the next start or upkeep closes: $($fence -join ' ')" })"
    try {
        $toolchain = Get-CiToolchain
        Write-Host ("Toolchains baked: {0}; {1}." -f (($toolchain.Baked | ForEach-Object { "$($_.Tool -replace '^(module|go):') $($_.Version)" }) -join ', '),
            $(if ($toolchain.Refreshed) { "the refresh last ran $($toolchain.Refreshed.ToString('yyyy-MM-dd HH:mm'))" } else { 'the refresh hasn''t run yet' }))
    } catch {
        Write-Host "Toolchains baked: can't say, $_"
    }
    $log = Join-Path $script:LogDir 'scaler.log'
    if (Test-Path -LiteralPath $log) {
        Get-Content -LiteralPath $log -Tail 5 | ForEach-Object { Write-Host "  $_" }
    }
    Invoke-CiDistro -Distro $config.Distro -AllowFailure -TimeoutSeconds 30 -Command @(
        'docker', 'ps', '--filter', "label=$script:JobLabel",
        '--format', '{{.Label "ci-runner.repo"}}|{{.Label "ci-runner.runner"}}|{{.RunningFor}}|{{.Image}}'
    ) | Where-Object { $_ } | ForEach-Object {
        $repo, $runner, $running, $image = $_ -split '\|'
        [pscustomobject]@{ Repo = $repo; Runner = $runner; Started = $running; Image = $image }
    }
}

#endregion

Export-ModuleMember -Function Install-CiRunner, Start-CiRunner, Stop-CiRunner, Wait-CiRunner, Wait-CiIdleStop, Get-CiRunnerStatus, Set-CiToken
