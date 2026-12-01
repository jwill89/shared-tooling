#Requires -Version 7.4
<#
The Linux host the deploy module's suites run its remote shell on, as root: WSL Ubuntu from
Windows (wsl.exe -u root), and this machine itself on Linux (as root, or through sudo -n). The
remote shell needs the real thing, systemd, runuser, flock, sqlite3 and Apache among it, so
these suites are tagged RemoteShell and CI runs them on GitHub's ubuntu-24.04 alone.

A script runs as the module's own run command runs it, `$SHELL -c` with standard input empty
and its errors merged into its output, in a process group of its own (setsid -w), so a kill-once
line placed in it can cut the whole run off with kill -9 0, as a dropped connection leaves a
step part way. Each suite names a folder of its own under /var/tmp/sd-pester, which is also the
SSH user's home for its scripts, so suites never share markers or files.
#>

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

# The WSL distro that stands in for the host on Windows.
$script:Distro = if ($env:SD_TEST_DISTRO) { $env:SD_TEST_DISTRO } else { 'Ubuntu' }
$script:Base = '/var/tmp/sd-pester'
$script:Root = $null
$script:KeepAlive = $null
$utf8 = [System.Text.UTF8Encoding]::new($false)
$script:Utf8 = $utf8

function Get-HostCommand {
    # The program and arguments that run a bash command line as root on the host.
    param([string]$Command)
    if ($IsWindows) {
        return @('wsl.exe', @('-d', $script:Distro, '-u', 'root', '--exec', 'bash', '-c', $Command))
    }
    $id = (& id -u)
    if ($id -eq '0') { return @('bash', @('-c', $Command)) }
    @('sudo', @('-n', '-H', 'bash', '-c', $Command))
}

function Open-HostProcess {
    param([string]$Command)
    $program, $arguments = Get-HostCommand -Command $Command
    $start = [System.Diagnostics.ProcessStartInfo]::new($program)
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    [System.Diagnostics.Process]::Start($start)
}

function Initialize-LinuxHost {
    <#
    .SYNOPSIS
    Checks the host answers as root and gives the calling suite its folder, emptied: /var/tmp/sd-pester/<Name>, its home inside. Returns the folder.
    #>
    param([Parameter(Mandatory)] [ValidatePattern('^[a-z0-9-]+$')] [string]$Name)
    $script:Root = "$script:Base/$Name"
    if ($IsWindows -and -not $script:KeepAlive) {
        # WSL stops an idle distro, and with it systemd and whatever a test started.
        $script:KeepAlive = Open-HostProcess -Command 'exec sleep 7200'
    }
    $check = Invoke-LinuxHost -Script "id -u; rm -rf '$script:Root'; mkdir -p '$script:Root/home'; command -v setsid flock runuser systemctl sqlite3 >/dev/null && echo tools-ok"
    if ($check.ExitCode -ne 0 -or $check.Lines[0] -ne '0' -or $check.Lines -notcontains 'tools-ok') {
        throw "No Linux host to run the remote shell on as root (exit $($check.ExitCode)): $($check.Lines -join ' '). On Windows it is WSL's $script:Distro distro; on Linux, root or passwordless sudo, with systemd, util-linux and sqlite3."
    }
    $script:Root
}

function Close-LinuxHost {
    <#
    .SYNOPSIS
    Removes the calling suite's folder on the host, and on Windows lets the distro idle again.
    #>
    param([switch]$Keep)
    if ($script:Root -and -not $Keep) { $null = Invoke-LinuxHost -Script "rm -rf '$script:Root'" }
    if ($script:KeepAlive) {
        try { $script:KeepAlive.Kill() } catch [System.InvalidOperationException] { Write-Verbose 'The keep-alive had ended.' }
        $script:KeepAlive = $null
    }
}

function Get-RunnerLine {
    # Reads the script from standard input, then runs it as the module's run command does.
    $sshHome = if ($script:Root) { "$script:Root/home" } else { "$script:Base/home" }
    "s=`$(cat); export HOME='$sshHome' SHELL=/bin/bash; mkdir -p `"`$HOME`"; cd `"`$HOME`"; setsid -w /bin/bash -c `"`$s`" </dev/null 2>&1"
}

function Get-KillOnceLine {
    <#
    .SYNOPSIS
    A shell line that kills its whole run (kill -9 0) the first time it runs, and does nothing after; a test places it in a script itself where -KillBefore can't, such as inside a condition. Clear-KillOnce lets it fire again.
    #>
    param([Parameter(Mandatory)] [ValidatePattern('^[a-z0-9-]+$')] [string]$Name)
    "if [ ! -e '$script:Root/killed-$Name' ]; then : > '$script:Root/killed-$Name'; kill -9 0; fi"
}

function Clear-KillOnce {
    <#
    .SYNOPSIS
    Lets every kill-once line of the calling suite fire again.
    #>
    $null = Invoke-LinuxHost -Script "rm -f '$script:Root'/killed-*"
}

function Invoke-LinuxHost {
    <#
    .SYNOPSIS
    Runs a script on the host as root, as the module's run command would, and returns what Invoke-SshOnce returns: ExitCode, Lines, ClientError (none) and Started.

    .PARAMETER KillBefore
    Cut the run off once, with kill -9 of its process group, just before the first line that holds this text. A second run of the same script, with the same text, runs whole. 137 is the exit of a run cut off.
    #>
    param(
        [Parameter(Mandatory, Position = 0)] [string]$Script,
        [string]$KillBefore
    )
    $text = $Script -replace "`r", ''
    if ($KillBefore) {
        $name = [Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($script:Utf8.GetBytes("$KillBefore`n$text"))).Substring(0, 16).ToLowerInvariant()
        $lines = [System.Collections.Generic.List[string]]($text -split "`n")
        $at = $lines.FindIndex([Predicate[string]] { param($line) $line.Contains($KillBefore) })
        if ($at -lt 0) { throw "No line holds '$KillBefore', so the run can't be cut off there." }
        $lines.Insert($at, (Get-KillOnceLine -Name $name))
        $text = $lines -join "`n"
    }
    $process = Open-HostProcess -Command (Get-RunnerLine)
    try {
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        $bytes = $script:Utf8.GetBytes($text)
        $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
        $process.StandardInput.Close()
        $process.WaitForExit()
        $lines = @(($out.Result + $err.Result) -replace "`r", '' -split "`n")
        if ($lines.Count -and $lines[-1] -eq '') { $lines = @($lines | Select-Object -SkipLast 1) }
        [pscustomobject]@{
            ExitCode    = $process.ExitCode
            Lines       = [string[]]$lines
            ClientError = [string[]]@()
            Started     = $true
            Output      = $lines -join "`n"
        }
    } finally {
        $process.Dispose()
    }
}

function Invoke-LinuxStream {
    <#
    .SYNOPSIS
    Runs a command on the host as root with a local file as its standard input or its standard output, byte for byte, and returns what Invoke-SshStream returns: Ok, Err and Elapsed.
    #>
    param([string]$Command, [string]$InputFile, [string]$OutputFile)
    $sshHome = if ($script:Root) { "$script:Root/home" } else { "$script:Base/home" }
    $process = Open-HostProcess -Command "export HOME='$sshHome' SHELL=/bin/bash; mkdir -p `"`$HOME`"; cd `"`$HOME`"; $Command"
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $err = $process.StandardError.ReadToEndAsync()
        if ($InputFile) {
            $source = [System.IO.File]::OpenRead($InputFile)
            try { $source.CopyTo($process.StandardInput.BaseStream) } finally { $source.Dispose() }
        }
        $process.StandardInput.Close()
        if ($OutputFile) {
            $target = [System.IO.File]::Create($OutputFile)
            try { $process.StandardOutput.BaseStream.CopyTo($target) } finally { $target.Dispose() }
        } else {
            $null = $process.StandardOutput.ReadToEnd()
        }
        $process.WaitForExit()
        [pscustomobject]@{ Ok = $process.ExitCode -eq 0; Err = ($err.Result -replace "`r", '').Trim(); Elapsed = $watch.Elapsed }
    } finally {
        $process.Dispose()
    }
}

function Get-TestConnection {
    <#
    .SYNOPSIS
    A connection for the module's functions whose transport the suite mocks: never opened, so nothing reconnects, and no client ever runs.
    #>
    [pscustomobject]@{
        PSTypeName         = 'SharedDeploy.Connection'
        VpsHost            = 'host.example.com'
        VpsUser            = 'root'
        KeyPath            = ''
        Target             = 'root@host.example.com'
        Transport          = 'OpenSSH'
        HostKey            = ''
        HostKeyPin         = $null
        HostKeyArgs        = [string[]]@()
        Plink              = $null
        Ssh                = 'ssh'
        Client             = 'ssh'
        SshFolder          = ''
        ControlPath        = ''
        Opened             = $false
        Holder             = $null
        HolderLog          = @()
        OpenTimeoutSeconds = 30
    }
}

Export-ModuleMember -Function Initialize-LinuxHost, Close-LinuxHost, Get-KillOnceLine, Clear-KillOnce, Invoke-LinuxHost, Invoke-LinuxStream, Get-TestConnection
