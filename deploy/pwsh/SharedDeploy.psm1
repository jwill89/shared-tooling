#Requires -Version 7.6
<#
SharedDeploy: the helpers and flow pieces a project's deploy script is built from. Nothing
here names a host, user, key or address: those stay in each project's git-ignored
deploy.config.ps1.

The shape of every deploy: everything it needs packed into ONE archive, one upload, then
one remote run that unpacks it to a staging folder, checks its SHA-256 and file count, and
only then runs the steps. The remote steps ride ONE SSH connection, held open and reopened
if it drops, through one of two SSH clients: on Windows a background plink with PuTTY's
connection sharing (-share), elsewhere an OpenSSH master (ControlMaster), which Windows'
own ssh cannot run. On plink a transfer of 1 MB or more runs on a connection of its own,
since a channel of PuTTY's shared connection moves one small window a round trip; an
OpenSSH channel has no such limit. The module opens at most four connections in any 30
seconds, so a host that runs `ufw limit ssh` (six in 30 seconds) never refuses one. pscp
and scp are not used: uploads and downloads stream through the SSH client.
#>

$ErrorActionPreference = 'Stop'
# Every native call here checks $LASTEXITCODE itself, with its own message. A profile that
# turns this on would make the call throw first, before the message.
$PSNativeCommandUseErrorActionPreference = $false

# git writes UTF-8, which PowerShell would read in the console's code page.
Import-Module -Name (Join-Path -Path $PSScriptRoot -ChildPath '..' -AdditionalChildPath '..', 'repo', 'Utf8Output.psm1') -Force

# `ufw limit ssh` refuses an address after six connections in 30 seconds. A retry waits
# this long first, so the window has passed.
$script:RetryDelaySeconds = 35
# What plink or ssh prints on its own error output when the connection failed. It is
# matched against the client's error output alone, never a remote script's, which runs
# with its errors merged into its standard output.
$script:ConnectionFailurePattern = 'Network error|Connection (timed out|refused|reset|abandoned)|Unable to (open connection|authenticate)|Server unexpectedly closed|ssh: connect to host|kex_exchange_identification|Connection closed by|Connection to \S+ closed by remote host|client_loop:|mux_client_|Control socket connect|Timeout, server \S+ not responding|the held SSH connection is gone'
# What ssh or plink prints when it cannot look the host's name up. That is no dropped
# connection and no rate limit, and waiting does not change it.
$script:ResolveFailurePattern = 'Could not resolve hostname|Host does not exist'
# What plink or ssh prints when it refuses the host's key: not cached or known, changed,
# or not the pinned one ("Host key not in manually configured list", "Host key
# verification failed."). Waiting does not change that answer.
$script:HostKeyFailurePattern = '(?i)\bhost key\b|POTENTIAL SECURITY BREACH'
# A systemd service's name, as the functions that take one accept it: no leading - or .,
# so it can never read as an option or a hidden name.
$script:ServiceNamePattern = '^[A-Za-z0-9_@][A-Za-z0-9_.@-]*\z'
# plink -share hands its command to the shared connection in one message, and a command
# over about 16 KB ends that pipe ("Error 109: The pipe has been ended") before the host
# sees any of it, while the shared connection stays up. So a remote script travels on the
# client's standard input, and plink's command itself stays well under that.
$script:MaxCommandBytes = 8KB
# The host runs a script as `$SHELL -c <script>`, and Linux takes at most 128 KB, less its
# closing NUL, in one argument.
$script:MaxScriptBytes = 128KB - 1
# On plink, a transfer this large or larger runs on an SSH connection of its own. A channel
# of a shared connection keeps PuTTY's small fixed window, so it moves one window a round
# trip, well under 1 MB/s to a distant host; plink alone on its connection (-noshare, with
# no forwarding) runs in PuTTY's simple mode, whose window has no limit. A channel of an
# OpenSSH master opens a 2 MB window, faster than a connection of its own even 30 ms away,
# so on OpenSSH every transfer rides the held connection.
$script:OwnConnectionBytes = 1MB
# How long an OpenSSH master stays up with no command riding it. Close-DeployConnection
# ends it at once; this bounds one left behind by a script that ended without it.
$script:ControlPersistSeconds = 600
# What a command on an OpenSSH master's channel runs when the master is gone, in place of
# a connection of its own that the module has not counted: it fails at once, saying so.
$script:SshGuardCommand = 'sh -c "echo shared-deploy: the held SSH connection is gone, so nothing was sent >&2; exit 1"'
# The most new SSH connections this module opens in any 30 seconds: under the six `ufw
# limit ssh` allows, with room left for a connection from elsewhere.
$script:ConnectionBudget = 4
$script:ConnectionWindowSeconds = 30
# When this module opened each of its recent connections, oldest first.
$script:ConnectionTimes = [System.Collections.Generic.List[datetime]]::new()
# The line the host prints once a script has arrived whole, just before it runs.
$script:StartedLine = 'shared-deploy: script started'
# The command the SSH client runs for each remote script. It reads the script from
# standard input and runs it only if its SHA-256 matches, so a script cut short in transit
# never runs part of itself. It runs it as sshd would have, with `$SHELL -c`, with standard
# input empty, so nothing in it can read the rest of the script, and its errors merged into
# its output in the order they were written.
$script:RunScriptCommand = 's=$(cat); if [ "$(printf %s "$s" | sha256sum)" = ''<hash>  -'' ]; then echo ''<started>''; exec "${SHELL:-/bin/sh}" -c "$s" </dev/null 2>&1; fi; echo ''The script reached the host incomplete, so none of it ran.'' >&2; exit 125'
# The connection the remote functions use when they are not handed one.
$script:DefaultConnection = $null
# Database snapshots kept on the host, and pulled copies kept here.
$script:SnapshotKeep = 3
# Every plink holding a shared connection open, so none outlives the session.
$script:Holders = [System.Collections.Generic.List[System.Diagnostics.Process]]::new()
# Every OpenSSH connection with a folder of its own (its master's socket, its known_hosts),
# so each master is ended and each folder removed with the session.
$script:SshConnections = [System.Collections.Generic.List[object]]::new()
# Which tar on this machine is GNU tar, by its path.
$script:GnuTar = @{}
# The folder under the temp folder that Expand-DeployTemplate and Compress-DeployArchive write
# into, one for each PowerShell process, made on first use (Get-DeployTempFolder) and removed
# when the module is removed or PowerShell exits.
$script:TemplateFolder = $null

# Two Windows calls the connection holder needs. While it starts, PowerShell's own standard
# handles are made non-inheritable, so the long-lived holder does not keep the deploy
# script's output pipe open (anything reading that output would wait for it). And it joins
# a job object that ends it when this PowerShell process ends, however that happens.
if ($IsWindows -and -not ('SharedDeploy.NativeMethods' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

namespace SharedDeploy
{
    public static class NativeMethods
    {
        [StructLayout(LayoutKind.Sequential)]
        struct BasicLimit
        {
            public long PerProcessUserTimeLimit;
            public long PerJobUserTimeLimit;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize;
            public UIntPtr MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass;
            public uint SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct IoCounters
        {
            public ulong ReadOperationCount;
            public ulong WriteOperationCount;
            public ulong OtherOperationCount;
            public ulong ReadTransferCount;
            public ulong WriteTransferCount;
            public ulong OtherTransferCount;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct ExtendedLimit
        {
            public BasicLimit BasicLimitInformation;
            public IoCounters IoInfo;
            public UIntPtr ProcessMemoryLimit;
            public UIntPtr JobMemoryLimit;
            public UIntPtr PeakProcessMemoryUsed;
            public UIntPtr PeakJobMemoryUsed;
        }

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern IntPtr GetStdHandle(int nStdHandle);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetHandleInformation(IntPtr hObject, out uint lpdwFlags);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetHandleInformation(IntPtr hObject, uint dwMask, uint dwFlags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr CreateJobObject(IntPtr lpJobAttributes, string lpName);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool SetInformationJobObject(IntPtr hJob, int infoClass, ref ExtendedLimit info, int length);

        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool AssignProcessToJobObject(IntPtr hJob, IntPtr hProcess);

        const uint HandleFlagInherit = 1;
        const int JobObjectExtendedLimitInformation = 9;
        const uint KillOnJobClose = 0x2000;
        static readonly int[] Std = { -10, -11, -12 };
        static IntPtr job = IntPtr.Zero;

        // Clears the inherit flag on stdin, stdout and stderr; returns which had it.
        public static bool[] HideStandardHandles()
        {
            bool[] had = new bool[Std.Length];
            for (int i = 0; i < Std.Length; i++)
            {
                IntPtr handle = GetStdHandle(Std[i]);
                uint flags;
                if (handle != IntPtr.Zero && handle != new IntPtr(-1) && GetHandleInformation(handle, out flags) && (flags & HandleFlagInherit) != 0)
                {
                    had[i] = SetHandleInformation(handle, HandleFlagInherit, 0);
                }
            }
            return had;
        }

        public static void RestoreStandardHandles(bool[] had)
        {
            for (int i = 0; i < Std.Length && i < had.Length; i++)
            {
                if (had[i]) { SetHandleInformation(GetStdHandle(Std[i]), HandleFlagInherit, HandleFlagInherit); }
            }
        }

        // Puts a process in a job that ends it when this process ends.
        public static bool EndWithThisProcess(IntPtr process)
        {
            if (job == IntPtr.Zero)
            {
                IntPtr created = CreateJobObject(IntPtr.Zero, null);
                if (created == IntPtr.Zero) { return false; }
                ExtendedLimit info = new ExtendedLimit();
                info.BasicLimitInformation.LimitFlags = KillOnJobClose;
                if (!SetInformationJobObject(created, JobObjectExtendedLimitInformation, ref info, Marshal.SizeOf(typeof(ExtendedLimit)))) { return false; }
                job = created;
            }
            return AssignProcessToJobObject(job, process);
        }
    }
}
'@
}

function Stop-AllHolder {
    <#
    .SYNOPSIS
    Ends every connection holder and OpenSSH master this module started, and removes the OpenSSH connections' folders (the fallback when a script did not close its connection).
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param()
    foreach ($holder in @($script:Holders)) {
        try {
            if (-not $holder.HasExited -and $PSCmdlet.ShouldProcess("plink $($holder.Id)", 'Stop the shared SSH connection')) { $holder.Kill() }
        } catch [System.InvalidOperationException] {
            Write-Verbose 'A connection holder had already exited.'
        }
    }
    $script:Holders.Clear()
    foreach ($connection in @($script:SshConnections)) {
        if ($PSCmdlet.ShouldProcess($connection.Target, 'Stop the OpenSSH master and remove its folder')) { Remove-SshFolder -Connection $connection -Confirm:$false }
    }
}

function Remove-TemplateFolder {
    <#
    .SYNOPSIS
    Removes the folders of filled templates that Expand-DeployTemplate wrote: this process's, and any left by a PowerShell process that has ended.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([switch]$StaleOnly)
    $temp = [System.IO.Path]::GetTempPath()
    foreach ($folder in Get-ChildItem -LiteralPath $temp -Directory -Filter 'shared-deploy-*' -ErrorAction SilentlyContinue) {
        # shared-deploy-<process ID>-<16 random hex digits>, or an earlier release's name
        # without the random part.
        if ($folder.Name -notmatch '^shared-deploy-(\d{1,10})(-[0-9a-f]{16})?\z') { continue }
        # A number past a process ID's range names no process, so its folder is left behind.
        $owner = [long]$Matches[1]
        $mine = $owner -eq $PID
        if ($mine -and $StaleOnly) { continue }
        if (-not $mine -and $owner -le [int]::MaxValue -and (Get-Process -Id $owner -ErrorAction SilentlyContinue)) { continue }
        if ($PSCmdlet.ShouldProcess($folder.FullName, 'Remove the filled templates')) {
            Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

# If an interactive PowerShell exits without Close-DeployConnection, its exit still ends the
# holder or master. PowerShell raises no exit event for a script run with -File or
# -Command: there a plink holder's job object ends it on Windows, and the next connection
# opened ends an OpenSSH master left behind (Remove-StaleSshFolder).
$script:ExitingJob = Register-EngineEvent -SourceIdentifier ([System.Management.Automation.PsEngineEvent]::Exiting) -Action {
    Stop-AllHolder -Confirm:$false
    Remove-TemplateFolder -Confirm:$false
}
$ExecutionContext.SessionState.Module.OnRemove = {
    Stop-AllHolder -Confirm:$false
    Remove-TemplateFolder -Confirm:$false
    $subscriber = Get-EventSubscriber -SourceIdentifier ([System.Management.Automation.PsEngineEvent]::Exiting) -ErrorAction SilentlyContinue |
        Where-Object { $_.Action -eq $script:ExitingJob }
    if ($subscriber) { Unregister-Event -SubscriptionId $subscriber.SubscriptionId -ErrorAction SilentlyContinue }
}

#region Private helpers

function Get-ActiveConnection {
    <#
    .SYNOPSIS
    Returns the connection to use: the one passed, else the one Open-DeployConnection or Resolve-DeployConnection stored.
    #>
    param([object]$Connection)
    if ($Connection) { return $Connection }
    if ($script:DefaultConnection) { return $script:DefaultConnection }
    throw 'No deploy connection. Call Open-DeployConnection first, or pass -Connection.'
}

function ConvertTo-ShellLiteral {
    <#
    .SYNOPSIS
    Quotes a value for a POSIX shell: single quotes, with any single quote inside escaped.
    #>
    param([AllowNull()] [AllowEmptyString()] [string]$Value)
    "'" + ([string]$Value).Replace("'", "'\''") + "'"
}

function Join-ShellScript {
    <#
    .SYNOPSIS
    Builds a shell block: set -e, name='value' lines, then the body parts; a ( ... ) subshell unless -Outer.
    #>
    param(
        [System.Collections.Specialized.OrderedDictionary]$Variable,
        [string[]]$Body,
        [switch]$Outer
    )
    $lines = [System.Collections.Generic.List[string]]::new()
    if (-not $Outer) { $lines.Add('(') }
    $lines.Add('set -e')
    foreach ($name in $Variable.Keys) {
        $lines.Add("$name=$(ConvertTo-ShellLiteral -Value $Variable[$name])")
    }
    foreach ($part in $Body) {
        if ($part) { $lines.Add($part) }
    }
    if (-not $Outer) { $lines.Add(')') }
    ($lines -join "`n") -replace "`r", ''
}

function Get-PathKey {
    <#
    .SYNOPSIS
    A short, stable name for a remote path, used to name its staging folder and marker files.
    #>
    param([string]$Value)
    $bytes = [System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes($Value))
    ([System.Convert]::ToHexString($bytes)).Substring(0, 16).ToLowerInvariant()
}

function Assert-SafeRemoteName {
    <#
    .SYNOPSIS
    Throws unless a name is one the remote steps can remove, rename and list safely.
    #>
    param([string]$Value, [string]$What, [switch]$AllowSlash)
    $pattern = if ($AllowSlash) { '^[A-Za-z0-9._/@-]+\z' } else { '^[A-Za-z0-9._@-]+\z' }
    $parts = $Value -split '/'
    # Counted, since a filter that finds only an empty part returns '', which reads as false.
    # A part starting with - would read as an option to tar or a command on the host.
    if (-not $Value -or $Value -notmatch $pattern -or $Value.StartsWith('/') -or @($parts | Where-Object { $_ -in '', '.', '..' -or $_.StartsWith('-') }).Count) {
        throw "$What '$Value' must be a plain relative name (letters, digits, . _ - @$(if ($AllowSlash) { ' and /' })), not empty, '.' or '..', and with no part starting with -."
    }
}

function Assert-RemotePath {
    <#
    .SYNOPSIS
    Throws unless a remote path is non-empty, on one line, and not the filesystem root.
    #>
    param([string]$Value, [string]$What)
    if (-not $Value -or $Value -match '[\r\n]' -or $Value.TrimEnd('/') -eq '') {
        throw "$What '$Value' must be a path on one line, and not the filesystem root."
    }
}

function Assert-RemoteFilePath {
    <#
    .SYNOPSIS
    Throws unless a remote path names a file: absolute, on one line, not ending in /, and with no empty, . or .. part.
    #>
    param([string]$Value, [string]$What)
    $parts = @("$Value".Split('/') | Select-Object -Skip 1)
    if (-not $Value -or $Value -match '[\r\n]' -or -not $Value.StartsWith('/') -or $Value.EndsWith('/') -or @($parts | Where-Object { $_ -in '', '.', '..' }).Count) {
        throw "$What '$Value' must be an absolute path to a file, on one line: starting with /, not ending with /, and with no empty, . or .. part."
    }
}

function Assert-SnapshotPrefix {
    <#
    .SYNOPSIS
    Throws unless a snapshot prefix is an absolute path on one line, not the root, with no empty, . or .. part before its last: the snapshots' folder and the start of their names.
    #>
    param([string]$Value)
    $parts = @("$Value".Split('/'))
    $inner = if ($parts.Count -gt 2) { $parts[1..($parts.Count - 2)] } else { @() }
    if (-not $Value -or $Value -match '[\r\n]' -or -not $Value.StartsWith('/') -or $Value.TrimEnd('/') -eq '' -or
        @($inner | Where-Object { $_ -in '', '.', '..' }).Count -or $parts[-1] -in '.', '..') {
        throw "SnapshotPrefix '$Value' must be an absolute path on one line, with no empty, . or .. part: the snapshots' folder, and the start of their names."
    }
}

function Get-DeployTempFolder {
    <#
    .SYNOPSIS
    This PowerShell process's own folder under the temp folder, for the filled templates and the deploy archive: made on first use under a name no one can guess, open to this user alone off Windows. Any a PowerShell process that has ended left are removed first.
    #>
    if ($script:TemplateFolder -and (Test-Path -LiteralPath $script:TemplateFolder -PathType Container)) { return $script:TemplateFolder }
    Remove-TemplateFolder -StaleOnly -Confirm:$false
    $temp = [System.IO.Path]::GetTempPath()
    do {
        $folder = Join-Path -Path $temp -ChildPath ('shared-deploy-{0}-{1}' -f $PID, [guid]::NewGuid().ToString('N').Substring(0, 16))
    } while (Test-Path -LiteralPath $folder)
    if ($IsWindows) {
        $null = [System.IO.Directory]::CreateDirectory($folder)
    } else {
        $private = [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute'
        $null = [System.IO.Directory]::CreateDirectory($folder, $private)
        # CreateDirectory takes a folder already there as it is.
        if ((Get-Item -LiteralPath $folder -Force).LinkType -or [System.IO.File]::GetUnixFileMode($folder) -ne $private) {
            throw "$folder was there before this process made it, so nothing was written to it."
        }
    }
    $script:TemplateFolder = $folder
    $folder
}

function Split-Owner {
    <#
    .SYNOPSIS
    Splits 'user' or 'user:group' into the two; a bare user also names the group, unless -NoDefaultGroup leaves the group empty for runuser to take the user's own.
    #>
    param([string]$Owner, [switch]$NoDefaultGroup)
    if (-not $Owner) { return @('', '') }
    $user, $group = $Owner -split ':', 2
    $given = [bool]$group
    if (-not $group) { $group = $user }
    foreach ($name in $user, $group) {
        if ($name -notmatch '^[A-Za-z0-9_.][A-Za-z0-9_.-]*\z') { throw "Owner '$Owner' is not a user or user:group." }
    }
    if ($NoDefaultGroup -and -not $given) { $group = '' }
    @($user, $group)
}

function Assert-ServiceName {
    <#
    .SYNOPSIS
    Throws unless a name is a systemd service's, as the parameters that take one accept it; returns $true for ValidateScript.
    #>
    param([string]$Value)
    if ($Value -notmatch $script:ServiceNamePattern) {
        throw "'$Value' is not a service name: letters, digits, _ . @ and -, starting with a letter, a digit, _ or @."
    }
    $true
}

function Get-AssemblyVersion {
    <#
    .SYNOPSIS
    The first "AssemblyVersion" value in a Dalamud manifest or repo index, or empty.
    #>
    param([string]$Text)
    $match = [regex]::Match([string]$Text, '"AssemblyVersion"\s*:\s*"([^"]+)"')
    if ($match.Success) { $match.Groups[1].Value } else { '' }
}

function Test-FileInUse {
    <#
    .SYNOPSIS
    True when a local file exists and another process holds it open (a running dev server): on Windows by opening it for this process alone, on Linux from /proc, elsewhere through lsof when it is installed.

    .DESCRIPTION
    Off Windows an open for this process alone takes only an advisory lock, which a process
    that has the file open without one (SQLite) never notices, so the open files are read
    instead: each process's /proc/<pid>/fd links on Linux, which show this user's processes,
    and lsof on macOS. Without lsof there it answers false.
    #>
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $false }
    if ($IsWindows) {
        try {
            $stream = [System.IO.File]::Open($Path, 'Open', 'ReadWrite', 'None')
            $stream.Dispose()
            return $false
        } catch {
            return $true
        }
    }
    $full = (Resolve-Path -LiteralPath $Path).ProviderPath
    if ($IsLinux) {
        foreach ($folder in [System.IO.Directory]::EnumerateDirectories('/proc')) {
            $id = [System.IO.Path]::GetFileName($folder)
            if ($id -notmatch '^\d+\z' -or [int]$id -eq $PID) { continue }
            try {
                foreach ($fd in [System.IO.Directory]::EnumerateFileSystemEntries("$folder/fd")) {
                    if ([System.IO.FileInfo]::new($fd).LinkTarget -ceq $full) { return $true }
                }
            } catch [System.UnauthorizedAccessException], [System.IO.IOException] {
                # Another user's process, or one that has ended.
                continue
            }
        }
        return $false
    }
    $lsof = Get-Command -Name 'lsof' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $lsof) { return $false }
    $null = & $lsof.Source -t -- $full 2>$null
    $LASTEXITCODE -eq 0
}

function Test-WindowsName {
    <#
    .SYNOPSIS
    True when a path from the host, its parts split by /, can name a file on Windows: no part holds < > : " \ | ? * or a control character, ends in a dot or a space, or is a device name such as CON or COM1.
    #>
    param([string]$Path)
    foreach ($part in $Path.Split('/')) {
        if (-not $part -or $part -match '[<>:"\\|?*\x00-\x1f]' -or $part -match '[. ]$' -or $part -match '^(?i:CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\..*)?$') { return $false }
    }
    $true
}

function Format-ByteSize {
    <#
    .SYNOPSIS
    A size for a message: bytes, KB, MB or GB.
    #>
    param([long]$Bytes)
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N1} MB' -f ($Bytes / 1MB) }
    if ($Bytes -ge 1KB) { return '{0:N0} KB' -f ($Bytes / 1KB) }
    "$Bytes bytes"
}

function Expand-GzipFile {
    <#
    .SYNOPSIS
    Decompresses a .gz file to Destination, replacing any file there.
    #>
    param([string]$Path, [string]$Destination)
    $source = [System.IO.File]::OpenRead($Path)
    try {
        $gzip = [System.IO.Compression.GZipStream]::new($source, [System.IO.Compression.CompressionMode]::Decompress)
        try {
            $target = [System.IO.File]::Create($Destination)
            try { $gzip.CopyTo($target) } finally { $target.Dispose() }
        } finally { $gzip.Dispose() }
    } finally { $source.Dispose() }
}

function Join-ProcessArgument {
    <#
    .SYNOPSIS
    Joins arguments into one command line for Start-Process, quoting those that need it.
    #>
    param([string[]]$Argument)
    $quoted = foreach ($item in $Argument) {
        if ($item -eq '') {
            '""'
        } elseif ($item -notmatch '[\s"]') {
            $item
        } else {
            '"' + (($item -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
        }
    }
    $quoted -join ' '
}

function Write-RemoteLine {
    <#
    .SYNOPSIS
    Prints a remote command's output lines, indented, skipping blank ones.
    #>
    param([string[]]$Line)
    foreach ($item in $Line) {
        if ("$item".Trim()) { Write-Host "    $item" }
    }
}

function Wait-ConnectionSlot {
    <#
    .SYNOPSIS
    Before this module opens a new SSH connection: waits while it has opened its budget of them in the last 30 seconds, then counts the new one.
    #>
    param()
    while ($true) {
        $cutoff = [datetime]::UtcNow.AddSeconds(-$script:ConnectionWindowSeconds)
        while ($script:ConnectionTimes.Count -and $script:ConnectionTimes[0] -le $cutoff) { $script:ConnectionTimes.RemoveAt(0) }
        if ($script:ConnectionTimes.Count -lt $script:ConnectionBudget) { break }
        $wait = [math]::Max(1, [math]::Ceiling(($script:ConnectionTimes[0] - $cutoff).TotalSeconds))
        Write-Host "    Waiting ${wait}s before the next SSH connection, to stay under the host's rate limit (ufw limit ssh)..."
        Start-Sleep -Seconds $wait
    }
    $script:ConnectionTimes.Add([datetime]::UtcNow)
}

function Resolve-SshTransport {
    <#
    .SYNOPSIS
    The SSH client a connection uses: the one named, else $env:DEPLOY_TRANSPORT, else plink on Windows and OpenSSH elsewhere.
    #>
    param([string]$Transport)
    $value = if ($Transport) { $Transport } elseif ($env:DEPLOY_TRANSPORT) { $env:DEPLOY_TRANSPORT } elseif ($IsWindows) { 'Plink' } else { 'OpenSSH' }
    switch ($value) {
        'Plink' { return 'Plink' }
        'OpenSSH' { return 'OpenSSH' }
    }
    throw "Transport '$value' is not one this module has: Plink or OpenSSH."
}

function Resolve-OpenSshClient {
    <#
    .SYNOPSIS
    The OpenSSH client on PATH. Refuses Windows' own, which cannot hold a shared connection, and with -KnownHostsCommand one older than 8.5, which cannot check a fingerprint pin.
    #>
    param([switch]$KnownHostsCommand)
    if ($IsWindows) {
        throw "The OpenSSH transport needs connection sharing (ControlMaster), which Windows' own ssh lacks (""getsockname failed: Not a socket""): every step would open a connection of its own, and ``ufw limit ssh`` refuses a seventh in 30 seconds. On Windows use plink, the default, or run the deploy in WSL."
    }
    $command = Get-Command -Name 'ssh' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $command) { throw 'ssh not found on PATH. Install the OpenSSH client (apt install openssh-client).' }
    if ($KnownHostsCommand) {
        $version = Get-OpenSshVersion -Path $command.Source
        if ($version -and $version -lt [version]'8.5') {
            throw "OpenSSH $version can't check a HostKey given as a fingerprint (KnownHostsCommand came in OpenSSH 8.5). Pin the key itself, the line of the host's /etc/ssh/ssh_host_ed25519_key.pub, or update OpenSSH."
        }
    }
    $command.Source
}

function Get-OpenSshVersion {
    <#
    .SYNOPSIS
    The major and minor version of the OpenSSH client at a path, as ssh -V gives it, or $null when it gives none.
    #>
    param([string]$Path)
    try {
        $said = "$(& $Path -V 2>&1)"
    } catch [System.Management.Automation.CommandNotFoundException] {
        return $null
    }
    if ($said -match 'OpenSSH_(\d+)\.(\d+)') { return [version]"$($Matches[1]).$($Matches[2])" }
    $null
}

function Assert-OpenSshKey {
    <#
    .SYNOPSIS
    Throws unless a key file is one ssh will use: not a PuTTY .ppk, and open to its owner alone.
    #>
    param([string]$Path)
    if ("$(Get-Content -LiteralPath $Path -TotalCount 1)" -like 'PuTTY-User-Key-File-*') {
        throw "$Path is a PuTTY key, which ssh can't read. Write it once in OpenSSH's form with puttygen (putty-tools): puttygen `"$Path`" -O private-openssh -o ~/.ssh/<name>; chmod 600 ~/.ssh/<name>; then point KeyPath there."
    }
    $mode = (Get-Item -LiteralPath $Path).UnixFileMode
    if ($mode -band [System.IO.UnixFileMode]'GroupRead, GroupWrite, GroupExecute, OtherRead, OtherWrite, OtherExecute') {
        throw "ssh won't use a private key others can read, and $Path is open to them ($mode). Make it the owner's alone: chmod 600 `"$Path`". Under /mnt/c in WSL a file can't be; copy the key into the Linux home first."
    }
}

function Test-GnuTar {
    <#
    .SYNOPSIS
    True when the tar at a path is GNU tar rather than bsdtar; asked once for each path.
    #>
    param([string]$Path)
    if (-not $script:GnuTar.ContainsKey($Path)) {
        $script:GnuTar[$Path] = "$(& $Path --version 2>&1 | Select-Object -First 1)" -match 'GNU tar'
    }
    $script:GnuTar[$Path]
}

function Test-OwnConnection {
    <#
    .SYNOPSIS
    True when a transfer of this many bytes runs on an SSH connection of its own: on plink from 1 MB, never on OpenSSH.
    #>
    param([object]$Connection, [long]$Bytes)
    $Connection.Transport -eq 'Plink' -and $Bytes -ge $script:OwnConnectionBytes
}

function Get-SshFolder {
    <#
    .SYNOPSIS
    An OpenSSH connection's folder, for its master's socket and its known_hosts: made on first use, open to this user alone, under the first of the runtime folder ($XDG_RUNTIME_DIR), the temp folder and /tmp that can hold the socket (Test-SshFolderBase).
    #>
    param([object]$Connection)
    if ($Connection.SshFolder -and (Test-Path -LiteralPath $Connection.SshFolder -PathType Container)) { return $Connection.SshFolder }
    $name = 'shared-deploy-ssh-{0}-{1}' -f $PID, [guid]::NewGuid().ToString('N').Substring(0, 8)
    $bases = @(@($env:XDG_RUNTIME_DIR, [System.IO.Path]::GetTempPath(), $(if (-not $IsWindows) { '/tmp' })) |
            Where-Object { $_ -and (Test-Path -LiteralPath $_ -PathType Container) })
    $base = $bases | Where-Object { Test-SshFolderBase -Base $_ -Name $name } | Select-Object -First 1
    if (-not $base) {
        throw "No folder can hold the SSH connection's socket: under $($bases -join ', ') its path is too long for a socket, holds a space, a quote, % or `$, or sits where another user can rename it. Point XDG_RUNTIME_DIR or TMPDIR at a short folder of your own."
    }
    Remove-StaleSshFolder -Ssh $Connection.Ssh -Base $base -Confirm:$false
    $folder = Join-Path -Path $base -ChildPath $name
    $null = [System.IO.Directory]::CreateDirectory($folder, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    $Connection.SshFolder = $folder
    if (-not $script:SshConnections.Contains($Connection)) { $script:SshConnections.Add($Connection) }
    $folder
}

function Test-SshFolderBase {
    <#
    .SYNOPSIS
    True when a folder can hold an OpenSSH connection's folder of this name: the master's socket in it is a path ssh reads as written and a socket can have, and no other user can rename what is in the folder.
    #>
    param([string]$Base, [string]$Name)
    $socket = Join-Path -Path (Join-Path -Path $Base -ChildPath $Name) -ChildPath 'master'
    # The master binds its socket at <path>.<16 random characters> before renaming it, and a
    # socket's path holds at most 103 bytes on macOS and 107 on Linux. ssh reads a space as the
    # path's end, and %, ${ and quotes in it as its own syntax.
    $limit = if ($IsMacOS) { 103 } else { 107 }
    if ($socket -match '[\s%$''"]' -or [System.Text.Encoding]::UTF8.GetByteCount($socket) + 17 -gt $limit) { return $false }
    if ($IsWindows) { return $true }
    # In a folder others can write, only the sticky bit stops them renaming this user's.
    $mode = [int][System.IO.File]::GetUnixFileMode($Base)
    ($mode -band [int][System.IO.UnixFileMode]'GroupWrite, OtherWrite') -eq 0 -or ($mode -band [int][System.IO.UnixFileMode]::StickyBit) -ne 0
}

function Remove-StaleSshFolder {
    <#
    .SYNOPSIS
    Ends the master and removes the folder of every OpenSSH connection left by a PowerShell process that has ended without closing it.

    .DESCRIPTION
    PowerShell's exit event does not run for a script started with -File or -Command, so a
    script that ends without Close-DeployConnection leaves its connection's folder, and its
    master until ControlPersist ends it. The folder's name holds its process's ID.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Ssh, [string]$Base)
    foreach ($folder in Get-ChildItem -LiteralPath $Base -Directory -Filter 'shared-deploy-ssh-*' -ErrorAction SilentlyContinue) {
        if ($folder.Name -notmatch '^shared-deploy-ssh-(\d{1,10})-[0-9a-f]{8}\z') { continue }
        # A number past a process ID's range names no process, so its folder is left behind.
        $owner = [long]$Matches[1]
        if ($owner -eq $PID -or ($owner -le [int]::MaxValue -and (Get-Process -Id $owner -ErrorAction SilentlyContinue))) { continue }
        if (-not $PSCmdlet.ShouldProcess($folder.FullName, 'End the OpenSSH master left there and remove the folder')) { continue }
        $socket = Join-Path -Path $folder.FullName -ChildPath 'master'
        if ($Ssh -and (Test-Path -LiteralPath $socket)) {
            # A master's socket answers for it whatever destination is named.
            $null = & $Ssh -O exit -o BatchMode=yes -o LogLevel=QUIET -o "ControlPath=$socket" -- left-behind 2>&1
        }
        Remove-Item -LiteralPath $folder.FullName -Recurse -Force -ErrorAction SilentlyContinue
    }
}

function Remove-SshFolder {
    <#
    .SYNOPSIS
    Ends an OpenSSH connection's master, if it is up, and removes the connection's folder.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([object]$Connection)
    if (-not $PSCmdlet.ShouldProcess($Connection.Target, 'End the OpenSSH master and remove its folder')) { return }
    Disconnect-SharedUpstream -Connection $Connection
    if ($Connection.SshFolder) { Remove-Item -LiteralPath $Connection.SshFolder -Recurse -Force -ErrorAction SilentlyContinue }
    $Connection.SshFolder = ''
    $Connection.ControlPath = ''
    $null = $script:SshConnections.Remove($Connection)
}

function Get-HostKeyAlgorithm {
    <#
    .SYNOPSIS
    The host key algorithms OpenSSH negotiates for a key type, or empty for a type it does not name here.
    #>
    param([string]$Type)
    switch -CaseSensitive ($Type) {
        'ssh-ed25519' { return 'ssh-ed25519' }
        'ssh-rsa' { return 'rsa-sha2-512,rsa-sha2-256' }
        'ecdsa-sha2-nistp256' { return $Type }
        'ecdsa-sha2-nistp384' { return $Type }
        'ecdsa-sha2-nistp521' { return $Type }
    }
    ''
}

function ConvertFrom-HostKeyPin {
    <#
    .SYNOPSIS
    Reads a host key pin: its SHA256 fingerprint, the key itself when the pin holds it, and the host key algorithms of its type when the pin names one; $null for a form this module does not read.

    .DESCRIPTION
    It reads the key itself, as a line of the host's .pub file ("ssh-ed25519 AAAA... comment")
    or its base64 blob alone, and computes its fingerprint; or a SHA256 fingerprint: alone
    ("SHA256:..."), as PuTTY prints it ("ssh-ed25519 255 SHA256:..."), or as ssh-keygen -l
    prints it ("256 SHA256:... comment (ED25519)"), the last two naming the key's type.
    #>
    param([string]$Pin)
    $tokens = @("$Pin".Trim() -split '\s+' | Where-Object { $_ })
    if (-not $tokens) { return $null }
    $blob = $tokens | Where-Object { $_ -cmatch '^AAAA[A-Za-z0-9+/]+={0,2}\z' } | Select-Object -First 1
    if ($blob) {
        try { $bytes = [System.Convert]::FromBase64String($blob) } catch [System.FormatException] { return $null }
        if ($bytes.Length -lt 5) { return $null }
        # The blob starts with the key's type, as a length and its letters.
        $length = ([int]$bytes[0] -shl 24) -bor ([int]$bytes[1] -shl 16) -bor ([int]$bytes[2] -shl 8) -bor [int]$bytes[3]
        if ($length -lt 1 -or $length -gt 64 -or 4 + $length -gt $bytes.Length) { return $null }
        $type = [System.Text.Encoding]::ASCII.GetString($bytes, 4, $length)
        $stated = $tokens | Where-Object { $_ -cmatch '^(ssh|ecdsa-sha2|sk)-' } | Select-Object -First 1
        if ($type -cnotmatch '^[a-z0-9@.-]+\z' -or ($stated -and $stated -cne $type)) { return $null }
        $hash = [System.Convert]::ToBase64String([System.Security.Cryptography.SHA256]::HashData($bytes)).TrimEnd('=')
        return [pscustomobject]@{ Fingerprint = "SHA256:$hash"; Key = "$type $blob"; Algorithms = Get-HostKeyAlgorithm -Type $type }
    }
    $fingerprint = $tokens | Where-Object { $_ -cmatch '^SHA256:[A-Za-z0-9+/]{43}=?\z' } | Select-Object -First 1
    if (-not $fingerprint) { return $null }
    $type = ''
    if ($tokens[0] -cmatch '^(ssh|ecdsa-sha2)-') {
        $type = $tokens[0]
    } elseif ($tokens[-1] -cmatch '^\((ED25519|RSA|ECDSA)\)\z') {
        $type = switch ($Matches[1]) {
            'ED25519' { 'ssh-ed25519' }
            'RSA' { 'ssh-rsa' }
            'ECDSA' { if ($tokens[0] -match '^(256|384|521)\z') { "ecdsa-sha2-nistp$($tokens[0])" } }
        }
    }
    [pscustomobject]@{ Fingerprint = $fingerprint.TrimEnd('='); Key = ''; Algorithms = Get-HostKeyAlgorithm -Type $type }
}

function Get-OpenSshOption {
    <#
    .SYNOPSIS
    The options every ssh call of an OpenSSH connection takes: batch mode, its key alone, strict host key checking against the pin (else the user's known_hosts), no forwarding, and keepalives that end a master on a dead link within a minute.
    #>
    param([object]$Connection)
    $pairs = [System.Collections.Generic.List[string]]::new()
    foreach ($setting in @(
            'BatchMode=yes'
            'IdentitiesOnly=yes'
            'StrictHostKeyChecking=yes'
            'CheckHostIP=no'
            'UpdateHostKeys=no'
            # Over the user's own config: no key taken on DNS's word, and one TCP connection
            # a try, as the connection count assumes.
            'VerifyHostKeyDNS=no'
            'ConnectionAttempts=1'
            'LogLevel=ERROR'
            "ConnectTimeout=$($Connection.OpenTimeoutSeconds)"
            'ServerAliveInterval=15'
            'ServerAliveCountMax=4'
            'ForwardAgent=no'
            'ForwardX11=no'
            'ClearAllForwardings=yes'
            'PermitLocalCommand=no'
        )) { $pairs.Add($setting) }
    $pin = $Connection.HostKeyPin
    if ($pin) {
        $pairs.Add('GlobalKnownHostsFile=/dev/null')
        if ($pin.Key) {
            # The pinned key, for whatever name or port the host is reached by.
            $file = Join-Path -Path (Get-SshFolder -Connection $Connection) -ChildPath 'known_hosts'
            if (-not (Test-Path -LiteralPath $file)) { [System.IO.File]::WriteAllText($file, "* $($pin.Key)`n", [System.Text.UTF8Encoding]::new($false)) }
            $pairs.Add("UserKnownHostsFile=$file")
            # The pin alone: no command of the user's own config vouches for another key. An
            # OpenSSH older than 8.5 has no KnownHostsCommand, and refuses the option.
            if ($Connection.SshVersion -and $Connection.SshVersion -ge [version]'8.5') { $pairs.Add('KnownHostsCommand=none') }
        } else {
            # ssh hands the command the key the host offered and its fingerprint, and takes
            # the key as known only if the command prints it back, which it does for the pin
            # alone. The fingerprint holds only letters, digits, + and /.
            $pairs.Add('UserKnownHostsFile=/dev/null')
            $pairs.Add("KnownHostsCommand=/bin/sh -c 'test ""`$1"" = $($pin.Fingerprint) && echo ""`$2 `$3 `$4""; exit 0' shared-deploy %f %H %t %K")
        }
        if ($pin.Algorithms) { $pairs.Add("HostKeyAlgorithms=$($pin.Algorithms)") }
    }
    $options = [System.Collections.Generic.List[string]]::new()
    foreach ($pair in $pairs) {
        $options.Add('-o')
        $options.Add($pair)
    }
    $options.Add('-i')
    $options.Add($Connection.KeyPath)
    [string[]]$options
}

function Get-SshArgument {
    <#
    .SYNOPSIS
    The SSH client's arguments for one command, and whether it opens a connection: on the held connection, or with -Own (or before the connection is held) on one of its own; throws, sending nothing, when a command is too long for plink's shared connection to carry.
    #>
    param([object]$Connection, [string]$Command, [switch]$Own)
    if ($Connection.Transport -eq 'OpenSSH') {
        $options = Get-OpenSshOption -Connection $Connection
        if ($Own -or -not $Connection.Opened) {
            return [pscustomobject]@{
                Arguments     = @('-T') + $options + @('-o', 'ControlMaster=no', '-o', 'ControlPath=none', '--', $Connection.Target, $Command)
                NewConnection = $true
            }
        }
        # A channel of the master. If the master is gone, ssh would otherwise open a
        # connection of its own; the guard in its place fails at once instead.
        return [pscustomobject]@{
            Arguments     = @('-T') + $options + @('-o', 'ControlMaster=no', '-o', "ControlPath=$($Connection.ControlPath)", '-o', "ProxyCommand=$($script:SshGuardCommand)", '--', $Connection.Target, $Command)
            NewConnection = $false
        }
    }
    if ($Own) {
        # -a and -x turn forwarding off whatever PuTTY's default settings say, so plink runs
        # in its simple mode.
        return [pscustomobject]@{
            Arguments     = @('-batch', '-noshare', '-a', '-x') + $Connection.HostKeyArgs + @('-i', $Connection.KeyPath, $Connection.Target, $Command)
            NewConnection = $true
        }
    }
    $size = [System.Text.Encoding]::UTF8.GetByteCount($Command)
    if ($size -gt $script:MaxCommandBytes) {
        throw "The remote command is $size bytes, over the $($script:MaxCommandBytes) a shared connection carries safely (plink -share ends its pipe at about 16 KB, and the host runs none of it). Nothing was sent."
    }
    # With no shared connection up, plink -share makes one of its own.
    [pscustomobject]@{
        Arguments     = @('-batch', '-share') + $Connection.HostKeyArgs + @('-i', $Connection.KeyPath, $Connection.Target, $Command)
        NewConnection = -not $Connection.Opened
    }
}

function Split-OutputLine {
    <#
    .SYNOPSIS
    Splits a command's output into lines as PowerShell does for a native command: no line endings, and no empty line after the last one.
    #>
    param([string]$Text)
    if (-not $Text) { return }
    $lines = $Text -split '\r?\n'
    if ($lines[-1] -eq '') { $lines = $lines[0..($lines.Count - 2)] }
    $lines
}

function Invoke-SshOnce {
    <#
    .SYNOPSIS
    Runs one remote script through the SSH client, riding the held connection, and returns its exit code, its output lines, the client's own error lines, and whether the host started it.

    .DESCRIPTION
    The script goes to the host on the client's standard input, under a short fixed command
    ($script:RunScriptCommand), never as the command itself. The host checks it arrived
    whole and prints $script:StartedLine before running it; that line is taken out of the
    output and becomes Started. A run that failed without it never reached the script, so
    none of it ran: the client could not connect, the shared connection refused the
    command, or the script arrived incomplete.

    Lines holds everything, for printing. ClientError holds the client's standard error
    alone: the script's errors are merged into its standard output on the host, so what is
    there is the client's own (a lost connection) or the fixed command's.
    #>
    param([object]$Connection, [string]$Script)
    $text = ($Script -replace "`r", '').TrimEnd("`n")
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $bytes = $utf8.GetBytes($text)
    if ($bytes.Length -gt $script:MaxScriptBytes) {
        throw "The remote script is $($bytes.Length) bytes, over the $($script:MaxScriptBytes) a host runs as one command. Nothing was sent; split it into smaller steps."
    }
    $hash = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($bytes)).ToLowerInvariant()
    $command = $script:RunScriptCommand.Replace('<hash>', $hash).Replace('<started>', $script:StartedLine)
    $call = Get-SshArgument -Connection $Connection -Command $command
    $start = [System.Diagnostics.ProcessStartInfo]::new($Connection.Client)
    foreach ($argument in $call.Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardOutputEncoding = $utf8
    $start.StandardErrorEncoding = $utf8
    if ($call.NewConnection) { Wait-ConnectionSlot }
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $stdout = $process.StandardOutput.ReadToEndAsync()
        $stderr = $process.StandardError.ReadToEndAsync()
        try {
            $process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            $process.StandardInput.Close()
        } catch [System.IO.IOException] {
            Write-Verbose 'The SSH client stopped reading the script; its own output says why, and the host runs no part of a script it did not get whole.'
        }
        $process.WaitForExit()
        $out = @(Split-OutputLine -Text $stdout.GetAwaiter().GetResult())
        $err = @(Split-OutputLine -Text $stderr.GetAwaiter().GetResult())
        $started = $out.Count -gt 0 -and $out[0] -ceq $script:StartedLine
        if ($started) { $out = @($out | Select-Object -Skip 1) }
        [pscustomobject]@{
            ExitCode    = $process.ExitCode
            Lines       = [string[]]($out + $err)
            ClientError = [string[]]$err
            Started     = $started
        }
    } finally {
        $process.Dispose()
    }
}

function Get-NotStartedMessage {
    <#
    .SYNOPSIS
    What a failed remote run says when the host never started its script, with the SSH client's reason.
    #>
    param([object]$Result)
    $why = @($Result.Lines | Where-Object { "$_".Trim() }) -join ' '
    "The step never started on the host, so none of it ran$(if ($why) { ": $why" } else { " (exit $($Result.ExitCode))." })"
}

function Get-HostKeyMessage {
    <#
    .SYNOPSIS
    What a failure says when the SSH client refused the host's key, with the client's own words; such a failure is never retried, since waiting does not change the key.
    #>
    param([object]$Connection, [string]$Reason)
    if ($Connection.Transport -eq 'OpenSSH') {
        $pin = if ($Connection.HostKey) { "the pinned key ($($Connection.HostKey))" } else { 'a key in ~/.ssh/known_hosts' }
        return @"
ssh refused the host key of $($Connection.Target), which is not $pin, so nothing was sent: $Reason
  - With a pin, check HostKey (`$DeployHostKey or `$env:DEPLOY_HOST_KEY) against the host's own key, read on the host: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub. A fingerprint alone must be the key the host offers first, its ed25519 key; pin another with its type in front (ssh-rsa SHA256:...), or pin the line of its .pub file.
  - Without one, ssh needs the key in ~/.ssh/known_hosts once: ssh -i "$($Connection.KeyPath)" $($Connection.Target) true, checking the fingerprint it shows against the host's.
  - A key that changed when nothing on the host did is a reason to stop and find out why.
"@
    }
    $pin = if ($Connection.HostKeyArgs) { "the pinned key ($($Connection.HostKeyArgs[1]))" } else { "PuTTY's cached key" }
    @"
plink refused the host key of $($Connection.Target), which is not $pin, so nothing was sent: $Reason
  - With a pin, check HostKey (`$DeployHostKey or `$env:DEPLOY_HOST_KEY) against the host's own fingerprint, read on the host: ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub
  - Without one, PuTTY's cache needs the key once: plink -i "$($Connection.KeyPath)" $($Connection.Target)
  - A key that changed when nothing on the host did is a reason to stop and find out why.
"@
}

function Get-UnresolvedMessage {
    <#
    .SYNOPSIS
    What a failure says when the SSH client could not look the host's name up, with the client's own words; such a failure is never retried or waited out.
    #>
    param([object]$Connection, [string]$Reason)
    @"
The SSH client could not resolve the host name $($Connection.VpsHost), so nothing was sent: $Reason
  - Check VpsHost (`$DeployVpsHost or `$env:DEPLOY_VPS_HOST): a name the DNS knows, or the host's address. Waiting does not change this answer, so the connection was not tried again.
"@
}

function Test-UpstreamExist {
    <#
    .SYNOPSIS
    True when plink's shared connection to the target is up (plink -shareexists, which opens no connection of its own).
    #>
    param([object]$Connection)
    $null = & $Connection.Plink -batch -share -shareexists $Connection.Target 2>&1
    $LASTEXITCODE -eq 0
}

function Invoke-SshControl {
    <#
    .SYNOPSIS
    Asks an OpenSSH master, through its socket, whether it is up (check) or to end (exit); opens no connection. Returns Ok and what ssh said.
    #>
    param([object]$Connection, [string]$Operation)
    if (-not $Connection.ControlPath -or -not (Test-Path -LiteralPath $Connection.ControlPath)) {
        return [pscustomobject]@{ Ok = $false; Text = 'No master socket.' }
    }
    $said = & $Connection.Ssh -O $Operation -o BatchMode=yes -o LogLevel=ERROR -o "ControlPath=$($Connection.ControlPath)" -- $Connection.Target 2>&1
    [pscustomobject]@{ Ok = $LASTEXITCODE -eq 0; Text = "$(@($said) -join ' ')".Trim() }
}

function Test-SharedUpstream {
    <#
    .SYNOPSIS
    True while this connection's plink holder is still running, or its OpenSSH master answers on its socket.
    #>
    param([object]$Connection)
    if ($Connection.Transport -eq 'OpenSSH') { return (Invoke-SshControl -Connection $Connection -Operation 'check').Ok }
    [bool]($Connection.Holder -and -not $Connection.Holder.HasExited)
}

function Disconnect-SharedUpstream {
    <#
    .SYNOPSIS
    Ends this connection's plink holder and removes its log files, or ends its OpenSSH master and removes its socket.
    #>
    param([object]$Connection)
    if ($Connection.Transport -eq 'OpenSSH') {
        if ($Connection.ControlPath) {
            $null = Invoke-SshControl -Connection $Connection -Operation 'exit'
            # A socket left at the path keeps the next master from sharing its connection.
            Remove-Item -LiteralPath $Connection.ControlPath -Force -ErrorAction SilentlyContinue
        }
        return
    }
    $holder = $Connection.Holder
    if ($holder) {
        try {
            if (-not $holder.HasExited) {
                $holder.Kill()
                $null = $holder.WaitForExit(5000)
            }
        } catch [System.InvalidOperationException] {
            Write-Verbose 'The connection holder had already exited.'
        }
        $null = $script:Holders.Remove($holder)
    }
    foreach ($file in @($Connection.HolderLog)) {
        if ($file) { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
    }
    $Connection.Holder = $null
    $Connection.HolderLog = @()
}

function Connect-SshMasterOnce {
    <#
    .SYNOPSIS
    Starts one OpenSSH master, which logs in, puts itself in the background holding the connection, and exits its starter; waits until it answers on its socket, or ssh fails, or the time runs out.
    #>
    param([object]$Connection)
    $Connection.ControlPath = Join-Path -Path (Get-SshFolder -Connection $Connection) -ChildPath 'master'
    # ssh will not share a connection through a path already taken, and runs on unshared,
    # in the foreground; a master that ended without removing its socket leaves one.
    Remove-Item -LiteralPath $Connection.ControlPath -Force -ErrorAction SilentlyContinue
    $arguments = @('-M', '-N', '-T') + (Get-OpenSshOption -Connection $Connection) +
    @('-o', 'ControlMaster=yes', '-o', "ControlPath=$($Connection.ControlPath)", '-o', "ControlPersist=$($script:ControlPersistSeconds)", '--', $Connection.Target)
    $start = [System.Diagnostics.ProcessStartInfo]::new($Connection.Ssh)
    foreach ($argument in $arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    Wait-ConnectionSlot
    $process = [System.Diagnostics.Process]::Start($start)
    try {
        $process.StandardInput.Close()
        $null = $process.StandardOutput.ReadToEndAsync()
        $errorText = $process.StandardError.ReadToEndAsync()
        # With ControlPersist, ssh logs in, moves the master into the background with its
        # standard streams on /dev/null, and exits 0.
        if (-not $process.WaitForExit($Connection.OpenTimeoutSeconds * 1000)) {
            try { $process.Kill() } catch [System.InvalidOperationException] { Write-Verbose 'ssh had already exited.' }
            return [pscustomobject]@{ Ok = $false; HostKey = $false; Refused = $false; Message = "No shared connection after $($Connection.OpenTimeoutSeconds)s." }
        }
        $message = if ($errorText.Wait(2000)) { $errorText.Result.Trim() } else { '' }
        if ($process.ExitCode -eq 0 -and (Test-SharedUpstream -Connection $Connection)) {
            return [pscustomobject]@{ Ok = $true; HostKey = $false; Refused = $false; Message = '' }
        }
        if (-not $message) { $message = "ssh exited with code $($process.ExitCode)$(if ($process.ExitCode -eq 0) { ', and no master answers on its socket' })." }
        $hostKey = $message -match $script:HostKeyFailurePattern
        [pscustomobject]@{ Ok = $false; HostKey = $hostKey; Refused = (-not $hostKey -and $message -match $script:ConnectionFailurePattern); Message = $message }
    } finally {
        $process.Dispose()
    }
}

function Connect-UpstreamOnce {
    <#
    .SYNOPSIS
    Starts one hidden plink -share -N holder, or an OpenSSH master, and waits until its shared connection is up, or it exits, or the time runs out.
    #>
    param([object]$Connection)
    if ($Connection.Transport -eq 'OpenSSH') { return Connect-SshMasterOnce -Connection $Connection }
    $holderArgs = @('-batch', '-share', '-N') + $Connection.HostKeyArgs + @('-i', $Connection.KeyPath, $Connection.Target)
    $logs = @()
    $errorText = $null
    Wait-ConnectionSlot
    if ($IsWindows) {
        $temp = [System.IO.Path]::GetTempPath()
        $errFile = Join-Path -Path $temp -ChildPath ('plink-holder-err-{0}.log' -f [guid]::NewGuid())
        $outFile = Join-Path -Path $temp -ChildPath ('plink-holder-out-{0}.log' -f [guid]::NewGuid())
        $inFile = Join-Path -Path $temp -ChildPath ('plink-holder-in-{0}' -f [guid]::NewGuid())
        [System.IO.File]::WriteAllBytes($inFile, [byte[]]::new(0))
        $logs = @($errFile, $outFile, $inFile)
        $hidden = [SharedDeploy.NativeMethods]::HideStandardHandles()
        try {
            $holder = Start-Process -FilePath $Connection.Plink -ArgumentList (Join-ProcessArgument -Argument $holderArgs) -WindowStyle Hidden -PassThru `
                -RedirectStandardInput $inFile -RedirectStandardError $errFile -RedirectStandardOutput $outFile
        } finally {
            [SharedDeploy.NativeMethods]::RestoreStandardHandles($hidden)
        }
    } else {
        # Start-Process off Windows has no hidden window, so the holder starts on pipes,
        # read for as long as it runs.
        $start = [System.Diagnostics.ProcessStartInfo]::new($Connection.Plink)
        foreach ($argument in $holderArgs) { $start.ArgumentList.Add($argument) }
        $start.UseShellExecute = $false
        $start.RedirectStandardInput = $true
        $start.RedirectStandardOutput = $true
        $start.RedirectStandardError = $true
        $holder = [System.Diagnostics.Process]::Start($start)
        $holder.StandardInput.Close()
        $null = $holder.StandardOutput.ReadToEndAsync()
        $errorText = $holder.StandardError.ReadToEndAsync()
    }
    # Tracked at once, so Stop-AllHolder ends it whatever happens while it connects.
    $script:Holders.Add($holder)
    if ($IsWindows -and -not $holder.HasExited) { $null = [SharedDeploy.NativeMethods]::EndWithThisProcess($holder.Handle) }
    $watch = [System.Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $Connection.OpenTimeoutSeconds) {
        if ($holder.HasExited) {
            $null = $script:Holders.Remove($holder)
            $message = if ($errorText) {
                if ($errorText.Wait(2000)) { $errorText.Result.Trim() }
            } else {
                "$(Get-Content -LiteralPath $errFile -Raw -ErrorAction SilentlyContinue)".Trim()
            }
            if (-not $message) { $message = "plink exited with code $($holder.ExitCode)." }
            if ($logs) { Remove-Item -LiteralPath $logs -Force -ErrorAction SilentlyContinue }
            $hostKey = $message -match $script:HostKeyFailurePattern
            return [pscustomobject]@{ Ok = $false; HostKey = $hostKey; Refused = (-not $hostKey -and $message -match $script:ConnectionFailurePattern); Message = $message }
        }
        if (Test-UpstreamExist -Connection $Connection) {
            $Connection.Holder = $holder
            $Connection.HolderLog = $logs
            return [pscustomobject]@{ Ok = $true; HostKey = $false; Refused = $false; Message = '' }
        }
        Start-Sleep -Milliseconds 250
    }
    try { $holder.Kill() } catch [System.InvalidOperationException] { Write-Verbose 'The connection holder had already exited.' }
    $null = $script:Holders.Remove($holder)
    if ($logs) { Remove-Item -LiteralPath $logs -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ Ok = $false; HostKey = $false; Refused = $false; Message = "No shared connection after $($Connection.OpenTimeoutSeconds)s." }
}

function Connect-SharedUpstream {
    <#
    .SYNOPSIS
    Opens (or reopens) the held connection: at once, and only if that is refused (the ufw window) once more after 35 seconds. A refused host key fails at once.
    #>
    param([object]$Connection, [switch]$Reconnect)
    Disconnect-SharedUpstream -Connection $Connection
    $result = Connect-UpstreamOnce -Connection $Connection
    if ($result.HostKey) {
        $Connection.Opened = $false
        throw (Get-HostKeyMessage -Connection $Connection -Reason $result.Message)
    }
    if (-not $result.Ok -and $result.Message -match $script:ResolveFailurePattern) {
        $Connection.Opened = $false
        throw (Get-UnresolvedMessage -Connection $Connection -Reason $result.Message)
    }
    if (-not $result.Ok -and $result.Refused) {
        Write-Host "    The connection was refused - likely the SSH rate limit (ufw limit ssh). Waiting $($script:RetryDelaySeconds)s, then trying once more..." -ForegroundColor Yellow
        Start-Sleep -Seconds $script:RetryDelaySeconds
        $result = Connect-UpstreamOnce -Connection $Connection
    }
    if (-not $result.Ok) {
        $Connection.Opened = $false
        if ($result.HostKey) { throw (Get-HostKeyMessage -Connection $Connection -Reason $result.Message) }
        $agent = if ($Connection.Transport -eq 'OpenSSH') { "ssh-agent first: ssh-add `"$($Connection.KeyPath)`"" } else { "Pageant first: pageant.exe `"$($Connection.KeyPath)`"" }
        throw @"
Could not open the SSH connection to $($Connection.Target): $($result.Message)
  - A key with a passphrase must be loaded into $agent
"@
    }
    $Connection.Opened = $true
    if ($Reconnect) { Write-Host "    Reconnected to $($Connection.Target) (one new SSH connection)." -ForegroundColor Yellow }
}

function Confirm-SharedUpstream {
    <#
    .SYNOPSIS
    Before a remote step: if the held connection has closed, open a new one and say so.
    #>
    param([object]$Connection)
    if ($Connection.Opened -and -not (Test-SharedUpstream -Connection $Connection)) {
        Write-Host '    The shared SSH connection had closed.' -ForegroundColor Yellow
        Connect-SharedUpstream -Connection $Connection -Reconnect
    }
}

function Test-ConnectionDropped {
    <#
    .SYNOPSIS
    True when a failed remote step lost its connection rather than failed on the host: the SSH client's own error output says so, or the held connection's holder or master has gone. A refused host key, or a host name the client could not resolve, is never a dropped connection.
    #>
    param([object]$Connection, [string[]]$ClientError)
    $text = $ClientError -join "`n"
    if ($text -match $script:HostKeyFailurePattern -or $text -match $script:ResolveFailurePattern) { return $false }
    ($text -match $script:ConnectionFailurePattern) -or ($Connection.Opened -and -not (Test-SharedUpstream -Connection $Connection))
}

function Resume-DeployConnection {
    <#
    .SYNOPSIS
    After a dropped step: reconnect at once when the connection is held, else wait out the rate-limit window.
    #>
    param([object]$Connection)
    if ($Connection.Opened) {
        Write-Host '    The connection dropped; reconnecting, then retrying the step once...' -ForegroundColor Yellow
        Connect-SharedUpstream -Connection $Connection -Reconnect
    } else {
        Write-Host "    Connection failed - likely the SSH rate limit (ufw limit ssh). Waiting $($script:RetryDelaySeconds)s, then retrying once..." -ForegroundColor Yellow
        Start-Sleep -Seconds $script:RetryDelaySeconds
    }
}

function Invoke-RemoteCore {
    <#
    .SYNOPSIS
    Runs a remote command on the held connection; if the connection dropped, reconnects and runs it once more.
    #>
    param([object]$Connection, [string]$Script, [switch]$NoRetry, [switch]$Echo)
    $Script = $Script -replace "`r", ''
    Confirm-SharedUpstream -Connection $Connection
    $result = Invoke-SshOnce -Connection $Connection -Script $Script
    if ($result.ExitCode -ne 0 -and -not $result.Started -and (($result.ClientError -join "`n") -match $script:HostKeyFailurePattern)) {
        throw (Get-HostKeyMessage -Connection $Connection -Reason (@($result.ClientError | Where-Object { "$_".Trim() }) -join ' '))
    }
    if ($result.ExitCode -ne 0 -and -not $result.Started -and (($result.ClientError -join "`n") -match $script:ResolveFailurePattern)) {
        throw (Get-UnresolvedMessage -Connection $Connection -Reason (@($result.ClientError | Where-Object { "$_".Trim() }) -join ' '))
    }
    if ($Echo) { Write-RemoteLine -Line $result.Lines }
    if ($result.ExitCode -ne 0 -and -not $NoRetry -and (Test-ConnectionDropped -Connection $Connection -ClientError $result.ClientError)) {
        Resume-DeployConnection -Connection $Connection
        $result = Invoke-SshOnce -Connection $Connection -Script $Script
        if ($Echo) { Write-RemoteLine -Line $result.Lines }
    }
    $result
}

function Invoke-RemoteFlow {
    <#
    .SYNOPSIS
    Runs one of the flow scripts below: its output printed, a throw with the given message on failure.
    #>
    param([object]$Connection, [string]$Script, [switch]$NoRetry, [string]$FailureMessage)
    $result = Invoke-RemoteCore -Connection (Get-ActiveConnection -Connection $Connection) -Script $Script -NoRetry:$NoRetry -Echo
    if ($result.ExitCode -ne 0) {
        if (-not $result.Started) { throw (Get-NotStartedMessage -Result $result) }
        throw "$FailureMessage (exit $($result.ExitCode))"
    }
}

function Invoke-SshStream {
    <#
    .SYNOPSIS
    One remote command through the SSH client, on the held connection or with -Own on one of its own, with a local file as its stdin (an upload) or its stdout (a download), byte for byte, with an elapsed-time indicator and a time limit.

    .DESCRIPTION
    The bytes go between the file and the client's own pipes, copied here, never through
    Start-Process's redirection, which off Windows reads and writes them as lines of text.
    The client's standard input is never the console, where it would read keystrokes and
    send them to the host: it gets the file, or nothing. An upload the client stopped taking
    before the file's end fails, even when the command it fed ended well on what it had.
    #>
    param(
        [object]$Connection,
        [string]$Command,
        [string]$InputFile,
        [string]$OutputFile,
        [string]$Activity,
        [string]$Status,
        [int]$TimeoutSeconds,
        [switch]$Own
    )
    $call = Get-SshArgument -Connection $Connection -Command $Command -Own:$Own
    $start = [System.Diagnostics.ProcessStartInfo]::new($Connection.Client)
    foreach ($argument in $call.Arguments) { $start.ArgumentList.Add($argument) }
    $start.UseShellExecute = $false
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $start.StandardErrorEncoding = [System.Text.UTF8Encoding]::new($false)
    $source = $null
    $target = $null
    $killed = $false
    $sendError = ''
    $code = -1
    $err = ''
    $watch = [System.Diagnostics.Stopwatch]::new()
    try {
        if ($InputFile) { $source = [System.IO.File]::OpenRead($InputFile) }
        if ($OutputFile) { $target = [System.IO.File]::Create($OutputFile) }
        if ($call.NewConnection) { Wait-ConnectionSlot }
        $process = [System.Diagnostics.Process]::Start($start)
        try {
            $errorText = $process.StandardError.ReadToEndAsync()
            $sending = $null
            if ($source) { $sending = $source.CopyToAsync($process.StandardInput.BaseStream) } else { $process.StandardInput.Close() }
            $receiving = if ($target) { $process.StandardOutput.BaseStream.CopyToAsync($target) } else { $process.StandardOutput.ReadToEndAsync() }
            $watch.Start()
            while (-not $process.WaitForExit(100)) {
                if ($sending -and $sending.IsCompleted) {
                    if (-not $sending.IsCompletedSuccessfully) {
                        # Part of the file never reached the client. Closing its input would
                        # end the command as if the file were whole, so the client is stopped.
                        $sendError = Get-SendError -Task $sending
                        try { $process.Kill() } catch [System.InvalidOperationException] { Write-Verbose 'The SSH client had already exited.' }
                        break
                    }
                    # The whole file has gone to the client: end the command's input.
                    try { $process.StandardInput.Close() } catch [System.IO.IOException] { Write-Verbose 'The SSH client had stopped reading.' }
                    $sending = $null
                }
                Write-Progress -Activity $Activity -Status ("{0} - {1:mm\:ss} elapsed" -f $Status, $watch.Elapsed)
                if ($watch.Elapsed.TotalSeconds -gt $TimeoutSeconds) {
                    # The client may finish between the check and the kill; that race is harmless.
                    try { $process.Kill() } catch [System.InvalidOperationException] { Write-Verbose 'The SSH client had already exited.' }
                    $killed = $true
                    break
                }
            }
            $process.WaitForExit()
            $watch.Stop()
            Write-Progress -Activity $Activity -Completed
            # A download is written whole once the client's output reaches its end.
            try { $null = $receiving.Wait(30000) } catch [System.AggregateException] { Write-Verbose "The SSH client's output ended early." }
            # An upload the client stopped reading before its end fails, even when the command
            # it fed ended well on what it had.
            if ($sending -and -not $sendError) {
                try { $null = $sending.Wait(5000) } catch [System.AggregateException] { Write-Verbose 'The SSH client stopped reading the file.' }
                if ($sending.IsCompleted -and -not $sending.IsCompletedSuccessfully) { $sendError = Get-SendError -Task $sending }
            }
            $code = $process.ExitCode
            $err = if ($killed) {
                "The transfer exceeded ${TimeoutSeconds}s and was stopped."
            } elseif ($code -ne 0 -and $errorText.Wait(5000) -and $errorText.Result.Trim()) {
                $errorText.Result.Trim()
            } elseif ($sendError) {
                "The SSH client stopped taking the file part way, so the upload is incomplete: $sendError"
            } else {
                ''
            }
        } finally {
            $process.Dispose()
        }
    } finally {
        if ($source) { $source.Dispose() }
        if ($target) { $target.Dispose() }
    }
    [pscustomobject]@{ Ok = ($code -eq 0 -and -not $killed -and -not $sendError); Err = $err; Elapsed = $watch.Elapsed }
}

function Get-SendError {
    <#
    .SYNOPSIS
    Why the copy of a file to the SSH client's input stopped before its end.
    #>
    param([System.Threading.Tasks.Task]$Task)
    if ($Task.Exception) { return $Task.Exception.GetBaseException().Message }
    'the copy was stopped'
}

function Invoke-StreamWithRetry {
    <#
    .SYNOPSIS
    Invoke-SshStream, run once more if its connection failed: on the held connection after reconnecting, on a connection of its own (Own) after the rate limit's window.
    #>
    param([hashtable]$Stream, [switch]$NoRetry)
    $connection = $Stream.Connection
    if ($Stream.Own) {
        $result = Invoke-SshStream @Stream
        if (-not $result.Ok -and -not $NoRetry -and $result.Err -notmatch $script:HostKeyFailurePattern -and $result.Err -notmatch $script:ResolveFailurePattern -and $result.Err -match $script:ConnectionFailurePattern) {
            Write-Host "    The transfer's connection failed, possibly at the SSH rate limit (ufw limit ssh). Waiting $($script:RetryDelaySeconds)s, then trying once more..." -ForegroundColor Yellow
            Start-Sleep -Seconds $script:RetryDelaySeconds
            $result = Invoke-SshStream @Stream
        }
    } else {
        Confirm-SharedUpstream -Connection $connection
        $result = Invoke-SshStream @Stream
        if (-not $result.Ok -and -not $NoRetry -and (Test-ConnectionDropped -Connection $connection -ClientError $result.Err)) {
            Resume-DeployConnection -Connection $connection
            $result = Invoke-SshStream @Stream
        }
    }
    if (-not $result.Ok -and $result.Err -match $script:HostKeyFailurePattern) {
        $result.Err = Get-HostKeyMessage -Connection $connection -Reason $result.Err
    } elseif (-not $result.Ok -and $result.Err -match $script:ResolveFailurePattern) {
        $result.Err = Get-UnresolvedMessage -Connection $connection -Reason $result.Err
    }
    $result
}

function Get-UploadStream {
    <#
    .SYNOPSIS
    The Invoke-StreamWithRetry stream that uploads one local file to a remote path: `cat` into it under umask 077, its folder made first, on a connection of its own from 1 MB on plink.
    #>
    param([object]$Connection, [string]$Path, [string]$Destination, [string]$Activity, [string]$Status, [int]$TimeoutSeconds)
    $target = ConvertTo-ShellLiteral -Value $Destination
    @{
        Connection     = $Connection
        Command        = "umask 077; mkdir -p `"`$(dirname $target)`" && cat > $target"
        InputFile      = $Path
        Activity       = $Activity
        Status         = $Status
        TimeoutSeconds = $TimeoutSeconds
        Own            = Test-OwnConnection -Connection $Connection -Bytes (Get-Item -LiteralPath $Path).Length
    }
}

function ConvertTo-HealthScript {
    <#
    .SYNOPSIS
    Shell lines that set $health from a URL template whose {NAME} parts are read from the env file on the host.
    #>
    param([string]$Template, [System.Collections.IDictionary]$Default, [string]$EnvFile)
    if (-not $Template) { return "health=''" }
    $parts = [regex]::Split($Template, '\{([A-Za-z_][A-Za-z0-9_]*)\}')
    if ($parts.Count -gt 1 -and -not $EnvFile) { throw "-HealthUrl '$Template' names settings in braces, so -EnvFile must say where they are." }
    $lines = [System.Collections.Generic.List[string]]::new()
    $expression = ''
    for ($i = 0; $i -lt $parts.Count; $i++) {
        if ($i % 2 -eq 0) {
            if ($parts[$i]) { $expression += ConvertTo-ShellLiteral -Value $parts[$i] }
            continue
        }
        $name = $parts[$i]
        $var = "health_part$i"
        $lines.Add(('{0}=$(sed -n ''s/^{1}=//p'' "$env_file" 2>/dev/null | tail -n 1 | sed -e ''s/^"//'' -e ''s/"$//'')' -f $var, $name))
        if ($Default -and $Default.Contains($name)) {
            $lines.Add(('[ -n "${0}" ] || {0}={1}' -f $var, (ConvertTo-ShellLiteral -Value ([string]$Default[$name]))))
        } else {
            $lines.Add(('if [ -z "${0}" ]; then echo "{1} is not set in $env_file, so the health URL cannot be built; nothing was changed." >&2; exit 3; fi' -f $var, $name))
        }
        $expression += '"$' + $var + '"'
    }
    $lines.Add("health=$expression")
    $lines -join "`n"
}

function Get-SnapshotShell {
    <#
    .SYNOPSIS
    Shell functions for the database snapshots, shared by Install-ServiceBinary, Restore-ServiceBinary, Backup-RemoteDatabase and Copy-LiveDatabase: run as the database's owner, find that owner, take one to the standard, list them newest first, and put one back.
    #>
    @'
# Runs a command as $snapshot_user (with group $snapshot_group, when set) through runuser,
# unless that is who runs this, keeping the umask in force, so what it writes is theirs.
snapshot_as() {
  if [ -n "${snapshot_user:-}" ] && [ "$(id -un)" != "$snapshot_user" ]; then
    runuser -u "$snapshot_user" ${snapshot_group:+-g "$snapshot_group"} -- sh -c 'umask "$1"; shift; exec "$@"' sh "$(umask)" "$@"
  else
    "$@"
  fi
}
# snapshot_owner <database>: sets snapshot_user and snapshot_group to the database file's own
# user and group, or empty when its user has no name on the host.
snapshot_owner() {
  snapshot_user=$(stat -c %U "$1")
  snapshot_group=$(stat -c %G "$1")
  if [ "$snapshot_user" = UNKNOWN ]; then snapshot_user=; snapshot_group=; fi
  if [ "$snapshot_group" = UNKNOWN ]; then snapshot_group=; fi
}
# snapshot_list <prefix> <suffix>: the snapshots in <prefix><yyyyMMdd-HHmmss><suffix> form,
# newest written first, compressed (.gz) or not. Only regular files with names of exactly
# that form count, so a .partial, a link or anything else beside them is never taken for one.
snapshot_list() {
  for f in "$1"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]"$2" \
    "$1"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]"$2.gz"; do
    if [ -f "$f" ] && [ ! -L "$f" ]; then printf '%s %s\n' "$(stat -c %Y "$f")" "$f"; fi
  done | sort -k 1,1nr | cut -d ' ' -f 2-
}
# snapshot_take <database> <snapshot.gz> <prefix> <suffix> <keep> <what a failure means>:
# sqlite3 .backup writes the database whole to <snapshot without .gz>.partial, PRAGMA
# integrity_check must pass, gzip writes <snapshot>.partial, gzip -t must pass, and only then
# is it renamed into place and the uncompressed copy removed; then the newest <keep> of
# snapshot_list stay. Whatever it writes goes through snapshot_as. A failure removes its
# partial files, leaves the earlier snapshots alone, says why, and returns 4 for a failed
# check or else the failing command's own code.
snapshot_take() {
  snapshot_raw="${2%.gz}.partial"
  snapshot_part="$2.partial"
  snapshot_as mkdir -p "$(dirname "$2")" || return
  rm -f "$snapshot_raw" "$snapshot_part" || return
  snapshot_as sqlite3 "$1" ".backup '$snapshot_raw'" || {
    snapshot_rc=$?
    rm -f "$snapshot_raw"
    echo "sqlite3 could not copy $1 (exit $snapshot_rc), so $6." >&2
    return "$snapshot_rc"
  }
  snapshot_verdict=$(snapshot_as sqlite3 "$snapshot_raw" 'PRAGMA integrity_check;') || {
    snapshot_rc=$?
    rm -f "$snapshot_raw" "$snapshot_raw-wal" "$snapshot_raw-shm"
    echo "sqlite3 could not check the database snapshot (exit $snapshot_rc), so $6." >&2
    return "$snapshot_rc"
  }
  if [ "$snapshot_verdict" != ok ]; then
    rm -f "$snapshot_raw" "$snapshot_raw-wal" "$snapshot_raw-shm"
    echo "The database snapshot failed its integrity check, so $6: $snapshot_verdict" >&2
    return 4
  fi
  snapshot_as sh -c 'gzip -c "$1" > "$2"' sh "$snapshot_raw" "$snapshot_part" && gzip -t "$snapshot_part" || {
    snapshot_rc=$?
    rm -f "$snapshot_raw" "$snapshot_part"
    echo "Compressing the database snapshot failed (exit $snapshot_rc), so $6." >&2
    return "$snapshot_rc"
  }
  snapshot_as mv -f "$snapshot_part" "$2" || return
  rm -f "$snapshot_raw"
  snapshot_list "$3" "$4" | tail -n +"$(($5 + 1))" | xargs -r -d '\n' rm -f -- || return
  echo "Database snapshot: $2 ($(du -h "$2" | cut -f1))"
}
# snapshot_put_back <snapshot> <database>: the snapshot back as the live database, written
# into the file in place so its owner and mode stay, once the stale -wal and -shm are gone.
# All of it runs through snapshot_as, as the database's own user, so it reads and writes
# only what that user can; a database that is a symbolic link is refused. A .gz is tested
# whole first.
snapshot_put_back() {
  if [ -L "$2" ]; then echo "$2 is a symbolic link, so $1 was not put back there." >&2; return 1; fi
  if [ -L "$1" ] || [ ! -f "$1" ]; then echo "$1 is not a snapshot file, so it was not put back." >&2; return 1; fi
  case "$1" in
    *.gz)
      if ! command -v gzip >/dev/null; then echo "gzip is not installed on the host, so $1 cannot be put back." >&2; return 1; fi
      if ! snapshot_as gzip -t "$1" 2>/dev/null; then echo "$1 is damaged or unreadable (gzip -t failed), so it was not put back." >&2; return 1; fi
      snapshot_as sh -c 'rm -f "$2-wal" "$2-shm" && gunzip -c "$1" > "$2"' sh "$1" "$2"
      ;;
    *)
      snapshot_as sh -c 'rm -f "$2-wal" "$2-shm" && cat "$1" > "$2"' sh "$1" "$2"
      ;;
  esac
}
'@
}

function Get-VhostVariable {
    <#
    .SYNOPSIS
    The shell variables the vhost functions read: the file in the upload, its live path in sites-available, its link in sites-enabled, and the ServerName it must declare (for a site served from a folder).
    #>
    param([string]$Path, [string]$Vhost, [string]$ServerName)
    if ($Path -notmatch '^/etc/apache2/sites-available/[A-Za-z0-9._@-]+\.conf\z') {
        throw "The vhost '$Path' must be a .conf file directly in /etc/apache2/sites-available, where the deploy enables it."
    }
    if ($Vhost) { Assert-SafeRemoteName -Value $Vhost -What 'Vhost' -AllowSlash }
    $base = ($Path -split '/')[-1]
    [ordered]@{
        vhost        = $Vhost
        vhost_live   = $Path
        vhost_link   = "/etc/apache2/sites-enabled/$base"
        vhost_target = "../sites-available/$base"
        vhost_server = "$ServerName".ToLowerInvariant()
    }
}

function Get-VhostPath {
    <#
    .SYNOPSIS
    The live vhost file for a name: /etc/apache2/sites-available/<name>.conf, the name in lower case.
    #>
    param([string]$Name, [string]$What)
    if ($Name -notmatch '^[A-Za-z0-9]([A-Za-z0-9_.@-]*[A-Za-z0-9])?\z') {
        throw "$What '$Name' must be a host or service name (letters, digits, . _ - @), to name the vhost file after."
    }
    "/etc/apache2/sites-available/$($Name.ToLowerInvariant()).conf"
}

function Get-VhostShell {
    <#
    .SYNOPSIS
    Shell functions for a site's one vhost file: putting back what a deploy changed in Apache, and with -Install, installing the file and retiring the sites it replaces.
    #>
    param([switch]$Install)
    $undo = @'
# vhost_undo: puts back what <vhost_live>.rollback says the deploy changed in Apache: the
# previous file from its .old copy (or no file, where there was none), and each link in
# sites-enabled as it was. Apache reloads only if it had already taken the new file, in this
# run or, as the record's "loaded" line says, in the run that wrote the record.
vhost_undo() {
  if [ -f "$vhost_live.rollback" ]; then
    if grep -qx loaded "$vhost_live.rollback"; then vhost_loaded=1; fi
    while read -r kind what was; do
      case "$kind" in
        file)
          if [ "$what" = new ]; then
            rm -f "$vhost_live" || echo "Could not remove $vhost_live." >&2
          elif [ -f "$vhost_live.old" ]; then
            cp -p "$vhost_live.old" "$vhost_live" || echo "Could not put $vhost_live.old back." >&2
          fi
          ;;
        link)
          if [ "$was" = - ]; then
            rm -f "$what" || echo "Could not remove $what." >&2
          else
            ln -sfn "$was" "$what" || echo "Could not put the link $what back." >&2
          fi
          ;;
      esac
    done < "$vhost_live.rollback"
    rm -f "$vhost_live.rollback"
  fi
  vhost_changed=
  if [ -n "${vhost_loaded:-}" ]; then
    vhost_loaded=
    if systemctl reload "$reload_svc"; then echo 'Apache is back on the previous vhost.' >&2; else echo "$reload_svc did not reload after the vhost went back." >&2; fi
  fi
}
# vhost_restore: after a failed smoke check, the vhost and the sites the last deploy retired
# go back as they were, and Apache reloads. A deploy that changed nothing in Apache left
# no record, and this does nothing.
vhost_restore() {
  if [ ! -f "$vhost_live.rollback" ]; then return 0; fi
  vhost_loaded=1
  vhost_undo
}
'@
    if (-not $Install) { return $undo }
    $installShell = (Get-RecordStateShell) + "`n" + @'
# vhost_names <file>: the names a site file declares in ServerName and ServerAlias lines,
# one a line, in lower case, without a scheme or port. CRs are dropped: a file saved with
# Windows line endings would otherwise end each name with one.
vhost_names() {
  tr -d '\r' < "$1" | sed -n -E 's/^[[:space:]]*Server(Name|Alias)[[:space:]]+//Ip' | tr -s ' \t' '\n\n' |
    sed -E -e '/^$/d' -e 's#^[A-Za-z][A-Za-z0-9+.-]*://##' -e 's/:[0-9]+$//' | tr 'A-Z' 'a-z' | sort -u
}
# vhost_sites: apachectl -S's dump on standard input, as "<port> <name> <file>" lines, one
# for each name a virtual host answers to, names in lower case. The dump lists aliases
# without a file, under the virtual host they belong to.
vhost_sites() {
  tr -d '\r' | awk '
    function fileof(s) {
      if (!match(s, /\(\/[^()]*:[0-9]+\)$/)) return ""
      s = substr(s, RSTART + 1, RLENGTH - 2)
      sub(/:[0-9]+$/, "", s)
      return s
    }
    function put(n) { if (file != "" && n != "") print port, tolower(n), file }
    { sub(/[ \t]+$/, "") }
    /^[^ \t]/ {
      file = ""
      if ($1 !~ /.:([0-9]+|\*)$/) next
      port = $1
      sub(/^.*:/, "", port)
      if ($2 != "is") { file = fileof($0); put($2) }
      next
    }
    $1 == "default" && $2 == "server" { file = fileof($0); put($3); next }
    $1 == "port" && $3 == "namevhost" { if ($2 != "*") port = $2; file = fileof($0); put($4); next }
    $1 == "alias" { put($2); next }
    $1 == "wild" && $2 == "alias" { put($3); next }
  '
}
# vhost_try <links>: Apache's verdict on a copy of its config, through APACHE_CONFDIR, with
# the new file enabled and the given sites-enabled links gone; nothing live changes. Prints
# the ports the new file serves there. A refusal writes Apache's output to
# $vhost_tmp/verdict and exits 5. Called from an if, so set -e does not hold here, and
# each step checks itself.
vhost_try() (
  t=$(mktemp -d) || exit 5
  trap 'rm -rf "$t"' EXIT
  cp -a /etc/apache2 "$t/apache2" 2> "$vhost_tmp/verdict" || exit 5
  for f in $1; do rm -f "$t/apache2/sites-enabled/${f##*/}" || exit 5; done
  cp "$bundle/$vhost" "$t/apache2/sites-available/${vhost_live##*/}" 2> "$vhost_tmp/verdict" || exit 5
  ln -sfn "$vhost_target" "$t/apache2/sites-enabled/${vhost_link##*/}" 2> "$vhost_tmp/verdict" || exit 5
  if ! APACHE_CONFDIR="$t/apache2" apachectl -t > "$vhost_tmp/verdict" 2>&1; then exit 5; fi
  if ! APACHE_CONFDIR="$t/apache2" apachectl -S > "$t/dump" 2> "$vhost_tmp/verdict"; then exit 5; fi
  vhost_sites < "$t/dump" | while read -r p n f; do
    if [ "$f" = "$t/apache2/sites-enabled/${vhost_link##*/}" ]; then echo "$p"; fi
  done | sort -u
)
vhost_refuse() {
  rm -rf "$vhost_tmp"
  echo "$2" >&2
  exit "$1"
}
vhost_fail() {
  vhost_undo
  rm -rf "$vhost_tmp"
  echo 'Installing the vhost failed part way, so what it changed is back and nothing else was changed.' >&2
  exit 4
}
# vhost_install: before anything else changes. Every other enabled site serving one of the
# new file's names (from apachectl -S) must serve no other name, and the new file must
# keep every port those names are served on now; Apache is tried with the new file in
# their place on a copy of its config; then the file goes in
# (the previous kept as .old), is enabled, those sites are disabled, and Apache's own
# config must pass configtest. Each change is written to <vhost_live>.rollback before it
# is made, so a failure here or later in the deploy puts all of it back (vhost_undo), as
# does a retry of this run after a dropped connection, or the next deploy when this one never
# finished. Sets vhost_changed when it changed anything: a file already in place, enabled and
# alone on its names leaves Apache as it is.
vhost_install() {
  if [ -f "$vhost_live.rollback" ]; then
    case "$(record_state "$vhost_live.rollback")" in
      mine)
        echo 'An earlier attempt of this deploy was cut off after changing Apache; putting that back first.'
        vhost_undo
        ;;
      cut)
        echo 'An earlier deploy was cut off after changing Apache and never finished; putting that back first.'
        vhost_undo
        ;;
    esac
  fi
  if [ ! -f "$bundle/$vhost" ]; then echo "The upload has no $vhost." >&2; exit 3; fi
  # Made LF-only in the upload, so what is compared, tried and installed holds no CR.
  tr -d '\r' < "$bundle/$vhost" > "$bundle/$vhost.lf"
  mv -f "$bundle/$vhost.lf" "$bundle/$vhost"
  for t in apachectl awk; do
    if ! command -v "$t" >/dev/null; then echo "$t is not installed on the host, so the vhost cannot be checked; nothing was changed." >&2; exit 3; fi
  done
  vhost_tmp=$(mktemp -d)
  vhost_names "$bundle/$vhost" > "$vhost_tmp/names"
  if [ -n "$vhost_server" ]; then
    declared=$(tr -d '\r' < "$bundle/$vhost" | sed -n -E 's/^[[:space:]]*ServerName[[:space:]]+([^[:space:]]+).*/\1/Ip' |
      sed -E -e 's#^[A-Za-z][A-Za-z0-9+.-]*://##' -e 's/:[0-9]+$//' | tr 'A-Z' 'a-z' | sort -u | tr '\n' ' ')
    if [ "$declared" != "$vhost_server " ]; then
      declared=${declared% }
      vhost_refuse 3 "The vhost's ServerName is ${declared:-missing}, not $vhost_server, which names its file; nothing was changed."
    fi
  fi
  if [ -e "$vhost_link" ] && [ ! -L "$vhost_link" ]; then
    vhost_refuse 3 "$vhost_link is a file, not a link to $vhost_live; nothing was changed."
  fi
  if ! apachectl -S > "$vhost_tmp/dump" 2> "$vhost_tmp/verdict"; then
    cat "$vhost_tmp/verdict" >&2
    vhost_refuse 3 'apachectl -S failed, so the sites serving the vhost'\''s names cannot be found; nothing was changed.'
  fi
  vhost_sites < "$vhost_tmp/dump" > "$vhost_tmp/sites"
  # The other sites serving one of the new file's names, each in sites-enabled, serving
  # no name the new file does not. The ports those names are served on now, by them or by
  # the file being replaced, go in old_ports, for the new file to keep.
  sites=
  : > "$vhost_tmp/old_ports"
  while read -r p n f; do
    if ! grep -qxF -- "$n" "$vhost_tmp/names"; then continue; fi
    echo "$p $f" >> "$vhost_tmp/old_ports"
    if [ "$f" = "$vhost_link" ]; then continue; fi
    case " $sites " in *" $f "*) continue ;; esac
    case "$f" in
      *[[:space:]]*) vhost_refuse 3 "$f serves $n, and its path holds a space; nothing was changed." ;;
      /etc/apache2/sites-enabled/*) ;;
      *) vhost_refuse 3 "$f serves $n but is not a site in /etc/apache2/sites-enabled, so the deploy cannot disable it; nothing was changed." ;;
    esac
    if [ ! -L "$f" ]; then vhost_refuse 3 "$f serves $n but is a file, not a link to sites-available, so the deploy cannot disable it; nothing was changed."; fi
    { vhost_names "$f"; while read -r q m g; do if [ "$g" = "$f" ]; then echo "$m"; fi; done < "$vhost_tmp/sites"; } | sort -u > "$vhost_tmp/served"
    other=$(grep -vxF -f "$vhost_tmp/names" "$vhost_tmp/served" | tr '\n' ' ')
    if [ -n "$other" ]; then vhost_refuse 3 "$f also serves ${other% }, which the new vhost does not; nothing was changed."; fi
    sites="$sites $f"
  done < "$vhost_tmp/sites"
  same=
  if cmp -s "$bundle/$vhost" "$vhost_live"; then same=1; fi
  enabled=
  if [ -L "$vhost_link" ] && [ "$(readlink -f "$vhost_link")" = "$(readlink -f "$vhost_live")" ]; then enabled=1; fi
  if [ -n "$same" ] && [ -n "$enabled" ] && [ -z "$sites" ]; then
    rm -f "$vhost_live.old" "$vhost_live.rollback"
    rm -rf "$vhost_tmp"
    echo "The vhost $vhost_live is unchanged."
    return 0
  fi
  if ! vhost_try "$sites" > "$vhost_tmp/ports"; then
    cat "$vhost_tmp/verdict" >&2
    vhost_refuse 5 "Apache would refuse the new vhost${sites:+ in place of$sites}, so nothing was changed."
  fi
  sort -u "$vhost_tmp/old_ports" > "$vhost_tmp/old_ports.sorted"
  while read -r p f; do
    if ! grep -qxF -- "$p" "$vhost_tmp/ports"; then
      vhost_refuse 3 "$f serves the vhost's names on port $p, and the new vhost has no site on port $p; nothing was changed."
    fi
  done < "$vhost_tmp/old_ports.sorted"
  printf 'deploy %s\n' "${token:-none}" > "$vhost_live.rollback" || vhost_refuse 4 "Cannot write $vhost_live.rollback; nothing was changed."
  if [ -z "$same" ]; then
    if [ -f "$vhost_live" ]; then
      echo 'file changed' >> "$vhost_live.rollback" || vhost_fail
      cp -p "$vhost_live" "$vhost_live.old" || vhost_fail
    else
      echo 'file new' >> "$vhost_live.rollback" || vhost_fail
      rm -f "$vhost_live.old" || vhost_fail
    fi
    install -m 644 -o root -g root "$bundle/$vhost" "$vhost_live" || vhost_fail
  else
    rm -f "$vhost_live.old"
  fi
  if [ -z "$enabled" ]; then
    echo "link $vhost_link $(readlink "$vhost_link" || echo -)" >> "$vhost_live.rollback" || vhost_fail
    ln -sfn "$vhost_target" "$vhost_link" || vhost_fail
  fi
  for f in $sites; do
    echo "link $f $(readlink "$f")" >> "$vhost_live.rollback" || vhost_fail
    rm -f "$f" || vhost_fail
  done
  if ! verdict=$(apachectl configtest 2>&1); then
    vhost_undo
    echo 'Apache refused the new vhost, so the previous one is back and nothing else was changed:' >&2
    vhost_refuse 5 "$verdict"
  fi
  rm -rf "$vhost_tmp"
  vhost_changed=1
  if [ -n "$sites" ]; then echo "The vhost $vhost_live is in, in place of$sites; Apache takes it once the deploy succeeds."; else echo "The vhost $vhost_live is in; Apache takes it once the deploy succeeds."; fi
}
# vhost_reload: Apache takes the new vhost, once the rest of the deploy has succeeded. The
# record notes it first, so whatever puts the vhost back after a cut-off reloads Apache too.
vhost_reload() {
  echo loaded >> "$vhost_live.rollback"
  if systemctl reload "$reload_svc"; then
    vhost_loaded=1
    echo 'Apache took the new vhost.'
  else
    echo "$reload_svc did not reload; the new vhost is in place but not live." >&2
  fi
}
# vhost_done: marks the record finished once the deploy's step has, so the next deploy keeps
# it for the step's Restore- function rather than undoing it.
vhost_done() {
  if [ -n "${vhost_changed:-}" ] && [ -f "$vhost_live.rollback" ]; then echo done >> "$vhost_live.rollback"; fi
}
'@
    $undo + "`n" + $installShell
}

function Get-RecordStateShell {
    <#
    .SYNOPSIS
    Shell functions that read a rollback record's first and last lines, shared by the step records (Get-RecordShell) and the vhost's (Get-VhostShell): which run wrote it, and whether that run finished.
    #>
    @'
# A rollback record's first line is "deploy <token>", naming the run that wrote it, and its
# last is "done" once that run's step finished. A record whose first line is "run <token>"
# was written by a release that marked no finish, and counts as finished.
#
# record_state <record>: what a record left on the host is to this run: mine (this run wrote
# it, in an attempt that was cut off, or that finished before its step was marked), cut
# (another run wrote it and never finished), or kept (another run finished, and its Restore-
# function may still read it).
record_state() {
  case "$(head -n 1 "$1")" in
    "deploy ${token:-none}") echo mine ;;
    'deploy '*) if grep -qx done "$1"; then echo kept; else echo cut; fi ;;
    *) echo kept ;;
  esac
}
# record_of <record> <token>: true when the record was written by the run with that token.
record_of() {
  case "$(head -n 1 "$1")" in
    "deploy $2"|"run $2") return 0 ;;
  esac
  return 1
}
'@
}

function Get-RecordShell {
    <#
    .SYNOPSIS
    Shell functions for a step's change record, shared by every step that installs files or a binary: lock, compare, keep the previous copy, record, install, mark the run finished, and put it all back.
    #>
    (Get-RecordStateShell) + "`n" + @'
# A step's changes are recorded in $cfg_record, in $cfg_state: a folder only the user running
# this can read (0700). Its first line is "deploy <token>"; then a line for each change,
# written before the change is made; and "done" once the step finished (cfg_done). So a
# failure, a retry after a dropped connection, a later deploy after a run that never finished,
# or the step's Restore- function puts back exactly what that run changed. A file's previous
# copy is kept in $cfg_state. A step that installs a pool joins Get-PoolShell as well.
#
# cfg_saved <path>: where the previous copy of a live file is kept: its path with each /
# made _ (/etc/cron.d/example becomes _etc_cron.d_example.old).
cfg_saved() { printf '%s/%s.old' "$cfg_state" "$(printf '%s' "$1" | tr '/' '_')"; }
# cfg_note <line>: adds a line to the record.
cfg_note() { printf '%s\n' "$*" >> "$cfg_record"; }
# cfg_undo: puts back every change the record lists, newest first: a file changed or taken away
# from its previous copy, a new one removed (a new unit stopped and disabled first), a binary from its
# <path>.old (a new one removed), a unit the deploy enabled disabled again. systemd reloads if
# a unit went back, and PHP-FPM if a pool did. Each change checks itself, so one that fails is
# said and the rest still go back. The record goes once it is done.
cfg_undo() {
  if [ ! -f "$cfg_record" ]; then return 0; fi
  cfg_units_back=
  cfg_fpm_back=
  cfg_pool_home=
  while read -r cfg_kind cfg_rest; do
    case "$cfg_kind" in
      file|binary)
        cfg_how=${cfg_rest%% *}
        cfg_path=${cfg_rest#* }
        case "$cfg_how" in
          changed|new|gone) ;;
          *) cfg_path=${cfg_rest% *}; cfg_how=${cfg_rest##* } ;;
        esac
        ;;
      enabled) cfg_path=$cfg_rest; cfg_how=enabled ;;
      *) continue ;;
    esac
    case "$cfg_kind:$cfg_path" in
      file:/etc/systemd/system/*|enabled:*) cfg_units_back=1 ;;
      file:/etc/php/*/fpm/pool.d/*) if [ "$cfg_how" = gone ]; then cfg_pool_home=$cfg_path; else cfg_fpm_back=$(fpm_of "$cfg_path"); fi ;;
    esac
    case "$cfg_kind:$cfg_how" in
      enabled:*)
        if systemctl disable --quiet "$cfg_path" 2>/dev/null; then echo "Disabled $cfg_path again."; else echo "Could not disable $cfg_path again." >&2; fi
        ;;
      *:new)
        case "$cfg_kind:$cfg_path" in file:/etc/systemd/system/*) systemctl disable --now --quiet "${cfg_path##*/}" 2>/dev/null || true ;; esac
        if rm -f "$cfg_path"; then echo "Removed $cfg_path (new in the deploy)."; else echo "Could not remove $cfg_path." >&2; fi
        ;;
      file:changed|file:gone)
        cfg_copy=$(cfg_saved "$cfg_path")
        if [ ! -e "$cfg_copy" ] && [ ! -L "$cfg_copy" ]; then
          echo "No previous copy of $cfg_path is kept, so it stays as the deploy left it." >&2
        elif cp -P -p --remove-destination "$cfg_copy" "$cfg_path.next" && mv -f "$cfg_path.next" "$cfg_path"; then
          echo "Put back $cfg_path."
        else
          echo "Could not put $cfg_path back." >&2
        fi
        ;;
      binary:changed)
        if [ ! -f "$cfg_path.old" ] || [ -L "$cfg_path.old" ]; then
          echo "$cfg_path.old is missing or not a plain file, so $cfg_path stays as the deploy left it." >&2
        elif cp -p --remove-destination "$cfg_path.old" "$cfg_path.next" && mv -f "$cfg_path.next" "$cfg_path"; then
          echo "Put back $cfg_path from $cfg_path.old."
        else
          echo "Could not put $cfg_path back from $cfg_path.old." >&2
        fi
        ;;
    esac
  done <<CFG_RECORD
$(tac "$cfg_record")
CFG_RECORD
  if [ -n "$cfg_units_back" ]; then systemctl daemon-reload || echo 'systemctl daemon-reload failed.' >&2; fi
  if [ -n "$cfg_fpm_back" ]; then fpm_reload "$cfg_fpm_back" || echo "php$cfg_fpm_back-fpm did not reload on the previous pool." >&2; fi
  # The PHP a pool goes back to takes its socket once the one it leaves has let go of it.
  if [ -n "$cfg_pool_home" ]; then
    cfg_fpm_home=$(fpm_of "$cfg_pool_home")
    cfg_listen=$(pool_value "$cfg_pool_home" listen)
    if [ -n "$cfg_fpm_back" ] && ! fpm_left "$cfg_fpm_back" "$cfg_listen"; then
      echo "php$cfg_fpm_back-fpm still listens on $cfg_listen, so php$cfg_fpm_home-fpm was not reloaded. Once it has let go: systemctl reload php$cfg_fpm_home-fpm" >&2
    else
      fpm_reload "$cfg_fpm_home" || echo "php$cfg_fpm_home-fpm did not reload on the previous pool." >&2
    fi
  fi
  rm -f "$cfg_record"
}
# cfg_folder: the state folder, made if missing: never a link, the running user's own, 0700.
cfg_folder() {
  if [ -L "$cfg_state" ]; then echo "$cfg_state is a symbolic link; nothing was changed." >&2; exit 3; fi
  mkdir -p "$cfg_state"
  if [ "$(stat -c %u "$cfg_state")" != "$(id -u)" ]; then echo "$cfg_state belongs to $(stat -c %U "$cfg_state"), not $(id -un); nothing was changed." >&2; exit 3; fi
  chmod 700 "$cfg_state"
}
# cfg_lock <seconds>: holds $cfg_state/lock on descriptor 8 for the rest of the run, so one run
# at a time reads and changes the record: the step, a retry of it, a later deploy, and its
# Restore- function. Waits up to <seconds> for another run to end. A project's hook runs with
# descriptor 8 closed, so nothing it leaves running keeps the lock.
cfg_lock() {
  cfg_folder
  if ! command -v flock >/dev/null; then echo 'flock (util-linux) is not installed on the host; nothing was changed.' >&2; exit 3; fi
  exec 8> "$cfg_state/lock"
  if ! flock -n 8; then
    echo "Another run holds $cfg_state/lock; waiting for it to end..."
    if ! flock -w "$1" 8; then
      echo "Another run still holds $cfg_state/lock after $1 seconds; nothing was changed. See what holds it: fuser -v $cfg_state/lock" >&2
      exit 3
    fi
  fi
}
# cfg_begin [any]: opens this run's record. A record this run's cut-off attempt left, or one a
# run that never finished left, is undone first, so the run starts from what was there before
# it, and cfg_undid names that run's token; one a finished deploy left, kept for its Restore-
# function, goes with its copies, unless "any" says to undo whatever was left.
cfg_begin() {
  cfg_folder
  cfg_run="deploy ${token:-none}"
  cfg_undid=
  if [ -f "$cfg_record" ]; then
    cfg_was=$(record_state "$cfg_record")
    if [ "$cfg_was" != kept ] || [ "${1:-}" = any ]; then
      if [ "$cfg_was" = cut ]; then
        echo 'An earlier deploy was cut off part way and never finished; putting back what it changed first.'
      else
        echo 'An earlier attempt was cut off part way; putting back what it changed first.'
      fi
      cfg_undid=$(head -n 1 "$cfg_record" | cut -d ' ' -f 2)
      cfg_undo
    else
      rm -f "$cfg_record"
    fi
  fi
  find "$cfg_state" -maxdepth 1 -name '*.old' ! -type d -delete
  printf '%s\n' "$cfg_run" > "$cfg_record"
}
# cfg_done: marks this run's record finished, so a later deploy keeps it for the step's
# Restore- function rather than undoing it.
cfg_done() { cfg_note done; }
# cfg_put <file> <live path> <mode> <user> <group>: installs the file where it differs from the
# live one: made beside it as <live>.next with the mode (and the user and group, when given),
# then renamed in. The previous copy (a link stays a link) is kept and the change recorded
# first. Sets cfg_did when it changed anything. Called on its own line, never as a
# condition, so set -e still stops it at a failed copy or install.
cfg_put() {
  cfg_did=
  if cmp -s "$1" "$2"; then return 0; fi
  if [ -e "$2" ] || [ -L "$2" ]; then
    cp -P -p --remove-destination "$2" "$(cfg_saved "$2")"
    cfg_note "file changed $2"
  else
    cfg_note "file new $2"
  fi
  install -m "$3" ${4:+-o "$4"} ${5:+-g "$5"} "$1" "$2.next"
  mv -f "$2.next" "$2"
  cfg_did=1
  echo "Installed $2."
}
# cfg_take <live path>: takes a live file away, its copy kept and the change recorded first.
cfg_take() {
  cp -P -p --remove-destination "$1" "$(cfg_saved "$1")"
  cfg_note "file gone $1"
  rm -f "$1"
  echo "Removed $1."
}
# cfg_drop: removes the record and the previous copies, keeping nothing to go back to.
cfg_drop() {
  rm -f "$cfg_record"
  find "$cfg_state" -maxdepth 1 -name '*.old' ! -type d -delete
}
'@
}

function Get-PoolShell {
    <#
    .SYNOPSIS
    Shell functions that read a PHP-FPM pool file, tell which PHP-FPM listens on a socket, and reload one, shared by Install-HostConfig and Restore-HostConfig. Get-RecordShell's cfg_undo calls them for a pool.
    #>
    @'
# PHP-FPM ends, every site's pool with it, when it reloads onto a socket another process listens
# on, onto a config it refuses, or with no pool at all.
#
# pool_value <file> <setting>: the last value a pool file gives a setting, its comment cut.
pool_value() { sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" "$1" | tail -n 1 | sed 's/[[:space:]]*;.*$//; s/[[:space:]]*$//'; }
# fpm_of <pool file>: the PHP whose pool.d it is in (/etc/php/8.5/fpm/pool.d/example.conf: 8.5).
fpm_of() { fpm_path=${1#/etc/php/}; printf '%s' "${fpm_path%%/*}"; }
# fpm_holds <PHP> <socket>: true while that PHP-FPM listens on the socket. As the kernel lists
# it, since a socket's file can outlive the pool that made it, and by the process that has it
# open, since another PHP-FPM may be the one listening there.
fpm_holds() {
  fpm_pid=$(systemctl show -p MainPID --value "php$1-fpm")
  if [ "${fpm_pid:-0}" = 0 ]; then return 1; fi
  for fpm_inode in $(awk -v s="$2" '$4 == "00010000" && $NF == s { print $7 }' /proc/net/unix); do
    if [ -n "$(find "/proc/$fpm_pid/fd" -lname "socket:\[$fpm_inode\]" 2>/dev/null)" ]; then return 0; fi
  done
  return 1
}
# fpm_left <PHP> <socket>: waits, for at most 30 seconds, until that PHP-FPM no longer listens on
# the socket; returns 1 when it still does. It closes a socket and then removes its file, so
# the file gets a moment to go: it would take the next owner's with it.
fpm_left() {
  fpm_tries=0
  while fpm_holds "$1" "$2"; do
    fpm_tries=$((fpm_tries + 1))
    if [ "$fpm_tries" -ge 300 ]; then return 1; fi
    sleep 0.1
  done
  for fpm_tries in 1 2 3 4 5; do
    if [ ! -S "$2" ]; then break; fi
    sleep 0.1
  done
}
# fpm_reload <PHP>: has that PHP-FPM take its pool.d as it is now, starting it when it is down.
# With no pool left it is stopped, and on a config it refuses it is left as it runs.
fpm_reload() {
  if ! command -v "php-fpm$1" >/dev/null; then return 0; fi
  if ! ls "/etc/php/$1/fpm/pool.d/"*.conf >/dev/null 2>&1; then
    systemctl stop "php$1-fpm" || return 1
    echo "php$1-fpm has no pool left, so it was stopped. To keep it from failing at the next boot: systemctl disable php$1-fpm"
  elif "php-fpm$1" -t >/dev/null 2>&1; then
    systemctl reload-or-restart "php$1-fpm" || return 1
  else
    echo "PHP-FPM $1 refuses its config, so php$1-fpm was left as it runs." >&2
    return 1
  fi
}
'@
}

function Get-ItemSetKey {
    <#
    .SYNOPSIS
    The name of an item set's state folder, from its root and backup folder, shared by Switch-RemoteItemSet and Restore-RemoteItemSet.
    #>
    param([string]$Root, [string]$Backup)
    Get-PathKey -Value ($Root.TrimEnd('/') + '/' + $Backup)
}

function Get-ItemSetShell {
    <#
    .SYNOPSIS
    The shell function that puts an item set back from its backup folder, shared by Switch-RemoteItemSet and Restore-RemoteItemSet.
    #>
    @'
# items_back: run from the root. Each item's previous copy comes back from the backup folder,
# and an item $items_new lists, which had no live copy before the deploy, is removed. Safe to
# run again after a cut-off: an item already back has no copy left in the backup folder.
items_back() {
  for p in $items; do
    if [ -e "$backup/$p" ] || [ -L "$backup/$p" ]; then
      rm -rf "$p"
      mv "$backup/$p" "$p"
    elif [ -f "$items_new" ] && tail -n +2 "$items_new" | grep -qxF -- "$p"; then
      rm -rf "$p"
      echo "Removed $p, which the deploy added."
    fi
  done
}
'@
}

function Get-ServiceShell {
    <#
    .SYNOPSIS
    Shell functions that restart services and check they came up, shared by Install-ServiceBinary, Restore-ServiceBinary, Install-HostConfig and Restore-HostConfig.
    #>
    @'
# svc_restart <service>...: restarts each, systemd's start limit cleared first: failed
# restarts may have used it up, and systemd would then refuse the start.
svc_restart() {
  for svc_s in "$@"; do
    systemctl reset-failed "$svc_s" 2>/dev/null || true
    systemctl restart "$svc_s" || true
  done
}
# svc_check <health URL> <seconds> <settle> <service>...: with a URL, fetches it once a second
# (curl -fs, two seconds each) until it answers, for at most <seconds> by the clock, and gives
# up at once when the first service has failed for good; without one, waits <settle>
# seconds. Then every service must be active. Says why, prints the journal of each service
# that is down, and returns 1 when any is; svc_down lists them.
svc_check() {
  svc_url=$1
  svc_wait=$2
  svc_settle=$3
  shift 3
  svc_down=
  if [ $# -eq 0 ]; then return 0; fi
  if [ -n "$svc_url" ]; then
    svc_deadline=$(($(date +%s) + svc_wait))
    while ! curl -fs -m 2 -o /dev/null "$svc_url"; do
      if systemctl is-failed --quiet "$1"; then
        echo "$1 failed before it answered $svc_url." >&2
      elif [ "$(date +%s)" -ge "$svc_deadline" ]; then
        echo "$1 did not answer $svc_url within ${svc_wait}s." >&2
      else
        sleep 1
        continue
      fi
      svc_down=" $1"
      journalctl -u "$1" -n 30 --no-pager >&2 || true
      return 1
    done
    echo "$1 answered $svc_url."
  else
    sleep "$svc_settle"
  fi
  for svc_s in "$@"; do
    if ! systemctl is-active --quiet "$svc_s"; then
      svc_down="$svc_down $svc_s"
      echo "$svc_s did not stay active." >&2
      journalctl -u "$svc_s" -n 30 --no-pager >&2 || true
    fi
  done
  [ -z "$svc_down" ]
}
'@
}

function Get-DirectorySwapStep {
    <#
    .SYNOPSIS
    The bundle step that swaps a folder from the unpacked upload into place; shared by Switch-RemoteDirectory and Publish-PluginRepository. Run again by a retry of the same deploy, it carries on from where the cut-off attempt stopped.
    #>
    param(
        [string]$Live,
        [string]$Item,
        [System.Collections.IDictionary]$File,
        [string]$Owner,
        [string]$BeforeSwap,
        [string]$AfterSwap,
        [string]$OnRestore,
        [switch]$NoBackup,
        [System.Collections.Specialized.OrderedDictionary]$ExtraVariable,
        [string]$Check,
        [string]$Vhost,
        [string]$ServerName,
        [string]$ServiceName
    )
    $Live = $Live.TrimEnd('/')
    Assert-RemotePath -Value $Live -What 'Live'
    if (-not $Item) { $Item = Split-Path -Path $Live -Leaf }
    Assert-SafeRemoteName -Value $Item -What 'Item' -AllowSlash
    if ($ServerName -and $ServiceName) { throw 'Pass -ServerName or -ServiceName, not both: the vhost file is named after one of them.' }
    if ([bool]$Vhost -ne [bool]($ServerName -or $ServiceName)) {
        throw 'Pass -Vhost with -ServerName (a site served from the folder) or -ServiceName (a service shipped as the folder): the vhost file is named after it.'
    }
    $user, $group = Split-Owner -Owner $Owner
    $variable = [ordered]@{
        live      = $Live
        item      = $Item
        owner     = $user
        group     = $group
        no_backup = if ($NoBackup) { '1' } else { '' }
        swap_key  = Get-PathKey -Value $Live
    }
    if ($ExtraVariable) {
        foreach ($name in $ExtraVariable.Keys) { $variable[$name] = $ExtraVariable[$name] }
    }
    $vhostShell = ''
    $vhostInstall = ''
    $vhostReload = ''
    $vhostDrop = ''
    if ($Vhost) {
        # A service's vhost is named after the service and may declare any ServerName; a
        # site's is named after its ServerName, which it must declare.
        $vhostVariable = if ($ServiceName) {
            Get-VhostVariable -Path (Get-VhostPath -Name $ServiceName -What 'ServiceName') -Vhost $Vhost
        } else {
            Get-VhostVariable -Path (Get-VhostPath -Name $ServerName -What 'ServerName') -Vhost $Vhost -ServerName $ServerName
        }
        foreach ($name in $vhostVariable.Keys) { $variable[$name] = $vhostVariable[$name] }
        $variable['reload_svc'] = 'apache2'
        $vhostShell = Get-VhostShell -Install
        # From here to the swap, a failure puts the vhost back; the swap's own undo then does.
        $vhostInstall = "vhost_changed=`nvhost_install`ntrap vhost_undo EXIT"
        $vhostReload = "if [ -n `"`$vhost_changed`" ]; then vhost_reload; fi`nvhost_done"
        $vhostDrop = 'if [ -n "$no_backup" ] && [ -n "$vhost_changed" ]; then rm -f "$vhost_live.old" "$vhost_live.rollback"; fi'
    }
    $moveFiles = foreach ($from in $File.Keys) {
        Assert-SafeRemoteName -Value $from -What 'File' -AllowSlash
        Assert-RemotePath -Value ([string]$File[$from]) -What 'File destination'
        $source = '"$bundle"/' + (ConvertTo-ShellLiteral -Value $from)
        'if [ -f {0} ]; then cfg_put {0} {1} 644 "$owner" "$group"; fi' -f $source, (ConvertTo-ShellLiteral -Value ([string]$File[$from]))
    }
    $begin = @'
old="$live.old"
new="$live.new"
src="$bundle/$item"
# What this swap keeps between attempts and for Restore-RemoteDirectory, in the SSH user's
# own folder: how far this deploy got, and the record of the files it changed.
swap_state="$HOME/.shared-deploy/swap-$swap_key"
swap_progress="$swap_state/progress"
cfg_state="$swap_state"
cfg_record="$swap_state/rollback"
mkdir -p "$swap_state"
chmod 700 "$swap_state"
# swap_back: the previous folder back as <live>, and safe to run again after a cut-off. With
# no previous folder (a first deploy), no folder is left.
swap_back() {
  if [ -d "$old" ]; then
    rm -rf "$live.failed"
    if [ -e "$live" ] || [ -L "$live" ]; then mv "$live" "$live.failed"; fi
    mv "$old" "$live"
  elif [ "$swap_had_old" = 0 ] && { [ -e "$live" ] || [ -L "$live" ]; }; then
    rm -rf "$live.failed"
    mv "$live" "$live.failed"
  fi
  rm -rf "$live.failed"
}
'@
    $restored = @'
# swap_restored <token>: once the previous folder is back, the files and the vhost the run
# with that token changed go back too, then -OnRestore runs.
swap_restored() {
  if [ -f "$cfg_record" ] && record_of "$cfg_record" "$1"; then cfg_undo; fi
  if [ -n "${vhost:-}" ] && [ -f "$vhost_live.rollback" ] && record_of "$vhost_live.rollback" "$1"; then vhost_undo; fi
'@
    $restoredEnd = @'
  :
}
'@
    $resume = @'
# How far an earlier attempt of this same deploy got before it was cut off: staged (the
# upload's folder moved to <live>.new), swapped (the renames began), undoing (a failure after
# the swap was putting the previous folder back) or done. Another deploy that got as far as
# its swap and was not done never finished: its previous folder, and the files and vhost it
# changed, go back first, so this deploy keeps the folder from before it.
swap_was=
swap_had_old=
if [ -f "$swap_progress" ]; then
  read -r swap_token swap_was swap_had_old < "$swap_progress" || true
  if [ "$swap_token" != "${token:-none}" ]; then
    case "$swap_was" in
      swapped|undoing)
        echo "An earlier deploy of $live was cut off after its swap and never finished; putting the previous folder back first."
        swap_back
        swap_restored "$swap_token"
        ;;
    esac
    rm -f "$swap_progress"
    swap_was=
    swap_had_old=
  fi
fi
if [ "$swap_was" = done ]; then
  echo "This deploy already swapped the new folder into $live."
  exit 0
fi
# A run cut off between the two renames left the live folder aside; put it back first.
if [ ! -e "$live" ] && [ ! -L "$live" ] && [ -d "$old" ]; then mv "$old" "$live"; fi
if [ "$swap_was" = undoing ]; then
  echo 'An earlier attempt of this deploy failed after its swap and was cut off while it put the previous folder back; finishing that.' >&2
  swap_back
  swap_restored "${token:-none}"
  rm -f "$swap_progress"
  exit 4
fi
# The renames had not finished while the new folder is still beside the live one.
if [ "$swap_was" = swapped ] && [ -d "$new" ]; then swap_was=staged; fi
from="$src"
if [ "$swap_was" = staged ] && [ ! -d "$src" ] && [ -d "$new" ]; then
  from="$new"
  echo "Carrying on from $new, which this deploy's cut-off attempt staged."
elif [ "$swap_was" = swapped ]; then
  echo "Carrying on after the swap, which this deploy's cut-off attempt made."
elif [ ! -d "$src" ]; then
  echo "The upload has no folder $item." >&2
  exit 3
fi
if [ "$swap_was" != swapped ]; then
'@
    $stage = @'
if [ "$from" = "$src" ]; then
  mkdir -p "$(dirname "$live")"
  printf '%s staged\n' "${token:-none}" > "$swap_progress"
  rm -rf "$new"
  mv "$src" "$new"
fi
if [ -n "$owner" ]; then chown -R "$owner:$group" "$new"; fi
'@
    $swap = @'
fi
'@
    $swapRenames = @'
# Each file this deploy changes is recorded first; a record an earlier deploy left goes.
cfg_begin
if [ "$swap_was" != swapped ]; then
  swap_had_old=0
  if [ -d "$live" ]; then swap_had_old=1; fi
  printf '%s swapped %s\n' "${token:-none}" "$swap_had_old" > "$swap_progress"
  rm -rf "$old"
  if [ -d "$live" ]; then mv "$live" "$old"; fi
  mv "$new" "$live" || { if [ -d "$old" ]; then mv "$old" "$live"; fi; exit 4; }
fi
undo() {
  rc=$?
  trap - EXIT
  # A step that ends before it finished has failed, even through an exit 0 in a hook.
  if [ "$rc" -eq 0 ]; then rc=1; fi
  printf '%s undoing %s\n' "${token:-none}" "${swap_had_old:-1}" > "$swap_progress"
  echo "A step after the swap failed (exit $rc); putting the previous folder back." >&2
  swap_back
  swap_restored "${token:-none}"
  rm -f "$swap_progress"
  exit "$rc"
}
trap undo EXIT
'@
    $end = @'
trap - EXIT
cfg_done
printf '%s done\n' "${token:-none}" > "$swap_progress"
if [ -n "$no_backup" ]; then rm -rf "$old"; cfg_drop; fi
echo "Swapped the new folder into $live."
'@
    # -OnRestore runs inside swap_restored, once the folder, the files and the vhost are back.
    Join-ShellScript -Variable $variable -Body (@($vhostShell, (Get-RecordShell), $begin, $restored, $OnRestore, $restoredEnd, $resume, $Check, $stage, $BeforeSwap, $swap, $vhostInstall, $swapRenames) + @($moveFiles) + @($AfterSwap, $vhostReload, $end, $vhostDrop))
}

#endregion

#region Output

function Write-Step {
    <#
    .SYNOPSIS
    Prints a step heading: a blank line, then "==> <message>" in cyan.

    .DESCRIPTION
    The heading a deploy script prints before each step.

    .PARAMETER Message
    What the step does.

    .EXAMPLE
    Write-Step 'Uploading the archive...'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string]$Message
    )
    Write-Host "`n==> $Message" -ForegroundColor Cyan
}

function Write-Ok {
    <#
    .SYNOPSIS
    Prints an indented line in green, for a step that went well.

    .PARAMETER Message
    What went well.

    .EXAMPLE
    Write-Ok 'Upload finished.'
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [AllowEmptyString()]
        [string]$Message
    )
    Write-Host "    $Message" -ForegroundColor Green
}

function Exit-Deploy {
    <#
    .SYNOPSIS
    Prints "ERROR: <message>" in red and ends the deploy script with exit code 1.

    .DESCRIPTION
    Also available as Fail. It ends the whole script, not just the function, so use it in
    the script itself; the module's own functions throw instead, so the caller can roll back
    first. It closes any held SSH connection before it exits.

    .PARAMETER Message
    Why the deploy stopped, and what to do about it.

    .PARAMETER ExitCode
    The script's exit code; 1 by default.

    .EXAMPLE
    Fail 'Upload failed. Live site untouched.'
    #>
    [CmdletBinding()]
    [Alias('Fail')]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Message,

        [int]$ExitCode = 1
    )
    Write-Host "`nERROR: $Message" -ForegroundColor Red
    if ($script:DefaultConnection) { Disconnect-SharedUpstream -Connection $script:DefaultConnection }
    Stop-AllHolder -Confirm:$false
    exit $ExitCode
}

#endregion

#region Settings and tools

function Resolve-DeploySetting {
    <#
    .SYNOPSIS
    Resolves each deploy setting from its parameter, then $env:DEPLOY_*, then the git-ignored config file.

    .DESCRIPTION
    For a setting named VpsHost it takes, first non-empty wins:
      1. the value passed in -Value (the script's own -VpsHost),
      2. $env:DEPLOY_VPS_HOST,
      3. $DeployVpsHost from the config file, which is dot-sourced in a scope of its own,
      4. the -Default value, if any.
    Every missing -Required setting is listed in one error, with the three places it can be
    set. The result has one property per setting.

    The SSH user is required in every config, so that nothing defaults to root: VpsUser is
    always treated as required when it is asked for, and a -Default for it is refused.

    .PARAMETER ConfigPath
    The git-ignored config file, usually (Join-Path $PSScriptRoot 'deploy.config.ps1'). It
    need not exist.

    .PARAMETER Value
    Each setting's name and the value the script was given, which may be empty.

    .PARAMETER Required
    The settings that must end up with a value.

    .PARAMETER Default
    Values for settings left empty everywhere else. Not allowed for VpsUser.

    .EXAMPLE
    $settings = Resolve-DeploySetting -ConfigPath (Join-Path $PSScriptRoot 'deploy.config.ps1') `
        -Value @{ VpsHost = $VpsHost; VpsUser = $VpsUser; KeyPath = $KeyPath; WebRoot = $WebRoot } `
        -Required VpsHost, VpsUser, KeyPath, WebRoot
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string]$ConfigPath,

        [Parameter(Mandatory)]
        [hashtable]$Value,

        [string[]]$Required = @(),

        [hashtable]$Default = @{}
    )
    if ($Default.ContainsKey('VpsUser')) {
        throw 'VpsUser has no default: the SSH user is set in each project''s deploy.config.ps1.'
    }
    $fromConfig = @{}
    if ($ConfigPath -and (Test-Path -LiteralPath $ConfigPath)) {
        $found = & {
            param([string]$Path)
            . $Path
            Get-Variable -Name 'Deploy*' -Scope Local
        } $ConfigPath
        foreach ($variable in $found | Where-Object { $_ -is [psvariable] }) { $fromConfig[$variable.Name] = $variable.Value }
    }

    $names = [System.Collections.Generic.List[string]]::new()
    foreach ($name in @($Required) + @($Value.Keys | Sort-Object) + @($Default.Keys | Sort-Object)) {
        if ($name -and -not $names.Contains($name)) { $names.Add($name) }
    }
    $mustHave = @($Required) + @(if ($names.Contains('VpsUser')) { 'VpsUser' })

    $resolved = [ordered]@{}
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($name in $names) {
        $envName = 'DEPLOY_' + ($name -creplace '(?<=[a-z0-9])([A-Z])', '_$1').ToUpperInvariant()
        $candidates = @(
            $Value[$name]
            [System.Environment]::GetEnvironmentVariable($envName)
            $fromConfig["Deploy$name"]
            $Default[$name]
        )
        $resolved[$name] = $candidates | Where-Object { $_ } | Select-Object -First 1
        if ($name -in $mustHave -and -not $resolved[$name]) {
            $missing.Add("$name (-$name / `$env:$envName / `$Deploy$name)")
        }
    }

    if ($missing.Count -gt 0) {
        $leaf = if ($ConfigPath) { Split-Path -Path $ConfigPath -Leaf } else { 'deploy.config.ps1' }
        $example = $leaf -replace '\.ps1$', '.example.ps1'
        throw "Missing deploy settings:`n  - $($missing -join "`n  - ")`nSet these via -params, `$env:DEPLOY_* variables, or $leaf (copy $example)."
    }
    [pscustomobject]$resolved
}

function Resolve-PuttyTool {
    <#
    .SYNOPSIS
    Finds a PuTTY tool (plink): on PATH first, then in C:\Program Files\PuTTY.

    .DESCRIPTION
    It throws, rather than exiting, when the tool is in neither place. The module itself
    needs only plink.

    .PARAMETER Name
    The tool's name without .exe, such as plink.

    .EXAMPLE
    $plink = Resolve-PuttyTool 'plink'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Name
    )
    $command = Get-Command -Name $Name -ErrorAction SilentlyContinue
    if ($command) { return $command.Source }
    if ($IsWindows) {
        $candidate = Join-Path -Path 'C:\Program Files\PuTTY' -ChildPath "$Name.exe"
        if (Test-Path -LiteralPath $candidate) { return $candidate }
        throw "$Name not found. Install PuTTY (winget install PuTTY.PuTTY) or add it to PATH."
    }
    throw "$Name not found. Install PuTTY (apt install putty-tools, or brew install putty) or add it to PATH."
}

function Resolve-TarTool {
    <#
    .SYNOPSIS
    Returns the local tar by its full path: on Windows, Windows' own (bsdtar); elsewhere the tar on PATH, GNU tar on Linux and bsdtar on macOS.

    .DESCRIPTION
    On Windows, not the tar on PATH: Git's GNU tar can come first there, and it reads
    "C:\..." as a remote host.

    .EXAMPLE
    $tar = Resolve-TarTool
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param()
    if (-not $IsWindows) {
        $command = Get-Command -Name 'tar' -ErrorAction SilentlyContinue
        if ($command) { return $command.Source }
        throw 'tar not found on PATH.'
    }
    $tar = Join-Path -Path $env:SystemRoot -ChildPath 'System32\tar.exe'
    if (-not (Test-Path -LiteralPath $tar)) { throw "tar.exe not found at $tar (it ships with Windows 10 1803 and later)." }
    $tar
}

function Resolve-DeployConnection {
    <#
    .SYNOPSIS
    Chooses the SSH client, checks the key, and stores the connection the remote functions use, without opening it.

    .DESCRIPTION
    Gathers what a script sets up before its first SSH call. The transport is -Transport,
    else $env:DEPLOY_TRANSPORT, else plink on Windows and OpenSSH elsewhere: Windows' own
    ssh cannot hold a shared connection, so OpenSSH is refused there. The key file must
    exist, the user and host must be plain names, and the target is user@host.

    On plink, plink is found with Resolve-PuttyTool and an optional pin is passed as
    -hostkey. On OpenSSH, ssh is found on PATH, the key must be in OpenSSH's form and
    readable by its owner alone, and the host's key is checked strictly
    (StrictHostKeyChecking=yes, never accept-new): against the pin when there is one, else
    against ~/.ssh/known_hosts. A pin that is the key itself is written to a known_hosts
    file of the connection's own, and on OpenSSH 8.5 or later any KnownHostsCommand of the
    user's own ssh config is turned off; a pin that is a fingerprint is checked against the
    key the host offers (KnownHostsCommand, OpenSSH 8.5 and later). An IPv6 VpsHost reaches
    ssh without brackets, which it would look up as a name.

    The result is stored as the module's default connection, so the remote functions need
    no -Connection, and returned for scripts that print $connection.Target or keep more
    than one. pscp and scp are not needed: uploads and downloads stream through the client.

    A deploy opens the connection with Open-DeployConnection instead, which does all this
    and then holds one shared SSH connection open. Without that, each remote call still
    works but opens a connection of its own.

    Settings can be piped in from Resolve-DeploySetting.

    .PARAMETER VpsHost
    The host's address or name, from the project's config: a name, an IPv4 address, or an
    IPv6 address, bare or in brackets (OpenSSH is handed it without them).

    .PARAMETER VpsUser
    The SSH user, from the project's config.

    .PARAMETER KeyPath
    The private key: PuTTY's .ppk for plink, OpenSSH's form for OpenSSH. A key with a
    passphrase must be loaded first, into Pageant or ssh-agent, since the client runs in
    batch mode.

    .PARAMETER HostKey
    Optional pin of the host's key: its SHA256 fingerprint (SHA256:..., as ssh-keygen -l or
    PuTTY prints it, optionally with the key's type), or the key itself (the line of the
    host's .pub file). Unset, plink uses PuTTY's cached key and ssh ~/.ssh/known_hosts.

    .PARAMETER Transport
    Plink or OpenSSH; by default $env:DEPLOY_TRANSPORT, else plink on Windows and OpenSSH
    elsewhere.

    .PARAMETER NoDefault
    Return the connection without storing it as the default.

    .EXAMPLE
    $connection = $settings | Resolve-DeployConnection
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$VpsHost,

        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$VpsUser,

        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$KeyPath,

        [Parameter(ValueFromPipelineByPropertyName)]
        [AllowEmptyString()]
        [string]$HostKey,

        [Parameter(ValueFromPipelineByPropertyName)]
        [AllowEmptyString()]
        [string]$Transport,

        [switch]$NoDefault
    )
    process {
        if (-not (Test-Path -LiteralPath $KeyPath)) { throw "SSH key not found: $KeyPath" }
        # Neither may read as one of the client's options. A host is a name or an IPv4
        # address, or an IPv6 address, bare or in brackets.
        if ($VpsUser -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.-]*\z') { throw "VpsUser '$VpsUser' is not a user name: letters, digits, _ . and -, starting with a letter, a digit or _." }
        if ($VpsHost -notmatch '^(?:[A-Za-z0-9_.-]+|\[?[0-9A-Fa-f.]*:[0-9A-Fa-f:.]*\]?)\z' -or $VpsHost.StartsWith('-') -or ($VpsHost.StartsWith('[') -ne $VpsHost.EndsWith(']'))) {
            throw "VpsHost '$VpsHost' is not a host name or address."
        }
        $chosen = Resolve-SshTransport -Transport $Transport
        $pin = if ($HostKey) { ConvertFrom-HostKeyPin -Pin $HostKey } else { $null }
        $plink = $null
        $ssh = $null
        $hostKeyArgs = [string[]]@()
        if ($chosen -eq 'OpenSSH') {
            if ($HostKey -and -not $pin) {
                throw "HostKey '$HostKey' is not a form ssh can check: give the host key's SHA256 fingerprint (SHA256:...), or its line from the host's /etc/ssh/ssh_host_ed25519_key.pub."
            }
            $ssh = Resolve-OpenSshClient -KnownHostsCommand:([bool]($pin -and -not $pin.Key))
            $KeyPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($KeyPath)
            Assert-OpenSshKey -Path $KeyPath
        } else {
            $plink = Resolve-PuttyTool -Name 'plink'
            # A fingerprint goes to plink as it was given; a key, as its fingerprint.
            if ($HostKey) { $hostKeyArgs = [string[]]@('-hostkey', $(if ($pin -and $pin.Key) { $pin.Fingerprint } else { $HostKey })) }
        }
        # ssh takes an IPv6 address bare in user@host, and would look a bracketed one up as a name.
        $address = if ($chosen -eq 'OpenSSH') { $VpsHost.TrimStart('[').TrimEnd(']') } else { $VpsHost }
        $connection = [pscustomobject]@{
            PSTypeName         = 'SharedDeploy.Connection'
            VpsHost            = $VpsHost
            VpsUser            = $VpsUser
            KeyPath            = $KeyPath
            Target             = "$VpsUser@$address"
            Transport          = $chosen
            HostKey            = $HostKey
            HostKeyPin         = $pin
            HostKeyArgs        = $hostKeyArgs
            Plink              = $plink
            Ssh                = $ssh
            SshVersion         = $(if ($ssh) { Get-OpenSshVersion -Path $ssh } else { $null })
            Client             = $(if ($ssh) { $ssh } else { $plink })
            SshFolder          = ''
            ControlPath        = ''
            Opened             = $false
            Holder             = $null
            HolderLog          = @()
            OpenTimeoutSeconds = 30
        }
        if (-not $NoDefault) { $script:DefaultConnection = $connection }
        $connection
    }
}

function Open-DeployConnection {
    <#
    .SYNOPSIS
    Opens the deploy's one SSH connection and holds it, as WinSCP does, so every remote step rides it.

    .DESCRIPTION
    Every deploy keeps one SSH connection open for the whole run. This resolves the
    connection as Resolve-DeployConnection does, then holds it open:

      - On plink (Windows' default), it starts a hidden background plink -batch -share -N,
        which logs in and holds the connection, and waits until plink -share -shareexists
        reports it is up. Every remote command then runs as plink -share, multiplexed over
        that connection with no new connection of its own, and so does an upload or
        download under 1 MB. One of 1 MB or more runs on a connection of its own (plink
        -noshare), many times faster than a channel of the shared one.
      - On OpenSSH (the default elsewhere), it starts an OpenSSH master (ControlMaster),
        which logs in and holds the connection in the background, and waits until it
        answers on its socket. Every remote command and every transfer, whatever its size,
        then runs as a channel of that master. A command that finds the master gone fails at
        once rather than opening a connection of its own.

    The module opens at most four connections in any 30 seconds, waiting when it must, so
    `ufw limit ssh` never refuses one.

    Before each remote step the holder or master is checked; if it has gone, a new one
    starts (one new connection) and a line says it reconnected. A step that failed because
    the connection dropped is retried once after reconnecting. A reconnect is tried at once;
    only if it is refused (the ufw window) does it wait 35 seconds and try once more.

    Close it with Close-DeployConnection in a finally block or the script's trap.
    Exit-Deploy (Fail) closes it too. A plink holder on Windows also ends with the
    PowerShell process, however it ends. An OpenSSH master that a script left open ends
    when this module next opens a connection, or after 10 minutes with nothing riding it
    (ControlPersist).

    .PARAMETER VpsHost
    The host's address or name, from the project's config: a name, an IPv4 address, or an
    IPv6 address, bare or in brackets (OpenSSH is handed it without them).

    .PARAMETER VpsUser
    The SSH user, from the project's config.

    .PARAMETER KeyPath
    The private key: PuTTY's .ppk for plink, OpenSSH's form for OpenSSH. A key with a
    passphrase must be loaded first, into Pageant or ssh-agent.

    .PARAMETER HostKey
    Optional pin of the host's key, as Resolve-DeployConnection takes it.

    .PARAMETER Transport
    Plink or OpenSSH; by default $env:DEPLOY_TRANSPORT, else plink on Windows and OpenSSH
    elsewhere.

    .PARAMETER TimeoutSeconds
    How long the connection may take to come up.

    .EXAMPLE
    $connection = $settings | Open-DeployConnection
    try { Write-Step "Deploying to $($connection.Target)" } finally { Close-DeployConnection }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$VpsHost,

        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$VpsUser,

        [Parameter(Mandatory, ValueFromPipelineByPropertyName)]
        [string]$KeyPath,

        [Parameter(ValueFromPipelineByPropertyName)]
        [AllowEmptyString()]
        [string]$HostKey,

        [Parameter(ValueFromPipelineByPropertyName)]
        [AllowEmptyString()]
        [string]$Transport,

        [ValidateRange(1, 600)]
        [int]$TimeoutSeconds = 30
    )
    process {
        $connection = Resolve-DeployConnection -VpsHost $VpsHost -VpsUser $VpsUser -KeyPath $KeyPath -HostKey $HostKey -Transport $Transport
        $connection.OpenTimeoutSeconds = $TimeoutSeconds
        Write-Step "Opening the SSH connection to $($connection.Target)..."
        try {
            Connect-SharedUpstream -Connection $connection
        } catch {
            if ($connection.Transport -eq 'OpenSSH') { Remove-SshFolder -Connection $connection -Confirm:$false }
            throw
        }
        Write-Ok "Connected ($($connection.Transport)); every remote step of this deploy shares this connection."
        $connection
    }
}

function Close-DeployConnection {
    <#
    .SYNOPSIS
    Ends the held SSH connection Open-DeployConnection started.

    .DESCRIPTION
    Stops the background plink holding the connection and removes its log files, or ends
    the OpenSSH master and removes its folder (its socket and known_hosts). Safe to call
    twice, or when nothing was opened. Call it in a finally block (or the script's trap);
    Exit-Deploy calls it. Open-DeployConnection says what ends a connection left open.

    .PARAMETER Connection
    The connection to close; by default the one Open-DeployConnection stored.

    .EXAMPLE
    Close-DeployConnection
    #>
    [CmdletBinding()]
    param(
        [object]$Connection
    )
    $target = if ($Connection) { $Connection } else { $script:DefaultConnection }
    if (-not $target) { return }
    if ($target.Transport -eq 'OpenSSH') { Remove-SshFolder -Connection $target -Confirm:$false } else { Disconnect-SharedUpstream -Connection $target }
    $target.Opened = $false
}

#endregion

#region Remote commands

function Invoke-RemoteWithRetry {
    <#
    .SYNOPSIS
    Runs a command on the host through the SSH client, prints its output, and returns whether it succeeded.

    .DESCRIPTION
    Carriage returns are stripped, output lines are printed indented, and when the
    connection dropped it reconnects and runs the command once more, printing that output
    too. It rides the connection Open-DeployConnection holds; a reconnect waits 35 seconds
    only if it is refused. A dropped connection is what plink or ssh itself reports on its
    own error output, or the held connection's holder or master having gone; whatever the
    command prints never counts, so a command that ran and failed is not retried. A command
    that was cut off part way by a drop does run again, so a command given here should be
    safe to run twice. A host key the client refuses fails at once, with a message of its
    own. A command that never started on the host (the client could not deliver it) prints
    a line saying none of it ran.

    The command goes to the host on the client's standard input, so its length is limited only
    by the host (128 KB), and it runs only if it arrived whole. It runs with an empty
    standard input, and its errors are merged into its output.

    .PARAMETER Script
    The shell command or script to run on the host.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    if (-not (Invoke-RemoteWithRetry "systemctl is-active --quiet example")) { Fail 'The service is not running.' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Script,

        [object]$Connection,

        [switch]$NoRetry
    )
    $result = Invoke-RemoteCore -Connection (Get-ActiveConnection -Connection $Connection) -Script $Script -NoRetry:$NoRetry -Echo
    if ($result.ExitCode -ne 0 -and -not $result.Started) {
        Write-Host '    The command never started on the host, so none of it ran.' -ForegroundColor Yellow
    }
    $result.ExitCode -eq 0
}

function Invoke-Remote {
    <#
    .SYNOPSIS
    Runs a command on the host through the SSH client and returns its output lines; throws if it fails.

    .DESCRIPTION
    Carriage returns stripped, stderr merged into the output, and on failure the output
    printed before the throw, so the reason shows. A command that never started on the
    host throws a message saying so, with the client's reason. Like every remote call here it
    rides the held connection and, after a dropped one, reconnects and retries once;
    -NoRetry turns that off. The command travels as Invoke-RemoteWithRetry's does.

    .PARAMETER Script
    The shell command or script to run on the host.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $output = Invoke-Remote "systemctl is-active example"
    #>
    [CmdletBinding()]
    [OutputType([string[]])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Script,

        [object]$Connection,

        [switch]$NoRetry
    )
    $result = Invoke-RemoteCore -Connection (Get-ActiveConnection -Connection $Connection) -Script $Script -NoRetry:$NoRetry
    if ($result.ExitCode -ne 0) {
        if (-not $result.Started) { throw (Get-NotStartedMessage -Result $result) }
        $result.Lines | Write-Host
        throw "Remote command failed ($($result.ExitCode))"
    }
    $result.Lines
}

function Invoke-RemoteStep {
    <#
    .SYNOPSIS
    Runs several self-contained shell blocks (such as the Restore- functions' -AsScript output) in one connection; throws if any fails.

    .DESCRIPTION
    For a rollback that spans targets, such as a backend and its frontend after a failed
    smoke check: one connection, set -e first, the blocks joined by newlines so the first
    failure stops the rest.

    .PARAMETER Script
    The blocks to run, in order.

    .PARAMETER FailureMessage
    What the throw says when a block fails.

    .PARAMETER AsScript
    Return the joined script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Invoke-RemoteStep -Script (Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' -AsScript), (Restore-RemoteDirectory -Live '/var/www/example.com/dist' -AsScript)
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string[]]$Script,

        [string]$FailureMessage = 'A remote step failed on the host',

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    $text = ((@('set -e') + @($Script | Where-Object { $_ })) -join "`n") -replace "`r", ''
    if ($AsScript) { return $text }
    Invoke-RemoteFlow -Connection $Connection -Script $text -NoRetry:$NoRetry -FailureMessage $FailureMessage
}

function Format-RemoteScript {
    <#
    .SYNOPSIS
    Fills a shell template's placeholders literally, so a $ in a value stays a $.

    .DESCRIPTION
    Fills both __NAME__ and {{NAME}} placeholders. Carriage returns are stripped. Values are
    inserted as they are, not quoted.

    .PARAMETER Template
    The shell script, usually a single-quoted here-string.

    .PARAMETER Value
    Each placeholder's name (without the underscores or braces) and its value.

    .EXAMPLE
    Format-RemoteScript -Template 'cd "__WEB__"' -Value @{ WEB = $webRoot }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Template,

        [Parameter(Mandatory, Position = 1)]
        [hashtable]$Value
    )
    $text = $Template -replace "`r", ''
    foreach ($key in $Value.Keys) {
        $replacement = [string]$Value[$key]
        $text = $text.Replace("__${key}__", $replacement).Replace("{{$key}}", $replacement)
    }
    $text
}

function Expand-DeployTemplate {
    <#
    .SYNOPSIS
    Fills a template the deploy ships, such as a cron file, a unit or a vhost, with the deploy's values, and writes the copy Compress-DeployArchive packs; refuses one with a placeholder left unfilled.

    .DESCRIPTION
    A file the deploy installs on the host is a template in the repo, with a placeholder
    wherever a host-specific value goes: the web root, the service user, the port, the
    certificate. This fills them with Format-RemoteScript ({{NAME}} and __NAME__, values
    inserted literally), drops every carriage return, and ends the text with one newline.
    Any {{NAME}}, or __NAME__ in capital letters, digits and _, still in the text then
    fails the deploy before anything is packed, naming each one, so a file never reaches
    the host with a placeholder in it.

    The copy is written to -Destination, by default in a folder of its own, named for the
    filled text, inside this PowerShell process's own folder under the temp folder, so the
    same template filled with other values is a copy of its own; and its path is returned,
    so it goes into Compress-DeployArchive's -Content under the name the step reads
    (Install-HostConfig's -CronFile and -Unit, or a -Vhost). The process's folder has a name
    no one can guess and, off Windows, is open to this user alone, so another user of the
    machine can neither read the copies nor plant a folder in their place. It is removed when
    the module is removed or PowerShell exits, and any a PowerShell process that has ended
    left are removed the next time one is made.

    .PARAMETER Path
    The template, such as deploy\example.cron in the release's checkout.

    .PARAMETER Value
    Each placeholder's name and its value, usually from Resolve-DeploySetting.

    .PARAMETER Destination
    Where the filled copy goes; by default a file of the template's name in a folder of its
    own inside this PowerShell process's own folder under the temp folder.

    .EXAMPLE
    $values = @{ WEB_ROOT = $settings.WebRoot; SERVICE_USER = $settings.ServiceUser }
    $archive = Compress-DeployArchive -Content ([ordered]@{
            'public'                       = Join-Path $tree 'public'
            'deploy/example.cron'          = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\example.cron') -Value $values
            'deploy/example-queue.service' = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\example-queue.service') -Value $values
        })
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Path,

        [Parameter(Mandatory, Position = 1)]
        [hashtable]$Value,

        [string]$Destination
    )
    $source = (Resolve-Path -LiteralPath $Path).ProviderPath
    $text = (Format-RemoteScript -Template (Get-Content -Raw -LiteralPath $source) -Value $Value).TrimEnd("`n") + "`n"
    $left = @([regex]::Matches($text, '\{\{[A-Za-z0-9_]+\}\}|__[A-Z][A-Z0-9_]*__') | ForEach-Object { $_.Value } | Select-Object -Unique)
    if ($left) {
        throw "$Path still has placeholders after filling: $($left -join ', '). Give each one a value, so the file never reaches the host with one in it."
    }
    if (-not $Destination) {
        $folder = Join-Path -Path (Get-DeployTempFolder) -ChildPath (Get-PathKey -Value "$source`n$text")
        $Destination = Join-Path -Path $folder -ChildPath (Split-Path -Path $source -Leaf)
    }
    $parent = Split-Path -Path $Destination -Parent
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
    [System.IO.File]::WriteAllText($Destination, $text, [System.Text.UTF8Encoding]::new($false))
    $Destination
}

#endregion

#region Transfers

function Compress-DeployArchive {
    <#
    .SYNOPSIS
    Packs everything a deploy needs into ONE .tar.gz, and returns its path, file count and SHA-256.

    .DESCRIPTION
    Every deploy ships one archive: the binary, systemd units, env templates, .htaccess,
    plugin files and static dist all go in it, and the host unpacks it once and checks it
    before anything changes (Invoke-DeployBundle). SCP negotiates each file separately, so
    loose files spend most of an upload on round trips, and a truncated archive refuses to
    unpack where a half-copied folder can look whole.

    -Content maps each path inside the archive to a local file or folder, so pieces from
    different places (server/, web/dist, deploy/) can be laid out as the steps want them;
    they are copied to a temporary folder, packed, and the folder removed. -Root and -Item
    pack a folder that is already laid out.

    It uses the local tar (Resolve-TarTool) in ustar format, since bsdtar's default pax
    format carries Windows file flags that GNU tar on the host warns about for every entry.
    bsdtar (Windows' own, and macOS's) writes the names in UTF-8 (hdrcharset), so a name
    with a letter outside ASCII arrives as it is rather than in the console's code page;
    GNU tar (Linux's) writes a name's bytes as they are, which there are UTF-8 already. The
    file count is that of the files packed, counted where they are rather than read back
    from the archive; with -Exclude, whose patterns only tar reads, the archive is listed
    instead.

    .PARAMETER Content
    An ordered dictionary: each key a path inside the archive ('dist', '.htaccess',
    'plugin/repo.json'), each value the local file or folder that goes there.

    .PARAMETER Root
    A local folder already laid out as the archive should be (tar -C).

    .PARAMETER Item
    The files and folders inside Root to pack: plain relative names, as -Content's keys are,
    none of whose parts starts with -.

    .PARAMETER Destination
    The local .tar.gz to write; by default a new file in this PowerShell process's own folder
    under the temp folder, which off Windows only this user can open (Expand-DeployTemplate
    writes there too).

    .PARAMETER Exclude
    tar --exclude patterns, such as '__pycache__'.

    .EXAMPLE
    $archive = Compress-DeployArchive -Content ([ordered]@{ 'example' = $binary; 'example.service' = $unit; 'dist' = $dist })
    #>
    [CmdletBinding(DefaultParameterSetName = 'Content')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Content')]
        [System.Collections.IDictionary]$Content,

        [Parameter(Mandatory, ParameterSetName = 'Root')]
        [string]$Root,

        [Parameter(Mandatory, ParameterSetName = 'Root')]
        [string[]]$Item,

        [string]$Destination,

        [string[]]$Exclude = @()
    )
    if ($PSCmdlet.ParameterSetName -eq 'Root') {
        # tar reads each as it is: a name starting with - would be an option.
        foreach ($name in $Item) { Assert-SafeRemoteName -Value $name -What 'Item' -AllowSlash }
    }
    if (-not $Destination) {
        $Destination = Join-Path -Path (Get-DeployTempFolder) -ChildPath ('deploy-{0}.tgz' -f [guid]::NewGuid())
    }
    $tar = Resolve-TarTool
    $stage = $null
    $count = 0
    try {
        if ($PSCmdlet.ParameterSetName -eq 'Content') {
            if ($Content.Count -eq 0) { throw 'Nothing to pack: -Content is empty.' }
            $stage = Join-Path -Path (Get-DeployTempFolder) -ChildPath ('deploy-stage-{0}' -f [guid]::NewGuid())
            $null = New-Item -ItemType Directory -Path $stage
            foreach ($name in $Content.Keys) {
                Assert-SafeRemoteName -Value $name -What 'Archive path' -AllowSlash
                $from = [string]$Content[$name]
                if (-not (Test-Path -LiteralPath $from)) { throw "Not found: $from (for $name in the archive)." }
                $to = Join-Path -Path $stage -ChildPath $name
                if (Test-Path -LiteralPath $to) { throw "$name is in the archive twice." }
                $parent = Split-Path -Path $to -Parent
                if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
                Copy-Item -LiteralPath $from -Destination $to -Recurse -Force
            }
            $Root = $stage
            $Item = @($Content.Keys | ForEach-Object { ($_ -split '/')[0] } | Select-Object -Unique)
        }
        # GNU tar has no --options; its --exclude goes before the files it applies to.
        $format = if (Test-GnuTar -Path $tar) { @('--format=ustar') } else { @('--format', 'ustar', '--options', 'hdrcharset=UTF-8') }
        $tarArgs = @($format) + @($Exclude | ForEach-Object { "--exclude=$_" }) + @('-czf', $Destination, '-C', $Root) + $Item
        & $tar @tarArgs
        if ($LASTEXITCODE -ne 0) { throw "Could not pack $Root into $Destination (tar exit $LASTEXITCODE)." }
        if (-not $Exclude) {
            # The regular files packed, as the host counts them (find -type f): links are not.
            foreach ($name in $Item) {
                $path = Join-Path -Path $Root -ChildPath $name
                $entries = if (Test-Path -LiteralPath $path -PathType Container) {
                    Get-ChildItem -LiteralPath $path -Recurse -File -Force
                } else {
                    Get-Item -LiteralPath $path -Force
                }
                $count += @($entries | Where-Object { -not ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint) }).Count
            }
        }
    } finally {
        if ($stage) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
    }
    if ($Exclude) {
        $count = @(& $tar -tzf $Destination | Where-Object { $_ -notmatch '/$' }).Count
        if ($LASTEXITCODE -ne 0) { throw "Could not read back $Destination (tar exit $LASTEXITCODE)." }
    }
    $file = Get-Item -LiteralPath $Destination
    [pscustomobject]@{
        Path      = $file.FullName
        FileCount = $count
        Size      = $file.Length
        Sha256    = (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash.ToLowerInvariant()
    }
}

function Invoke-Upload {
    <#
    .SYNOPSIS
    Uploads the deploy archive, byte for byte, with an elapsed-time indicator and a time limit: on the held connection, or on plink on one of its own from 1 MB.

    .DESCRIPTION
    The one upload of every deploy. The archive streams through the SSH client, which runs
    `cat > <Destination>` on the host with the archive copied byte for byte into its
    standard input. On OpenSSH it rides the held connection whatever its size. On plink an
    archive under 1 MB rides the held connection, and one of 1 MB or more goes on an SSH
    connection of its own (plink -noshare), many times faster than a channel of PuTTY's
    shared one. The SHA-256 check in
    Invoke-DeployBundle then confirms what arrived. The console shows an elapsed-time bar,
    and the upload is stopped after 15 minutes. If its connection fails, it uploads once
    more: at once after reconnecting the held connection, or after 35 seconds on a
    connection of its own. Returns Ok, Err and Elapsed.

    Upload into the SSH user's home (a relative -Destination), which always exists.

    .PARAMETER Path
    The local archive.

    .PARAMETER Destination
    The remote file; relative paths are relative to the SSH user's home.

    .PARAMETER Activity
    The progress bar's title.

    .PARAMETER Status
    What the progress bar says before the elapsed time; by default the file names, or the
    file count when -FileCount is given.

    .PARAMETER FileCount
    The number of files in the archive, for the progress bar.

    .PARAMETER TimeoutSeconds
    How long the upload may take before it is stopped; 900 by default.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $upload = Invoke-Upload -Path $archive.Path -Destination 'example-deploy.tgz' -Activity 'Uploading example' -FileCount $archive.FileCount
    if (-not $upload.Ok) { Fail "Upload failed. Nothing on the host changed.`n$($upload.Err)" }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [Alias('ArchivePath')]
        [string]$Path,

        [Parameter(Mandatory, Position = 1)]
        [Alias('RemotePath')]
        [string]$Destination,

        [Alias('Label')]
        [string]$Activity = 'Uploading',

        [string]$Status,

        [int]$FileCount = 0,

        [ValidateRange(1, 86400)]
        [int]$TimeoutSeconds = 900,

        [object]$Connection,

        [switch]$NoRetry
    )
    $active = Get-ActiveConnection -Connection $Connection
    Assert-RemotePath -Value $Destination -What 'Destination'
    $local = (Resolve-Path -LiteralPath $Path).ProviderPath
    $bytes = (Get-Item -LiteralPath $local).Length
    if (-not $Status) {
        $size = $bytes / 1KB
        $Status = if ($FileCount -gt 0) { '{0} files, {1:N0} KB' -f $FileCount, $size } else { '{0}, {1:N0} KB' -f (Split-Path -Path $local -Leaf), $size }
    }
    $stream = Get-UploadStream -Connection $active -Path $local -Destination $Destination -Activity $Activity -Status $Status -TimeoutSeconds $TimeoutSeconds
    Invoke-StreamWithRetry -Stream $stream -NoRetry:$NoRetry
}

function Send-File {
    <#
    .SYNOPSIS
    Uploads single files, each on the held connection or, on plink from 1 MB, on one of its own; returns whether it worked. For the rare case outside a deploy's one archive.

    .DESCRIPTION
    Streamed through the SSH client (`cat > <path>` with the file as standard input, under
    umask 077), on the held connection, or on plink on a connection of its own from 1 MB,
    as Invoke-Upload does. A new file is the SSH user's, mode 0600; one that was
    there keeps its owner and mode. Deploys ship one archive through Invoke-Upload and
    Invoke-DeployBundle instead; this is for the rare case that truly cannot. Folders are
    not sent: put them in an archive. If a file's connection fails, it sends that file once
    more.

    .PARAMETER Path
    The local file or files.

    .PARAMETER Destination
    The remote file, or with several files (or a path ending in /) the remote folder they
    go into. Relative paths are relative to the SSH user's home.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    if (-not (Send-File $notes 'notes.txt')) { Write-Warning 'The notes were not uploaded.' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string[]]$Path,

        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,

        [object]$Connection,

        [switch]$NoRetry
    )
    $active = Get-ActiveConnection -Connection $Connection
    Assert-RemotePath -Value $Destination -What 'Destination'
    $intoFolder = $Path.Count -gt 1 -or $Destination.EndsWith('/')
    foreach ($item in $Path) {
        if (-not (Test-Path -LiteralPath $item -PathType Leaf)) { throw "Not a file: $item (folders go in a deploy archive)." }
        $local = (Resolve-Path -LiteralPath $item).ProviderPath
        $remote = if ($intoFolder) { $Destination.TrimEnd('/') + '/' + (Split-Path -Path $local -Leaf) } else { $Destination }
        $stream = Get-UploadStream -Connection $active -Path $local -Destination $remote -Activity 'Uploading' -Status (Split-Path -Path $local -Leaf) -TimeoutSeconds 900
        $result = Invoke-StreamWithRetry -Stream $stream -NoRetry:$NoRetry
        if (-not $result.Ok) {
            Write-Host "    Upload of $local failed: $($result.Err)" -ForegroundColor Yellow
            return $false
        }
    }
    $true
}

function Get-File {
    <#
    .SYNOPSIS
    Downloads a file, on the held connection or, on plink from 1 MB, on one of its own, and checks it against the host's SHA-256; returns whether it worked.

    .DESCRIPTION
    The mirror of Send-File, streamed through the SSH client: `cat` on the host with its
    standard output copied byte for byte into a local file. The host first gives the file's
    size and SHA-256 on the held connection; the file then downloads on that connection,
    or on plink, from 1 MB, on an SSH connection of its own, many times faster than a
    channel of PuTTY's shared one. The download
    goes to <Destination>.part, is compared with the host's SHA-256, and only a match is
    moved into place; otherwise the partial file is removed. If its connection fails, it
    downloads once more. Copy-LiveDatabase and Copy-LiveFolder use it.

    .PARAMETER Source
    The remote file. Relative paths are relative to the SSH user's home.

    .PARAMETER Destination
    The local file.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    if (-not (Get-File 'pull/files.tgz' (Join-Path $devData 'files.tgz'))) { Fail 'Download failed.' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Source,

        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,

        [object]$Connection,

        [switch]$NoRetry
    )
    $active = Get-ActiveConnection -Connection $Connection
    Assert-RemotePath -Value $Source -What 'Source'
    $quoted = ConvertTo-ShellLiteral -Value $Source
    $probe = Invoke-RemoteCore -Connection $active -Script "wc -c < $quoted && sha256sum < $quoted" -NoRetry:$NoRetry
    $size = $null
    $remoteHash = ''
    foreach ($line in $probe.Lines) {
        if ($line -match '^\s*(\d+)\s*$') { $size = [long]$Matches[1] }
        elseif ($line -match '^([0-9a-f]{64})  -$') { $remoteHash = $Matches[1] }
    }
    if ($probe.ExitCode -ne 0 -or $null -eq $size -or -not $remoteHash) {
        $why = if (-not $probe.Started) { Get-NotStartedMessage -Result $probe } else { "$Source could not be read on the host: $(@($probe.Lines | Where-Object { "$_".Trim() }) -join ' ')" }
        Write-Host "    $why" -ForegroundColor Yellow
        return $false
    }
    $folder = Split-Path -Path $Destination -Parent
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { $null = New-Item -ItemType Directory -Path $folder -Force }
    $part = "$Destination.part"
    Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
    $stream = @{
        Connection     = $active
        Command        = "cat $quoted"
        OutputFile     = $part
        Activity       = 'Downloading'
        Status         = '{0}, {1}' -f (Split-Path -Path $Source -Leaf), (Format-ByteSize -Bytes $size)
        TimeoutSeconds = 900
        Own            = Test-OwnConnection -Connection $active -Bytes $size
    }
    $result = Invoke-StreamWithRetry -Stream $stream -NoRetry:$NoRetry
    if (-not $result.Ok) {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        Write-Host "    Download of $Source failed: $($result.Err)" -ForegroundColor Yellow
        return $false
    }
    $localHash = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($remoteHash -ne $localHash) {
        Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        Write-Host "    The download of $Source does not match the host's SHA-256; it was discarded." -ForegroundColor Yellow
        return $false
    }
    Move-Item -LiteralPath $part -Destination $Destination -Force
    $true
}

function Send-FileVerified {
    <#
    .SYNOPSIS
    Uploads one file beside its place, checks its SHA-256 on the host, and only then renames it in. For the rare case outside a deploy archive.

    .DESCRIPTION
    The file goes to <Destination>.new under umask 077 (Send-File), the host checks the hash
    computed here, the staged copy takes the live file's mode and owner (chmod and chown
    --reference), and a rename puts it in place, so a reader sees the old file or the new
    one, and a 0600 env file stays 0600 and its owner's. A file that was not there before
    stays the SSH user's, mode 0600. The remote step is safe to retry: if the staged file is
    gone, the rename already ran, and the final check confirms what is in place. On failure
    the live file is untouched, and the staged copy is removed when the host can still be
    reached; otherwise <Destination>.new stays until the next upload replaces it. The upload
    rides the held connection under 1 MB and a connection of its own from 1 MB, as
    Send-File's does; the check is one more call on the held connection. Files that ship
    with a deploy, .htaccess and plugin files included, go in its one archive instead.

    .PARAMETER Path
    The local file.

    .PARAMETER Destination
    The live remote path.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .EXAMPLE
    if (-not (Send-FileVerified $file "$webRoot/robots.txt")) { Write-Warning 'robots.txt was not updated.' }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Path,

        [Parameter(Mandatory, Position = 1)]
        [string]$Destination,

        [object]$Connection
    )
    $active = Get-ActiveConnection -Connection $Connection
    Assert-RemotePath -Value $Destination -What 'Destination'
    $staged = "$Destination.new"
    $clear = Join-ShellScript -Variable ([ordered]@{ staged = $staged }) -Body 'rm -f "$staged"'
    if (-not (Send-File -Path $Path -Destination $staged -Connection $active)) {
        $null = Invoke-SshOnce -Connection $active -Script $clear
        return $false
    }
    $hash = (Get-FileHash -Algorithm SHA256 -LiteralPath $Path).Hash.ToLowerInvariant()
    $check = Join-ShellScript -Variable ([ordered]@{ hash = $hash; staged = $staged; live = $Destination }) -Body @'
if [ -f "$staged" ]; then
  printf '%s  %s\n' "$hash" "$staged" | sha256sum -c - >/dev/null
  # The live file's mode and owner carry over, so a file for its owner alone stays so.
  if [ -e "$live" ]; then
    chmod --reference="$live" "$staged"
    chown --reference="$live" "$staged"
  fi
  mv -f "$staged" "$live"
fi
printf '%s  %s\n' "$hash" "$live" | sha256sum -c - >/dev/null
'@
    if (Invoke-RemoteWithRetry -Script $check -Connection $active) { return $true }
    # Leave the live file untouched and clear the staged copy.
    $null = Invoke-SshOnce -Connection $active -Script $clear
    $false
}

#endregion

#region Builds and checks before a deploy

function Restore-Env {
    <#
    .SYNOPSIS
    Puts an environment variable back to a value saved earlier; $null removes it.

    .DESCRIPTION
    Invoke-GoBuild uses it to put GOOS, GOARCH and CGO_ENABLED back after its build.

    .PARAMETER Name
    The variable's name, without Env:.

    .PARAMETER Value
    The saved value, or $null if it was not set.

    .EXAMPLE
    Restore-Env 'GOOS' $savedGoos
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory, Position = 0)]
        [string]$Name,

        [Parameter(Position = 1)]
        [AllowNull()]
        [AllowEmptyString()]
        [object]$Value
    )
    if ($null -eq $Value) {
        Remove-Item -Path "Env:$Name" -ErrorAction SilentlyContinue
    } else {
        Set-Item -Path "Env:$Name" -Value $Value
    }
}

function Invoke-GoBuild {
    <#
    .SYNOPSIS
    Cross-compiles a static, stripped linux/amd64 binary and returns its path.

    .DESCRIPTION
    Checks that go is on PATH, sets GOOS=linux GOARCH=amd64 CGO_ENABLED=0 for the build only
    (the previous values come back afterwards, even on failure), and runs go build
    "-ldflags=-s -w" in the module's folder. -ForceRebuild adds -a, for a binary whose
    embedded front end must never be stale. Throws if the build fails or leaves no binary.

    .PARAMETER Path
    The folder holding the Go main package.

    .PARAMETER Output
    The binary's file name (go build -o), written into Path.

    .PARAMETER ForceRebuild
    Rebuild every package (go build -a).

    .EXAMPLE
    $binary = Invoke-GoBuild -Path $repoRoot -Output 'example'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Output,

        [switch]$ForceRebuild
    )
    if (-not (Get-Command -Name 'go' -ErrorAction SilentlyContinue)) {
        throw 'Go toolchain not found (go). Install Go or add it to PATH.'
    }
    Write-Step "Building $Output (GOOS=linux GOARCH=amd64 CGO_ENABLED=0, stripped$(if ($ForceRebuild) { ', every package' }))..."
    $saved = @{ GOOS = $env:GOOS; GOARCH = $env:GOARCH; CGO_ENABLED = $env:CGO_ENABLED }
    Push-Location -LiteralPath $Path
    try {
        $env:GOOS = 'linux'
        $env:GOARCH = 'amd64'
        $env:CGO_ENABLED = '0'
        $goArgs = @('build')
        if ($ForceRebuild) { $goArgs += '-a' }
        $goArgs += @('-ldflags=-s -w', '-o', $Output, '.')
        & go @goArgs
        if ($LASTEXITCODE -ne 0) { throw "go build failed (exit $LASTEXITCODE). Nothing was deployed." }
    } finally {
        Pop-Location
        foreach ($name in $saved.Keys) { Restore-Env -Name $name -Value $saved[$name] }
    }
    $binary = Join-Path -Path $Path -ChildPath $Output
    if (-not (Test-Path -LiteralPath $binary)) { throw "Binary not found at $binary after the build." }
    Write-Ok ("Binary built: $binary ({0:N1} MB)" -f ((Get-Item -LiteralPath $binary).Length / 1MB))
    $binary
}

function Invoke-NpmBuild {
    <#
    .SYNOPSIS
    Runs npm run build in a folder and checks the build left its index.html.

    .DESCRIPTION
    Throws if npm fails or the expected output is missing, so nothing is deployed.

    .PARAMETER Path
    The folder with package.json.

    .PARAMETER Output
    A file the build must leave, usually dist/index.html.

    .EXAMPLE
    Invoke-NpmBuild -Path $frontend -Output (Join-Path $frontend 'dist/index.html')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$Output
    )
    Write-Step "Building $(Split-Path -Path $Path -Leaf) (npm run build)..."
    Push-Location -LiteralPath $Path
    try {
        npm run build
        if ($LASTEXITCODE -ne 0) { throw "npm run build failed (exit $LASTEXITCODE). Nothing was deployed." }
    } finally {
        Pop-Location
    }
    if ($Output) {
        if (-not (Test-Path -LiteralPath $Output)) { throw "$Output is missing after the build - nothing to deploy." }
        Write-Ok "Build present: $(Split-Path -Path $Output -Parent)"
    }
}

function Invoke-PluginBuild {
    <#
    .SYNOPSIS
    Builds a Dalamud plugin in Release after deleting its bin/ and obj/ folders.

    .DESCRIPTION
    It always starts clean: DalamudPackager's incremental packaging can leave a stale
    latest.zip whose embedded version lags the freshly built manifest, and Dalamud then
    offers an update it can never reconcile. Throws if dotnet is missing or the build fails.

    .PARAMETER Project
    The plugin's .csproj, or the folder holding it.

    .EXAMPLE
    Invoke-PluginBuild -Project (Join-Path $repoRoot 'plugins\Example\Example.csproj')
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Project
    )
    if (-not (Get-Command -Name 'dotnet' -ErrorAction SilentlyContinue)) {
        throw '.NET SDK not found (dotnet). Install it or add it to PATH.'
    }
    if (-not (Test-Path -LiteralPath $Project)) { throw "Plugin project not found: $Project" }
    $folder = if (Test-Path -LiteralPath $Project -PathType Container) { $Project } else { Split-Path -Path $Project -Parent }
    Write-Step 'Building the plugin (dotnet build -c Release, from clean bin/ and obj/)...'
    foreach ($leaf in 'bin', 'obj') {
        Remove-Item -LiteralPath (Join-Path -Path $folder -ChildPath $leaf) -Recurse -Force -ErrorAction SilentlyContinue
    }
    & dotnet build $Project -c Release --nologo -v minimal
    if ($LASTEXITCODE -ne 0) { throw "Plugin build failed (exit $LASTEXITCODE). Nothing was published." }
}

function Assert-CleanWorkingTree {
    <#
    .SYNOPSIS
    Throws unless the git working tree has no uncommitted changes, listing them if it does.

    .DESCRIPTION
    For deploys that ship a commit. It also catches git itself failing, and lists the
    changed files.

    .PARAMETER Path
    The repository; by default the current location.

    .EXAMPLE
    Assert-CleanWorkingTree -Path $repoRoot
    #>
    [CmdletBinding()]
    param(
        [string]$Path = (Get-Location).Path
    )
    $dirty = Invoke-Utf8Output { git -C $Path -c core.quotePath=false status --porcelain }
    if ($LASTEXITCODE -ne 0) { throw "git status failed in $Path; is this the repository?" }
    if ($dirty) { throw "Working tree is not clean. Commit or stash first:`n$($dirty -join "`n")" }
}

function Get-ReleaseTag {
    <#
    .SYNOPSIS
    Returns the tag on HEAD, or throws if HEAD is not tagged.

    .DESCRIPTION
    For a deploy that ships only a tagged HEAD. A release deploy uses Get-DeployRelease
    instead, which needs no tag on HEAD.

    .PARAMETER Path
    The repository; by default the current location.

    .EXAMPLE
    $version = Get-ReleaseTag -Path $repoRoot
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [string]$Path = (Get-Location).Path
    )
    $tag = git -C $Path describe --tags --exact-match 2>$null
    if ($LASTEXITCODE -ne 0 -or -not $tag) { throw 'HEAD is not tagged. Deploys ship tagged commits only.' }
    "$tag".Trim()
}

function Get-DeployRelease {
    <#
    .SYNOPSIS
    The newest release CI tagged on the branch this checkout tracks: what a deploy ships.

    .DESCRIPTION
    Fetches the tags first, since CI tags a release once main is green. Then it takes the
    newest tag matching -Match (by version) among those on the branch HEAD tracks
    (origin/main), or on HEAD when it tracks none. Commits after that release, such as a
    shared-tooling update or work not yet released, are not part of it: the deploy builds the
    release as CI tested and tagged it (New-ReleaseTree), so HEAD need not be tagged and the
    working tree need not be clean. Throws if no release is tagged yet.

    Returns the tag, its commit, the branch it was found on, and how many commits on that
    branch follow it.

    .PARAMETER Path
    The repository; by default the current location.

    .PARAMETER Match
    The tags that are releases, as a git tag pattern.

    .EXAMPLE
    $release = Get-DeployRelease -Path $repoRoot
    Write-Step "Deploying $($release.Tag)"
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [string]$Path = (Get-Location).Path,
        [string]$Match = 'v[0-9]*'
    )
    git -C $Path fetch --tags --quiet | Out-Host
    if ($LASTEXITCODE -ne 0) { Write-Warning 'Could not fetch the tags; looking among the local ones.' }
    $branch = "$(git -C $Path rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>$null)".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $branch) { $branch = 'HEAD' }
    $tags = @(git -C $Path tag --merged $branch --list $Match --sort=-v:refname)
    if ($LASTEXITCODE -ne 0) { throw "git could not list the tags merged into $branch in $Path (exit $LASTEXITCODE)." }
    $tag = "$($tags | Select-Object -First 1)".Trim()
    if (-not $tag) { throw "No release ($Match) is tagged on $branch yet. CI tags one when a push raises the version." }
    $commit = "$(git -C $Path rev-parse "$tag^{commit}")".Trim()
    if ($LASTEXITCODE -ne 0 -or -not $commit) { throw "git could not find the commit $tag names (exit $LASTEXITCODE)." }
    $since = "$(git -C $Path rev-list --count "$tag..$branch")".Trim()
    if ($LASTEXITCODE -ne 0 -or $since -notmatch '^\d+\z') { throw "git could not count the commits on $branch after $tag (exit $LASTEXITCODE)." }
    [pscustomobject]@{
        Tag    = $tag
        Commit = $commit
        Branch = $branch
        Since  = [int]$since
    }
}

function Get-DeployedRelease {
    <#
    .SYNOPSIS
    The release the host last took for a name, as Set-DeployedRelease recorded it; empty if none.

    .DESCRIPTION
    A deploy records its release on the host once the site has passed its checks, in
    ~/.shared-deploy/<name> of the SSH user: outside every web root, and written only by a
    deploy that stayed, never by one that rolled back. A release deploy reads it first and
    stops when the host already runs that release, unless told to deploy it again. An empty
    answer (nothing recorded yet, as before the first deploy that records) means the release
    goes out. Rides the held connection.

    .PARAMETER Name
    What was deployed, one name a project (or one of its parts) keeps: myapp,
    myapp-backend.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .EXAMPLE
    if ((Get-DeployedRelease -Name 'example') -eq $release.Tag) { Write-Ok "$($release.Tag) is live already." }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [object]$Connection
    )
    Assert-SafeRemoteName -Value $Name -What 'The release record'
    $script = Join-ShellScript -Variable ([ordered]@{ name = $Name }) -Body 'cat "$HOME/.shared-deploy/$name" 2>/dev/null || true'
    $lines = Invoke-Remote -Connection $Connection -Script $script
    "$(@($lines) | Select-Object -First 1)".Trim()
}

function Set-DeployedRelease {
    <#
    .SYNOPSIS
    Records on the host the release a deploy put there, for Get-DeployedRelease.

    .DESCRIPTION
    Call it once the deployed site has passed its checks, so a deploy that rolled back
    leaves the record of the release still running. A -Preview deploy records its preview
    stamp, so the next release deploy goes out whatever release the record named before.
    Written whole (to a partial file, then renamed) and readable by the SSH user alone.

    .PARAMETER Name
    The name Get-DeployedRelease reads it by.

    .PARAMETER Release
    The release now running: its tag, or a preview stamp.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .EXAMPLE
    Set-DeployedRelease -Name 'example' -Release $release.Tag
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$Release,

        [object]$Connection
    )
    Assert-SafeRemoteName -Value $Name -What 'The release record'
    Assert-SafeRemoteName -Value $Release -What 'The release'
    if (-not $PSCmdlet.ShouldProcess("~/.shared-deploy/$Name on the host", "Record $Release")) { return }
    $script = Join-ShellScript -Variable ([ordered]@{ name = $Name; release = $Release }) -Body @'
umask 077
mkdir -p "$HOME/.shared-deploy"
printf '%s\n' "$release" > "$HOME/.shared-deploy/$name.partial"
mv -f "$HOME/.shared-deploy/$name.partial" "$HOME/.shared-deploy/$name"
'@
    $null = Invoke-Remote -Connection $Connection -Script $script
}

function New-ReleaseTree {
    <#
    .SYNOPSIS
    Checks a release out into a folder of its own, with its submodules and clean npm installs, to build from.

    .DESCRIPTION
    A release deploy builds the tagged commit, not the working tree. The commits after the release and any change not committed stay out of it, and so do
    the packages installed for HEAD, which can differ from the release's lockfiles. git
    worktree adds the tag, detached, in a new folder under the temp folder; its submodules
    (shared/) follow at the commits the release names; and npm ci installs each -Npm folder
    from the release's lockfile. npm takes a package it has in its cache from there, by the
    integrity the lockfile records, so a Font Awesome kit is not downloaded again. Untracked
    files of the checkout (a .env, the deploy config) are not in it; a build that needs one
    reads it from the checkout.

    Remove it with Remove-ReleaseTree in a finally block. A failure part-way removes what
    was made and throws.

    .PARAMETER Path
    The repository's checkout.

    .PARAMETER Tag
    The release to check out, from Get-DeployRelease.

    .PARAMETER Npm
    The folders, relative to the repository, to run npm ci in: web, frontend.

    .EXAMPLE
    $tree = New-ReleaseTree -Path $repoRoot -Tag $release.Tag -Npm 'web'
    try { task -d $tree build:linux } finally { Remove-ReleaseTree -Path $tree -Repository $repoRoot }
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Tag,

        [string[]]$Npm = @()
    )
    $name = ((Split-Path -Path $Path -Leaf) -replace '[^A-Za-z0-9]', '').ToLowerInvariant()
    if ($name.Length -gt 12) { $name = $name.Substring(0, 12) }
    # Short, so a package deep in node_modules stays inside Windows' path limit.
    $tree = Join-Path ([IO.Path]::GetTempPath()) "rel-$name-$([guid]::NewGuid().ToString('N').Substring(0, 6))"
    if (-not $PSCmdlet.ShouldProcess($tree, "Check out $Tag and install its packages")) { return }
    Write-Step "Checking out $Tag to build it, in $tree..."
    # Every command's output goes to the screen, so the folder is all this returns.
    git -C $Path worktree add --detach --quiet $tree "$Tag^{commit}" | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "git worktree add could not check out $Tag." }
    try {
        git -C $tree submodule update --init --recursive --quiet | Out-Host
        if ($LASTEXITCODE -ne 0) { throw "The submodules $Tag names could not be checked out." }
        foreach ($folder in $Npm) {
            $dir = Join-Path -Path $tree -ChildPath $folder
            if (-not (Test-Path -LiteralPath (Join-Path -Path $dir -ChildPath 'package-lock.json'))) { throw "$folder has no package-lock.json in $Tag." }
            Write-Step "Installing $folder's packages from $Tag's lockfile (npm ci)..."
            Push-Location -LiteralPath $dir
            try {
                npm ci --prefer-offline --no-audit --no-fund | Out-Host
                if ($LASTEXITCODE -ne 0) { throw "npm ci failed in $folder (exit $LASTEXITCODE). Nothing was deployed." }
            } finally {
                Pop-Location
            }
        }
    } catch {
        Remove-ReleaseTree -Path $tree -Repository $Path
        throw
    }
    Write-Ok "$Tag checked out, with its submodules and packages"
    $tree
}

function Remove-ReleaseTree {
    <#
    .SYNOPSIS
    Removes a folder New-ReleaseTree made, and git's record of it.

    .DESCRIPTION
    git worktree remove --force, which also takes the worktree's submodules; where Windows
    still holds a file (a build tool's binary), the folder is deleted and git's record
    pruned instead. Never throws: a folder it could not remove is named in a warning.

    .PARAMETER Path
    The folder New-ReleaseTree returned.

    .PARAMETER Repository
    The checkout it was made from.

    .EXAMPLE
    Remove-ReleaseTree -Path $tree -Repository $repoRoot
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Repository
    )
    if (-not $PSCmdlet.ShouldProcess($Path, 'Remove the release checkout')) { return }
    if (Test-Path -LiteralPath $Path) {
        git -C $Repository worktree remove --force $Path 2>$null | Out-Host
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
    git -C $Repository worktree prune 2>$null | Out-Host
    if (Test-Path -LiteralPath $Path) { Write-Warning "The release's build folder could not be removed; delete $Path by hand." }
}

#endregion

#region The deploy bundle

function Invoke-DeployBundle {
    <#
    .SYNOPSIS
    The one remote run of a deploy: unpack the uploaded archive to a staging folder, check its SHA-256 and file count, then run each step in order.

    .DESCRIPTION
    Every deploy's shape: one archive, one upload, one remote run. This is the run. Nothing
    on the host changes until the archive's SHA-256 and file count both match; then the
    steps run under set -e, each a block from a flow function's -AsStep
    (Install-ServiceBinary, Switch-RemoteDirectory, Switch-RemoteItemSet,
    Publish-PluginRepository) or the project's own shell. A deploy with several targets
    (a backend, its front end and a plugin) passes one step for each, so it still rides the
    deploy's one connection, with no pause between targets.

    Steps find the unpacked upload in the shell variable $bundle. Files are unpacked with
    the server's usual owner, modes (644 files, 755 folders) and times rather than the
    archive's, since Windows' tar records 0666 files.

    The whole run goes to the host as one script on the SSH client's standard input, which
    the host runs only once it has all of it (Invoke-RemoteWithRetry), so a long list of
    steps is not cut short by the shared connection. A run the host never started fails saying so,
    rather than as a failed deploy.

    The run rides the connection Open-DeployConnection holds. If that connection drops,
    it reconnects and runs once more, and the retry resumes rather
    than starting again: marker files in the SSH user's
    ~/.shared-deploy record that this run's upload was checked and which steps finished,
    so finished steps are skipped, and a run that already completed says so and succeeds.
    A step the drop cut off part way runs again from its start, and each flow function's
    step is written to carry on from there: it puts back what the cut-off attempt changed,
    or keeps what it finished. The staging folder is removed when every step has
    succeeded; after a failure it stays until the next deploy of the same archive path,
    which replaces it.

    Each run holds a lock (flock on ~/.shared-deploy/<key>.lock, named for the archive's
    path) from its start to its end, so a retry, or a second deploy of the same archive,
    waits for the earlier run to end before it reads the markers, up to 30 minutes. The
    host keeps running a cut-off script until it next writes to the closed connection.
    Each step runs in a subshell of its own, without the lock's file, so a variable, a
    trap or an exit in one step stays in it, and nothing a step starts holds the lock.

    .PARAMETER Archive
    The uploaded archive on the host. Relative paths are relative to the SSH user's home.

    .PARAMETER Sha256
    The archive's SHA-256 (Compress-DeployArchive returns it).

    .PARAMETER ExpectedFileCount
    How many files the archive holds (Compress-DeployArchive returns it).

    .PARAMETER Step
    The steps to run, in order: blocks from the flow functions' -AsStep, or shell of the
    project's own that reads files from "$bundle".

    .PARAMETER AsScript
    Return the remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Invoke-DeployBundle -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount -Step @(
        Install-ServiceBinary -AsStep -ServiceName 'example' -Binary '/opt/example/example'
        Switch-RemoteDirectory -AsStep -Live '/var/www/example.com/dist'
    )
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Archive,

        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory)]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(Mandatory)]
        [AllowEmptyString()]
        [string[]]$Step,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    Assert-RemotePath -Value $Archive -What 'Archive'
    $steps = @($Step | Where-Object { $_ })
    if ($steps.Count -eq 0) { throw 'Nothing to run: every -Step is empty.' }
    $variable = [ordered]@{
        archive = $Archive
        sha     = $Sha256.ToLowerInvariant()
        expect  = "$ExpectedFileCount"
        key     = Get-PathKey -Value $Archive
        token   = [guid]::NewGuid().ToString()
    }
    $open = @'
case "$archive" in /*) ;; *) archive="$HOME/$archive" ;; esac
base="$HOME/.shared-deploy"
bundle="$base/$key.bundle"
mkdir -p "$base"
chmod 700 "$base"
# One run at a time for this archive: a retry waits here while the attempt it replaces is
# still running on the host, which goes on until it next writes to the closed connection.
if ! command -v flock >/dev/null; then echo 'flock (util-linux) is not installed on the host, so a retry could run beside the attempt it replaces; nothing was changed.' >&2; exit 3; fi
exec 9> "$base/$key.lock"
if ! flock -n 9; then
  echo 'An earlier attempt of this deploy is still running on the host; waiting for it to end...'
  if ! flock -w 1800 9; then
    echo "The earlier attempt still holds $base/$key.lock after 30 minutes; nothing was changed. See what holds it: fuser -v $base/$key.lock" >&2
    exit 3
  fi
fi
if [ -f "$archive" ]; then
  if ! printf '%s  %s\n' "$sha" "$archive" | sha256sum -c --quiet - >/dev/null 2>&1; then
    echo "The upload does not match its SHA-256; nothing was changed." >&2
    exit 3
  fi
  rm -rf "$bundle"
  rm -f "$base/$key".step* "$base/$key.verified"
  mkdir -p "$bundle"
  tar --no-same-owner --no-same-permissions --touch -xzf "$archive" -C "$bundle"
  find "$bundle" -type d -exec chmod 755 {} +
  find "$bundle" -type f -exec chmod 644 {} +
  count=$(find "$bundle" -type f | wc -l)
  if [ "$count" -ne "$expect" ]; then
    rm -rf "$bundle"
    echo "Incomplete upload: $count of $expect files; nothing was changed." >&2
    exit 3
  fi
  printf '%s' "$token" > "$base/$key.verified"
  rm -f "$archive"
  echo "Upload checked: $count files, SHA-256 matches."
elif [ -d "$bundle" ] && [ "$(cat "$base/$key.verified" 2>/dev/null)" = "$token" ]; then
  echo 'Resuming from the checked upload (a retried connection).'
elif [ "$(cat "$base/$key.deployed" 2>/dev/null)" = "$token" ]; then
  echo 'Already deployed (a retried connection).'
  exit 0
else
  echo "The upload is missing on the host: $archive" >&2
  exit 3
fi
'@
    $body = [System.Collections.Generic.List[string]]::new()
    $body.Add($open)
    for ($i = 0; $i -lt $steps.Count; $i++) {
        # Each step in a subshell of its own, without the lock's descriptor.
        $body.Add(('if [ "$(cat "$base/$key.step{0}" 2>/dev/null)" != "$token" ]; then' -f $i))
        $body.Add('(')
        $body.Add($steps[$i])
        $body.Add(') 9>&-')
        $body.Add(('printf ''%s'' "$token" > "$base/$key.step{0}"' -f $i))
        $body.Add('fi')
    }
    # The run is recorded as deployed before its staging goes, so a retry cut off in between
    # still finds one or the other.
    $body.Add(@'
printf '%s' "$token" > "$base/$key.deployed"
rm -rf "$bundle"
rm -f "$base/$key".step* "$base/$key.verified"
echo 'Deploy finished on the host.'
'@)
    $script = Join-ShellScript -Variable $variable -Body $body -Outer
    if ($AsScript) { return $script }
    Invoke-RemoteFlow -Connection $Connection -Script $script -NoRetry:$NoRetry -FailureMessage 'The deploy failed on the host; the lines above say how far it got and what was rolled back'
}

#endregion

#region Service binaries

function Install-ServiceBinary {
    <#
    .SYNOPSIS
    From the checked upload, in one remote run: stop the services, keep the old binary, snapshot the database, install the binary, units and vhost, start, check, and roll back everything together if anything fails.

    .DESCRIPTION
    The binary swap for one service or a set of them. The binary, units and vhost travel in
    the deploy's one archive, uploaded before anything stops. In order:
      - checks before anything stops: the binary and units are in the upload; the binary
        and <Binary>.old are plain files where they exist, not links; -Owner's user and
        group exist on the host; with -HealthUrl, curl is installed and the URL can be
        built; with -Database, sqlite3 and gzip are installed and the database's own user
        can write the snapshot's folder; the vhost goes in (below) and must pass apachectl
        configtest, or it and the sites it replaced are put back and the deploy stops with
        nothing else changed;
      - every listed service stops (a missing one is tolerated). From here, any failure
        puts back everything this step changed, as below, and starts the services on it;
      - with -Database, the database is snapshotted (below) and the newest three snapshots
        are kept;
      - each unit is made LF-only and compared with the live one (cmp); one that differs is
        installed (made beside it and renamed in), its previous copy kept in
        /var/lib/shared-deploy/<first ServiceName>.service, which only root can read, and
        systemd reloaded; a new unit's service is enabled, and the first service whenever
        its own unit changed;
      - <Binary>.old keeps the current binary, and the new one is installed with its mode
        and owner; then -BeforeStart runs, and each service restarts, systemd's start limit
        cleared first: the first always, the others if they are enabled (a worker that runs
        only where it is set up);
      - the check: with -HealthUrl, the first service must answer it within
        -HealthTimeoutSeconds, by the clock, given up at once if the service has failed for
        good; without it, a wait of -SettleSeconds; then every started service must be
        active;
      - on any failure after the stop, everything goes back together: the journal's last
        30 lines of each failed service, the binary from <Binary>.old (one new in this
        deploy removed), the units (one new in this deploy stopped, disabled and removed, a
        service the deploy enabled disabled again), the vhost and the sites it replaced,
        and, once the new binary has been installed, the database snapshot if
        -RestoreDatabaseOnRollback (or the command to do it); then -OnRollback runs, the
        services start on what is back (with a binary to start), and the step fails;
      - on success, Apache reloads if the vhost changed, changed units that are not services
        (timers) get try-restart, and -NoBackup removes the previous copies.

    Each change is written to /var/lib/shared-deploy/<first ServiceName>.service/rollback
    before it is made, and the record is marked done once the step has finished. A retry
    after a dropped connection puts back what its cut-off attempt changed before it starts
    again, and keeps the snapshot that attempt took, which is the database as it was before
    the deploy; so does the next deploy when it finds a record a run that never finished
    left, whatever deploy that was, so <Binary>.old and the kept units stay those from before
    that run. Restore-ServiceBinary reads the record after a failed smoke check. The step
    holds the record's lock (<state folder>/lock) for its run, waiting up to 30 minutes for
    another, as Restore-ServiceBinary does; the hooks run with it closed.

    The vhost is the site's one file, holding its port-80 redirect and its port-443 site:
    /etc/apache2/sites-available/<first ServiceName>.conf. On every deploy:
      - the uploaded file is made LF-only first;
      - every other enabled site serving one of the file's ServerName and ServerAlias names
        is found from apachectl -S (aliases included), such as certbot's <site>-le-ssl.conf
        or an old pair of files under other names. Each must be a link in sites-enabled and
        serve no name the new file does not, and the new file must serve every port those
        names are served on now, by those sites or by the file it replaces; otherwise the
        deploy stops, changing nothing. Names are read with any CRs dropped;
      - Apache is tried with the new file enabled and those sites gone on a copy of its
        config (APACHE_CONFDIR, apachectl -t), changing nothing live;
      - the file goes in where it differs (the previous kept as <file>.old), is enabled
        where it is not, those sites are disabled, and apachectl configtest must pass;
      - each change is first written to <file>.rollback, from which a failure in this
        deploy, a retry after a dropped connection, or Restore-ServiceBinary after a failed
        smoke check puts the file and every site back as they were;
      - a file already in place, enabled and alone on its names leaves Apache as it is, and
        removes the .old and .rollback of an earlier deploy.
    The sites disabled stay in sites-available, so a rollback can enable them again.

    The snapshot is <SnapshotPrefix><yyyyMMdd-HHmmss><SnapshotSuffix>.gz, the time read from
    the host's clock, in UTC, compressed like every backup kept on the host. sqlite3 .backup
    writes it whole to <snapshot without .gz>.partial, PRAGMA integrity_check must pass,
    gzip writes <snapshot>.partial, gzip -t must pass, and only then is it renamed into
    place and the uncompressed copy removed, all before anything is installed
    (Backup-RemoteDatabase takes the same snapshot for a site that is not a service); if
    any of it fails, the services come back up on what is in place and nothing is
    installed. It is made as the database file's own user (runuser), under umask 077, so
    the snapshot and whatever sqlite3 makes beside the database keep that owner and each
    snapshot is 0600; before anything stops, that user must be able to write the
    snapshot's folder. The newest three are kept across both forms, so uncompressed ones
    under the same names age out over the next three deploys. Nothing else matching the
    prefix is touched. A restore writes the database in place as its own user (gunzip -c,
    or cat for an uncompressed one), after removing its -wal and -shm, and refuses a
    database that is a symbolic link. By hand, with the service stopped:
      rm -f <Database>-wal <Database>-shm && gunzip -c <snapshot> > <Database>

    Hooks run under set -e with these shell variables set: services, main, bin, old, bundle,
    db, snap (the snapshot's .gz path), health. A hook may set health. -OnRollback runs in a
    subshell of its own, so one that fails is said and the rollback carries on.

    .PARAMETER ServiceName
    The systemd services, restarted and rolled back together. The first is the binary's
    own; -HealthUrl checks it, and it names the vhost and the state folder.

    .PARAMETER Binary
    The live binary's absolute path on the host, such as /opt/example/example: not ending in
    /, with no . or .. part.

    .PARAMETER Source
    The binary's path inside the upload; by default Binary's file name.

    .PARAMETER Mode
    The installed binary's mode; 755 by default.

    .PARAMETER Owner
    user or user:group for the binary (a bare user also names the group), such as the
    service's own user; both must exist on the host. When empty the binary is owned by the
    SSH user. The database's snapshot is made as the database file's owner, whatever this
    says.

    .PARAMETER Unit
    Systemd unit files inside the upload, each installed as /etc/systemd/system/<its name>
    when it differs from the live one.

    .PARAMETER UnitMode
    The units' mode: 600 for a unit that holds a secret.

    .PARAMETER UnitBackupDirectory
    No longer used: the previous units are kept in /var/lib/shared-deploy/<first
    ServiceName>.service, which only root can read. Passing it prints a warning.

    .PARAMETER Vhost
    The site's vhost file inside the upload, rendered from the project's template, holding
    both its port-80 and port-443 sites. Installed as
    /etc/apache2/sites-available/<first ServiceName>.conf and checked before anything stops.

    .PARAMETER VhostPath
    Optional, and only for a deploy written before the vhost was named after the service:
    the live file, in /etc/apache2/sites-available, in place of <first ServiceName>.conf.

    .PARAMETER ReloadService
    What reloads once the new vhost is in: apache2.

    .PARAMETER HealthUrl
    A URL fetched on the host (curl -fs, two seconds each) once a second until it answers,
    instead of a wait before the first service's is-active check, such as its /healthz.
    Parts in braces, such as http://{EXAMPLE_ADDR}/healthz, are read from -EnvFile on the
    host.

    .PARAMETER EnvFile
    The service's env file on the host, for -HealthUrl's {NAME} parts.

    .PARAMETER HealthDefault
    Values for -HealthUrl's {NAME} parts the env file does not set.

    .PARAMETER HealthTimeoutSeconds
    How long, in seconds by the clock, -HealthUrl may take to answer, such as 30.

    .PARAMETER SettleSeconds
    How long to wait before the is-active check; 2 by default. Not used with -HealthUrl.

    .PARAMETER Umask
    The umask for the whole step, such as 077, so what it writes is for root alone. The
    database's snapshot is made under 077 whatever this says.

    .PARAMETER Database
    The live SQLite database's absolute path on the host, snapshotted with sqlite3 .backup
    after the stop and compressed with gzip, as the database file's own user. It must not be
    a symbolic link.

    .PARAMETER SnapshotPrefix
    The snapshot's absolute path up to its time stamp, such as
    /opt/example/backups/example-pre-. By default <Database>.pre-.

    .PARAMETER SnapshotSuffix
    What follows the time stamp, such as .sqlite; .gz follows it. Letters, digits, . _ @
    and - only.

    .PARAMETER RestoreDatabaseOnRollback
    Put the snapshot back on a rollback, since the new binary may have migrated the schema
    before it fell over. Opt-in per project; without it, the command to do so (gunzip -c)
    is printed.

    .PARAMETER AfterStop
    Shell run just after the stop, before the snapshot.

    .PARAMETER BeforeStart
    Shell run after the install, just before the start, such as retiring a service the new
    one replaces. A failure rolls everything back.

    .PARAMETER OnRollback
    Shell run on a rollback, after everything is back and before the services start.

    .PARAMETER AfterSuccess
    Shell run once the services are up.

    .PARAMETER NoBackup
    Remove the previous copies and the record once the services are up.
    Restore-ServiceBinary then has nothing to go back to.

    .PARAMETER Archive
    The uploaded archive, when this runs on its own rather than as one step of Invoke-DeployBundle.

    .PARAMETER Sha256
    The archive's SHA-256.

    .PARAMETER ExpectedFileCount
    How many files the archive holds.

    .PARAMETER AsStep
    Return the step for Invoke-DeployBundle instead of running it.

    .PARAMETER AsScript
    Return the whole remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Install-ServiceBinary -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -ServiceName 'example' -Binary '/opt/example/example' -Owner 'example' -Unit 'example.service'

    .EXAMPLE
    Install-ServiceBinary -AsStep -ServiceName 'example', 'example-worker' -Binary '/opt/example/example' `
        -Unit 'units/example.service', 'units/example-worker.service', 'units/example-backup.timer' `
        -Vhost 'apache-vhost.conf' `
        -EnvFile '/etc/example/example.env' -HealthUrl 'http://{EXAMPLE_ADDR}/healthz' -Umask '077' `
        -Database '/opt/example/data/example.sqlite' -SnapshotPrefix '/opt/example/backups/example-pre-' -SnapshotSuffix '.sqlite' -RestoreDatabaseOnRollback
    #>
    [CmdletBinding(DefaultParameterSetName = 'Archive')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$ServiceName,

        [Parameter(Mandatory)]
        [string]$Binary,

        [string]$Source,

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$Mode = '755',

        [string]$Owner,

        [string[]]$Unit = @(),

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$UnitMode = '644',

        [string]$UnitBackupDirectory,

        [string]$Vhost,

        [string]$VhostPath,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string]$ReloadService = 'apache2',

        [string]$HealthUrl,

        [string]$EnvFile,

        [System.Collections.IDictionary]$HealthDefault = @{},

        [ValidateRange(1, 3600)]
        [int]$HealthTimeoutSeconds = 30,

        [ValidateRange(0, 3600)]
        [int]$SettleSeconds = 2,

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$Umask,

        [string]$Database,

        [string]$SnapshotPrefix,

        [ValidatePattern('^[A-Za-z0-9._@-]*\z')]
        [string]$SnapshotSuffix = '',

        [switch]$RestoreDatabaseOnRollback,

        [string]$AfterStop,

        [string]$BeforeStart,

        [string]$OnRollback,

        [string]$AfterSuccess,

        [switch]$NoBackup,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [string]$Archive,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(ParameterSetName = 'Step')]
        [switch]$AsStep,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$AsScript,

        [Parameter(ParameterSetName = 'Archive')]
        [object]$Connection,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$NoRetry
    )
    Assert-RemoteFilePath -Value $Binary -What 'Binary'
    if (-not $Source) { $Source = Split-Path -Path $Binary -Leaf }
    Assert-SafeRemoteName -Value $Source -What 'Source' -AllowSlash
    foreach ($path in $Unit) {
        Assert-SafeRemoteName -Value $path -What 'Unit' -AllowSlash
    }
    $unitNames = @($Unit | ForEach-Object { ($_ -split '/')[-1] })
    if (@($unitNames | Select-Object -Unique).Count -ne $unitNames.Count) { throw 'Two -Unit files have the same name.' }
    if ($VhostPath -and -not $Vhost) { throw '-VhostPath goes with -Vhost.' }
    $vhostVariable = [ordered]@{}
    if ($Vhost) {
        if (-not $VhostPath) { $VhostPath = Get-VhostPath -Name $ServiceName[0] -What 'ServiceName' }
        $vhostVariable = Get-VhostVariable -Path $VhostPath -Vhost $Vhost
    }
    if ($EnvFile) { Assert-RemotePath -Value $EnvFile -What 'EnvFile' }
    $state = "/var/lib/shared-deploy/$($ServiceName[0]).service"
    if ($UnitBackupDirectory) { Write-Warning "-UnitBackupDirectory is no longer used: the previous units are kept in $state, which only root can read." }
    $user, $group = Split-Owner -Owner $Owner
    if ($Database) {
        Assert-RemoteFilePath -Value $Database -What 'Database'
        if (-not $SnapshotPrefix) { $SnapshotPrefix = "$Database.pre-" }
        if ("$SnapshotPrefix$SnapshotSuffix" -match "'") { throw 'The snapshot path cannot hold a single quote (it goes into sqlite3 .backup).' }
    }
    if ($SnapshotPrefix) { Assert-SnapshotPrefix -Value $SnapshotPrefix }
    $snapshotShell = if ($Database) { Get-SnapshotShell } else { '' }

    $variable = [ordered]@{
        services    = $ServiceName -join ' '
        main        = $ServiceName[0]
        bin         = $Binary
        src         = $Source
        mode        = $Mode
        owner       = $user
        group       = $group
        units       = $Unit -join ' '
        unit_mode   = $UnitMode
        cfg_state   = $state
        cfg_record  = "$state/rollback"
        vhost       = $Vhost
        reload_svc  = $ReloadService
        env_file    = $EnvFile
        health_wait = "$HealthTimeoutSeconds"
        settle      = "$SettleSeconds"
        umask_value = $Umask
        db          = $Database
        snap_prefix = $SnapshotPrefix
        snap_suffix = $SnapshotSuffix
        snap_keep   = "$script:SnapshotKeep"
        restore_db  = if ($RestoreDatabaseOnRollback) { '1' } else { '' }
        no_backup   = if ($NoBackup) { '1' } else { '' }
    }
    foreach ($name in $vhostVariable.Keys) { $variable[$name] = $vhostVariable[$name] }
    $vhostShell = if ($Vhost) { Get-VhostShell -Install } else { '' }
    $health = ConvertTo-HealthScript -Template $HealthUrl -Default $HealthDefault -EnvFile $EnvFile

    $functions = @'
# sb_enable <service>: enables a service whose unit the deploy installed, recording it first
# when it was not enabled, so a rollback disables it again.
sb_enable() {
  if systemctl is-enabled --quiet "$1" 2>/dev/null; then return 0; fi
  cfg_note "enabled $1.service"
  systemctl enable --quiet "$1" >/dev/null 2>&1 || true
}
sb_on_rollback() {
'@
    $functionsEnd = @'
  :
}
# sb_exit: the step's EXIT trap. Unless the step succeeded, everything it changed goes back:
# the services stop (once they have been), the record is undone (the binary, units and
# enabled services), the vhost goes back, the database snapshot is put back once the new
# binary was installed and the project opted in, -OnRollback runs, and the services start
# on what is back, with a binary to start.
sb_exit() {
  sb_rc=$?
  trap - EXIT
  if [ -z "$sb_done" ]; then
    # A step that ends before it finished has failed, even through an exit 0 in a hook.
    if [ "$sb_rc" -eq 0 ]; then sb_rc=1; fi
    if [ -n "${snapshot_raw:-}" ]; then rm -f "$snapshot_raw" "$snapshot_part"; fi
    if [ -n "$sb_stopped" ]; then
      echo "Rolling back (exit $sb_rc): putting back what this deploy changed." >&2
      for s in $rev; do systemctl stop "$s" 2>/dev/null || true; done
    fi
    # Only this run's record: before cfg_begin opens it, the record is an earlier deploy's.
    if [ -n "$sb_begun" ]; then cfg_undo; fi
    if [ -n "$vhost_changed" ]; then vhost_undo; fi
    if [ -n "$sb_installed" ] && [ -n "$sb_snap" ] && [ -f "$sb_snap" ]; then
      if [ -n "$restore_db" ]; then
        if snapshot_put_back "$sb_snap" "$db"; then
          echo 'The database is back as the snapshot before the deploy left it.' >&2
        else
          echo "The database could not be put back from $sb_snap; check it before the services run on it." >&2
        fi
      else
        echo "If the previous binary refuses the database the new one migrated, put the snapshot back: systemctl stop $main && rm -f $db-wal $db-shm && gunzip -c $sb_snap > $db && systemctl start $main" >&2
      fi
    fi
    if [ -n "$sb_stopped" ] && ! (sb_on_rollback) 8>&-; then echo 'The -OnRollback shell failed; the rollback carries on.' >&2; fi
    if [ -f "$bin" ]; then
      for s in $services; do
        if [ "$s" = "$main" ] || systemctl is-enabled --quiet "$s" 2>/dev/null; then
          systemctl reset-failed "$s" 2>/dev/null || true
          systemctl start "$s" || true
        fi
      done
    fi
  fi
  rm -rf "$sb_work"
  exit "$sb_rc"
}
'@
    $check = @'
if [ -n "$umask_value" ]; then umask "$umask_value"; fi
old="$bin.old"
sb_done=
sb_begun=
sb_stopped=
sb_installed=
sb_snap=
vhost_changed=
sb_work=
for p in "$bin" "$old"; do
  if [ -L "$p" ]; then echo "$p is a symbolic link, and the deploy keeps and installs only plain files there; nothing was changed." >&2; exit 3; fi
done
if [ ! -f "$bundle/$src" ]; then echo "The upload has no $src." >&2; exit 3; fi
for u in $units; do
  if [ ! -f "$bundle/$u" ]; then echo "The upload has no $u." >&2; exit 3; fi
done
if [ -n "$owner" ] && ! id -u "$owner" >/dev/null 2>&1; then echo "The binary's owner $owner is not a user on the host; nothing was changed." >&2; exit 3; fi
if [ -n "$group" ] && ! getent group "$group" >/dev/null 2>&1; then echo "The binary's group $group is not a group on the host; nothing was changed." >&2; exit 3; fi
if [ -n "$health" ] && ! command -v curl >/dev/null; then echo "curl is not installed on the host, so $health cannot be checked; nothing was changed." >&2; exit 3; fi
snap=
if [ -n "$db" ] && [ -L "$db" ]; then echo "$db is a symbolic link, so it is neither snapshotted nor put back; nothing was changed." >&2; exit 3; fi
if [ -n "$db" ] && [ -f "$db" ]; then
  for t in sqlite3 gzip; do
    if ! command -v "$t" >/dev/null; then echo "$t is not installed on the host, so the database cannot be snapshotted; nothing was changed." >&2; exit 3; fi
  done
  # The snapshot is made as the database file's own user, so it, and whatever sqlite3 makes
  # beside the database, stays theirs; that user must be able to write the snapshot's folder.
  snapshot_owner "$db"
  if [ -n "$snapshot_user" ] && [ "$snapshot_user" != "$(id -un)" ] && ! command -v runuser >/dev/null; then
    echo "runuser is not installed on the host, so the database cannot be snapshotted as $snapshot_user; nothing was changed." >&2
    exit 3
  fi
  # Named by the host's clock, in UTC.
  snap="$snap_prefix$(date -u +%Y%m%d-%H%M%S)$snap_suffix.gz"
  snap_dir=$(dirname "$snap")
  if ! { snapshot_as mkdir -p "$snap_dir" && snapshot_as test -w "$snap_dir"; }; then
    echo "${snapshot_user:-$(id -un)}, who owns $db, cannot write $snap_dir, where its snapshot goes; nothing was changed." >&2
    exit 3
  fi
fi
# One run at a time reads and changes the record: a retry, the next deploy, Restore-ServiceBinary.
cfg_lock 1800
# The units, LF-only, as they are compared and installed.
sb_work=$(mktemp -d)
for u in $units; do tr -d '\r' < "$bundle/$u" > "$sb_work/$(basename "$u")"; done
rev=
service_units=
for s in $services; do rev="$s $rev"; service_units="$service_units $s.service"; done
# A retry of this deploy keeps the snapshot its cut-off attempt took, of the database before
# anything was installed, and its partial files go; so does a deploy after one that never
# finished, whose snapshot is the database before that run. Then what that run changed goes
# back.
sb_kept_by=
if [ -f "$cfg_record" ]; then
  case "$(record_state "$cfg_record")" in
    mine) sb_kept_by="this deploy's cut-off attempt took before anything was installed" ;;
    cut) sb_kept_by='an earlier deploy cut off part way took before it installed anything' ;;
  esac
fi
if [ -n "$sb_kept_by" ]; then
  sb_kept=$(sed -n 's/^snapshot //p' "$cfg_record" | tail -n 1)
  if [ -n "$sb_kept" ] && [ -f "$sb_kept" ] && [ -n "$snap" ]; then
    snap=$sb_kept
  elif [ -n "$sb_kept" ]; then
    rm -f "${sb_kept%.gz}.partial" "${sb_kept%.gz}.partial-wal" "${sb_kept%.gz}.partial-shm" "$sb_kept.partial"
  fi
fi
trap sb_exit EXIT
cfg_begin
sb_begun=1
if [ -n "$vhost" ]; then vhost_install; fi
sb_stopped=1
for s in $rev; do systemctl stop "$s" 2>/dev/null || true; done
'@
    $install = @'
if [ -n "$snap" ]; then
  cfg_note "snapshot $snap"
  if [ -f "$snap" ]; then
    echo "Keeping the snapshot $sb_kept_by: $snap"
  else
    # Whole and checked, then compressed and checked, before anything is installed, and for
    # the database's user alone.
    snapshot_umask_was=$(umask)
    umask 077
    snapshot_take "$db" "$snap" "$snap_prefix" "$snap_suffix" "$snap_keep" 'nothing was installed' || exit
    umask "$snapshot_umask_was"
  fi
  sb_snap=$snap
fi
mkdir -p "$(dirname "$bin")"
sb_changed_units=
sb_new_units=
for u in $units; do
  name=$(basename "$u")
  live_unit="/etc/systemd/system/$name"
  had=
  if [ -e "$live_unit" ] || [ -L "$live_unit" ]; then had=1; fi
  cfg_put "$sb_work/$name" "$live_unit" "$unit_mode" root root
  if [ -n "$cfg_did" ]; then
    sb_changed_units="$sb_changed_units $name"
    if [ -z "$had" ]; then sb_new_units="$sb_new_units $name"; fi
  fi
done
if [ -n "$sb_changed_units" ]; then
  systemctl daemon-reload
  for s in $services; do
    case " $sb_new_units " in *" $s.service "*) sb_enable "$s"; continue ;; esac
    if [ "$s" = "$main" ]; then
      case " $sb_changed_units " in *" $s.service "*) sb_enable "$s" ;; esac
    fi
  done
fi
# The binary in place is kept as <bin>.old, and the change recorded, before the new one goes in.
if [ -f "$bin" ]; then
  cp -p --remove-destination "$bin" "$old"
  cfg_note "binary changed $bin"
else
  cfg_note "binary new $bin"
fi
install -m "$mode" ${owner:+-o "$owner"} ${group:+-g "$group"} "$bundle/$src" "$bin"
sb_installed=1
'@
    $start = @'
started=
for s in $services; do
  if [ "$s" = "$main" ] || systemctl is-enabled --quiet "$s" 2>/dev/null; then started="$started $s"; fi
done
# A start that fails outright is left for the check, which rolls back.
svc_restart $started
if ! svc_check "$health" "$health_wait" "$settle" $started; then
  echo "Rolling back:$started" >&2
  exit 1
fi
sb_done=1
if [ -n "$vhost_changed" ]; then vhost_reload; fi
for name in $sb_changed_units; do
  case " $service_units " in *" $name "*) ;; *) systemctl try-restart "$name" || true ;; esac
done
'@
    $finish = @'
if [ -n "$no_backup" ]; then
  rm -f "$old"
  cfg_drop
  if [ -n "$vhost_changed" ]; then rm -f "$vhost_live.old" "$vhost_live.rollback"; fi
else
  cfg_done
  if [ -n "$vhost" ]; then vhost_done; fi
fi
echo "Active:$started"
'@
    # A hook runs in this shell, so it can set what the step reads after it, with the record's
    # lock closed, so nothing it leaves running holds the lock.
    $unlocked = { param([string]$Hook) if ($Hook) { "{`n$Hook`n} 8>&-" } else { '' } }
    $step = Join-ShellScript -Variable $variable -Body @($health, $snapshotShell, $vhostShell, (Get-RecordShell), (Get-ServiceShell), $functions, $OnRollback, $functionsEnd, $check,
        (& $unlocked $AfterStop), $install, (& $unlocked $BeforeStart), $start, (& $unlocked $AfterSuccess), $finish)
    if ($AsStep) { return $step }
    Invoke-DeployBundle -Archive $Archive -Sha256 $Sha256 -ExpectedFileCount $ExpectedFileCount -Step $step -AsScript:$AsScript -Connection $Connection -NoRetry:$NoRetry
}

function Restore-ServiceBinary {
    <#
    .SYNOPSIS
    Puts the previous binary, units, vhost and optionally database back after a deploy that came up but failed its smoke check.

    .DESCRIPTION
    The rollback Install-ServiceBinary does on its own when a service fails to start, as a
    step of its own for when the services start but the site is wrong. It stops the
    services, puts back what the last deploy's record lists (the binary from <Binary>.old,
    each unit it changed from its previous copy, each unit it added stopped, disabled and
    removed, each service it enabled disabled again; systemd reloads), the vhost and the
    sites it replaced if the last deploy changed them (as its <vhost>.rollback says, after
    which Apache reloads), optionally the newest database snapshot, then starts the
    services, systemd's start limit cleared first, and checks they are active. Needs
    <Binary>.old, so it does nothing useful after Install-ServiceBinary -NoBackup. One
    connection.

    It first takes the lock Install-ServiceBinary's step holds on the record
    (<state folder>/lock), waiting up to 30 minutes, so it never runs beside a deploy of the
    same service that is still running on the host: one cut off from this machine goes on
    there until it next writes to the closed connection.

    The record is /var/lib/shared-deploy/<first ServiceName>.service/rollback. Without one
    (a deploy by an earlier release of this module), only the binary goes back, from
    <Binary>.old, with -Mode and -Owner.

    The newest snapshot is the one written last of those Install-ServiceBinary names
    <SnapshotPrefix><yyyyMMdd-HHmmss><SnapshotSuffix>.gz, or the same names without .gz;
    nothing else matching the prefix, and no link, is taken for one. A .gz must pass gzip -t,
    then is decompressed into the database file in place (an uncompressed one is copied
    in), after the database's -wal and -shm are removed, all as the database file's own
    user, and a database that is a symbolic link is refused. If it cannot be put back, the
    services still start on the previous binary and this fails.

    .PARAMETER ServiceName
    The systemd services, as given to Install-ServiceBinary.

    .PARAMETER Binary
    The live binary's absolute path on the host, as given to Install-ServiceBinary.

    .PARAMETER Mode
    The restored binary's mode, when the last deploy left no record. With one, the binary
    comes back with the mode and owner it had.

    .PARAMETER Owner
    user or user:group for the restored binary, as for Install-ServiceBinary, when the last
    deploy left no record.

    .PARAMETER Unit
    No longer needed: the units the last deploy changed are put back from its record.
    Still checked, so a script that passes it runs as before.

    .PARAMETER UnitBackupDirectory
    No longer used: the record and the previous units are in /var/lib/shared-deploy/<first
    ServiceName>.service. Passing it prints a warning.

    .PARAMETER VhostPath
    Optional, as given to Install-ServiceBinary -VhostPath; by default
    /etc/apache2/sites-available/<first ServiceName>.conf.

    .PARAMETER ReloadService
    What reloads after the vhost goes back: apache2.

    .PARAMETER Database
    The live database's absolute path, to put back from the newest snapshot. Leave empty to
    keep the database as it is.

    .PARAMETER SnapshotPrefix
    The snapshots' absolute path up to the time stamp; by default <Database>.pre-.

    .PARAMETER SnapshotSuffix
    What follows the time stamp (and comes before .gz), as given to Install-ServiceBinary.

    .PARAMETER SettleSeconds
    How long to wait before the is-active check.

    .PARAMETER OnRollback
    Shell run after everything is back, before the start.

    .PARAMETER AsScript
    Return the shell block instead of running it, to join with others in Invoke-RemoteStep.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Invoke-SmokeCheck -Url 'https://example.com/' -Rollback { Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$ServiceName,

        [Parameter(Mandatory)]
        [string]$Binary,

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$Mode = '755',

        [string]$Owner,

        [string[]]$Unit = @(),

        [string]$UnitBackupDirectory,

        [string]$VhostPath,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string]$ReloadService = 'apache2',

        [string]$Database,

        [string]$SnapshotPrefix,

        [ValidatePattern('^[A-Za-z0-9._@-]*\z')]
        [string]$SnapshotSuffix = '',

        [ValidateRange(0, 3600)]
        [int]$SettleSeconds = 2,

        [string]$OnRollback,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    Assert-RemoteFilePath -Value $Binary -What 'Binary'
    foreach ($path in $Unit) { Assert-SafeRemoteName -Value $path -What 'Unit' -AllowSlash }
    if (-not $VhostPath) { $VhostPath = Get-VhostPath -Name $ServiceName[0] -What 'ServiceName' }
    $vhostVariable = Get-VhostVariable -Path $VhostPath
    $state = "/var/lib/shared-deploy/$($ServiceName[0]).service"
    if ($UnitBackupDirectory) { Write-Warning "-UnitBackupDirectory is no longer used: the record and the previous units are in $state." }
    $user, $group = Split-Owner -Owner $Owner
    if ($Database) { Assert-RemoteFilePath -Value $Database -What 'Database' }
    if ($Database -and -not $SnapshotPrefix) { $SnapshotPrefix = "$Database.pre-" }
    if ($SnapshotPrefix) { Assert-SnapshotPrefix -Value $SnapshotPrefix }
    $variable = [ordered]@{
        services    = $ServiceName -join ' '
        main        = $ServiceName[0]
        bin         = $Binary
        mode        = $Mode
        owner       = $user
        group       = $group
        cfg_state   = $state
        cfg_record  = "$state/rollback"
        vhost_live  = $vhostVariable.vhost_live
        vhost_link  = $vhostVariable.vhost_link
        reload_svc  = $ReloadService
        db          = $Database
        snap_prefix = $SnapshotPrefix
        snap_suffix = $SnapshotSuffix
        settle      = "$SettleSeconds"
    }
    $restore = @'
# Never beside a deploy of the same service still running on the host: it holds this lock.
cfg_lock 1800
old="$bin.old"
if [ -L "$old" ] || [ ! -f "$old" ]; then echo "No previous binary at $old; nothing to roll back to." >&2; exit 3; fi
if [ -n "$db" ] && [ -L "$db" ]; then echo "$db is a symbolic link, so it is not put back; nothing was changed." >&2; exit 3; fi
rev=
for s in $services; do rev="$s $rev"; done
for s in $rev; do systemctl stop "$s" || true; done
if [ -f "$cfg_record" ]; then
  cfg_undo
else
  # A deploy that left no record: the binary alone goes back.
  install -m "$mode" ${owner:+-o "$owner"} ${group:+-g "$group"} "$old" "$bin"
fi
vhost_restore
db_failed=
if [ -n "$db" ]; then
  if [ -f "$db" ]; then snapshot_owner "$db"; fi
  snap=$(snapshot_list "$snap_prefix" "$snap_suffix" | head -n 1)
  if [ -z "$snap" ]; then
    echo "No snapshot matches $snap_prefix<time>$snap_suffix(.gz); the database is left as it is." >&2
  elif snapshot_put_back "$snap" "$db"; then
    echo "Database restored from $snap"
  else
    db_failed=1
  fi
fi
'@
    $start = @'
started=
for s in $services; do
  if [ "$s" = "$main" ] || systemctl is-enabled --quiet "$s" 2>/dev/null; then started="$started $s"; fi
done
svc_restart $started
if ! svc_check '' 0 "$settle" $started; then echo "Did not come back up on the previous binary:$svc_down" >&2; exit 1; fi
if [ -n "$db_failed" ]; then echo "Back on the previous binary:$started, but the database was not put back from $snap." >&2; exit 1; fi
echo "Back on the previous binary:$started"
'@
    $snapshotShell = if ($Database) { Get-SnapshotShell } else { '' }
    $script = Join-ShellScript -Variable $variable -Body @($snapshotShell, (Get-VhostShell), (Get-RecordShell), (Get-ServiceShell), $restore, $OnRollback, $start)
    if ($AsScript) { return $script }
    Invoke-RemoteFlow -Connection $Connection -Script $script -NoRetry:$NoRetry -FailureMessage "Rolling $($ServiceName -join ', ') back failed on the host"
}

#endregion

#region Folder swaps

function Switch-RemoteDirectory {
    <#
    .SYNOPSIS
    From the checked upload: swap a folder into place by renames, keeping the previous one as <Live>.old, and put it back if a later step fails.

    .DESCRIPTION
    For a site's front end, a plugin repository, a theme or any folder that ships whole.
    The folder always arrives in the deploy's one archive, checked by SHA-256 and file
    count before anything changes. Then:
      - the new folder moves beside the live one as <Live>.new (so the swap itself is two
        renames on one filesystem) and, with -Owner, is given to that owner;
      - -BeforeSwap runs on it; a failure leaves the live folder untouched;
      - with -Vhost, the site's vhost goes in as Install-ServiceBinary installs one (below);
        a refusal leaves the live folder untouched;
      - <Live> becomes <Live>.old and the new folder becomes <Live>; if that last rename
        fails, the old folder and the vhost are put back;
      - each -File that differs from the live one moves into place too, made beside it and
        renamed in (a site's .htaccess); its previous copy is kept, and the change recorded
        first, in ~/.shared-deploy/swap-<key> of the SSH user, a folder only that user can
        read, never beside the live file;
      - -AfterSwap runs; if it fails, the previous folder goes back, and the files and the
        vhost this deploy changed (a file new in it removed), then -OnRestore runs;
      - Apache reloads if the vhost changed.
    A retry of the same deploy after a dropped connection carries on where its cut-off
    attempt stopped: from <Live>.new once the upload's folder has moved there, after the
    swap once it has happened (running the files, -AfterSwap and the reload again, with the
    check and -BeforeSwap skipped), or by finishing a rollback that was under way, after
    which it fails as that attempt did; a swap that had finished is not made again. A run cut off between the two renames is noticed by
    the next and the live folder put back first. A deploy that finds another deploy was cut
    off after its swap and never finished (its retry never came) puts that deploy's previous
    folder, files and vhost back first and runs -OnRestore, so <Live>.old and the kept files
    stay those from before it. A live folder that is a symlink (a release
    folder behind a current link) is swapped as the link: it becomes <Live>.old, and a
    rollback renames it back.

    The vhost is the site's one file, holding its port-80 redirect and its port-443 site,
    installed as /etc/apache2/sites-available/<name>.conf and enabled: <ServerName>.conf for
    a site served from the folder, or <ServiceName>.conf for a service whose code is the
    folder (a Python web service). Every other enabled site serving one of its names (a
    certbot -le-ssl file, an old pair under other names) is disabled in the same configtest
    and reload, and enabled again on a rollback. The deploy refuses, changing nothing, when
    one of those sites also serves a name the new file does not, when the new file drops a
    port those names are served on now, or, with -ServerName, when the file's ServerName is
    not -ServerName. Install-ServiceBinary's help has the detail.

    Hooks run under set -e with these shell variables set: live, new, old, bundle.

    .PARAMETER Live
    The live folder on the host, such as /var/www/example.com/dist.

    .PARAMETER Item
    The folder inside the upload that becomes <Live>; by default Live's own name.

    .PARAMETER File
    Single files to move into place in the same step: each key is the file's path inside
    the upload, each value its live path. Each is installed mode 644. A file missing from
    the upload, or the same as the live one, is left as it is.

    .PARAMETER Owner
    user or user:group given the new folder and files before the swap, such as www-data.

    .PARAMETER BeforeSwap
    Shell run on the new folder ($new) before the swap, such as php -l on its scripts.

    .PARAMETER AfterSwap
    Shell run after the swap, such as clearing the site's cache, or Install-HostConfig's step
    restarting the service on the new code; a failure swaps back.

    .PARAMETER OnRestore
    Shell run once a failure after the swap has put the previous folder, files and vhost
    back, such as restarting the service on the old code:
    systemctl reset-failed example; systemctl restart example.

    .PARAMETER Vhost
    The site's vhost file inside the upload, rendered from the project's template. Goes
    with -ServerName or -ServiceName.

    .PARAMETER ServerName
    For a site served from the folder: its ServerName, which names the vhost file,
    /etc/apache2/sites-available/<ServerName>.conf, in lower case. The file must declare it.

    .PARAMETER ServiceName
    For a service whose code is the folder: the service, which names the vhost file,
    /etc/apache2/sites-available/<ServiceName>.conf, in lower case, as Install-ServiceBinary
    names a binary service's.

    .PARAMETER NoBackup
    Remove <Live>.old, the files' kept copies and record, and the vhost's rollback copies
    once the swap is done. Restore-RemoteDirectory then has nothing to go back to.

    .PARAMETER Archive
    The uploaded archive, when this runs on its own rather than as one step of Invoke-DeployBundle.

    .PARAMETER Sha256
    The archive's SHA-256.

    .PARAMETER ExpectedFileCount
    How many files the archive holds.

    .PARAMETER AsStep
    Return the step for Invoke-DeployBundle instead of running it.

    .PARAMETER AsScript
    Return the whole remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Switch-RemoteDirectory -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Live '/var/www/example.com/dist' -File @{ '.htaccess' = '/var/www/example.com/.htaccess' }

    .EXAMPLE
    Switch-RemoteDirectory -AsStep -Live '/var/www/example.com/site' -Vhost 'apache-vhost.conf' -ServerName 'example.com'

    .EXAMPLE
    # A Python web service: its environment built before the swap, its unit installed and
    # its /healthz awaited after it, and its vhost named after the service.
    Switch-RemoteDirectory -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Live '/opt/example/current' -Owner 'example' `
        -BeforeSwap (Install-PythonEnvironment -AppDir '/opt/example' -Owner 'example') `
        -AfterSwap (Install-HostConfig -AsStep -Name 'example' -Unit 'example.service' -Service 'example' -HealthUrl 'http://127.0.0.1:8000/healthz') `
        -OnRestore 'systemctl reset-failed example; systemctl restart example' `
        -Vhost 'apache-vhost.conf' -ServiceName 'example'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Archive')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Live,

        [string]$Item,

        [System.Collections.IDictionary]$File = @{},

        [string]$Owner,

        [string]$BeforeSwap,

        [string]$AfterSwap,

        [string]$OnRestore,

        [string]$Vhost,

        [string]$ServerName,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string]$ServiceName,

        [switch]$NoBackup,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [string]$Archive,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(ParameterSetName = 'Step')]
        [switch]$AsStep,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$AsScript,

        [Parameter(ParameterSetName = 'Archive')]
        [object]$Connection,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$NoRetry
    )
    $swap = @{
        Live        = $Live
        Item        = $Item
        File        = $File
        Owner       = $Owner
        BeforeSwap  = $BeforeSwap
        AfterSwap   = $AfterSwap
        OnRestore   = $OnRestore
        NoBackup    = $NoBackup
        Vhost       = $Vhost
        ServerName  = $ServerName
        ServiceName = $ServiceName
    }
    $step = Get-DirectorySwapStep @swap
    if ($AsStep) { return $step }
    Invoke-DeployBundle -Archive $Archive -Sha256 $Sha256 -ExpectedFileCount $ExpectedFileCount -Step $step -AsScript:$AsScript -Connection $Connection -NoRetry:$NoRetry
}

function Restore-RemoteDirectory {
    <#
    .SYNOPSIS
    Puts <Live>.old back as <Live>, after a swap that went in but failed its smoke check.

    .DESCRIPTION
    Done by renames: the failed folder is moved aside and removed only once the old one is
    back. (A plain mv '<Live>.old' '<Live>' would move the old folder inside the live one
    while that exists.) The files the last swap of <Live> changed go back too, from the
    record and copies it kept in ~/.shared-deploy/swap-<key> (a file it added is removed),
    whether or not -File lists them. With -ServerName or -ServiceName, the vhost and the
    sites the deploy disabled go back as they were, if the deploy changed them, and Apache
    reloads. Then -OnRestore runs. One connection.

    .PARAMETER Live
    The live folder on the host.

    .PARAMETER File
    No longer needed: the files the last swap changed go back from its record. Still
    checked, so a script that passes it runs as before.

    .PARAMETER ServerName
    The ServerName given to Switch-RemoteDirectory -ServerName, whose vhost goes back.

    .PARAMETER ServiceName
    The service given to Switch-RemoteDirectory -ServiceName, whose vhost goes back.

    .PARAMETER OnRestore
    Shell run once the previous folder, files and vhost are back, such as restarting a
    service on the old code. A service whose unit Install-HostConfig installed is
    restarted by Restore-HostConfig instead, run after this in the same Invoke-RemoteStep.

    .PARAMETER AsScript
    Return the shell block instead of running it, to join with others in Invoke-RemoteStep.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Restore-RemoteDirectory -Live '/var/www/example.com/dist' -File '/var/www/example.com/.htaccess'

    .EXAMPLE
    Restore-RemoteDirectory -Live '/var/www/example.com/site' -ServerName 'example.com'

    .EXAMPLE
    # A Python web service after a failed smoke check: the code and vhost, then its unit and restart.
    Invoke-RemoteStep -Script @(
        Restore-RemoteDirectory -AsScript -Live '/opt/example/current' -ServiceName 'example'
        Restore-HostConfig -AsScript -Name 'example' -Service 'example'
    )
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Live,

        [string[]]$File = @(),

        [string]$ServerName,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string]$ServiceName,

        [string]$OnRestore,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    $Live = $Live.TrimEnd('/')
    Assert-RemotePath -Value $Live -What 'Live'
    foreach ($path in $File) { Assert-RemotePath -Value $path -What 'File' }
    if ($ServerName -and $ServiceName) { throw 'Pass -ServerName or -ServiceName, not both: the vhost file is named after one of them.' }
    $variable = [ordered]@{ live = $Live; swap_key = Get-PathKey -Value $Live }
    $vhostShell = ''
    $vhostRestore = ''
    if ($ServerName -or $ServiceName) {
        $vhostPath = if ($ServiceName) { Get-VhostPath -Name $ServiceName -What 'ServiceName' } else { Get-VhostPath -Name $ServerName -What 'ServerName' }
        $vhostVariable = Get-VhostVariable -Path $vhostPath
        foreach ($name in $vhostVariable.Keys) { $variable[$name] = $vhostVariable[$name] }
        $variable['reload_svc'] = 'apache2'
        $vhostShell = Get-VhostShell
        $vhostRestore = 'vhost_restore'
    }
    $restore = @'
old="$live.old"
failed="$live.failed"
cfg_state="$HOME/.shared-deploy/swap-$swap_key"
cfg_record="$cfg_state/rollback"
if [ ! -d "$old" ]; then echo "No previous copy at $old; nothing to roll back to." >&2; exit 3; fi
rm -rf "$failed"
if [ -d "$live" ]; then mv "$live" "$failed"; fi
mv "$old" "$live"
rm -rf "$failed"
# The files the last swap changed, as its record lists them.
cfg_undo
'@
    $script = Join-ShellScript -Variable $variable -Body @($vhostShell, (Get-RecordShell), $restore, $vhostRestore, $OnRestore, 'echo "Rolled $live back to the previous copy."')
    if ($AsScript) { return $script }
    Invoke-RemoteFlow -Connection $Connection -Script $script -NoRetry:$NoRetry -FailureMessage "Rolling $Live back failed on the host"
}

function Switch-RemoteItemSet {
    <#
    .SYNOPSIS
    From the checked upload: swap a set of top-level files and folders into place by renames, and put the old ones back if a later step fails.

    .DESCRIPTION
    For sites whose code is several entries in one folder rather than one folder of its
    own, such as a Laravel app:
      - the listed entries are copied from the upload into a staging folder inside Root, so
        the swap is renames on one filesystem and the upload keeps them for a retry;
      - -Prepare runs on the staging folder, still beside the live site (copy vendor/,
        run composer);
      - every listed entry must then be in the staging folder, or the deploy stops with the
        live site untouched;
      - with -Vhost, the site's vhost goes in as Switch-RemoteDirectory installs one; a
        refusal leaves the live site untouched;
      - the entries with no live copy are recorded, then each live entry moves into the
        backup folder and its new one takes its place;
      - -AfterSwap runs (migrate, optimize); if it or anything after the swap fails, a trap
        moves the previous entries back, removes the ones the deploy added, puts the vhost
        back and runs -OnRestore;
      - Apache reloads if the vhost changed.

    Run again by a retry of the same deploy, the step carries on from where the cut-off
    attempt stopped: before the swap it starts again from the upload; once the swap began, it
    finishes the renames and runs -AfterSwap again; a rollback that was under way is
    finished, and the step fails as that attempt did; a swap that had finished is not made
    again. How far it got and the entries it added are kept in the SSH user's
    ~/.shared-deploy/items-<key>, which Restore-RemoteItemSet reads too. A deploy that finds
    another deploy was cut off after its swap and never finished (its retry never came)
    puts that deploy's previous entries and vhost back first and runs -OnRestore, so the
    backup folder keeps the entries from before it.

    Hooks run from Root under set -e with these shell variables set: root, stage, backup, bundle.

    .PARAMETER Root
    The folder on the host holding the entries, such as the Laravel app's folder.

    .PARAMETER Item
    The top-level entries that make up the code, such as app, config, public, composer.json.

    .PARAMETER Source
    The folder inside the upload that holds the entries; by default the upload's top.

    .PARAMETER Staging
    The staging folder, relative to Root; .deploy-next by default.

    .PARAMETER Backup
    The backup folder, relative to Root; .deploy-backup by default.

    .PARAMETER Prepare
    Shell run on the staging folder before the swap.

    .PARAMETER AfterSwap
    Shell run after the swap; a failure here puts the previous entries back.

    .PARAMETER OnRestore
    Shell run after the previous entries are put back, such as restarting a queue worker.

    .PARAMETER Vhost
    The site's vhost file inside the upload, rendered from the project's template. Goes
    with -ServerName.

    .PARAMETER ServerName
    The site's ServerName, which names the vhost file:
    /etc/apache2/sites-available/<ServerName>.conf, in lower case. The file must declare it.

    .PARAMETER NoBackup
    Remove the backup folder and the vhost's rollback copies once everything has succeeded.

    .PARAMETER Archive
    The uploaded archive, when this runs on its own rather than as one step of Invoke-DeployBundle.

    .PARAMETER Sha256
    The archive's SHA-256.

    .PARAMETER ExpectedFileCount
    How many files the archive holds.

    .PARAMETER AsStep
    Return the step for Invoke-DeployBundle instead of running it.

    .PARAMETER AsScript
    Return the whole remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Switch-RemoteItemSet -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Root '/var/www/example.com' -Item 'app', 'config', 'public', 'composer.json' -AfterSwap 'php artisan migrate --force'

    .EXAMPLE
    Switch-RemoteItemSet -AsStep -Root '/var/www/example.com' -Item 'app', 'public' -Vhost 'apache-vhost.conf' -ServerName 'example.com'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Archive')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string[]]$Item,

        [string]$Source,

        [string]$Staging = '.deploy-next',

        [string]$Backup = '.deploy-backup',

        [string]$Prepare,

        [string]$AfterSwap,

        [string]$OnRestore,

        [string]$Vhost,

        [string]$ServerName,

        [switch]$NoBackup,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [string]$Archive,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(ParameterSetName = 'Step')]
        [switch]$AsStep,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$AsScript,

        [Parameter(ParameterSetName = 'Archive')]
        [object]$Connection,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$NoRetry
    )
    Assert-RemotePath -Value $Root -What 'Root'
    foreach ($name in $Item) { Assert-SafeRemoteName -Value $name -What 'Item' }
    if ($Source) { Assert-SafeRemoteName -Value $Source -What 'Source' -AllowSlash }
    Assert-SafeRemoteName -Value $Staging -What 'Staging' -AllowSlash
    Assert-SafeRemoteName -Value $Backup -What 'Backup' -AllowSlash
    if ([bool]$Vhost -ne [bool]$ServerName) { throw 'Pass -Vhost and -ServerName together: the vhost file is named after the site''s ServerName.' }

    $variable = [ordered]@{
        root      = $Root
        source    = if ($Source) { $Source } else { '.' }
        stage     = $Staging
        backup    = $Backup
        items     = $Item -join ' '
        no_backup = if ($NoBackup) { '1' } else { '' }
        items_key = Get-ItemSetKey -Root $Root -Backup $Backup
    }
    $vhostShell = ''
    $vhostInstall = ''
    $vhostReload = ''
    $vhostDrop = ''
    if ($Vhost) {
        $vhostVariable = Get-VhostVariable -Path (Get-VhostPath -Name $ServerName -What 'ServerName') -Vhost $Vhost -ServerName $ServerName
        foreach ($name in $vhostVariable.Keys) { $variable[$name] = $vhostVariable[$name] }
        $variable['reload_svc'] = 'apache2'
        $vhostShell = Get-VhostShell -Install
        $vhostInstall = 'vhost_install'
        $vhostReload = "if [ -n `"`$vhost_changed`" ]; then vhost_reload; fi`nvhost_done"
        $vhostDrop = 'if [ -n "$no_backup" ] && [ -n "$vhost_changed" ]; then rm -f "$vhost_live.old" "$vhost_live.rollback"; fi'
    }
    $begin = @'
src="$bundle/$source"
cd "$root" || { echo "Cannot enter $root." >&2; exit 2; }
# What this swap keeps between attempts and for Restore-RemoteItemSet, in the SSH user's own
# folder: how far this deploy got, and the items it added.
items_state="$HOME/.shared-deploy/items-$items_key"
items_progress="$items_state/progress"
items_new="$items_state/new"
mkdir -p "$items_state"
chmod 700 "$items_state"
swapped=
success=
vhost_changed=
# items_restored <token>: once the items are back, the vhost the run with that token changed
# goes back too, then -OnRestore runs.
items_restored() {
  if [ -n "${vhost:-}" ] && [ -f "$vhost_live.rollback" ] && record_of "$vhost_live.rollback" "$1"; then vhost_undo; fi
'@
    $restoredEnd = @'
  :
}
'@
    $resume = @'
# How far an earlier attempt of this same deploy got before it was cut off: swapped (the
# renames began), undoing (a failure after the swap was putting the previous items back) or
# done. Another deploy that got as far as its swap and was not done never finished: its
# previous items, and the vhost it changed, go back first, so this deploy keeps the items
# from before it.
items_was=
if [ -f "$items_progress" ]; then
  read -r items_token items_was < "$items_progress" || true
  if [ "$items_token" != "${token:-none}" ]; then
    case "$items_was" in
      swapped|undoing)
        echo "An earlier deploy of $root was cut off after its swap and never finished; putting its previous items back first."
        items_back
        items_restored "$items_token"
        rm -f "$items_progress"
        ;;
    esac
    items_was=
  fi
fi
if [ "$items_was" = done ]; then
  echo "This deploy already swapped its items into $root."
  exit 0
fi
if [ "$items_was" = undoing ]; then
  echo 'An earlier attempt of this deploy failed after its swap and was cut off while it put the previous items back; finishing that.' >&2
  items_back
  items_restored "${token:-none}"
  rm -f "$items_progress"
  rm -rf "$stage"
  exit 4
fi
# Carrying on after the swap, a failure puts the previous items back from the start.
if [ "$items_was" = swapped ]; then
  swapped=1
  echo "Carrying on after the swap, which this deploy's cut-off attempt began."
fi
finish() {
  rc=$?
  trap - EXIT
  if [ -n "$success" ]; then rm -rf "$stage"; exit 0; fi
  # A step that ends before it finished has failed, even through an exit 0 in a hook.
  if [ "$rc" -eq 0 ]; then rc=1; fi
  if [ -n "$swapped" ]; then
    printf '%s undoing\n' "${token:-none}" > "$items_progress"
    echo "The deploy failed (exit $rc); putting the previous items back from $backup." >&2
    items_back
    items_restored "${token:-none}"
    rm -f "$items_progress"
  else
    if [ -n "$vhost_changed" ]; then vhost_undo; fi
    echo "The deploy failed (exit $rc) before the swap; the live items were not touched." >&2
  fi
  rm -rf "$stage"
  exit "$rc"
}
trap finish EXIT
# Before the swap, every attempt starts from a fresh staging folder: the items are copied
# from the upload, which keeps them for a retry, and -Prepare runs on the copy.
if [ "$items_was" != swapped ]; then
rm -rf "$stage"
mkdir -p "$stage"
for p in $items; do
  if [ -e "$src/$p" ] || [ -L "$src/$p" ]; then cp -a "$src/$p" "$stage/$p"; fi
done
'@
    $check = @'
for p in $items; do
  if [ ! -e "$stage/$p" ] && [ ! -L "$stage/$p" ]; then echo "Missing from the new set: $p" >&2; exit 3; fi
done
fi
'@
    $swap = @'
# The items with no live copy are recorded before anything moves, then the swap is marked
# begun; a retry carries on with the items still in the staging folder.
if [ "$items_was" != swapped ]; then
  rm -rf "$backup"
  mkdir -p "$backup"
  printf 'run %s\n' "${token:-none}" > "$items_new"
  for p in $items; do
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then printf '%s\n' "$p" >> "$items_new"; fi
  done
  printf '%s swapped\n' "${token:-none}" > "$items_progress"
fi
swapped=1
for p in $items; do
  if [ -e "$stage/$p" ] || [ -L "$stage/$p" ]; then
    if [ -e "$p" ] || [ -L "$p" ]; then mv "$p" "$backup/$p"; fi
    mv "$stage/$p" "$p"
  fi
done
'@
    $finish = @'
success=1
printf '%s done\n' "${token:-none}" > "$items_progress"
if [ -n "$no_backup" ]; then rm -rf "$backup"; rm -f "$items_new"; fi
echo "Swapped the new items into $root."
'@
    # -OnRestore runs inside items_restored, once the items and the vhost are back.
    $step = Join-ShellScript -Variable $variable -Body @($vhostShell, (Get-ItemSetShell), $begin, $OnRestore, $restoredEnd, $resume, $Prepare, $check, $vhostInstall, $swap, $AfterSwap, $vhostReload, $finish, $vhostDrop)
    if ($AsStep) { return $step }
    Invoke-DeployBundle -Archive $Archive -Sha256 $Sha256 -ExpectedFileCount $ExpectedFileCount -Step $step -AsScript:$AsScript -Connection $Connection -NoRetry:$NoRetry
}

function Restore-RemoteItemSet {
    <#
    .SYNOPSIS
    Puts the items Switch-RemoteItemSet moved into its backup folder back, after a deploy that failed its smoke check.

    .DESCRIPTION
    The rollback Switch-RemoteItemSet's trap does, as a step of its own. Each item found
    in the backup folder replaces the live one, and an item the last deploy added, as its
    record lists, is removed; any other item stays as it is. With -ServerName, the vhost and
    the sites the deploy disabled go back as they were, if the deploy changed them, and
    Apache reloads, before -OnRestore. One connection.

    .PARAMETER Root
    The folder on the host holding the items.

    .PARAMETER Item
    The top-level entries to put back.

    .PARAMETER Backup
    The backup folder, relative to Root.

    .PARAMETER ServerName
    The ServerName given to Switch-RemoteItemSet -ServerName, whose vhost goes back.

    .PARAMETER OnRestore
    Shell run, from Root, after the items are back.

    .PARAMETER AsScript
    Return the shell block instead of running it, to join with others in Invoke-RemoteStep.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Restore-RemoteItemSet -Root '/var/www/example.com' -Item 'app', 'config', 'public' -OnRestore 'php artisan queue:restart'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Root,

        [Parameter(Mandatory)]
        [string[]]$Item,

        [string]$Backup = '.deploy-backup',

        [string]$ServerName,

        [string]$OnRestore,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    Assert-RemotePath -Value $Root -What 'Root'
    foreach ($name in $Item) { Assert-SafeRemoteName -Value $name -What 'Item' }
    Assert-SafeRemoteName -Value $Backup -What 'Backup' -AllowSlash
    $variable = [ordered]@{
        root      = $Root
        backup    = $Backup
        items     = $Item -join ' '
        items_key = Get-ItemSetKey -Root $Root -Backup $Backup
    }
    $vhostShell = ''
    $vhostRestore = ''
    if ($ServerName) {
        $vhostVariable = Get-VhostVariable -Path (Get-VhostPath -Name $ServerName -What 'ServerName')
        foreach ($name in $vhostVariable.Keys) { $variable[$name] = $vhostVariable[$name] }
        $variable['reload_svc'] = 'apache2'
        $vhostShell = Get-VhostShell
        $vhostRestore = 'vhost_restore'
    }
    $restore = @'
cd "$root" || { echo "Cannot enter $root." >&2; exit 2; }
items_new="$HOME/.shared-deploy/items-$items_key/new"
if [ ! -d "$backup" ]; then echo "No previous items at $root/$backup; nothing to roll back to." >&2; exit 3; fi
items_back
rm -f "$items_new"
'@
    $script = Join-ShellScript -Variable $variable -Body @($vhostShell, (Get-ItemSetShell), $restore, $vhostRestore, $OnRestore, 'echo "Put the previous items back in $root."')
    if ($AsScript) { return $script }
    Invoke-RemoteFlow -Connection $Connection -Script $script -NoRetry:$NoRetry -FailureMessage "Rolling the items in $Root back failed on the host"
}

#endregion

#region Python environments

function Install-PythonEnvironment {
    <#
    .SYNOPSIS
    Returns the shell, for Switch-RemoteDirectory's -BeforeSwap, that installs the exact Python the new folder names, builds or reuses its environment, links it as the folder's .venv, compiles the folder's bytecode, and removes environments nothing links to.

    .DESCRIPTION
    A Python service's code ships as a folder holding its version file (.python-version,
    an exact version such as 3.14.9) and its requirements file, every package pinned with
    its hashes; never an environment. This builds what that folder needs on the host, under
    -AppDir, before the swap, so a failure leaves the live folder untouched. It runs nothing
    itself: pass it as the swap's -BeforeSwap. In order:
      - uv must be at <AppDir>/bin/uv, put there by the project's host setup; the version
        file must name an exact version, and both files must be in the new folder;
      - that Python is installed with uv into <AppDir>/python, which does nothing when it
        is there already;
      - the environment is keyed by the SHA-256 of that version and the requirements file
        (line endings aside): <AppDir>/venvs/<key>. One that holds its completion marker is
        reused. Otherwise any partial one (a build cut off) is removed and the environment
        built in place, since a virtualenv can't be moved once built: uv venv on that
        Python, then uv pip install --require-hashes --no-build --compile-bytecode, which
        refuses a package whose hash doesn't match and one that has no wheel to install, so
        no package's build code runs on the host. The marker is written, and then the whole
        environment given to -Owner;
      - nothing under <AppDir>/python, cache or venvs is left writable by group or others:
        uv makes its lock files writable by every account, each time it runs;
      - the new folder's .venv becomes a link to it;
      - the folder's own bytecode is compiled with that Python (python -m compileall),
        which also refuses a file that doesn't parse, and what that writes takes the
        folder's owner: the running service can't write it under ProtectSystem=strict. With
        -Owner, this runs as that user (runuser), since the environment is theirs, so root
        never runs a Python the service's user could have changed; that user must be able to
        write the new folder, as it can when the swap gives it the same -Owner;
      - every environment that no folder links to is removed: the new folder's, the live
        one's and that of <Live>.old, still a rollback's target until the swap replaces it,
        all stay. A live folder that is a symlink (a release folder behind a current link)
        keeps the environment its .venv names.
    uv's cache sits in <AppDir>/cache. uv, its cache and the Python installs stay root's;
    files are copied from the cache rather than linked, so an environment shares no file
    with it. Everything runs under umask 022, so the service's user can read the Python.

    The block is a subshell: it reads $new and $live from the swap, and sets nothing the
    swap's later lines see. It exits 3 when something it needs is missing and 4 when the
    install fails, and the swap stops before anything live changes.

    .PARAMETER AppDir
    The service's folder on the host, such as /opt/example, holding bin/uv, python/,
    venvs/ and cache/ beside the live folder.

    .PARAMETER Owner
    user or user:group given each environment it builds, such as the service's own user
    (a bare user also names the group), and as whom the folder's bytecode is compiled.
    Without it they stay root's.

    .PARAMETER Requirements
    The requirements file inside the new folder; requirements.txt by default.

    .PARAMETER VersionFile
    The file inside the new folder naming the exact Python; .python-version by default.

    .EXAMPLE
    Switch-RemoteDirectory -AsStep -Live '/opt/example/current' -Owner 'example' `
        -BeforeSwap (Install-PythonEnvironment -AppDir '/opt/example' -Owner 'example')
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$AppDir,

        [string]$Owner,

        [string]$Requirements = 'requirements.txt',

        [string]$VersionFile = '.python-version'
    )
    Assert-RemotePath -Value $AppDir -What 'AppDir'
    if (-not $AppDir.StartsWith('/')) { throw "AppDir '$AppDir' must be an absolute path." }
    $AppDir = $AppDir.TrimEnd('/')
    Assert-SafeRemoteName -Value $Requirements -What 'Requirements' -AllowSlash
    Assert-SafeRemoteName -Value $VersionFile -What 'VersionFile' -AllowSlash
    $user, $group = Split-Owner -Owner $Owner
    $variable = [ordered]@{
        py_app          = $AppDir
        py_owner        = $user
        py_group        = $group
        py_requirements = $Requirements
        py_version_file = $VersionFile
    }
    $body = @'
umask 022
py_uv="$py_app/bin/uv"
export UV_PYTHON_INSTALL_DIR="$py_app/python" UV_CACHE_DIR="$py_app/cache" UV_LINK_MODE=copy UV_NO_CONFIG=1
if [ ! -x "$py_uv" ]; then echo "uv is not at $py_uv, where the host setup puts it; nothing was changed." >&2; exit 3; fi
if [ -n "$py_owner" ] && ! command -v runuser >/dev/null; then echo "runuser is not installed on the host, so the bytecode cannot be compiled as $py_owner; nothing was changed." >&2; exit 3; fi
for f in "$py_version_file" "$py_requirements"; do
  if [ ! -f "$new/$f" ]; then echo "The new folder has no $f; nothing was changed." >&2; exit 3; fi
done
py_version=$(tr -d '[:space:]' < "$new/$py_version_file")
if ! printf '%s' "$py_version" | grep -Eqx '[0-9]+\.[0-9]+\.[0-9]+'; then
  echo "$py_version_file names '$py_version', not an exact Python such as 3.14.9; nothing was changed." >&2
  exit 3
fi
"$py_uv" python install --quiet --no-bin "$py_version"
py_key=$({ printf 'python %s\n' "$py_version"; tr -d '\r' < "$new/$py_requirements"; } | sha256sum | cut -c 1-16)
py_env="$py_app/venvs/$py_key"
py_mark="$py_env/.shared-deploy-complete"
if [ -f "$py_mark" ]; then
  echo "Reusing Python environment $py_key (Python $py_version)."
else
  # A folder without the marker is a build that was cut off. The environment is built by root
  # from nothing, so the Python that installs into it is root's until it is handed over.
  rm -rf "$py_env"
  mkdir -p "$py_app/venvs"
  echo "Building Python environment $py_key (Python $py_version)..."
  "$py_uv" venv --quiet --managed-python --no-python-downloads --python "$py_version" "$py_env"
  if ! "$py_uv" pip install --quiet --require-hashes --no-build --compile-bytecode --python "$py_env/bin/python" -r "$new/$py_requirements"; then
    rm -rf "$py_env"
    echo "Installing $py_requirements failed, so the live folder is untouched." >&2
    exit 4
  fi
  touch "$py_mark"
  if [ -n "$py_owner" ]; then chown -R "$py_owner:$py_group" "$py_env"; fi
fi
# uv makes its lock files writable by every account, in the Python installs, its cache and each
# environment it builds, so whatever it left open there is closed.
for py_tree in "$py_app/python" "$py_app/cache" "$py_app/venvs"; do
  if [ -d "$py_tree" ]; then find "$py_tree" ! -type l -perm /022 -exec chmod go-w {} +; fi
done
rm -rf "$new/.venv"
ln -s "$py_env" "$new/.venv"
chown -h --reference="$new" "$new/.venv"
# An environment -Owner holds is run as that user, never as root.
py_run() {
  if [ -n "$py_owner" ]; then runuser -u "$py_owner" -g "$py_group" -- "$@"; else "$@"; fi
}
if ! py_run "$py_env/bin/python" -m compileall -q "$new" >&2; then
  echo "The new folder's Python does not compile${py_owner:+ as $py_owner}, so the live folder is untouched." >&2
  exit 4
fi
find "$new" -name __pycache__ -type d -exec chown -R --reference="$new" {} +
# Environments no folder links to: not the new one, the live one, or the previous one kept
# beside it, which stays a rollback's target until this swap replaces it.
py_keep_live=$(readlink -f "$live/.venv" 2>/dev/null || true)
py_keep_old=$(readlink -f "$live.old/.venv" 2>/dev/null || true)
py_keep_new=$(readlink -f "$new/.venv")
for py_dir in "$py_app"/venvs/*; do
  if [ ! -d "$py_dir" ]; then continue; fi
  py_real=$(readlink -f "$py_dir")
  if [ "$py_real" != "$py_keep_live" ] && [ "$py_real" != "$py_keep_old" ] && [ "$py_real" != "$py_keep_new" ]; then
    rm -rf "$py_dir"
    echo "Removed Python environment ${py_dir##*/}, which no folder uses."
  fi
done
echo "Linked $new/.venv to Python environment $py_key."
'@
    Join-ShellScript -Variable $variable -Body @($body)
}

#endregion

#region Database snapshots

function Backup-RemoteDatabase {
    <#
    .SYNOPSIS
    Returns the shell block that snapshots a site's SQLite database to Install-ServiceBinary's standard, for a step's hook; later lines of the step find the snapshot and the command that puts it back in shell variables.

    .DESCRIPTION
    The snapshot before the migrations that PHP sites take for themselves, since they are
    not services, made to the standard
    Install-ServiceBinary -Database keeps, with the same shell underneath. It runs nothing
    itself: embed the block in a step's hook, such as Switch-RemoteItemSet's -Prepare or
    -AfterSwap, ahead of the migrations, with Format-RemoteScript or by joining strings.

    The block is plain shell, not a subshell, so the variables it sets are there for the
    lines after it in the same step:
      - $snapshot: the snapshot just written, or empty when there is no database file yet
        (a first deploy), which is said and is not a failure;
      - $snapshot_db: the database it snapshotted, as an absolute path;
      - $snapshot_restore: the command that puts the snapshot back, or empty with no
        snapshot: rm -f <db>-wal <db>-shm && gunzip -c <snapshot> > <db>, wrapped in
        systemctl stop and start of -Service when given. It writes the database file in
        place, which keeps its owner and mode. Print it in the step's failure message.
    The shell functions snapshot_put_back and snapshot_list come with it, so
    snapshot_put_back "$snapshot" "$snapshot_db" puts the snapshot back there and then.
    Everything else it sets starts with snapshot_. It sets no trap and no shell option, and
    puts the umask back after its own work.

    In order: the database path is made absolute (a relative one is taken from the current
    folder, which is Root in Switch-RemoteItemSet's hooks); a database that is a symbolic
    link is refused; sqlite3 and gzip, and runuser when the snapshot is made as another
    user, must be installed, and that user must be able to write the snapshot's folder;
    then the standard, under umask 077 so each snapshot is 0600: sqlite3 .backup to
    <snapshot without .gz>.partial, PRAGMA integrity_check, gzip to <snapshot>.partial,
    gzip -t, and the rename to <SnapshotPrefix><yyyyMMdd-HHmmss><SnapshotSuffix>.gz, the
    time the block was made, in UTC. Everything that writes beside the database runs as
    -Owner, or else as the database file's own user (runuser), so the files there keep its
    owner. Then the newest -Keep snapshots stay, across both forms: the .gz names, and the
    same names without .gz, so the uncompressed copies a site took before age out. Only
    names of exactly that form are counted, so nothing else matching the prefix is touched.

    The name comes from the time the block was made, so a retry of the same deploy after a
    dropped connection names the same snapshot: when it is there already, whole, it is
    kept as the database before the deploy, never taken again over a database the cut-off
    attempt may have migrated.

    A failure says why and exits, so the step stops, and the step's own trap (such as
    Switch-RemoteItemSet's) puts its changes back: 3 when the database path is empty, holds
    a single quote or is a link, a tool is missing, or the snapshot's folder cannot be
    written; 4 when the snapshot fails its integrity check; otherwise the failing command's
    code. Its partial files are removed and the earlier snapshots stay as they are.

    The returned string also carries the note properties Database, Snapshot and Restore,
    the values those shell variables will have, for a failure message in the deploy script
    itself; they are known before the run only with -Database, and are empty with
    -DatabaseVariable.

    .PARAMETER Database
    The live SQLite database on the host, as an absolute path.

    .PARAMETER DatabaseVariable
    The name of a shell variable that holds the database's path when the block runs, for a
    path found on the host, such as DB_DATABASE in a Laravel site's .env. Set it in the
    lines before the block; if it is empty when the block runs, the block fails.

    .PARAMETER SnapshotPrefix
    The snapshot's path up to its time stamp. An absolute path is used as it is; a relative
    one is taken from the database's folder, such as .backups/example- for a .backups
    folder beside the database. By default <Database>.pre-, as for Install-ServiceBinary.

    .PARAMETER SnapshotSuffix
    What follows the time stamp, such as .db; .gz follows it.

    .PARAMETER Keep
    How many snapshots stay, across both forms; the module's three unless set.

    .PARAMETER Owner
    user or user:group to write the snapshot as, through runuser, such as www-data, so
    whatever is made in the database's folder stays that user's. The group is passed to
    runuser only when given. Without it, the snapshot is made as the database file's own
    user and group, read on the host.

    .PARAMETER Umask
    No longer used: the snapshot is always made under umask 077, and the umask in force
    before is put back after it. Still taken, so a script that passes it runs as before.

    .PARAMETER Service
    The systemd services that write to the database, stopped first and started again in
    the restore command. Without it, the command assumes the writers are stopped.

    .EXAMPLE
    # A Laravel site whose host .env names the database: the
    # snapshot in a .backups folder beside the database, five kept, its earlier
    # example-<yyyyMMdd-HHmmss>.db copies counted among them; then the migrations.
    $afterSwap = Format-RemoteScript -Value @{
        SNAPSHOT = Backup-RemoteDatabase -DatabaseVariable 'DB' -SnapshotPrefix '.backups/example-' -SnapshotSuffix '.db' -Keep 5
    } -Template @'
    DB=$(grep -E '^DB_DATABASE=' .env | head -n 1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//')
    __SNAPSHOT__
    if ! php artisan migrate --force --no-interaction; then
      echo 'The migrations failed.' >&2
      if [ -n "$snapshot" ]; then echo "To put the database back, with the site's writes stopped: $snapshot_restore" >&2; fi
      exit 5
    fi
    '@
    Switch-RemoteItemSet -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Root '/var/www/example.com' -Item 'app', 'config', 'public' -AfterSwap $afterSwap

    .EXAMPLE
    # A site whose database belongs to www-data: the snapshot made as
    # www-data under umask 077, beside the database as example.db.pre-<time>.gz, three kept,
    # before the swap; the migrations after it; the same command in the script's own message.
    $snapshot = Backup-RemoteDatabase -Database '/var/lib/example/db/example.db' -Owner 'www-data'
    $afterSwap = @'
    if ! runuser -u www-data -- php vendor/bin/phinx migrate; then
      echo "The migrations failed. To put the database back, with the site's writes stopped: $snapshot_restore" >&2
      exit 6
    fi
    '@
    $step = Switch-RemoteItemSet -AsStep -Root '/var/www/example.com' -Item 'api', 'vendor' -Prepare $snapshot -AfterSwap $afterSwap
    # ...and after a failed smoke check:
    throw "The database stays as the migrations left it. To put back $($snapshot.Snapshot), run on the host: $($snapshot.Restore)"
    #>
    [CmdletBinding(DefaultParameterSetName = 'Path')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory, ParameterSetName = 'Path')]
        [string]$Database,

        [Parameter(Mandatory, ParameterSetName = 'Variable')]
        [ValidatePattern('^[A-Za-z_][A-Za-z0-9_]*\z')]
        [string]$DatabaseVariable,

        [string]$SnapshotPrefix,

        [ValidatePattern('^[A-Za-z0-9._@-]*\z')]
        [string]$SnapshotSuffix = '',

        [ValidateRange(1, 1000)]
        [int]$Keep = $script:SnapshotKeep,

        [string]$Owner,

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$Umask,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$Service = @()
    )
    $byPath = $PSCmdlet.ParameterSetName -eq 'Path'
    if ($byPath) {
        Assert-RemotePath -Value $Database -What 'Database'
        if (-not $Database.StartsWith('/')) { throw "Database '$Database' must be an absolute path; use -DatabaseVariable for one found on the host." }
        if ($Database -match "'") { throw 'The database path cannot hold a single quote (it goes into the restore command).' }
    }
    if ($SnapshotPrefix) {
        if ($SnapshotPrefix.StartsWith('/')) {
            Assert-RemotePath -Value $SnapshotPrefix -What 'SnapshotPrefix'
        } else {
            Assert-SafeRemoteName -Value $SnapshotPrefix.TrimEnd('/') -What 'SnapshotPrefix' -AllowSlash
        }
        if ($SnapshotPrefix -match "'") { throw 'The snapshot path cannot hold a single quote (it goes into sqlite3 .backup).' }
    }
    $user, $group = Split-Owner -Owner $Owner -NoDefaultGroup
    if ($Umask) { Write-Verbose "-Umask $Umask is no longer used: the snapshot is always made under umask 077." }
    $stamp = [datetime]::UtcNow.ToString('yyyyMMdd-HHmmss', [cultureinfo]::InvariantCulture)

    $variable = [ordered]@{
        snapshot_prefix   = $SnapshotPrefix
        snapshot_suffix   = $SnapshotSuffix
        snapshot_stamp    = $stamp
        snapshot_keep     = "$Keep"
        snapshot_user     = $user
        snapshot_group    = $group
        snapshot_services = $Service -join ' '
        snapshot_from     = $DatabaseVariable
    }
    $lines = [System.Collections.Generic.List[string]]::new()
    $lines.Add("# Backup-RemoteDatabase: the database's snapshot; sets `$snapshot, `$snapshot_db and `$snapshot_restore.")
    $lines.Add((Get-SnapshotShell))
    $lines.Add(@'
# The restore command's paths, quoted only where the shell needs it.
snapshot_quote() {
  case "$1" in
    *[!A-Za-z0-9._/@:+,=-]*) printf "'%s'" "$1" ;;
    *) printf '%s' "$1" ;;
  esac
}
'@)
    $lines.Add($(if ($byPath) { "snapshot_db=$(ConvertTo-ShellLiteral -Value $Database)" } else { "snapshot_db=`"`${$($DatabaseVariable):-}`"" }))
    foreach ($name in $variable.Keys) { $lines.Add("$name=$(ConvertTo-ShellLiteral -Value $variable[$name])") }
    $lines.Add(@'
case "$snapshot_db" in
  '') echo "\$$snapshot_from names no database, so it cannot be snapshotted." >&2; exit 3 ;;
  /*) ;;
  *) snapshot_db="$(pwd)/$snapshot_db" ;;
esac
case "$snapshot_prefix" in
  '') snapshot_prefix="$snapshot_db.pre-" ;;
  /*) ;;
  *) snapshot_prefix="$(dirname "$snapshot_db")/$snapshot_prefix" ;;
esac
snapshot="$snapshot_prefix$snapshot_stamp$snapshot_suffix.gz"
snapshot_restore=
case "$snapshot_db$snapshot" in
  *\'*) echo "The database or snapshot path holds a single quote, so it cannot be snapshotted: $snapshot" >&2; exit 3 ;;
esac
if [ -L "$snapshot_db" ]; then echo "$snapshot_db is a symbolic link, so it is not snapshotted." >&2; exit 3; fi
if [ ! -f "$snapshot_db" ]; then
  echo "No database at $snapshot_db yet, so there is nothing to snapshot."
  snapshot=
else
  # Made as -Owner, or else as the database file's own user, so what is made beside it
  # stays theirs.
  if [ -z "$snapshot_user" ]; then snapshot_owner "$snapshot_db"; fi
  if [ -n "$snapshot_user" ] && [ "$snapshot_user" = "$(id -un)" ]; then snapshot_user=; snapshot_group=; fi
  for snapshot_t in sqlite3 gzip ${snapshot_user:+runuser}; do
    if ! command -v "$snapshot_t" >/dev/null 2>&1; then echo "$snapshot_t is not installed on the host, so the database cannot be snapshotted." >&2; exit 3; fi
  done
  snapshot_umask_was=$(umask)
  umask 077
  if ! { snapshot_as mkdir -p "$(dirname "$snapshot")" && snapshot_as test -w "$(dirname "$snapshot")"; }; then
    echo "${snapshot_user:-$(id -un)} cannot write $(dirname "$snapshot"), where the snapshot of $snapshot_db goes." >&2
    exit 3
  fi
  if [ -f "$snapshot" ] && [ ! -L "$snapshot" ]; then
    # Only a retry of this same deploy names it again: the snapshot it took is kept.
    echo "Keeping $snapshot, which this deploy's cut-off attempt took."
  else
    snapshot_take "$snapshot_db" "$snapshot" "$snapshot_prefix" "$snapshot_suffix" "$snapshot_keep" 'the step stops here' || exit
  fi
  umask "$snapshot_umask_was"
  snapshot_restore="rm -f $(snapshot_quote "$snapshot_db-wal") $(snapshot_quote "$snapshot_db-shm") && gunzip -c $(snapshot_quote "$snapshot") > $(snapshot_quote "$snapshot_db")"
  if [ -n "$snapshot_services" ]; then snapshot_restore="systemctl stop $snapshot_services && $snapshot_restore && systemctl start $snapshot_services"; fi
fi
# Whatever runs after this in the step runs as itself again.
snapshot_user=
snapshot_group=
'@)
    $block = ($lines -join "`n") -replace "`r", ''

    $known = [ordered]@{ Database = $null; Snapshot = $null; Restore = $null }
    if ($byPath) {
        $prefix = if (-not $SnapshotPrefix) {
            "$Database.pre-"
        } elseif ($SnapshotPrefix.StartsWith('/')) {
            $SnapshotPrefix
        } else {
            ($Database -replace '/[^/]*$', '') + '/' + $SnapshotPrefix
        }
        $quote = { param([string]$Path) if ($Path -cmatch '[^A-Za-z0-9._/@:+,=-]') { "'$Path'" } else { $Path } }
        $known.Database = $Database
        $known.Snapshot = "$prefix$stamp$SnapshotSuffix.gz"
        $known.Restore = 'rm -f {0} {1} && gunzip -c {2} > {3}' -f (& $quote "$Database-wal"), (& $quote "$Database-shm"), (& $quote $known.Snapshot), (& $quote $Database)
        if ($Service) { $known.Restore = "systemctl stop $($Service -join ' ') && $($known.Restore) && systemctl start $($Service -join ' ')" }
    }
    Add-Member -InputObject $block -NotePropertyMembers $known -PassThru
}

#endregion

#region Plugin publishing

function Export-PluginRepository {
    <#
    .SYNOPSIS
    Lays out a Dalamud plugin repository folder locally: the package, its files and the repo index, with the versions checked and the download links cache-busted.

    .DESCRIPTION
    The local half of plugin publishing. It reads the version DalamudPackager built into
    the manifest, and refuses to go on unless the repo index carries the same version,
    since Dalamud refuses an update whose package does not match its index. The index is
    the project's own file (a pluginmaster.json), the built manifest itself (for a server
    that reads it), or written from the built manifest with download and icon links (a
    repo.json). Download links to the package get ?v=<version>, so an edge cache serves
    each release under a new address.

    The result's Path goes into the deploy archive (Compress-DeployArchive), and its Version
    to Publish-PluginRepository, which also checks it is higher than the one published.

    .PARAMETER Manifest
    The built manifest DalamudPackager wrote beside latest.zip, such as bin/Release/Example/Example.json.

    .PARAMETER File
    An ordered dictionary of the repository's files: each key its path in the repository
    (such as Example/latest.zip, icon.png, .htaccess), each value the local file.

    .PARAMETER IndexPath
    The index's path in the repository: pluginmaster.json, repo.json, or the manifest's own
    name.

    .PARAMETER IndexSource
    The project's own index file to publish. Its AssemblyVersion must equal the built one.

    .PARAMETER BaseUrl
    With no -IndexSource: the public address of the repository folder, for the index's
    download and icon links. It comes from the project, never from this module.

    .PARAMETER PackagePath
    The package's path in the repository; by default the .zip in -File.

    .PARAMETER IconPath
    With -BaseUrl: the icon's path in the repository, for IconUrl.

    .PARAMETER Destination
    The local folder to lay out; by default a new one in the temp folder.

    .EXAMPLE
    $repo = Export-PluginRepository -Manifest $built -IndexPath 'pluginmaster.json' -IndexSource (Join-Path $repoRoot 'pluginmaster.json') `
        -File ([ordered]@{ 'Example/latest.zip' = $zip; '.htaccess' = $htaccess })
    #>
    [CmdletBinding(DefaultParameterSetName = 'Index')]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Manifest,

        [Parameter(Mandatory)]
        [System.Collections.IDictionary]$File,

        [Parameter(Mandatory)]
        [string]$IndexPath,

        [Parameter(Mandatory, ParameterSetName = 'Index')]
        [string]$IndexSource,

        [Parameter(Mandatory, ParameterSetName = 'Generate')]
        [string]$BaseUrl,

        [string]$PackagePath,

        [Parameter(ParameterSetName = 'Generate')]
        [string]$IconPath,

        [string]$Destination
    )
    if (-not (Test-Path -LiteralPath $Manifest)) { throw "Not built: $Manifest" }
    $manifestText = Get-Content -LiteralPath $Manifest -Raw
    $version = Get-AssemblyVersion -Text $manifestText
    if ($version -notmatch '^\d+(\.\d+){1,3}\z') { throw "The built manifest has no usable AssemblyVersion: '$version' ($Manifest)." }
    Assert-SafeRemoteName -Value $IndexPath -What 'IndexPath' -AllowSlash
    foreach ($name in $File.Keys) {
        Assert-SafeRemoteName -Value $name -What 'Repository path' -AllowSlash
        if (-not (Test-Path -LiteralPath ([string]$File[$name]))) { throw "Not found: $($File[$name]) (for $name)." }
    }
    if ($File.Contains($IndexPath)) { throw "$IndexPath is written from the index; leave it out of -File." }
    if (-not $PackagePath) { $PackagePath = @($File.Keys | Where-Object { $_ -like '*.zip' })[0] }
    if (-not $PackagePath -or -not $File.Contains($PackagePath)) { throw 'Name the plugin package (.zip) in -File, or pass -PackagePath.' }
    $packageLeaf = ($PackagePath -split '/')[-1]

    if ($PSCmdlet.ParameterSetName -eq 'Index') {
        if (-not (Test-Path -LiteralPath $IndexSource)) { throw "Index not found: $IndexSource" }
        $index = Get-Content -LiteralPath $IndexSource -Raw
        $indexVersion = Get-AssemblyVersion -Text $index
        if ($indexVersion -ne $version) {
            throw "Version mismatch: the built package is $version but $(Split-Path -Path $IndexSource -Leaf) says '$indexVersion'. Set its AssemblyVersion (and LastUpdate) to $version, then re-run."
        }
        $index = [regex]::Replace($index, ([regex]::Escape($packageLeaf) + '(\?v=[^"\s]*)?'), "${packageLeaf}?v=$version")
    } else {
        if ($IconPath -and -not $File.Contains($IconPath)) { throw "-IconPath $IconPath is not in -File." }
        $entry = $manifestText | ConvertFrom-Json
        $base = $BaseUrl.TrimEnd('/')
        $packageUrl = "$base/$PackagePath`?v=$version"
        foreach ($link in 'DownloadLinkInstall', 'DownloadLinkUpdate', 'DownloadLinkTesting') {
            $entry | Add-Member -NotePropertyName $link -NotePropertyValue $packageUrl -Force
        }
        if ($IconPath) { $entry | Add-Member -NotePropertyName 'IconUrl' -NotePropertyValue "$base/$IconPath" -Force }
        $index = ConvertTo-Json -InputObject @($entry) -Depth 12
    }

    if (-not $Destination) {
        $Destination = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath ('plugin-repo-{0}' -f [guid]::NewGuid())
    }
    if (Test-Path -LiteralPath $Destination) { Remove-Item -LiteralPath $Destination -Recurse -Force }
    $null = New-Item -ItemType Directory -Path $Destination
    foreach ($name in @($File.Keys) + @($IndexPath)) {
        $to = Join-Path -Path $Destination -ChildPath $name
        $parent = Split-Path -Path $to -Parent
        if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        if ($name -eq $IndexPath) {
            [System.IO.File]::WriteAllText($to, $index)
        } else {
            Copy-Item -LiteralPath ([string]$File[$name]) -Destination $to
        }
    }
    Write-Ok "Plugin repository laid out: v$version, $($File.Count + 1) files"
    [pscustomobject]@{
        Path      = $Destination
        Version   = $version
        IndexPath = $IndexPath
    }
}

function Publish-PluginRepository {
    <#
    .SYNOPSIS
    From the checked upload: refuse a plugin version that is not higher than the published one, then swap the repository folder into place.

    .DESCRIPTION
    The host half of plugin publishing. Before anything changes it reads the version in the
    uploaded index, which must equal -Version, and the version in the live index, which
    -Version must be higher than, since Dalamud updates to nothing else. A first publish,
    with nothing live yet, passes. Then the whole repository folder swaps in as
    Switch-RemoteDirectory does, keeping the previous as <Live>.old, so no file is ever
    written straight onto a live one. A retry after a dropped connection carries on as
    Switch-RemoteDirectory's does: once the cut-off attempt's swap has happened, the
    version checks are not made again, since the live index already holds the new version.

    Swapping the whole folder replaces everything in it: check before the first run that
    the live folder holds only this plugin's files.

    .PARAMETER Live
    The live repository folder, such as /var/www/example.com/plugin.

    .PARAMETER Version
    The version being published (Export-PluginRepository returns it).

    .PARAMETER IndexPath
    The index's path in the repository, read in both the upload and the live folder.

    .PARAMETER Item
    The repository folder inside the upload; by default Live's own name.

    .PARAMETER Owner
    user or user:group given the new folder, such as the user of a service that reads it.

    .PARAMETER AfterSwap
    Shell run after the swap, such as a check that the server now lists the version; a failure swaps back.

    .PARAMETER NoBackup
    Remove <Live>.old once the swap is done, keeping no previous plugin folder.

    .PARAMETER Archive
    The uploaded archive, when this runs on its own rather than as one step of Invoke-DeployBundle.

    .PARAMETER Sha256
    The archive's SHA-256.

    .PARAMETER ExpectedFileCount
    How many files the archive holds.

    .PARAMETER AsStep
    Return the step for Invoke-DeployBundle instead of running it.

    .PARAMETER AsScript
    Return the whole remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Publish-PluginRepository -Archive 'plugin-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Live '/var/www/example.com/plugins' -Version $repo.Version -IndexPath 'pluginmaster.json'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Archive')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Live,

        [Parameter(Mandatory)]
        [ValidatePattern('^\d+(\.\d+){1,3}\z')]
        [string]$Version,

        [Parameter(Mandatory)]
        [string]$IndexPath,

        [string]$Item,

        [string]$Owner,

        [string]$AfterSwap,

        [switch]$NoBackup,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [string]$Archive,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(ParameterSetName = 'Step')]
        [switch]$AsStep,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$AsScript,

        [Parameter(ParameterSetName = 'Archive')]
        [object]$Connection,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$NoRetry
    )
    Assert-SafeRemoteName -Value $IndexPath -What 'IndexPath' -AllowSlash
    $check = @'
read_version() { sed -n 's/.*"AssemblyVersion"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$1" 2>/dev/null | head -n 1; }
uploaded=$(read_version "$from/$index")
if [ "$uploaded" != "$version" ]; then echo "The uploaded $index says '$uploaded', not $version; nothing was changed." >&2; exit 3; fi
published=$(read_version "$live/$index")
if [ -n "$published" ] && [ "$(printf '%s\n%s\n' "$published" "$version" | sort -V | tail -n 1)" = "$published" ]; then
  echo "Version $version is not higher than the published $published, and Dalamud updates to nothing else. Raise the plugin's version; nothing was changed." >&2
  exit 3
fi
echo "Publishing $version (published now: ${published:-none})."
'@
    $swap = @{
        Live          = $Live
        Item          = $Item
        File          = @{}
        Owner         = $Owner
        AfterSwap     = $AfterSwap
        NoBackup      = $NoBackup
        ExtraVariable = [ordered]@{ index = $IndexPath; version = $Version }
        Check         = $check
    }
    $step = Get-DirectorySwapStep @swap
    if ($AsStep) { return $step }
    Invoke-DeployBundle -Archive $Archive -Sha256 $Sha256 -ExpectedFileCount $ExpectedFileCount -Step $step -AsScript:$AsScript -Connection $Connection -NoRetry:$NoRetry
}

#endregion

#region Cron files and worker units

function Install-HostConfig {
    <#
    .SYNOPSIS
    From the checked upload: install a site's PHP-FPM pool, cron file and units where they differ, restart its workers, check them, and put everything back if anything fails.

    .DESCRIPTION
    For what a site runs beside its code that is not a binary: its PHP-FPM pool, which runs
    its PHP as an account of the site's own, its cron file in /etc/cron.d, and the systemd units of a worker or service that runs the site's own
    code, such as a PHP queue worker (ExecStart=/usr/bin/php artisan queue:work), a timer
    that runs one of its scripts, or a Python web service run by gunicorn from the swapped
    folder. A service with a binary of its own uses Install-ServiceBinary instead.
    In order:
      - checks before anything changes: each file is in the upload; the cron file has only
        comments, NAME=value lines and jobs (five time fields or an @keyword, a user, a
        command), and every user it names exists; with -HealthUrl, curl is installed and
        the URL can be built; the pool file holds the one pool [<Name>], whose user and group
        exist, whose user is neither root nor www-data nor another pool's, and whose socket no
        other pool listens on, whichever PHP runs it; and PHP-FPM has opcache.validate_permission
        on, without which its pools' shared cache gives one site's account another site's cached
        files, whatever their modes; for a site whose pool another PHP runs, that PHP-FPM's
        config passes php-fpm -t, and -PhpVersion's starts with the host. A site with its pool
        in two PHPs' folders is refused, both named;
      - each file is made LF-only with a trailing newline, then compared with the live
        copy (cmp); one that differs is installed (root:root, 644 for the cron file,
        -UnitMode for units), made beside the live copy and renamed in, its previous copy
        kept in /var/lib/shared-deploy/<Name>;
      - if the pool changed, php-fpm -t must pass, then PHP-FPM reloads; either way it must be
        active and listening on the pool's socket within ten seconds, and after a reload for a
        second on end;
      - if another PHP runs the site's pool, the pool moves: after that php-fpm -t, the old copy
        is taken away and the old PHP-FPM reloads (one left with no pool is stopped), and the
        new one reloads once the old one has let go of the socket, waiting up to 30 seconds for
        that. The site answers 503 in between, for less than a second;
      - if a unit changed, systemd reloads; a new timer, path or socket unit is enabled and
        started, a changed one restarted if it runs, and a new -Service enabled;
      - each -Service restarts, systemd's start limit cleared first, so the worker runs the
        code now in place, and must be active after -SettleSeconds; with -HealthUrl, the
        URL must answer within -HealthTimeoutSeconds, by the clock, instead of the wait,
        fetched once a second (and given up early once the first service has failed for
        good), and every -Service must then be active;
      - on any failure, every file goes back as it was (a new unit stopped, disabled and
        removed), systemd and PHP-FPM reload (a moved pool goes back to its old PHP, the new one
        letting go of the socket first), each -Service that was running before restarts and the
        others stop, and the step fails.
    Each change is written to /var/lib/shared-deploy/<Name>/rollback before it is made, and
    the record is marked done once the step has finished, so a retry after a dropped
    connection undoes a cut-off attempt first, as does the next deploy when it finds a run
    that never finished, and Restore-HostConfig puts the files back after a failed smoke
    check. The workers that ran before the deploy are noted beside the record and kept, so a
    failed retry, even one after the step had finished, starts again only those. The step
    holds the record's lock (/var/lib/shared-deploy/<Name>/lock) for its run, waiting up to 30
    minutes for another, as Restore-HostConfig does. A deploy that changes nothing restarts
    the workers and leaves the files alone.

    Run it as -AfterSwap of the swap that ships the site's code (Switch-RemoteItemSet or
    Switch-RemoteDirectory), so the workers restart on the new code and a failure here
    also swaps the code back; give that swap -OnRestore with the workers' restart, so
    they run the old code again once it is back. Apache reloads the swap's -Vhost only after
    this step, so a vhost that names the pool's socket never goes live before the pool
    listens on it. The restart here, on a failure, runs on
    the new code, since the swap puts the old code back only after this step: so -OnRestore
    restarts every worker that should run, after systemctl reset-failed, rather than
    try-restart, which skips a worker that crashed.

    .PARAMETER Name
    The site's short name, which names the state folder /var/lib/shared-deploy/<Name>.

    .PARAMETER CronFile
    The site's cron file inside the upload, installed as /etc/cron.d/<CronName>.

    .PARAMETER CronName
    The cron file's name in /etc/cron.d: letters, digits, - and _ only, since cron skips
    any other name. By default -Name.

    .PARAMETER PhpPool
    The site's PHP-FPM pool file inside the upload, installed as
    /etc/php/<PhpVersion>/fpm/pool.d/<Name>.conf. It holds the one pool [<Name>], with a
    user of the site's own and a socket of its own.

    .PARAMETER PhpVersion
    The PHP whose FPM runs the pool, such as 8.5. Goes with -PhpPool. Another version than the
    live pool's moves the site to it.

    .PARAMETER Unit
    Systemd unit files inside the upload, each installed as /etc/systemd/system/<its name>.

    .PARAMETER UnitMode
    The units' mode: 600 for a unit that holds a secret.

    .PARAMETER Service
    The services restarted and checked once the files are in: the workers.

    .PARAMETER SettleSeconds
    How long to wait before the is-active check; 2 by default. Not used with -HealthUrl.

    .PARAMETER HealthUrl
    A URL fetched on the host (curl -fs, two seconds each) once a second after the restart
    until it answers, such as the first -Service's /healthz. Parts in braces, such as
    http://{EXAMPLE_ADDR}/healthz, are read from -EnvFile on the host.

    .PARAMETER EnvFile
    The service's env file on the host, for -HealthUrl's {NAME} parts.

    .PARAMETER HealthDefault
    Values for -HealthUrl's {NAME} parts the env file does not set.

    .PARAMETER HealthTimeoutSeconds
    How long -HealthUrl may take to answer; 60 by default, room for an app that loads a
    model or a large index at start. Only a failing check waits that long.

    .PARAMETER NoBackup
    Remove the previous copies and the rollback record once the step succeeds.
    Restore-HostConfig then has nothing to go back to.

    .PARAMETER Archive
    The uploaded archive, when this runs on its own rather than as one step of Invoke-DeployBundle.

    .PARAMETER Sha256
    The archive's SHA-256.

    .PARAMETER ExpectedFileCount
    How many files the archive holds.

    .PARAMETER AsStep
    Return the step for Invoke-DeployBundle, or for a swap's -AfterSwap, instead of running it.

    .PARAMETER AsScript
    Return the whole remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $config = Install-HostConfig -AsStep -Name 'example' -CronFile 'deploy/example.cron' `
        -Unit 'deploy/example-queue.service' -Service 'example-queue'
    Switch-RemoteItemSet -AsStep -Root '/var/www/example.com' -Item 'app', 'public', 'vendor' `
        -AfterSwap $config -OnRestore 'systemctl reset-failed example-queue; systemctl restart example-queue'

    .EXAMPLE
    # A PHP site's own pool and its cron file, whose jobs run as the same account.
    Install-HostConfig -AsStep -Name 'example' -PhpPool 'deploy/php-fpm.conf' -PhpVersion '8.5' -CronFile 'deploy/example.cron'

    .EXAMPLE
    # A Python web service's unit, its /healthz awaited after the restart.
    Install-HostConfig -AsStep -Name 'example' -Unit 'example.service' -Service 'example' `
        -HealthUrl 'http://127.0.0.1:8000/healthz'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Archive')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*\z', Options = 'None')]
        [string]$Name,

        [string]$CronFile,

        [ValidatePattern('^[A-Za-z0-9_-]+\z')]
        [string]$CronName,

        [string]$PhpPool,

        [ValidatePattern('^[0-9]+\.[0-9]+\z')]
        [string]$PhpVersion,

        [string[]]$Unit = @(),

        [ValidatePattern('^[0-7]{3,4}\z')]
        [string]$UnitMode = '644',

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$Service = @(),

        [ValidateRange(0, 3600)]
        [int]$SettleSeconds = 2,

        [string]$HealthUrl,

        [string]$EnvFile,

        [System.Collections.IDictionary]$HealthDefault = @{},

        [ValidateRange(1, 3600)]
        [int]$HealthTimeoutSeconds = 60,

        [switch]$NoBackup,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [string]$Archive,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidatePattern('^[0-9a-fA-F]{64}\z')]
        [string]$Sha256,

        [Parameter(Mandatory, ParameterSetName = 'Archive')]
        [ValidateRange(1, [int]::MaxValue)]
        [int]$ExpectedFileCount,

        [Parameter(ParameterSetName = 'Step')]
        [switch]$AsStep,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$AsScript,

        [Parameter(ParameterSetName = 'Archive')]
        [object]$Connection,

        [Parameter(ParameterSetName = 'Archive')]
        [switch]$NoRetry
    )
    if (-not $CronFile -and -not $PhpPool -and -not $Unit -and -not $Service) { throw 'Nothing to install: pass -CronFile, -PhpPool, -Unit or -Service.' }
    if ([bool]$PhpPool -ne [bool]$PhpVersion) { throw 'Pass -PhpPool and -PhpVersion together: the pool goes in that PHP''s pool.d.' }
    if ($PhpPool) { Assert-SafeRemoteName -Value $PhpPool -What 'PhpPool' -AllowSlash }
    $Service = @($Service | ForEach-Object { $_ -replace '\.service$', '' })
    if ($CronFile) { Assert-SafeRemoteName -Value $CronFile -What 'CronFile' -AllowSlash }
    if (-not $CronName) { $CronName = $Name }
    foreach ($path in $Unit) {
        Assert-SafeRemoteName -Value $path -What 'Unit' -AllowSlash
        if (($path -split '/')[-1] -notmatch '\.(service|timer|path|socket|target)$') { throw "Unit '$path' must be a .service, .timer, .path, .socket or .target file." }
    }
    $unitNames = @($Unit | ForEach-Object { ($_ -split '/')[-1] })
    if (@($unitNames | Select-Object -Unique).Count -ne $unitNames.Count) { throw 'Two -Unit files have the same name.' }
    if ($HealthUrl -and -not $Service) { throw '-HealthUrl checks the first -Service, so it needs one.' }
    if ($EnvFile) { Assert-RemotePath -Value $EnvFile -What 'EnvFile' }

    $variable = [ordered]@{
        cfg_state     = "/var/lib/shared-deploy/$Name"
        cfg_record    = "/var/lib/shared-deploy/$Name/rollback"
        cfg_cron      = $CronFile
        cfg_cron_live = "/etc/cron.d/$CronName"
        cfg_pool      = $PhpPool
        cfg_pool_name = $Name
        cfg_php       = $PhpVersion
        cfg_units     = $Unit -join ' '
        cfg_unit_mode = $UnitMode
        cfg_services  = $Service -join ' '
        cfg_settle    = "$SettleSeconds"
        cfg_no_backup = if ($NoBackup) { '1' } else { '' }
        env_file      = $EnvFile
        health_wait   = "$HealthTimeoutSeconds"
    }
    $health = ConvertTo-HealthScript -Template $HealthUrl -Default $HealthDefault -EnvFile $EnvFile
    $check = @'
for f in $cfg_cron $cfg_pool $cfg_units; do
  if [ ! -f "$bundle/$f" ]; then echo "The upload has no $f; nothing was changed." >&2; exit 3; fi
done
if [ -n "$health" ] && ! command -v curl >/dev/null; then echo "curl is not installed on the host, so $health cannot be checked; nothing was changed." >&2; exit 3; fi
# One run at a time reads and changes the record: a retry, the next deploy, Restore-HostConfig.
cfg_lock 1800
cfg_work=$(mktemp -d)
if [ -n "$cfg_cron" ]; then
  tr -d '\r' < "$bundle/$cfg_cron" > "$cfg_work/cron"
  if [ -s "$cfg_work/cron" ] && [ -n "$(tail -c 1 "$cfg_work/cron")" ]; then echo >> "$cfg_work/cron"; fi
  # Each job line names its user: the sixth field, or the second after an @keyword.
  cfg_users=$(awk '
    /^[ \t]*(#|$)/ { next }
    /^[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*=/ { next }
    $1 ~ /^@/ { if (NF < 3) { print "BAD:" NR } else { print $2 }; next }
    { if (NF < 7) { print "BAD:" NR } else { print $6 } }' "$cfg_work/cron")
  cfg_bad=$(printf '%s\n' "$cfg_users" | sed -n 's/^BAD://p' | tr '\n' ' ')
  if [ -n "$cfg_bad" ]; then
    rm -rf "$cfg_work"
    echo "$cfg_cron has a line that is not a schedule, a user and a command (line $cfg_bad); nothing was changed." >&2
    exit 3
  fi
  for u in $(printf '%s\n' "$cfg_users" | sort -u); do
    if ! id -u "$u" >/dev/null 2>&1; then rm -rf "$cfg_work"; echo "$cfg_cron runs a job as $u, who does not exist on the host; nothing was changed." >&2; exit 3; fi
  done
fi
if [ -n "$cfg_pool" ]; then
  cfg_pools="/etc/php/$cfg_php/fpm/pool.d"
  cfg_pool_live="$cfg_pools/$cfg_pool_name.conf"
  cfg_fpm="php$cfg_php-fpm"
  # pool_refuse <why>: ends the step with nothing changed.
  pool_refuse() { rm -rf "$cfg_work"; echo "$*; nothing was changed." >&2; exit 3; }
  # pool_was: the site's pool in another PHP's pool.d, which this deploy moves to this PHP.
  pool_was() { for f in /etc/php/*/fpm/pool.d/"$cfg_pool_name.conf"; do if [ -f "$f" ] && [ "$f" != "$cfg_pool_live" ]; then echo "$f"; fi; done; }
  if [ ! -d "$cfg_pools" ] || ! command -v "php-fpm$cfg_php" >/dev/null; then pool_refuse "PHP-FPM $cfg_php is not installed on the host"; fi
  tr -d '\r' < "$bundle/$cfg_pool" > "$cfg_work/pool"
  if [ -s "$cfg_work/pool" ] && [ -n "$(tail -c 1 "$cfg_work/pool")" ]; then echo >> "$cfg_work/pool"; fi
  if [ "$(sed -n 's/^[[:space:]]*\[\(.*\)\][[:space:]]*$/\1/p' "$cfg_work/pool")" != "$cfg_pool_name" ]; then pool_refuse "$cfg_pool must hold the one pool [$cfg_pool_name]"; fi
  cfg_pool_user=$(pool_value "$cfg_work/pool" user)
  cfg_pool_group=$(pool_value "$cfg_work/pool" group)
  cfg_pool_listen=$(pool_value "$cfg_work/pool" listen)
  if [ -z "$cfg_pool_user" ] || ! id -u "$cfg_pool_user" >/dev/null 2>&1; then pool_refuse "$cfg_pool runs as ${cfg_pool_user:-no user}, who does not exist on the host"; fi
  if [ -n "$cfg_pool_group" ] && ! getent group "$cfg_pool_group" >/dev/null; then pool_refuse "$cfg_pool runs in the group $cfg_pool_group, which does not exist on the host"; fi
  if [ "$(id -u "$cfg_pool_user")" = 0 ] || [ "$cfg_pool_user" = www-data ]; then pool_refuse "$cfg_pool runs as $cfg_pool_user, and a site's pool runs as an account of its own"; fi
  case "$cfg_pool_listen" in /*) ;; *) pool_refuse "$cfg_pool must listen on a socket's full path" ;; esac
  for f in /etc/php/*/fpm/pool.d/*.conf; do
    if [ ! -f "$f" ] || [ "${f##*/}" = "$cfg_pool_name.conf" ]; then continue; fi
    if [ "$(pool_value "$f" user)" = "$cfg_pool_user" ]; then pool_refuse "$f runs as $cfg_pool_user too, and a site's pool runs as an account of its own"; fi
    if [ "$(pool_value "$f" listen)" = "$cfg_pool_listen" ]; then pool_refuse "$f listens on $cfg_pool_listen too"; fi
  done
  # The pools share one OPcache, which by default hands a cached file to any of them without
  # asking whether its account may read the file.
  if "php-fpm$cfg_php" -i 2>/dev/null | grep -q '^opcache.validate_permission => Off'; then
    pool_refuse "PHP-FPM $cfg_php has opcache.validate_permission off, so one site's account can read another's cached files. Turn it on, once for the host: echo 'opcache.validate_permission=1' > /etc/php/$cfg_php/fpm/conf.d/99-site-accounts.ini && systemctl restart $cfg_fpm"
  fi
  # A run cut off part way can leave the pool with both PHPs; the record says so, and
  # cfg_begin undoes it.
  cfg_pool_was=$(pool_was)
  if [ -n "$cfg_pool_was" ] && { [ ! -f "$cfg_record" ] || [ "$(record_state "$cfg_record")" = kept ]; }; then
    cfg_copies=$cfg_pool_was
    if [ -f "$cfg_pool_live" ]; then cfg_copies="$cfg_copies $cfg_pool_live"; fi
    if [ "$(printf '%s\n' $cfg_copies | wc -l)" -gt 1 ]; then
      cfg_in_use=none
      for f in $cfg_copies; do if fpm_holds "$(fpm_of "$f")" "$(pool_value "$f" listen)"; then cfg_in_use=$f; fi; done
      pool_refuse "The site's pool is in more than one PHP's folder, and only one PHP-FPM can listen on its socket:" $cfg_copies "In use: $cfg_in_use. Remove the others, restart the PHP-FPM of each, then deploy again"
    fi
    cfg_php_was=$(fpm_of "$cfg_pool_was")
    if systemctl is-active --quiet "php$cfg_php_was-fpm" && ! "php-fpm$cfg_php_was" -t >/dev/null 2>&1; then
      pool_refuse "PHP-FPM $cfg_php_was refuses its config as it stands (php-fpm$cfg_php_was -t), so it could not reload without the site's pool"
    fi
    if ! systemctl is-enabled --quiet "$cfg_fpm" 2>/dev/null; then pool_refuse "$cfg_fpm does not start with the host, so the site would be down after a reboot. Turn it on: systemctl enable --now $cfg_fpm"; fi
  fi
fi
for u in $cfg_units; do
  tr -d '\r' < "$bundle/$u" > "$cfg_work/$(basename "$u")"
done
trap 'rm -rf "$cfg_work"' EXIT
# A retry of this run, or a deploy after one that never finished, first undoes what that run
# changed. A record a finished deploy left, kept for Restore-HostConfig, goes with its
# copies: this run keeps its own.
cfg_begin
# The workers running before this deploy, which a failure starts again, are noted beside
# the record under the run's token, and kept once the run succeeds. A retry finds them as its
# earlier attempt left them, so it reads the note that attempt wrote; so does a deploy after
# one that never finished, whose note says what ran before it.
cfg_active="$cfg_state/active"
cfg_was_active=
cfg_noted=
if [ -f "$cfg_active" ]; then
  cfg_note_run=$(head -n 1 "$cfg_active")
  if [ "$cfg_note_run" = "run ${token:-none}" ] || { [ -n "$cfg_undid" ] && [ "$cfg_note_run" = "run $cfg_undid" ]; }; then
    cfg_noted=1
    cfg_was_active=$(sed -n 2p "$cfg_active")
  fi
fi
if [ -z "$cfg_noted" ]; then
  for s in $cfg_services; do
    if systemctl is-active --quiet "$s" 2>/dev/null; then cfg_was_active="$cfg_was_active $s"; fi
  done
fi
printf 'run %s\n%s\n' "${token:-none}" "$cfg_was_active" > "$cfg_active"
cfg_abort() {
  cfg_rc=$?
  if [ "$cfg_rc" -ne 0 ]; then
    echo "Putting the host config back (exit $cfg_rc)." >&2
    cfg_undo
    for s in $cfg_services; do
      case " $cfg_was_active " in
        *" $s "*) systemctl reset-failed "$s" 2>/dev/null || true; systemctl restart "$s" || true ;;
        *) systemctl stop "$s" 2>/dev/null || true ;;
      esac
    done
  fi
  rm -rf "$cfg_work"
  rm -f "$cfg_active"
  exit "$cfg_rc"
}
trap cfg_abort EXIT
'@
    $install = @'
cfg_changed_units=
cfg_new_units=
if [ -n "$cfg_pool" ]; then
  cfg_put "$cfg_work/pool" "$cfg_pool_live" 644 root root
  cfg_pool_was=$(pool_was)
  cfg_steady=1
  if [ -n "$cfg_did" ] || [ -n "$cfg_pool_was" ]; then
    if ! "php-fpm$cfg_php" -t 2> "$cfg_work/pool-test"; then
      cat "$cfg_work/pool-test" >&2
      echo "PHP-FPM refuses its config with $cfg_pool_live." >&2
      exit 1
    fi
    # The site is on neither PHP from the old one's reload to the new one's, less than a second.
    if [ -n "$cfg_pool_was" ]; then
      cfg_php_was=$(fpm_of "$cfg_pool_was")
      cfg_listen=$(pool_value "$cfg_pool_was" listen)
      echo "Moving the pool from PHP $cfg_php_was to PHP $cfg_php."
      cfg_take "$cfg_pool_was"
      if systemctl is-active --quiet "php$cfg_php_was-fpm"; then
        fpm_reload "$cfg_php_was"
        if ! fpm_left "$cfg_php_was" "$cfg_listen"; then echo "php$cfg_php_was-fpm still listens on $cfg_listen after 30 seconds." >&2; exit 1; fi
      fi
    fi
    if ! systemctl reload-or-restart "$cfg_fpm"; then journalctl -u "$cfg_fpm" -n 30 --no-pager >&2 || true; exit 1; fi
    # A reload hands the sockets on, so for a moment PHP-FPM listens as it did before: it must
    # still be listening a second later.
    cfg_steady=3
  fi
  cfg_tries=0
  cfg_seen=0
  while :; do
    if systemctl is-active --quiet "$cfg_fpm" && fpm_holds "$cfg_php" "$cfg_pool_listen"; then cfg_seen=$((cfg_seen + 1)); else cfg_seen=0; fi
    if [ "$cfg_seen" -ge "$cfg_steady" ]; then break; fi
    cfg_tries=$((cfg_tries + 1))
    if [ "$cfg_tries" -ge 20 ]; then
      echo "$cfg_fpm is not listening on $cfg_pool_listen." >&2
      journalctl -u "$cfg_fpm" -n 30 --no-pager >&2 || true
      exit 1
    fi
    sleep 0.5
  done
  echo "PHP runs as $cfg_pool_user on $cfg_pool_listen."
fi
if [ -n "$cfg_cron" ]; then
  cfg_put "$cfg_work/cron" "$cfg_cron_live" 644 root root
fi
for u in $cfg_units; do
  name=$(basename "$u")
  live="/etc/systemd/system/$name"
  had=
  if [ -e "$live" ] || [ -L "$live" ]; then had=1; fi
  cfg_put "$cfg_work/$name" "$live" "$cfg_unit_mode" root root
  if [ -n "$cfg_did" ]; then
    cfg_changed_units="$cfg_changed_units $name"
    if [ -z "$had" ]; then cfg_new_units="$cfg_new_units $name"; fi
  fi
done
if [ -n "$cfg_changed_units" ]; then
  systemctl daemon-reload
  for name in $cfg_changed_units; do
    case " $cfg_new_units " in
      *" $name "*)
        case "$name" in
          *.timer|*.path|*.socket) systemctl enable --now --quiet "$name" ;;
          *.service) case " $cfg_services " in *" ${name%.service} "*) systemctl enable --quiet "$name" ;; esac ;;
        esac
        ;;
      *)
        case "$name" in *.service) case " $cfg_services " in *" ${name%.service} "*) continue ;; esac ;; esac
        systemctl try-restart "$name" || true
        ;;
    esac
  done
fi
svc_restart $cfg_services
if ! svc_check "$health" "$health_wait" "$cfg_settle" $cfg_services; then
  echo "Did not stay active:$svc_down" >&2
  exit 1
fi
trap - EXIT
rm -rf "$cfg_work"
if [ -n "$cfg_no_backup" ]; then cfg_drop; else cfg_done; fi
if [ -n "$cfg_services" ]; then echo "Active: $cfg_services"; fi
'@
    $step = Join-ShellScript -Variable $variable -Body @($health, (Get-RecordShell), (Get-PoolShell), (Get-ServiceShell), $check, $install)
    if ($AsStep) { return $step }
    Invoke-DeployBundle -Archive $Archive -Sha256 $Sha256 -ExpectedFileCount $ExpectedFileCount -Step $step -AsScript:$AsScript -Connection $Connection -NoRetry:$NoRetry
}

function Restore-HostConfig {
    <#
    .SYNOPSIS
    Puts back the PHP-FPM pool, cron file and units the last Install-HostConfig changed, after a deploy that went in but failed its smoke check, and restarts the workers.

    .DESCRIPTION
    Reads /var/lib/shared-deploy/<Name>/rollback, which the last deploy wrote: each file it
    changed or took away comes back from its previous copy, each it added is removed (a new unit
    stopped and disabled first), and systemd and PHP-FPM reload; a pool the deploy moved to
    another PHP goes back to the one it came from. Then each -Service restarts and must be
    active after -SettleSeconds. When the last deploy changed nothing, or ran with
    -NoBackup, there is nothing to put back and only the restart runs.

    Run it after the code is back (Restore-RemoteItemSet or Restore-RemoteDirectory), so the
    workers restart on the old code, and Apache, on the old vhost, has left the pool: one Invoke-RemoteStep with both -AsScript blocks, in
    that order. One connection.

    It first takes the lock Install-HostConfig's step holds on the record
    (/var/lib/shared-deploy/<Name>/lock), waiting up to 30 minutes, so it never runs beside
    a deploy that is still running on the host.

    .PARAMETER Name
    The site's short name, as given to Install-HostConfig.

    .PARAMETER Service
    The services restarted once the files are back: the workers.

    .PARAMETER SettleSeconds
    How long to wait before the is-active check.

    .PARAMETER AsScript
    Return the shell block instead of running it, to join with others in Invoke-RemoteStep.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Invoke-SmokeCheck -SiteUrl 'https://example.com' -EntryScript $entry -Rollback {
        Invoke-RemoteStep -Script @(
            Restore-RemoteItemSet -AsScript -Root '/var/www/example.com' -Item 'app', 'public', 'vendor'
            Restore-HostConfig -AsScript -Name 'example' -Service 'example-queue'
        )
    }
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*\z', Options = 'None')]
        [string]$Name,

        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$Service = @(),

        [ValidateRange(0, 3600)]
        [int]$SettleSeconds = 2,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    $Service = @($Service | ForEach-Object { $_ -replace '\.service$', '' })
    $variable = [ordered]@{
        cfg_state    = "/var/lib/shared-deploy/$Name"
        cfg_record   = "/var/lib/shared-deploy/$Name/rollback"
        cfg_services = $Service -join ' '
        cfg_settle   = "$SettleSeconds"
    }
    $restore = @'
# Never beside a deploy of the same files still running on the host: it holds this lock.
cfg_lock 1800
if [ -f "$cfg_record" ] && grep -qE '^(file|binary|enabled) ' "$cfg_record"; then
  cfg_undo
else
  rm -f "$cfg_record"
  echo 'The last deploy changed no pool, cron file or unit; nothing to put back.'
fi
if [ -d "$cfg_state" ]; then find "$cfg_state" -maxdepth 1 -name '*.old' ! -type d -delete; fi
svc_restart $cfg_services
if ! svc_check '' 0 "$cfg_settle" $cfg_services; then echo "Did not come back up:$svc_down" >&2; exit 1; fi
if [ -n "$cfg_services" ]; then echo "Back up: $cfg_services"; fi
'@
    $script = Join-ShellScript -Variable $variable -Body @((Get-RecordShell), (Get-PoolShell), (Get-ServiceShell), $restore)
    if ($AsScript) { return $script }
    Invoke-RemoteFlow -Connection $Connection -Script $script -NoRetry:$NoRetry -FailureMessage "Putting $Name's host config back failed on the host"
}

#endregion

#region Scheduled backup

function Assert-UnitPath {
    <#
    .SYNOPSIS
    Throws unless a path can go into a systemd unit unquoted: absolute, one line, no spaces, quotes, backslashes or % (a systemd specifier).
    #>
    param([string]$Value, [string]$What)
    if (-not $Value -or $Value -notmatch '^/[^\s''"\\%]*\z' -or $Value.TrimEnd('/') -eq '') {
        throw "$What '$Value' must be an absolute path with no spaces, quotes, backslashes or %, and not the filesystem root."
    }
}

function Assert-ExcludePattern {
    <#
    .SYNOPSIS
    Throws unless each -Exclude pattern is one that tar and Sync-LiveFolder read alike: a name, or a path inside the folder, on one line, with no empty, . or .. part, and a valid wildcard.
    #>
    param([string[]]$Pattern)
    foreach ($item in $Pattern) {
        $parts = "$item" -split '/'
        if (-not $item -or $item -match '[\r\n\0]' -or @($parts | Where-Object { $_ -in '', '.', '..' }).Count) {
            throw "Exclude pattern '$item' must be a name, such as cache or *.tmp, or a path inside the folder, such as cache/thumbs: on one line, with no empty, . or .. part."
        }
        try {
            $null = 'x' -clike $item
        } catch {
            throw "Exclude pattern '$item' is not a valid wildcard: $($_.Exception.Message)"
        }
    }
}

function Test-ExcludedPath {
    <#
    .SYNOPSIS
    True when a path inside a folder (with / between its parts) matches an -Exclude pattern: a name matches any part of the path, and a path matches its first parts, so a folder's contents go with it. * and ? never cross a /.
    #>
    param([string]$Path, [string[]]$Pattern)
    $have = $Path.Split('/')
    foreach ($item in $Pattern) {
        $want = $item.Split('/')
        if ($want.Count -eq 1) {
            foreach ($part in $have) { if ($part -clike $item) { return $true } }
        } elseif ($have.Count -ge $want.Count) {
            $all = $true
            for ($i = 0; $i -lt $want.Count; $i++) {
                if ($have[$i] -cnotlike $want[$i]) { $all = $false; break }
            }
            if ($all) { return $true }
        }
    }
    $false
}

function Get-TarExcludeArgument {
    <#
    .SYNOPSIS
    GNU tar's options for -Exclude patterns, read as Test-ExcludedPath reads them, for an archive whose entries start with the folder's own name (-Base). They come before the folder on tar's command line, since tar applies them only to what follows.
    #>
    param([string]$Base, [string[]]$Pattern)
    if (-not $Pattern) { return }
    '--no-wildcards-match-slash'
    foreach ($item in $Pattern) {
        if ($item.Contains('/')) {
            '--anchored'
            "--exclude=$Base/$item"
        } else {
            '--no-anchored'
            "--exclude=$item"
        }
    }
}

function Install-BackupTimer {
    <#
    .SYNOPSIS
    Installs or updates a project's daily backup of its database or of a folder, a systemd timer and its oneshot service, and checks it with a first run whenever it changes.

    .DESCRIPTION
    A project's backup timer, installed by the deploy rather than by hand. It backs up a
    SQLite database (-Database), a folder such as the site's uploads (-Folder), or runs the
    project's own backup command (-Command). In one remote run on the held connection:
      - -Directory, where the shared job writes, is checked before anything changes: a
        symbolic link there is refused, and a folder already there must belong to -Owner
        and be closed to everyone else (mode 0700, as the deploy makes it), or the deploy
        stops, saying how to fix it; nothing chowns it. One that is missing is made, 0700,
        and given to -Owner;
      - the units, and the shared job's script unless -Command names the project's own, are
        written here and compared with the live copies (cmp); if all match, nothing changes;
      - if any differs or is new, a first run is recorded as pending, then each that differs
        is installed (made beside the live copy and renamed in), its previous copy kept and
        the change recorded first in /var/lib/shared-deploy/<Name>-backup.timer, which only
        root can read; systemd reloads, and the service runs once, waited for. If that run
        fails, its journal is printed, every copy goes back as it was (a new unit stopped,
        disabled and removed), and this throws;
      - the timer is enabled and started, re-armed if it changed, and its next run printed.
    One run at a time holds the state folder's lock, waiting up to 35 minutes for another,
    longer than another's first run of the job may take (TimeoutStartSec=30min). A record a
    cut-off run left, by a retry after a dropped connection or by an earlier deploy, is put
    back first, so the install and its first run happen again rather than being taken for
    unchanged. The first run's own last line is printed, read from the journal after that
    run began, so an earlier run's line never stands in for it.

    The shared job copies the live SQLite database with VACUUM INTO, which reads it
    consistently while the app keeps writing, WAL included, to <copy>.partial. The copy is
    checked with PRAGMA integrity_check, then compressed with gzip, like every backup kept
    on the host: gzip writes <copy>.gz.partial, gzip -t checks it,
    and only then does it take the day's name, <Prefix>YYYY-MM-DD<Suffix>.gz (UTC), in
    -Directory, with no uncompressed copy left behind. A second run the same day replaces
    that day's copy. If the copy fails its check, or sqlite3 or gzip is missing, the run
    fails and the earlier copies stay as they are.

    Then, dated copies older than -Keep days are removed, compressed or not, and each dated
    copy still uncompressed is compressed the same way, keeping its time, so a folder of
    uncompressed copies is converted by one run. Nothing
    else in the folder is touched, so a deploy's own snapshots may share it as long as their
    names never take that dated form. The run's log line gives the day's copy, its size
    compressed and not, and how many copies were removed and converted.

    A deploy keeps its newest few snapshots however old they are, so a project that promises
    deleted data is out of its backups by some day passes -SnapshotDays as well: the job then
    removes the deploys' snapshots beside the database once they are older than that.

    To put a copy back, stop the app's service, remove the database's -wal and -shm, and
    decompress the copy into the database file in place, which keeps its owner and mode:
      rm -f <Database>-wal <Database>-shm && gunzip -c <copy>.gz > <Database>
    then start the service again. The job's own header on the host gives the line with
    its paths.

    The folder job archives -Folder with tar, compressed with gzip, as -Owner, to
    <archive>.partial in -Directory; gzip -t and a full tar listing must pass before it
    takes the day's name, <Prefix>YYYY-MM-DD<Suffix>.gz (UTC), so <Name>-2026-01-31.tar.gz.
    tar's warning that a file changed while it was read (exit 1) leaves the archive whole,
    holding that file as it was read, and the run says so; any other failure leaves the
    earlier archives as they are. Archives older than -Keep days are removed, and nothing
    else in -Directory is touched. Every archive is a whole copy of the folder, so a large
    folder may want a smaller -Keep. -Directory must sit outside -Folder and outside the
    web root, and the service writes only there: it reads -Folder under ProtectSystem=strict.
    -Exclude leaves out what needn't be kept, such as a cache the site rebuilds: a name
    leaves out every file or folder of that name inside the folder, and a path leaves out
    that file or folder from the folder's top. The job's header lists them.
    To put the folder back, stop what writes to it, move it aside, and unpack the archive
    beside it as root, which keeps every file's owner:
      mv <Folder> <Folder>.before-restore && tar -xzf <archive> -C <Folder's parent>
    The job's header on the host gives the line with its paths. A folder too large to
    archive on the host every day is copied off it instead, such as with Sync-LiveFolder.

    Call it after the smoke check, so a deploy that rolls back changes no backup. The
    service carries the standard hardening (ProtectSystem=strict, UMask=0077 and the rest)
    and writes only to -ReadWritePath. The copies stay on the host. Remove-BackupTimer takes
    one away that a project no longer wants.

    .PARAMETER Name
    The project's short name: the units are <Name>-backup.service and <Name>-backup.timer,
    and the shared job is /usr/local/libexec/shared-deploy/<Name>-backup. A project that
    backs up its database and a folder installs two timers, under two names (example and
    example-media).

    .PARAMETER Database
    The live SQLite database on the host, for the shared job.

    .PARAMETER Folder
    The live folder on the host, such as the site's uploads, for the shared folder job.

    .PARAMETER Directory
    Where the shared job writes its copies; for a database by default a backups folder
    beside it, and for a folder always given. It is made if missing, mode 0700, and given
    to -Owner, since the job runs as that user; one already there must be -Owner's, mode
    0700, and not a link, or the deploy stops.

    .PARAMETER Prefix
    What the copies' names start with; by default <Name>-.

    .PARAMETER Suffix
    What follows the date in the copies' names, before .gz; by default the database's own
    extension, such as .sqlite, or .tar for a folder.

    .PARAMETER Keep
    Days of copies kept: 28 unless set. A host whose copies also go somewhere else every day
    needs only a few, such as 3.

    .PARAMETER SnapshotDays
    Days a deploy's snapshot of the database may stay, <Database>.pre-<yyyyMMdd-HHmmss>,
    compressed or not, by the date in its name. Without it the job leaves them alone, and
    each deploy keeps the newest of them.

    .PARAMETER Exclude
    What a folder's archive leaves out: names, such as cache or *.tmp, matched against
    every file and folder inside it, or paths from its top, such as cache/thumbs. * and ?
    match within one name.

    .PARAMETER Command
    The project's own backup command, run instead of the shared job (such as
    `myapp backup`), which then keeps its own copies, pruning and compression.

    .PARAMETER EnvironmentFile
    An env file the service reads, optional at run time (EnvironmentFile=-), for -Command.

    .PARAMETER WorkingDirectory
    The service's working directory, for -Command.

    .PARAMETER ReadWritePath
    The paths the service may write under ProtectSystem=strict. For the shared job, by
    default the database's folder (SQLite writes its -shm there) and -Directory, or for a
    folder -Directory alone.

    .PARAMETER Owner
    user or user:group the service runs as: the app's own user (www-data for a PHP site),
    which can read the database or the folder. A bare user also names the group.

    .PARAMETER OnCalendar
    When it runs: 10:00 UTC every day unless set, after any evening has closed. A missed
    run happens at the next boot (Persistent=true).

    .PARAMETER RandomizedDelay
    The spread after -OnCalendar, so the projects' backups don't all start at once.

    .PARAMETER Description
    The units' description; by default "<Name> daily database backup", or "<Name> daily
    folder backup".

    .PARAMETER AsScript
    Return the remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Install-BackupTimer -Name 'example' -Database '/var/www/example.com/db/example.db' -Owner 'www-data'

    .EXAMPLE
    Install-BackupTimer -Name 'example' -Command '/opt/example/example backup' -Owner 'example' `
        -EnvironmentFile '/etc/example/example.env' -WorkingDirectory '/opt/example' -ReadWritePath '/opt/example'

    .EXAMPLE
    Install-BackupTimer -Name 'example-media' -Folder '/var/www/example.com/media' -Directory '/var/backups/example/media' -Owner 'www-data' -Keep 14

    .EXAMPLE
    Install-BackupTimer -Name 'example-media' -Folder '/var/www/example.com/media' -Directory '/var/backups/example/media' -Owner 'www-data' -Exclude 'cache', '*.tmp'
    #>
    [CmdletBinding(DefaultParameterSetName = 'Shared')]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*\z', Options = 'None')]
        [string]$Name,

        [Parameter(Mandatory, ParameterSetName = 'Shared')]
        [string]$Database,

        [Parameter(Mandatory, ParameterSetName = 'Folder')]
        [string]$Folder,

        [Parameter(ParameterSetName = 'Shared')]
        [Parameter(Mandatory, ParameterSetName = 'Folder')]
        [string]$Directory,

        [Parameter(ParameterSetName = 'Shared')]
        [Parameter(ParameterSetName = 'Folder')]
        [ValidatePattern('^[A-Za-z0-9._@-]*\z')]
        [string]$Prefix,

        [Parameter(ParameterSetName = 'Shared')]
        [Parameter(ParameterSetName = 'Folder')]
        [ValidatePattern('^[A-Za-z0-9._@-]*\z')]
        [string]$Suffix,

        [Parameter(ParameterSetName = 'Shared')]
        [Parameter(ParameterSetName = 'Folder')]
        [ValidateRange(1, 3650)]
        [int]$Keep = 28,

        [Parameter(ParameterSetName = 'Shared')]
        [ValidateRange(1, 3650)]
        [int]$SnapshotDays,

        [Parameter(ParameterSetName = 'Folder')]
        [string[]]$Exclude = @(),

        [Parameter(Mandatory, ParameterSetName = 'Command')]
        [ValidatePattern('^/[^\r\n%]+\z')]
        [string]$Command,

        [Parameter(ParameterSetName = 'Command')]
        [string]$EnvironmentFile,

        [Parameter(ParameterSetName = 'Command')]
        [string]$WorkingDirectory,

        [Parameter(ParameterSetName = 'Shared')]
        [Parameter(ParameterSetName = 'Folder')]
        [Parameter(Mandatory, ParameterSetName = 'Command')]
        [string[]]$ReadWritePath,

        [Parameter(Mandatory)]
        [string]$Owner,

        [ValidatePattern('^[A-Za-z0-9 *:,./~-]+\z')]
        [string]$OnCalendar = '*-*-* 10:00:00 UTC',

        [ValidatePattern('^[0-9]+(ms|s|min|h)?\z')]
        [string]$RandomizedDelay = '15min',

        [ValidatePattern('^[^\r\n%]+\z')]
        [string]$Description,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    $user, $group = Split-Owner -Owner $Owner
    if (-not $Description) { $Description = if ($PSCmdlet.ParameterSetName -eq 'Folder') { "$Name daily folder backup" } else { "$Name daily database backup" } }
    $unit = "$Name-backup"
    $job = ''
    $jobText = ''
    if ($PSCmdlet.ParameterSetName -eq 'Shared') {
        Assert-UnitPath -Value $Database -What 'Database'
        $dbFolder = $Database -replace '/[^/]*$', ''
        if (-not $dbFolder) { throw "Database '$Database' must name a file inside a folder." }
        if (-not $Directory) { $Directory = "$dbFolder/backups" }
        Assert-UnitPath -Value $Directory -What 'Directory'
        $Directory = $Directory.TrimEnd('/')
        if (-not $PSBoundParameters.ContainsKey('Prefix')) { $Prefix = "$Name-" }
        if (-not $PSBoundParameters.ContainsKey('Suffix')) {
            $leaf = Split-Path -Path $Database -Leaf
            $Suffix = if ($leaf -match '(\.[A-Za-z0-9]+)$') { $Matches[1] } else { '.sqlite' }
        }
        if (-not $ReadWritePath) {
            $ReadWritePath = if ($Directory.StartsWith("$dbFolder/")) { @($dbFolder) } else { @($dbFolder, $Directory) }
        }
        $job = "/usr/local/libexec/shared-deploy/$unit"
        $jobVariable = [ordered]@{
            db     = $Database
            dir    = $Directory
            prefix = $Prefix
            suffix = $Suffix
            keep   = "$Keep"
        }
        $jobBody = @'
if [ ! -f "$db" ]; then echo "No database at $db." >&2; exit 1; fi
if ! command -v sqlite3 >/dev/null; then echo 'sqlite3 is not installed on the host.' >&2; exit 1; fi
if ! command -v gzip >/dev/null; then echo 'gzip is not installed on the host.' >&2; exit 1; fi
day=$(date -u +%Y-%m-%d)
copy="$dir/$prefix$day$suffix"
dest="$copy.gz"
raw="$copy.partial"
part="$dest.partial"
conv=
mkdir -p "$dir"
rm -f "$raw" "$part"
trap 'rm -f "$raw" "$part" ${conv:+"$conv"}' EXIT
# VACUUM INTO reads the live database consistently while the app keeps writing, WAL included.
sqlite3 "$db" "VACUUM INTO '$raw'"
verdict=$(sqlite3 "$raw" 'PRAGMA integrity_check;')
if [ "$verdict" != ok ]; then echo "The copy failed its integrity check, so the earlier copies stay as they are: $verdict" >&2; exit 1; fi
size=$(du -h "$raw" | cut -f1)
gzip -c "$raw" > "$part"
gzip -t "$part"
mv -f "$part" "$dest"
# The day's copy is now the .gz alone, replacing one an earlier run wrote uncompressed.
rm -f "$raw" "$copy"
# Dated copies older than $keep days go, in either form. Nothing else in the folder is touched.
cutoff=$(date -u -d "$keep days ago" +%Y-%m-%d)
pruned=0
for ending in "$suffix" "$suffix.gz"; do
  for f in "$dir/$prefix"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]"$ending"; do
    [ -e "$f" ] || continue
    d=${f#"$dir/$prefix"}
    d=${d%"$ending"}
    if [[ "$d" < "$cutoff" ]]; then rm -f -- "$f"; pruned=$((pruned + 1)); fi
  done
done
# Copies still uncompressed are compressed the same way, keeping their time; one whose .gz
# is already whole (a run cut off before the rm) just loses the original.
converted=0
for f in "$dir/$prefix"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]"$suffix"; do
  [ -f "$f" ] || continue
  if [ ! -f "$f.gz" ] || ! gzip -t "$f.gz" 2>/dev/null; then
    conv="$f.gz.partial"
    gzip -c "$f" > "$conv"
    gzip -t "$conv"
    touch -r "$f" "$conv"
    mv -f "$conv" "$f.gz"
    conv=
    converted=$((converted + 1))
  fi
  rm -f -- "$f"
done
note=
if [ "$converted" -gt 0 ]; then note="; $converted earlier copies compressed"; fi
echo "Backup: $dest ($(du -h "$dest" | cut -f1) compressed, $size uncompressed); $pruned older removed$note."
'@
        $jobLines = [System.Collections.Generic.List[string]]::new()
        $jobLines.Add('#!/bin/bash')
        $jobLines.Add("# $Description, written by SharedDeploy's Install-BackupTimer at each deploy.")
        $jobLines.Add("# Change the project's deploy script, not this file: the next deploy rewrites it.")
        $jobLines.Add("# Each day's copy is $Directory/$Prefix<YYYY-MM-DD>$Suffix.gz (UTC), $Keep days kept. To put")
        $jobLines.Add("# one back, stop the app's service, run this line, then start the service again:")
        $jobLines.Add("#   rm -f $Database-wal $Database-shm && gunzip -c $Directory/$Prefix<YYYY-MM-DD>$Suffix.gz > $Database")
        $jobLines.Add('set -euo pipefail')
        foreach ($key in $jobVariable.Keys) { $jobLines.Add("$key=$(ConvertTo-ShellLiteral -Value $jobVariable[$key])") }
        if ($SnapshotDays) {
            # The lines go before the last one, the log line; a job without them stays as it was.
            $jobLines.Add("snapshot_days='$SnapshotDays'")
            $snapshotBody = @'
# The deploys' snapshots beside the database older than $snapshot_days days go too.
cutoff=$(date -u -d "$snapshot_days days ago" +%Y%m%d)
snapshots=0
for ending in '' .gz; do
  for f in "$db.pre-"[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]"$ending"; do
    if [ ! -f "$f" ] || [ -L "$f" ]; then continue; fi
    d=${f#"$db.pre-"}
    if [[ "${d%%-*}" < "$cutoff" ]]; then rm -f -- "$f"; snapshots=$((snapshots + 1)); fi
  done
done
if [ "$snapshots" -gt 0 ]; then note="$note; $snapshots deploy snapshots past $snapshot_days days removed"; fi
'@
            $jobBody = $jobBody.Replace('echo "Backup: $dest', "$snapshotBody`necho `"Backup: `$dest")
        }
        $jobLines.Add($jobBody)
        $jobText = ($jobLines -join "`n") -replace "`r", ''
        if ("$Directory/$Prefix$Suffix" -match "'") { throw 'The backup path cannot hold a single quote (it goes into VACUUM INTO).' }
        $execStart = $job
        $EnvironmentFile = ''
        $WorkingDirectory = ''
    } elseif ($PSCmdlet.ParameterSetName -eq 'Folder') {
        Assert-UnitPath -Value $Folder -What 'Folder'
        $Folder = $Folder.TrimEnd('/')
        $parent = $Folder -replace '/[^/]*$', ''
        if (-not $parent) { throw "Folder '$Folder' must be a folder inside another, not one at the root." }
        Assert-UnitPath -Value $Directory -What 'Directory'
        $Directory = $Directory.TrimEnd('/')
        if ($Directory -eq $Folder -or $Directory.StartsWith("$Folder/")) { throw "Directory '$Directory' must sit outside the folder it backs up, '$Folder'." }
        Assert-ExcludePattern -Pattern $Exclude
        $base = ($Folder -split '/')[-1]
        foreach ($item in $Exclude) {
            if (-not $item.Contains('/') -and $base -clike $item) { throw "Exclude pattern '$item' matches the folder's own name, '$base', so the archive would hold nothing." }
        }
        if (-not $PSBoundParameters.ContainsKey('Prefix')) { $Prefix = "$Name-" }
        if (-not $PSBoundParameters.ContainsKey('Suffix')) { $Suffix = '.tar' }
        if (-not $ReadWritePath) { $ReadWritePath = @($Directory) }
        $job = "/usr/local/libexec/shared-deploy/$unit"
        $jobVariable = [ordered]@{
            src    = $Folder
            dir    = $Directory
            prefix = $Prefix
            suffix = $Suffix
            keep   = "$Keep"
        }
        $jobBody = @'
if [ ! -d "$src" ]; then echo "No folder at $src." >&2; exit 1; fi
for t in tar gzip; do
  if ! command -v "$t" >/dev/null; then echo "$t is not installed on the host." >&2; exit 1; fi
done
day=$(date -u +%Y-%m-%d)
dest="$dir/$prefix$day$suffix.gz"
part="$dest.partial"
mkdir -p "$dir"
rm -f "$part"
trap 'rm -f "$part"' EXIT
# tar exits 1 when a file changed while it was read: the archive is still whole, holding that
# file as it was read. Anything above 1 is a failure, and the earlier archives stay.
rc=0
tar -C "$(dirname "$src")" -czf "$part" "$(basename "$src")" || rc=$?
if [ "$rc" -gt 1 ]; then echo "tar could not archive $src (exit $rc), so the earlier archives stay as they are." >&2; exit 1; fi
note=
if [ "$rc" -eq 1 ]; then note='; some files changed while they were read'; fi
gzip -t "$part"
entries=$(tar -tzf "$part" | wc -l)
mv -f "$part" "$dest"
size=$(du -sh "$src" | cut -f1)
# Archives older than $keep days go. Nothing else in the folder is touched.
cutoff=$(date -u -d "$keep days ago" +%Y-%m-%d)
pruned=0
for f in "$dir/$prefix"[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]"$suffix.gz"; do
  [ -e "$f" ] || continue
  d=${f#"$dir/$prefix"}
  d=${d%"$suffix.gz"}
  if [[ "$d" < "$cutoff" ]]; then rm -f -- "$f"; pruned=$((pruned + 1)); fi
done
echo "Backup: $dest ($(du -h "$dest" | cut -f1) compressed, $size uncompressed, $entries entries); $pruned older removed$note."
'@
        $jobLines = [System.Collections.Generic.List[string]]::new()
        $jobLines.Add('#!/bin/bash')
        $jobLines.Add("# $Description, written by SharedDeploy's Install-BackupTimer at each deploy.")
        $jobLines.Add("# Change the project's deploy script, not this file: the next deploy rewrites it.")
        $jobLines.Add("# Each day's archive of $Folder is $Directory/$Prefix<YYYY-MM-DD>$Suffix.gz (UTC), $Keep days kept.")
        $jobLines.Add('# To put one back, stop what writes to the folder, run this line as root, then start it again:')
        $jobLines.Add("#   mv $Folder $Folder.before-restore && tar -xzf $Directory/$Prefix<YYYY-MM-DD>$Suffix.gz -C $parent")
        if ($Exclude) { $jobLines.Add("# The archive leaves out: $($Exclude -join ', ').") }
        $jobLines.Add('set -euo pipefail')
        foreach ($key in $jobVariable.Keys) { $jobLines.Add("$key=$(ConvertTo-ShellLiteral -Value $jobVariable[$key])") }
        if ($Exclude) {
            # The patterns go before the folder on tar's line; a job without them stays as it was.
            $jobLines.Add('excludes=(' + ((Get-TarExcludeArgument -Base $base -Pattern $Exclude | ForEach-Object { ConvertTo-ShellLiteral -Value $_ }) -join ' ') + ')')
            $jobBody = $jobBody.Replace('-czf "$part" "$(basename "$src")"', '-czf "$part" "${excludes[@]}" "$(basename "$src")"')
        }
        $jobLines.Add($jobBody)
        $jobText = ($jobLines -join "`n") -replace "`r", ''
        $execStart = $job
        $EnvironmentFile = ''
        $WorkingDirectory = ''
    } else {
        $execStart = $Command
        if ($EnvironmentFile) { Assert-UnitPath -Value $EnvironmentFile -What 'EnvironmentFile' }
        if ($WorkingDirectory) { Assert-UnitPath -Value $WorkingDirectory -What 'WorkingDirectory' }
        $Directory = ''
    }
    foreach ($path in $ReadWritePath) { Assert-UnitPath -Value $path -What 'ReadWritePath' }
    $ReadWritePath = @($ReadWritePath | ForEach-Object { $_.TrimEnd('/') } | Select-Object -Unique)

    $service = [System.Collections.Generic.List[string]]::new()
    $service.Add("# Written by SharedDeploy's Install-BackupTimer at each deploy; the project's deploy")
    $service.Add('# script holds its settings, so change them there.')
    $service.Add('')
    $service.Add('[Unit]')
    $service.Add("Description=$Description")
    $service.Add('')
    $service.Add('[Service]')
    $service.Add('Type=oneshot')
    $service.Add("User=$user")
    $service.Add("Group=$group")
    if ($WorkingDirectory) { $service.Add("WorkingDirectory=$WorkingDirectory") }
    if ($EnvironmentFile) { $service.Add("EnvironmentFile=-$EnvironmentFile") }
    $service.Add("ExecStart=$execStart")
    $service.Add('Nice=10')
    $service.Add('TimeoutStartSec=30min')
    $service.Add('')
    $service.Add('# The standard hardening for a service unit.')
    $service.Add('NoNewPrivileges=yes')
    $service.Add('ProtectSystem=strict')
    $service.Add("ReadWritePaths=$($ReadWritePath -join ' ')")
    foreach ($line in @(
            'ProtectHome=yes', 'PrivateTmp=yes', 'PrivateDevices=yes', 'ProtectKernelTunables=yes',
            'ProtectKernelModules=yes', 'ProtectKernelLogs=yes', 'ProtectControlGroups=yes', 'ProtectClock=yes',
            'ProtectHostname=yes', 'RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX', 'RestrictNamespaces=yes',
            'RestrictRealtime=yes', 'RestrictSUIDSGID=yes', 'LockPersonality=yes', 'SystemCallFilter=@system-service',
            'SystemCallArchitectures=native', 'MemoryDenyWriteExecute=yes', 'CapabilityBoundingSet=', 'UMask=0077',
            '', 'StandardOutput=journal', 'StandardError=journal', "SyslogIdentifier=$unit"
        )) { $service.Add($line) }
    $timer = @(
        "# Written by SharedDeploy's Install-BackupTimer at each deploy; a missed run happens at the next boot."
        ''
        '[Unit]'
        "Description=$Description"
        ''
        '[Timer]'
        "OnCalendar=$OnCalendar"
        "RandomizedDelaySec=$RandomizedDelay"
        'Persistent=true'
        ''
        '[Install]'
        'WantedBy=timers.target'
    )

    $state = "/var/lib/shared-deploy/$unit.timer"
    $variable = [ordered]@{
        unit         = $unit
        service_text = ($service -join "`n")
        timer_text   = ($timer -join "`n")
        job          = $job
        job_text     = $jobText
        dir          = $Directory
        owner        = $user
        group        = $group
        cfg_state    = $state
        cfg_record   = "$state/rollback"
        # The same on a retry of this script, so a retry knows its own record.
        token        = [guid]::NewGuid().ToString()
    }
    $body = @'
service="/etc/systemd/system/$unit.service"
timer="/etc/systemd/system/$unit.timer"
if ! command -v flock >/dev/null; then echo 'flock (util-linux) is not installed on the host; nothing was changed.' >&2; exit 3; fi
# The folder the job writes, checked before anything changes: never a link, and one that is
# there already must be the job's user's and closed to everyone else. Nothing chowns it, so a
# link or folder its user planted can never hand a path to it.
if [ -n "$dir" ]; then
  if [ -L "$dir" ]; then echo "$dir is a symbolic link, and the backups go only into a real folder; nothing was changed." >&2; exit 3; fi
  if [ -e "$dir" ] && [ ! -d "$dir" ]; then echo "$dir is not a folder; nothing was changed." >&2; exit 3; fi
  if [ -d "$dir" ]; then
    dir_owner=$(stat -c %U "$dir")
    dir_mode=$(stat -c %a "$dir")
    if [ "$dir_owner" != "$owner" ] || [ $((0$dir_mode & 077)) -ne 0 ]; then
      echo "$dir belongs to $dir_owner with mode $dir_mode, and must be $owner's alone (0700), as the deploy makes it; nothing was changed. Once it holds only backups: chown $owner:$group $dir && chmod 700 $dir" >&2
      exit 3
    fi
  else
    mkdir -p "$(dirname "$dir")"
    mkdir -m 700 "$dir"
    chown -h "$owner:$group" "$dir"
  fi
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf '%s\n' "$service_text" > "$work/service"
printf '%s\n' "$timer_text" > "$work/timer"
if [ -n "$job" ]; then printf '%s\n' "$job_text" > "$work/job"; fi
# One run at a time, waiting out another's first run of the job (TimeoutStartSec=30min); a
# record a cut-off run left is put back first, whichever run left it, so what it installed is
# installed and checked again rather than taken for unchanged.
cfg_lock 2100
cfg_begin any
changed=
cmp -s "$work/service" "$service" || changed=1
cmp -s "$work/timer" "$timer" || changed=1
if [ -n "$job" ]; then cmp -s "$work/job" "$job" || changed=1; fi
state=unchanged
if [ -n "$changed" ]; then
  had=
  if [ -e "$service" ]; then had=1; fi
  bt_abort() {
    bt_rc=$?
    trap - EXIT
    cfg_undo
    if [ -n "$had" ]; then echo "$unit failed its first run, so the previous timer is back." >&2; else echo "$unit failed its first run, so no timer was installed." >&2; fi
    rm -rf "$work"
    exit "$bt_rc"
  }
  trap bt_abort EXIT
  # Recorded before anything is installed: the record stands until the first run passes.
  cfg_note 'first-run pending'
  cfg_put "$work/service" "$service" 644 root root
  cfg_put "$work/timer" "$timer" 644 root root
  if [ -n "$job" ]; then
    install -d -m 755 "$(dirname "$job")"
    cfg_put "$work/job" "$job" 755 root root
  fi
  systemctl daemon-reload
  # Where the journal ends before the run, so what is read after it is this run's alone.
  bt_since=
  bt_cursor=$(journalctl -n 1 --show-cursor -o cat -q --no-pager 2>/dev/null | sed -n 's/^-- cursor: //p' | tail -n 1) || true
  if [ -n "$bt_cursor" ]; then bt_since="--after-cursor=$bt_cursor"; fi
  echo "Running $unit once to check it..."
  if ! systemctl start "$unit.service"; then
    journalctl ${bt_since:+"$bt_since"} -u "$unit.service" -n 20 --no-pager >&2 || true
    exit 1
  fi
  # The job's own last line in this run, under the service's SyslogIdentifier, not systemd's
  # "Finished": none at all rather than an earlier run's.
  journalctl ${bt_since:+"$bt_since"} -t "$unit" -n 1 -o cat --no-pager || true
  if [ -n "$had" ]; then state=updated; else state=installed; fi
  systemctl enable --quiet "$unit.timer"
  systemctl restart "$unit.timer"
  trap 'rm -rf "$work"' EXIT
else
  systemctl enable --quiet --now "$unit.timer"
fi
cfg_drop
next=$(systemctl show "$unit.timer" -p NextElapseUSecRealtime --value 2>/dev/null || true)
echo "Backup timer $unit: $state; next run ${next:-not scheduled}."
'@
    $remote = Join-ShellScript -Variable $variable -Body @((Get-RecordShell), $body)
    if ($AsScript) { return $remote }
    Invoke-RemoteFlow -Connection $Connection -Script $remote -NoRetry:$NoRetry -FailureMessage "The backup timer $unit was not installed"
}

function Remove-BackupTimer {
    <#
    .SYNOPSIS
    Removes a backup timer Install-BackupTimer installed, when a project no longer wants it, and leaves the copies it made.

    .DESCRIPTION
    Under the lock Install-BackupTimer takes, so never during another run: the timer is
    stopped and disabled, then its two units and the shared job's script are deleted and
    systemd reloads. A run of the job that is under way is left to finish first. A service
    that Install-BackupTimer didn't write is refused, and nothing is changed. With no such
    timer on the host it says nothing and changes nothing, so a deploy can call it every time.

    The copies the job made stay, since they may be the only ones: the last line names their
    folder and its size, for the owner to delete by hand once the copies are somewhere else.

    .PARAMETER Name
    The name Install-BackupTimer was given, such as example-media.

    .PARAMETER AsScript
    Return the remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Remove-BackupTimer -Name 'example-media'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[a-z0-9][a-z0-9-]*\z', Options = 'None')]
        [string]$Name,

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    $unit = "$Name-backup"
    $state = "/var/lib/shared-deploy/$unit.timer"
    $variable = [ordered]@{
        unit       = $unit
        job        = "/usr/local/libexec/shared-deploy/$unit"
        cfg_state  = $state
        cfg_record = "$state/rollback"
        token      = [guid]::NewGuid().ToString()
    }
    $body = @'
service="/etc/systemd/system/$unit.service"
timer="/etc/systemd/system/$unit.timer"
there() { [ -e "$service" ] || [ -e "$timer" ] || [ -e "$job" ]; }
if there; then
  for f in "$service" "$timer" "$job"; do
    if [ -L "$f" ] || { [ -e "$f" ] && ! grep -q "SharedDeploy's Install-BackupTimer" "$f"; }; then
      echo "$f was not written by Install-BackupTimer, so nothing was changed." >&2
      exit 3
    fi
  done
  # A first run cut off is put back first, so what is removed is what was there before it.
  cfg_lock 2100
  cfg_begin any
  cfg_drop
fi
if there; then
  if [ -e "$timer" ]; then systemctl disable --now --quiet "$unit.timer"; fi
  # A run under way ends by itself: the job's own limit is 30 minutes.
  bt_left=1860
  while [ "$(systemctl show "$unit.service" -p ActiveState --value 2>/dev/null)" = activating ] && [ "$bt_left" -gt 0 ]; do
    sleep 2
    bt_left=$((bt_left - 2))
  done
  dir=
  # The job names its folder in a line of its own, quoted as ConvertTo-ShellLiteral writes it.
  if [ -f "$job" ]; then dir=$(sed -n "s/^dir='\(.*\)'\$/\1/p" "$job" | head -n 1); fi
  rm -f "$timer" "$service" "$job"
  systemctl daemon-reload
  systemctl reset-failed "$unit.service" "$unit.timer" 2>/dev/null || true
  echo "Removed the backup timer $unit."
  if [ -n "$dir" ] && [ -d "$dir" ]; then
    echo "The copies it made are still in $dir ($(du -sh "$dir" | cut -f1)); delete them by hand once they are no longer needed."
  fi
fi
'@
    $remote = Join-ShellScript -Variable $variable -Body @((Get-RecordShell), $body)
    if ($AsScript) { return $remote }
    if (-not $PSCmdlet.ShouldProcess($unit, 'Remove the backup timer')) { return }
    Invoke-RemoteFlow -Connection $Connection -Script $remote -NoRetry:$NoRetry -FailureMessage "The backup timer $unit was not removed"
}

#endregion

#region Copies of live data

function Get-LiveCopyFolder {
    <#
    .SYNOPSIS
    The folder outside every repo where a project's temporary copy of its live database goes: live-copies/<the project folder's name> in this user's temp folder.
    #>
    param([string]$Project)
    $name = Split-Path -Path (Resolve-Path -LiteralPath $Project).ProviderPath -Leaf
    Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'live-copies' -AdditionalChildPath $name
}

function Remove-LiveCopy {
    <#
    .SYNOPSIS
    Deletes the temporary copy of a project's live database that Copy-LiveDatabase -Project made.

    .DESCRIPTION
    The copy holds people's data, so it goes as soon as the problem it was pulled for is
    solved. The project's folder in live-copies is deleted whole, with the -wal and -shm a
    server left beside the copy. A copy a server still has open can't be deleted, and the
    error says to stop it first. With no copy there, it says so.

    .PARAMETER Project
    The project's folder; by default the current one.

    .EXAMPLE
    Remove-LiveCopy
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param([string]$Project = '.')
    $folder = Get-LiveCopyFolder -Project $Project
    if (-not (Test-Path -LiteralPath $folder)) {
        Write-Host '    There is no copy of live data to delete.'
        return
    }
    if (-not $PSCmdlet.ShouldProcess($folder, 'Delete the copy of live data')) { return }
    $open = @(Get-ChildItem -LiteralPath $folder -File -Recurse | Where-Object { Test-FileInUse -Path $_.FullName })
    if ($open) { throw "The copy of live data is still open, so nothing was deleted. Stop the server that uses it, then run this again: $($open[0].FullName)" }
    Remove-Item -LiteralPath $folder -Recurse -Force
    Write-Ok "Deleted the copy of live data in $folder."
}

function Copy-LiveDatabase {
    <#
    .SYNOPSIS
    Pulls a copy of the live SQLite database to this machine, its secrets blanked on the host first: an online snapshot there, a checked download, the host's copy removed.

    .DESCRIPTION
    For looking into a problem only the live data shows. Development runs on made-up data.

    The pull:
      - if the local copy is open (a server is running on it), it warns and skips, before any
        connection;
      - sqlite3 .backup takes a consistent snapshot on the host while the service keeps
        running, under umask 077, since it holds live accounts and secrets;
      - -Blank's statements run on that snapshot, in one transaction, as the database's user.
        What they clear is overwritten (secure_delete) and the file rebuilt (VACUUM), so
        nothing of it is left in the copy's free pages. If they fail, the snapshot is deleted
        and nothing is downloaded;
      - gzip compresses it to <Snapshot>.gz;
      - that is downloaded and decompressed beside the local copy, and must match the
        snapshot's SHA-256 the host gave; then it takes the local copy's place, with any
        stale -wal and -shm removed;
      - the host's snapshot is removed whether or not the download worked.

    With -Project the copy goes to live-copies/<the project folder's name> in this user's temp
    folder, outside the repo and replacing the one before it, and Remove-LiveCopy deletes it.
    With -Destination it goes where that says, and the copy before it is kept as
    <Destination>.bak-<time>, the newest three of them.

    Returns $true when the local copy was made. Its commands ride the connection
    Open-DeployConnection holds, and a compressed snapshot of 1 MB or more downloads on a
    connection of its own (Get-File).

    The snapshot is made as the SSH user unless -Owner names the database's own user, as
    for a site whose database folder must hold only that user's files (www-data): then
    sqlite3 runs as that user through runuser, still under umask 077, and the host's copy
    can stay at its default place beside the database.

    .PARAMETER Database
    The live database on the host.

    .PARAMETER Project
    The project's folder, whose name the copy's own folder takes.

    .PARAMETER Blank
    The SQL that clears the secrets from the snapshot: sign-in sessions, tokens, keys, and
    the addresses a server would post to, so a copy can neither sign anyone in nor send
    anything. Needed with -Project.

    .PARAMETER Destination
    A local path to keep the copy at, with the three before it, in place of -Project.

    .PARAMETER Snapshot
    Where the snapshot is made on the host, compressed beside it as <Snapshot>.gz; by
    default <Database>.pull. With -Owner, that user must be able to write there.

    .PARAMETER Owner
    user or user:group to make the host's snapshot as, through runuser, such as www-data.
    The group is passed to runuser only when given.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $null = Copy-LiveDatabase -Database '/opt/example/data/example.sqlite' -Project $repoRoot -Owner 'example' `
        -Blank (Get-Content -Raw (Join-Path $PSScriptRoot 'blank-live-copy.sql'))
    #>
    [CmdletBinding(DefaultParameterSetName = 'Temporary')]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)]
        [string]$Database,

        [Parameter(Mandatory, ParameterSetName = 'Temporary')]
        [string]$Project,

        [Parameter(Mandatory, ParameterSetName = 'Temporary')]
        [Parameter(ParameterSetName = 'Kept')]
        [ValidateNotNullOrWhiteSpace()]
        [string]$Blank,

        [Parameter(Mandatory, ParameterSetName = 'Kept')]
        [string]$Destination,

        [string]$Snapshot,

        [string]$Owner,

        [object]$Connection,

        [switch]$NoRetry
    )
    Assert-RemotePath -Value $Database -What 'Database'
    if (-not $Snapshot) { $Snapshot = "$Database.pull" }
    Assert-RemotePath -Value $Snapshot -What 'Snapshot'
    if ($Snapshot -match "'") { throw 'The snapshot path cannot hold a single quote (it goes into sqlite3 .backup).' }
    $user, $group = Split-Owner -Owner $Owner -NoDefaultGroup
    $temporary = $PSCmdlet.ParameterSetName -eq 'Temporary'
    if ($temporary) {
        $Destination = Join-Path -Path (Get-LiveCopyFolder -Project $Project) -ChildPath (Split-Path -Path $Database -Leaf)
    }
    if (Test-FileInUse -Path $Destination) {
        Write-Warning "The local database is in use (stop the dev server to refresh it): $Destination. The pull was skipped."
        return $false
    }
    $active = Get-ActiveConnection -Connection $Connection
    Write-Step 'Taking an online snapshot of the live database...'
    $variable = [ordered]@{ db = $Database; snap = $Snapshot; snapshot_user = $user; snapshot_group = $group; blank = $Blank }
    $take = Join-ShellScript -Variable $variable -Body @((Get-SnapshotShell), @'
umask 077
if [ ! -f "$db" ]; then echo no-database; exit 0; fi
snapshot_as mkdir -p "$(dirname "$snap")"
rm -f "$snap" "$snap.gz"
# Until it is whole, a snapshot that still holds the secrets never outlives this run.
trap 'rm -f "$snap" "$snap-wal" "$snap-shm" "$snap.gz"' EXIT
snapshot_as sqlite3 "$db" ".backup '$snap'"
if [ -n "$blank" ]; then
  if ! snapshot_as sqlite3 -bail "$snap" "PRAGMA secure_delete=ON; BEGIN; $blank
; COMMIT; VACUUM;" >/dev/null; then
    echo 'The secrets could not be blanked, so the snapshot was deleted and nothing was downloaded.' >&2
    exit 4
  fi
  echo 'Blanked the secrets in the snapshot.'
fi
sum=$(snapshot_as sha256sum "$snap")
echo "snapshot-sha256 ${sum%% *}"
snapshot_as gzip -f "$snap"
trap - EXIT
echo snapshot-ok
'@)
    $lines = Invoke-Remote -Script $take -Connection $active -NoRetry:$NoRetry
    if ($lines -notcontains 'snapshot-ok') {
        Write-Host '    No database on the host yet; skipping the pull.'
        return $false
    }
    $snapshotHash = @($lines | Where-Object { $_ -match '^snapshot-sha256 [0-9a-f]{64}$' } | ForEach-Object { $_.Substring(16) })[0]
    if (-not $snapshotHash) { throw 'The host did not give the snapshot''s SHA-256; the local database was not changed.' }
    $download = "$Destination.download"
    $compressed = "$download.gz"
    try {
        $folder = Split-Path -Path $Destination -Parent
        if ($folder -and -not (Test-Path -LiteralPath $folder)) {
            $null = New-Item -ItemType Directory -Path $folder -Force
            # Windows' temp folder is this user's alone already.
            if ($temporary -and -not $IsWindows) { [System.IO.File]::SetUnixFileMode($folder, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
        }
        Remove-Item -LiteralPath $download, $compressed -Force -ErrorAction SilentlyContinue
        Write-Step "Downloading the snapshot, compressed -> $Destination ..."
        if (-not (Get-File -Source "$Snapshot.gz" -Destination $compressed -Connection $active -NoRetry:$NoRetry)) {
            Remove-Item -LiteralPath $compressed -Force -ErrorAction SilentlyContinue
            throw 'The snapshot could not be downloaded; the local database was not changed.'
        }
        try {
            Expand-GzipFile -Path $compressed -Destination $download
        } catch {
            Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
            throw "The downloaded snapshot could not be decompressed ($($_.Exception.Message)); the local database was not changed."
        } finally {
            Remove-Item -LiteralPath $compressed -Force -ErrorAction SilentlyContinue
        }
        # The gzip reader takes a cut-short stream without complaint, so the result is checked
        # against the snapshot itself.
        if ((Get-FileHash -LiteralPath $download -Algorithm SHA256).Hash.ToLowerInvariant() -ne $snapshotHash) {
            Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
            throw 'The decompressed snapshot does not match the host''s SHA-256 of it; the local database was not changed.'
        }
        if (Test-Path -LiteralPath $Destination) {
            try {
                if ($temporary) {
                    Remove-Item -LiteralPath $Destination -Force -ErrorAction Stop
                } else {
                    Move-Item -LiteralPath $Destination -Destination ('{0}.bak-{1}' -f $Destination, (Get-Date -Format 'yyyyMMdd-HHmmss'))
                }
            } catch {
                Remove-Item -LiteralPath $download -Force -ErrorAction SilentlyContinue
                Write-Warning "The local database is in use (stop the dev server to refresh it): $Destination. The pull was skipped."
                return $false
            }
        }
        Remove-Item -LiteralPath "$Destination-wal", "$Destination-shm" -Force -ErrorAction SilentlyContinue
        Move-Item -LiteralPath $download -Destination $Destination
        if ($temporary) {
            Write-Ok "The live database, with its secrets blanked: $Destination"
            Write-Host '    It still holds people''s data: delete it when you are done (task db:clean).'
            return $true
        }
        $leaf = Split-Path -Path $Destination -Leaf
        $stale = @(Get-ChildItem -LiteralPath $folder -Filter "$leaf.bak-*" -File | Sort-Object -Property Name -Descending | Select-Object -Skip $script:SnapshotKeep)
        $stale | Remove-Item -Force
        Write-Ok "Local database refreshed: $Destination (previous copies kept as $leaf.bak-<time>, newest $($script:SnapshotKeep); they hold live data, keep them local)."
        $true
    } finally {
        $cleanup = Invoke-RemoteCore -Connection $active -Script "rm -f $(ConvertTo-ShellLiteral -Value $Snapshot) $(ConvertTo-ShellLiteral -Value "$Snapshot.gz")" -NoRetry:$NoRetry
        if ($cleanup.ExitCode -ne 0) { Write-Warning "The snapshot on the host could not be removed: $Snapshot.gz" }
    }
}

function Copy-LiveFolder {
    <#
    .SYNOPSIS
    Pulls a compressed archive of a live folder, such as the site's uploads, to this machine: made fresh on the host, downloaded and checked, three kept here, the host's copy removed.

    .DESCRIPTION
    The folder's counterpart of Copy-LiveDatabase, and with it the copy that leaves the
    host:
      - tar archives the folder on the host, compressed with gzip, into the SSH user's
        ~/.shared-deploy, under umask 077, and gzip -t checks it. With -Owner, tar runs as
        that user through runuser, so it reads what the site's own user can;
      - the archive is downloaded and checked against the host's SHA-256, then kept as
        <Destination>\<folder name>-<yyyyMMdd-HHmmss>.tar.gz; the newest three are kept;
      - the host's archive is removed whether or not the download worked.
    The archive is kept, not unpacked: it holds live uploads, so it stays on this machine,
    git-ignored. Returns the local archive's path, or nothing when there was no folder.
    Its commands ride the connection Open-DeployConnection holds, and an archive of 1 MB or
    more downloads on a connection of its own (Get-File).

    .PARAMETER Folder
    The live folder on the host.

    .PARAMETER Destination
    The local folder the archives are kept in, such as devdata\media.

    .PARAMETER Owner
    user or user:group to read the folder as, through runuser, such as www-data. The group
    is passed to runuser only when given.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $null = Copy-LiveFolder -Folder '/var/www/example.com/media' -Destination (Join-Path $repoRoot 'devdata\media') -Owner 'www-data'
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)]
        [string]$Folder,

        [Parameter(Mandatory)]
        [string]$Destination,

        [string]$Owner,

        [object]$Connection,

        [switch]$NoRetry
    )
    $Folder = $Folder.TrimEnd('/')
    Assert-RemotePath -Value $Folder -What 'Folder'
    $leaf = Split-Path -Path $Folder -Leaf
    Assert-SafeRemoteName -Value $leaf -What "Folder's name"
    $user, $group = Split-Owner -Owner $Owner -NoDefaultGroup
    $active = Get-ActiveConnection -Connection $Connection
    $archive = ".shared-deploy/$(Get-PathKey -Value $Folder).pull.tar.gz"
    $variable = [ordered]@{
        src            = $Folder
        archive        = $archive
        snapshot_user  = $user
        snapshot_group = $group
    }
    $take = @'
umask 077
if [ ! -d "$src" ]; then echo no-folder; exit 0; fi
for t in tar gzip; do
  if ! command -v "$t" >/dev/null; then echo "$t is not installed on the host." >&2; exit 3; fi
done
mkdir -p "$HOME/.shared-deploy"
chmod 700 "$HOME/.shared-deploy"
rc=0
snapshot_as tar -C "$(dirname "$src")" -czf - "$(basename "$src")" > "$HOME/$archive" || rc=$?
if [ "$rc" -gt 1 ]; then rm -f "$HOME/$archive"; echo "tar could not archive $src (exit $rc)." >&2; exit 4; fi
if ! gzip -t "$HOME/$archive"; then rm -f "$HOME/$archive"; echo "The archive of $src failed gzip -t." >&2; exit 4; fi
echo "archive-ok $(du -h "$HOME/$archive" | cut -f1)"
'@
    Write-Step "Archiving $Folder on the host..."
    $script = Join-ShellScript -Variable $variable -Body @((Get-SnapshotShell), $take)
    $lines = Invoke-Remote -Script $script -Connection $active -NoRetry:$NoRetry
    $made = @($lines | Where-Object { $_ -like 'archive-ok *' })
    if (-not $made) {
        Write-Host "    No folder at $Folder on the host; skipping the pull."
        return
    }
    try {
        if (-not (Test-Path -LiteralPath $Destination)) { $null = New-Item -ItemType Directory -Path $Destination -Force }
        $local = Join-Path $Destination ('{0}-{1}.tar.gz' -f $leaf, (Get-Date -Format 'yyyyMMdd-HHmmss'))
        Write-Step "Downloading the archive ($(($made[0] -split ' ', 2)[1])) -> $local ..."
        if (-not (Get-File -Source $archive -Destination $local -Connection $active -NoRetry:$NoRetry)) {
            throw "The archive of $Folder could not be downloaded; nothing was kept."
        }
        $stale = @(Get-ChildItem -LiteralPath $Destination -Filter "$leaf-*.tar.gz" -File |
                Where-Object { $_.Name -match ('^{0}-\d{{8}}-\d{{6}}\.tar\.gz$' -f [regex]::Escape($leaf)) } |
                Sort-Object -Property Name -Descending | Select-Object -Skip $script:SnapshotKeep)
        $stale | Remove-Item -Force
        Write-Ok "Archive of $Folder kept: $local (newest $($script:SnapshotKeep) kept; they hold live files, keep them local)."
        $local
    } finally {
        $cleanup = Invoke-RemoteCore -Connection $active -Script "rm -f $(ConvertTo-ShellLiteral -Value $archive)" -NoRetry:$NoRetry
        if ($cleanup.ExitCode -ne 0) { Write-Warning "The archive on the host could not be removed: ~/$archive" }
    }
}

function Sync-LiveFolder {
    <#
    .SYNOPSIS
    Keeps a local copy of a large live folder, such as a site's media, fetching only the files that are new or changed on the host; nothing is archived there, and nothing here is deleted unless -Delete says so.

    .DESCRIPTION
    For a folder only the host holds that is too large to archive on the host every day
    (Install-BackupTimer -Folder): its copy off the host is this mirror on the dev machine,
    brought up to date at each deploy. Its commands ride the held connection, and:
      - the host lists the folder's regular files, each with its size and modification
        time, as -Owner through runuser when given;
      - each is compared with its copy under -Destination: one missing here, or of another
        size or time, is fetched. -Exclude leaves files out, as Install-BackupTimer's does;
      - the files go in batches of up to -BatchSize. For each, the list of names is sent,
        the host streams those files as one tar straight to this machine, with nothing
        written on the host, on the held connection, or on plink on an SSH connection of
        its own when the batch is 1 MB or more, many times faster than a channel of
        PuTTY's shared one. The host's SHA-256 of each file is then checked against the
        copy that arrived. Only a copy that matches takes its place, with the host's
        modification time; a file that changed or went while it was read is left for the
        next pull. A batch has 30 minutes;
      - a file here that the host no longer has stays, and is counted, unless -Delete
        removes it (and any folder that leaves empty).
    Each batch is in place before the next starts, so a pull cut short keeps what it
    fetched and the next carries on from there. The tar is pax, so a name keeps its UTF-8.
    On Windows a name Windows can't hold (a : or ?, a trailing dot, CON) is skipped and
    listed, and on Windows and macOS, whose names match whatever their case, so is one
    that differs from another only in case. Links and empty folders are not copied.
    The copy holds live files: keep -Destination git-ignored and on this machine.

    Returns Destination, Files (on the host, after -Exclude), Fetched, Bytes (fetched),
    Failed (changed or gone while read), Skipped, Extra (here but not on the host) and
    Deleted.

    .PARAMETER Folder
    The live folder on the host.

    .PARAMETER Destination
    The local folder the copy is kept in, such as devdata\media.

    .PARAMETER Owner
    user or user:group to read the folder as, through runuser, such as www-data. The group
    is passed to runuser only when given.

    .PARAMETER Exclude
    What the copy leaves out: names, such as cache or *.tmp, matched against every file
    and folder inside it, or paths from its top, such as cache/thumbs. * and ? match within
    one name. A local file that matches is never counted or deleted.

    .PARAMETER BatchSize
    The most a batch fetches, in bytes: 256MB unless given. A larger file goes alone.

    .PARAMETER Delete
    Delete each local file the host no longer has, once the fetch has finished.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $null = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination (Join-Path $repoRoot 'devdata\media') -Owner 'www-data' -Exclude 'cache'
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory)]
        [string]$Folder,

        [Parameter(Mandatory)]
        [string]$Destination,

        [string]$Owner,

        [string[]]$Exclude = @(),

        [ValidateRange(1MB, 64GB)]
        [long]$BatchSize = 256MB,

        [switch]$Delete,

        [object]$Connection,

        [switch]$NoRetry
    )
    $Folder = $Folder.TrimEnd('/')
    Assert-RemotePath -Value $Folder -What 'Folder'
    Assert-ExcludePattern -Pattern $Exclude
    $user, $group = Split-Owner -Owner $Owner -NoDefaultGroup
    $active = Get-ActiveConnection -Connection $Connection
    $list = ".shared-deploy/$(Get-PathKey -Value $Folder).sync.list"
    $owners = [ordered]@{ src = $Folder; snapshot_user = $user; snapshot_group = $group }

    Write-Step "Listing $Folder on the host..."
    $listing = @'
if [ ! -d "$src" ]; then echo no-folder; exit 0; fi
for t in find tar sha256sum xargs; do
  if ! command -v "$t" >/dev/null; then echo "$t is not installed on the host." >&2; exit 3; fi
done
nl=$(printf '\nx')
nl=${nl%x}
tab=$(printf '\t')
echo folder-ok
# A line for each regular file: its size, its modification time and its path inside the
# folder. A name holding a newline or a tab can't go on a line, so it is only counted. find
# starts from / since -Owner may not be able to enter the SSH user's home, where this runs.
cd /
if ! snapshot_as find "$src" -type f \( -name "*$nl*" -o -name "*$tab*" \) -printf 'odd\n' -o -type f -printf 'f\t%s\t%T@\t%P\n'; then
  echo "find could not read all of $src as ${snapshot_user:-$(id -un)}." >&2
  exit 4
fi
'@
    $result = Invoke-RemoteCore -Connection $active -Script (Join-ShellScript -Variable $owners -Body @((Get-SnapshotShell), $listing)) -NoRetry:$NoRetry
    if ($result.ExitCode -ne 0) {
        if (-not $result.Started) { throw (Get-NotStartedMessage -Result $result) }
        Write-RemoteLine -Line @($result.Lines | Where-Object { -not $_.StartsWith("f`t") } | Select-Object -Last 20)
        throw "Listing $Folder on the host failed (exit $($result.ExitCode)); nothing here was changed."
    }
    if ($result.Lines -notcontains 'folder-ok') {
        Write-Host "    No folder at $Folder on the host; skipping the pull."
        return
    }

    $culture = [System.Globalization.CultureInfo]::InvariantCulture
    # Windows and macOS match names whatever their case; Linux does not.
    $nameComparer = if ($IsLinux) { [System.StringComparer]::Ordinal } else { [System.StringComparer]::OrdinalIgnoreCase }
    $remote = [System.Collections.Generic.List[object]]::new()
    $seen = [System.Collections.Generic.HashSet[string]]::new($nameComparer)
    $skipped = [System.Collections.Generic.List[string]]::new()
    $odd = 0
    foreach ($line in $result.Lines) {
        if ($line -ceq 'odd') { $odd++; continue }
        if (-not $line.StartsWith("f`t")) { continue }
        $parts = $line.Split("`t", 4)
        if ($parts.Count -ne 4) { continue }
        $rel = $parts[3]
        if ($Exclude -and (Test-ExcludedPath -Path $rel -Pattern $Exclude)) { continue }
        if (($IsWindows -and -not (Test-WindowsName -Path $rel)) -or -not $seen.Add($rel)) {
            $skipped.Add($rel)
            continue
        }
        $remote.Add([pscustomobject]@{
                Path = $rel
                Size = [long]$parts[1]
                Time = [long][math]::Floor([double]::Parse($parts[2], $culture))
            })
    }

    if (-not (Test-Path -LiteralPath $Destination)) { $null = New-Item -ItemType Directory -Path $Destination -Force }
    $root = (Resolve-Path -LiteralPath $Destination).ProviderPath
    $staging = Join-Path -Path $root -ChildPath '.shared-deploy-sync'
    if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force }
    # The local copies by their path inside the folder, as the host names them, matched as
    # this system matches names. Off Windows a \ is part of a name, not a separator.
    $local = [System.Collections.Generic.Dictionary[string, string]]::new($nameComparer)
    foreach ($file in [System.IO.Directory]::EnumerateFiles($root, '*', [System.IO.SearchOption]::AllDirectories)) {
        $rel = [System.IO.Path]::GetRelativePath($root, $file)
        if ($IsWindows) { $rel = $rel.Replace('\', '/') }
        if (-not $rel.StartsWith('.shared-deploy-sync/')) { $local[$rel] = $file }
    }
    $fetch = [System.Collections.Generic.List[object]]::new()
    $total = [long]0
    foreach ($entry in $remote) {
        $have = $null
        if ($local.TryGetValue($entry.Path, [ref]$have)) {
            $info = [System.IO.FileInfo]::new($have)
            if ($info.Length -eq $entry.Size -and ([DateTimeOffset]$info.LastWriteTimeUtc).ToUnixTimeSeconds() -eq $entry.Time) { continue }
        }
        $fetch.Add($entry)
        $total += $entry.Size
    }
    Write-Ok "$($remote.Count) files on the host; $($fetch.Count) to fetch ($(Format-ByteSize -Bytes $total))."

    $batches = [System.Collections.Generic.List[object]]::new()
    $batch = [System.Collections.Generic.List[object]]::new()
    $size = [long]0
    foreach ($entry in $fetch) {
        if ($batch.Count -and $size + $entry.Size -gt $BatchSize) {
            $batches.Add($batch)
            $batch = [System.Collections.Generic.List[object]]::new()
            $size = 0
        }
        $batch.Add($entry)
        $size += $entry.Size
    }
    if ($batch.Count) { $batches.Add($batch) }

    # The host's side of a batch, as the SSH client's command: tar reads the names from the
    # list sent just before, as -Owner, and writes the files to standard output. tar's exit 1
    # (a file changed as it was read) still leaves a whole archive; the checksums catch it.
    $stream = @(
        "src=$(ConvertTo-ShellLiteral -Value $Folder)"
        "u=$(ConvertTo-ShellLiteral -Value $user)"
        "g=$(ConvertTo-ShellLiteral -Value $group)"
        "list=`"`$HOME`"/$(ConvertTo-ShellLiteral -Value $list)"
        'cd /'
        'set -- tar --format=pax -C "$src" -cf - --ignore-failed-read --null --verbatim-files-from -T -'
        'if [ -n "$u" ] && [ "$(id -un)" != "$u" ]; then set -- runuser -u "$u" ${g:+-g "$g"} -- "$@"; fi'
        '"$@" < "$list"'
        'rc=$?'
        'if [ "$rc" -gt 1 ]; then echo "tar could not read $src (exit $rc)." >&2; exit "$rc"; fi'
    ) -join '; '
    $hashScript = Join-ShellScript -Variable ([ordered]@{ src = $Folder; list = $list; snapshot_user = $user; snapshot_group = $group }) -Body @((Get-SnapshotShell), @'
cd "$src"
snapshot_as xargs -0 -r sha256sum -- < "$HOME/$list" || true
rm -f "$HOME/$list"
'@)
    $utf8 = [System.Text.UTF8Encoding]::new($false)
    $tar = Resolve-TarTool
    $fetched = 0
    $fetchedBytes = [long]0
    $failed = [System.Collections.Generic.List[string]]::new()
    $sent = $false
    try {
        for ($b = 0; $b -lt $batches.Count; $b++) {
            $batch = $batches[$b]
            $label = "batch $($b + 1) of $($batches.Count)"
            $batchBytes = [long]0
            foreach ($entry in $batch) { $batchBytes += $entry.Size }
            Write-Step "Fetching $label`: $($batch.Count) $(if ($batch.Count -eq 1) { 'file' } else { 'files' }), $(Format-ByteSize -Bytes $batchBytes)..."
            $files = Join-Path -Path $staging -ChildPath 'files'
            $null = New-Item -ItemType Directory -Path $files -Force
            $listFile = Join-Path -Path $staging -ChildPath 'list'
            [System.IO.File]::WriteAllText($listFile, (($batch | ForEach-Object { $_.Path }) -join "`0") + "`0", $utf8)
            $upload = Invoke-Upload -Path $listFile -Destination $list -Activity 'Sending the file list' -Connection $active -NoRetry:$NoRetry
            $sent = $true
            if (-not $upload.Ok) { throw "The list of files for $label could not be sent: $($upload.Err)" }
            $archive = Join-Path -Path $staging -ChildPath 'batch.tar'
            $download = Invoke-StreamWithRetry -NoRetry:$NoRetry -Stream @{
                Connection     = $active
                Command        = $stream
                OutputFile     = $archive
                Activity       = "Fetching $Folder"
                Status         = $label
                TimeoutSeconds = 1800
                Own            = Test-OwnConnection -Connection $active -Bytes $batchBytes
            }
            if (-not $download.Ok) { throw "The files of $label could not be fetched: $($download.Err)" }
            $sums = Invoke-RemoteCore -Connection $active -Script $hashScript -NoRetry:$NoRetry
            if ($sums.ExitCode -ne 0) {
                if (-not $sums.Started) { throw (Get-NotStartedMessage -Result $sums) }
                throw "The host's checksums for $label could not be read (exit $($sums.ExitCode))."
            }
            $hashes = [System.Collections.Generic.Dictionary[string, string]]::new([System.StringComparer]::Ordinal)
            foreach ($line in $sums.Lines) {
                if ($line -match '^([0-9a-f]{64})  (.+)$') { $hashes[$Matches[2]] = $Matches[1] }
            }
            $out = @(& $tar -x -f $archive -C $files 2>&1)
            if ($LASTEXITCODE -ne 0) { $out | Select-Object -Last 5 | ForEach-Object { Write-Host "    $_" } }
            foreach ($entry in $batch) {
                $relative = $entry.Path.Replace('/', [System.IO.Path]::DirectorySeparatorChar)
                $staged = Join-Path -Path $files -ChildPath $relative
                $want = $null
                if (-not $hashes.TryGetValue($entry.Path, [ref]$want) -or -not (Test-Path -LiteralPath $staged -PathType Leaf) -or
                    (Get-FileHash -LiteralPath $staged -Algorithm SHA256).Hash -ne $want) {
                    $failed.Add($entry.Path)
                    continue
                }
                $target = Join-Path -Path $root -ChildPath $relative
                try {
                    $parent = Split-Path -Path $target -Parent
                    if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
                    [System.IO.File]::Move($staged, $target, $true)
                    $fetched++
                    $fetchedBytes += $entry.Size
                } catch {
                    Write-Warning "$target could not be written: $($_.Exception.Message)"
                    $failed.Add($entry.Path)
                }
            }
            Remove-Item -LiteralPath $files, $archive, $listFile -Recurse -Force -ErrorAction SilentlyContinue
        }
    } finally {
        if (Test-Path -LiteralPath $staging) { Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue }
        if ($sent) {
            $cleanup = Invoke-RemoteCore -Connection $active -Script "rm -f `"`$HOME`"/$(ConvertTo-ShellLiteral -Value $list)" -NoRetry:$NoRetry
            if ($cleanup.ExitCode -ne 0) { Write-Warning "The list of files on the host could not be removed: ~/$list" }
        }
    }

    $extra = @($local.Keys | Where-Object { -not $seen.Contains($_) -and -not ($Exclude -and (Test-ExcludedPath -Path $_ -Pattern $Exclude)) } | Sort-Object)
    $deleted = 0
    if ($extra -and $Delete) {
        $emptied = [System.Collections.Generic.HashSet[string]]::new($nameComparer)
        foreach ($rel in $extra) {
            Remove-Item -LiteralPath $local[$rel] -Force
            $deleted++
            for ($dir = Split-Path -Path $local[$rel] -Parent; $dir.Length -gt $root.Length; $dir = Split-Path -Path $dir -Parent) { $null = $emptied.Add($dir) }
        }
        # Folders left empty go too, deepest first; the destination itself stays.
        foreach ($dir in $emptied | Sort-Object -Property Length -Descending) {
            if ((Test-Path -LiteralPath $dir) -and -not [System.IO.Directory]::EnumerateFileSystemEntries($dir).GetEnumerator().MoveNext()) { Remove-Item -LiteralPath $dir -Force }
        }
        Write-Ok "Deleted $deleted files the host no longer has."
    } elseif ($extra) {
        Write-Warning "$($extra.Count) files in $root are no longer on the host and were kept (-Delete removes them): $(($extra | Select-Object -First 5) -join ', ')$(if ($extra.Count -gt 5) { ', ...' })"
    }
    if ($skipped.Count -or $odd) {
        $names = if ($skipped.Count) { ': ' + (($skipped | Select-Object -First 5) -join ', ') + $(if ($skipped.Count -gt 5) { ', ...' }) } else { '' }
        $oddNote = if ($odd) { " $odd more have a newline or a tab in their name." } else { '' }
        $why = if ($IsWindows) { "names Windows can't hold, or that differ from another only in case" } else { 'names that differ from another only in case' }
        Write-Warning "$($skipped.Count) files on the host have $why, and were skipped$names.$oddNote"
    }
    if ($failed.Count) {
        Write-Warning "$($failed.Count) files changed or went while they were read, and are left for the next pull: $(($failed | Select-Object -First 5) -join ', ')$(if ($failed.Count -gt 5) { ', ...' })"
    }
    Write-Ok "Copy of $Folder in $root`: $fetched fetched ($(Format-ByteSize -Bytes $fetchedBytes)), $($remote.Count - $fetch.Count) already current (it holds live files; keep it local)."
    [pscustomobject]@{
        Destination = $root
        Files       = $remote.Count
        Fetched     = $fetched
        Bytes       = $fetchedBytes
        Failed      = $failed.Count
        Skipped     = $skipped.Count + $odd
        Extra       = $extra.Count
        Deleted     = $deleted
    }
}

#endregion

#region Service memory

function Get-ServiceMemory {
    <#
    .SYNOPSIS
    Reads what systemd services use on the host: their memory now, the most they have held since they started, and their cap. Changes nothing.

    .DESCRIPTION
    For setting a service's MemoryMax= from its own use rather than a guess. systemd's
    MemoryPeak (the control group's memory.peak where systemd doesn't show it) is the most
    the service's processes have held at once since it last started, so read it after a
    stretch of normal use, before the next deploy restarts the service and starts it
    again. One remote call on the held connection.

    Prints a line for each service and returns, for each: Service, Since (when it last
    started), Days (since then), Current, Peak and Max in bytes (Max empty when there is no
    cap, Current and Peak empty when systemd keeps no memory figures for it), and Suggested,
    twice the peak rounded up to a multiple of 16M, as MemoryMax= takes it.

    .PARAMETER ServiceName
    The services, such as example or example-worker.service.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    $settings = Resolve-DeploySetting -ConfigPath .\scripts\deploy.config.ps1 -Value @{} -Required VpsHost, VpsUser, KeyPath, ServiceName
    $null = $settings | Open-DeployConnection
    try { Get-ServiceMemory -ServiceName $settings.ServiceName | Format-Table } finally { Close-DeployConnection }
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Mandatory, Position = 0)]
        [ValidateScript({ Assert-ServiceName -Value $_ })]
        [string[]]$ServiceName,

        [object]$Connection,

        [switch]$NoRetry
    )
    $units = @($ServiceName | ForEach-Object { if ($_ -match '\.service$') { $_ } else { "$_.service" } })
    $body = @'
for s in $units; do
  echo "unit=$s"
  systemctl show --timestamp=unix "$s" -p LoadState -p ActiveState -p ActiveEnterTimestamp -p MemoryCurrent -p MemoryPeak -p MemoryMax
  cg=$(systemctl show "$s" -p ControlGroup --value)
  if [ -n "$cg" ] && [ -r "/sys/fs/cgroup$cg/memory.peak" ]; then echo "CgroupPeak=$(cat "/sys/fs/cgroup$cg/memory.peak")"; fi
done
'@
    $lines = Invoke-Remote -Script (Join-ShellScript -Variable ([ordered]@{ units = $units -join ' ' }) -Body @($body)) -Connection $Connection -NoRetry:$NoRetry
    $now = [DateTimeOffset]::UtcNow
    $read = $null
    $found = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($line in $lines) {
        if ($line -notmatch '^([A-Za-z]+)=(.*)$') { continue }
        if ($Matches[1] -eq 'unit') {
            $read = @{ unit = $Matches[2] }
            $found.Add($read)
        } elseif ($read) {
            $read[$Matches[1]] = $Matches[2]
        }
    }
    # A figure systemd reports as a number of bytes; "[not set]", "infinity" and the rest are empty.
    $bytes = { param($Text) if ("$Text" -match '^\d+$') { [long]$Text } else { $null } }
    foreach ($item in $found) {
        $name = $item.unit -replace '\.service$', ''
        if ($item.LoadState -ne 'loaded') {
            Write-Warning "$name is not a service on the host ($($item.LoadState))."
            continue
        }
        $peak = & $bytes $item.MemoryPeak
        if ($null -eq $peak) { $peak = & $bytes $item.CgroupPeak }
        $since = if ($item.ActiveEnterTimestamp -match '^@(\d+)$') { [DateTimeOffset]::FromUnixTimeSeconds([long]$Matches[1]) } else { $null }
        $days = if ($since -and $item.ActiveState -eq 'active') { [math]::Round(($now - $since).TotalDays, 1) } else { $null }
        $result = [pscustomobject]@{
            Service   = $name
            Since     = $since
            Days      = $days
            Current   = & $bytes $item.MemoryCurrent
            Peak      = $peak
            Max       = & $bytes $item.MemoryMax
            Suggested = if ($peak) { '{0}M' -f ([math]::Ceiling(2 * $peak / 16MB) * 16) } else { $null }
        }
        if ($item.ActiveState -ne 'active') {
            Write-Warning "$name is $($item.ActiveState), so its figures say nothing about normal use."
        } elseif ($null -eq $peak) {
            Write-Warning "$name has no memory figures (systemd's memory accounting is off for it)."
        } else {
            $cap = if ($null -eq $result.Max) { 'no cap' } else { "cap $(Format-ByteSize -Bytes $result.Max)" }
            $over = if ($null -eq $days) { 'since it started' } elseif ($days -ge 1) { "over $days days" } else { "over $([math]::Round(($now - $since).TotalHours, 1)) hours" }
            Write-Ok "$name`: peak $(Format-ByteSize -Bytes $peak) $over, $(Format-ByteSize -Bytes ([long]$result.Current)) now, $cap; twice the peak is MemoryMax=$($result.Suggested)."
        }
        $result
    }
}

#endregion

#region Owners and modes

function Test-RemotePermission {
    <#
    .SYNOPSIS
    Checks owners and modes on the host: what the app runs belongs to root alone, and what holds its secrets is closed to every other account. Changes nothing.

    .DESCRIPTION
    For the end of a deploy, so a change of owner or mode that would let one account on the
    host reach another's data, or replace what a service runs, shows the next time the
    project deploys. One remote call on the held connection, as the SSH user, who must be
    root to read every folder.

    Each -RootOwned path, and everything under it, must belong to root, with no write for
    its group or others; so must every folder above it, up to /, since whoever can write a
    folder can replace what is in it. A folder above it may be open to everyone's writes
    only with the sticky bit (/tmp's 1777), which lets no one rename another's entry. A
    symbolic link given is followed; one inside is passed over.

    A -Private path itself may grant others nothing (no o bits): its files' contents and
    names are for its owner and group alone. Below it, whatever another account could reach,
    through folders that all let others in (o+x), may grant them nothing either; what sits
    inside a folder closed to them is out of their reach whatever its own mode, so an app
    writing files with a umask of 022 into its closed data folder passes. A -Private path
    inside a -RootOwned one is passed over by the root check, as the folder the account
    writes in a tree root owns.

    A path that isn't on the host is a problem too, so a misnamed one can't pass. Each
    problem is a line naming the path, its owner and group and its mode, at most ten for
    each path given. With any, it throws, and nothing on the host was changed.

    .PARAMETER RootOwned
    Absolute paths that root alone may change: a service's binary, /opt/<app>, a plugin
    package it hands out, a PHP site's code and vendor/.

    .PARAMETER Private
    Absolute paths that hold secrets or private data: a database and its folder, an env
    file, logs, a framework's cached settings.

    .PARAMETER AsScript
    Return the remote script instead of running it.

    .PARAMETER Connection
    The connection to use; by default the one Open-DeployConnection stored.

    .PARAMETER NoRetry
    Never retry, even after a dropped connection.

    .EXAMPLE
    Test-RemotePermission -RootOwned '/opt/example' -Private '/opt/example/data', '/etc/example/env'
    #>
    [CmdletBinding()]
    [OutputType([void])]
    param(
        [ValidateScript({ foreach ($path in $_) { Assert-RemoteFilePath -Value $path -What 'RootOwned' }; $true })]
        [string[]]$RootOwned = @(),

        [ValidateScript({ foreach ($path in $_) { Assert-RemoteFilePath -Value $path -What 'Private' }; $true })]
        [string[]]$Private = @(),

        [switch]$AsScript,

        [object]$Connection,

        [switch]$NoRetry
    )
    if (-not ($RootOwned.Count + $Private.Count)) {
        throw 'Give Test-RemotePermission a -RootOwned or a -Private path to check.'
    }
    $variable = [ordered]@{
        root_owned = $RootOwned -join "`n"
        private    = $Private -join "`n"
    }
    $body = @'
problems=0
problem() {
  echo "  $1" >&2
  problems=$((problems + 1))
}
# Whether a path is a -Private one or inside one.
is_private() {
  local q
  while IFS= read -r q; do
    [ -n "$q" ] || continue
    case "$1/" in "$q"/*) return 0 ;; esac
  done <<<"$private"
  return 1
}
# Each line find printed (path, a tab, owner:group and mode) as a problem, at most ten.
report() {
  local f info shown=0 more=0
  while IFS=$'\t' read -r f info; do
    if [ "$1" = root ] && is_private "$f"; then continue; fi
    if [ "$shown" -lt 10 ]; then
      if [ "$1" = root ]; then
        problem "$f is ${info% *}, mode ${info##* }: it must be root's, and no one else may write it."
      else
        problem "$f is ${info% *}, mode ${info##* }: every account on the host can reach it; it must be closed to others (chmod o-rwx)."
      fi
      shown=$((shown + 1))
    else
      more=$((more + 1))
    fi
  done
  if [ "$more" -gt 0 ]; then problem "...and $more more under $2."; fi
}
checked=0
while IFS= read -r p; do
  [ -n "$p" ] || continue
  checked=$((checked + 1))
  if [ ! -e "$p" ]; then
    problem "$p isn't on the host."
    continue
  fi
  report root "$p" < <(find -H "$p" ! -type l \( ! -user root -o -perm /022 \) -printf '%p\t%u:%g %m\n')
  d=$(dirname -- "$(readlink -f -- "$p")")
  while :; do
    set -- $(stat -c '%U:%G %a' -- "$d")
    if [ "${1%%:*}" != root ] || { [ $((8#$2 & 8#022)) -ne 0 ] && [ $((8#$2 & 8#1000)) -eq 0 ]; }; then
      problem "$d, a folder above $p, is $1, mode $2: it must be root's, and no one else may write it, or $p can be replaced."
    fi
    [ "$d" = / ] && break
    d=$(dirname -- "$d")
  done
done <<<"$root_owned"
while IFS= read -r p; do
  [ -n "$p" ] || continue
  checked=$((checked + 1))
  if [ ! -e "$p" ]; then
    problem "$p isn't on the host."
    continue
  fi
  # Below the path, only what another account can reach: a folder it can't enter (no o+x)
  # is reported for its own mode, if open, and not walked into.
  report private "$p" < <(find -H "$p" ! -type l -perm /007 -printf '%p\t%u:%g %m\n' , -type d ! -perm -001 -prune)
done <<<"$private"
where="the $checked paths"
if [ "$checked" -eq 1 ]; then where='the 1 path'; fi
if [ "$problems" -gt 0 ]; then
  what="$problems problems"
  if [ "$problems" -eq 1 ]; then what='1 problem'; fi
  echo "Owners and modes: $what in $where checked; nothing was changed." >&2
  exit 3
fi
echo "Owners and modes are as they should be in $where checked."
'@
    $remote = Join-ShellScript -Variable $variable -Body @($body)
    if ($AsScript) { return $remote }
    Invoke-RemoteFlow -Connection $Connection -Script $remote -NoRetry:$NoRetry -FailureMessage "Owners or modes on the host aren't as they should be, as listed above; nothing was changed"
}

#endregion

#region Smoke check

function Add-DeployToken {
    <#
    .SYNOPSIS
    The URL with a deploy=<token> query parameter added, before any #fragment, so no cached answer can be served for it.
    #>
    param([string]$Uri, [string]$Token)
    $fragment = ''
    $hash = $Uri.IndexOf('#')
    if ($hash -ge 0) {
        $fragment = $Uri.Substring($hash)
        $Uri = $Uri.Substring(0, $hash)
    }
    $separator = if ($Uri.Contains('?')) { '&' } else { '?' }
    "$Uri${separator}deploy=$([uri]::EscapeDataString($Token))$fragment"
}

function Test-ReportedVersion {
    <#
    .SYNOPSIS
    Whether a health answer reports a version: its JSON's top-level version field, or else the version as a whole word in the body; a leading v is ignored on both sides. Returns what it found, for the message.
    #>
    param([string]$Content, [string]$Version)
    $want = $Version -replace '^v', ''
    $json = $null
    try { $json = $Content | ConvertFrom-Json -ErrorAction Stop } catch { $json = $null }
    if ($json -is [pscustomobject] -and $json.PSObject.Properties['version']) {
        $found = [string]$json.version
        return [pscustomobject]@{ Ok = (($found -replace '^v', '') -eq $want); Found = "version $found" }
    }
    $ok = $Content -match ('(?<![\w.-])v?' + [regex]::Escape($want) + '(?![\w.-])')
    [pscustomobject]@{ Ok = $ok; Found = '' }
}

function Invoke-SmokeCheck {
    <#
    .SYNOPSIS
    Fetches each listed URL from this machine, each with a fresh ?deploy= token, checks its status and optional text or version, and rolls back and throws if any fails.

    .DESCRIPTION
    The checks a deploy makes once the new release is in, such as a page that must name the
    build it ships, a form endpoint that must answer 405 to a GET, a /healthz that must
    report the new version, a POST whose answer must hold known words, or a plugin index
    that must list the new version. Each check is a URL with an expected status (200 unless
    given) and, optionally, text the body must contain (case-sensitive, as grep) or the
    version it must report. A redirect is never followed: a URL that redirects answers its
    3xx, so a check names the address that answers, or expects the redirect's status. A
    check is tried up to -Attempts times, -DelaySeconds apart. A line is printed for each.

    -SiteUrl adds the two checks most deploys make: with -Version, <SiteUrl>/healthz must
    report that version, and with -EntryScript, <SiteUrl>/ must name that script (the
    content-hashed bundle this build's index.html loads).

    Every request carries a query parameter of its own, deploy=<DeployId>-<attempt>, so
    neither Cloudflare nor any other cache can answer it with a copy from before the
    deploy. A check that must go out exactly as written says CacheBust = $false.

    A failed smoke check rolls back automatically: pass -Rollback with
    what puts the previous release back, or -NoRollback for a deploy with nothing to undo;
    it throws if given neither or both. When a check fails, -Rollback runs and the function
    throws, so the caller stops; with -PassThru it returns each result (Url, Method,
    Status, Ok, Reason) instead of throwing, after the rollback.

    .PARAMETER Url
    URLs that must answer 200.

    .PARAMETER Check
    One hashtable per check: Url (required), Status (a code or a list, default 200),
    Contains (text the body must hold), Version (the version the body must report, read as
    -Version reads it), Method (default GET), Body and ContentType (for a POST), and
    CacheBust ($false sends the URL without the deploy token).

    .PARAMETER SiteUrl
    The site's address, as visitors reach it, for -Version and -EntryScript.

    .PARAMETER Version
    The version <SiteUrl>/healthz must report: the top-level version field of its JSON, or
    else the version as a whole word in its body. A leading v is ignored on either side.

    .PARAMETER EntryScript
    Text <SiteUrl>/ must contain: the entry script this build's index.html names, such as
    /assets/index-B2x9kQ1c.js.

    .PARAMETER DeployId
    The token's stem; by default the time (UTC) and a random part.

    .PARAMETER Attempts
    How many times to try each URL before it counts as failed.

    .PARAMETER DelaySeconds
    The wait between attempts.

    .PARAMETER TimeoutSec
    The limit for each request, in seconds.

    .PARAMETER Rollback
    What puts the previous release back, run when a check fails, such as
    { Restore-RemoteDirectory -Live $live }.

    .PARAMETER NoRollback
    Say there is nothing to undo; a failure only throws.

    .PARAMETER PassThru
    Return the results, and do not throw on a failure.

    .EXAMPLE
    Invoke-SmokeCheck -Url 'https://example.com/' -Rollback { Restore-RemoteDirectory -Live '/var/www/example.com/dist' }

    .EXAMPLE
    Invoke-SmokeCheck -SiteUrl 'https://example.com' -Version $release.Tag -EntryScript '/assets/index-B2x9kQ1c.js' -Attempts 5 `
        -Rollback { Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' }

    .EXAMPLE
    Invoke-SmokeCheck -Check @(
        @{ Url = 'https://example.com/'; Contains = 'vue@3.5.0/' }
        @{ Url = 'https://example.com/contact.php'; Status = 405 }
    ) -NoRollback
    #>
    [CmdletBinding()]
    [OutputType([pscustomobject])]
    param(
        [Parameter(Position = 0)]
        [string[]]$Url = @(),

        [hashtable[]]$Check = @(),

        [string]$SiteUrl,

        [string]$Version,

        [string]$EntryScript,

        [ValidatePattern('^[A-Za-z0-9._-]+\z')]
        [string]$DeployId,

        [ValidateRange(1, 600)]
        [int]$Attempts = 1,

        [ValidateRange(0, 600)]
        [int]$DelaySeconds = 1,

        [ValidateRange(1, 600)]
        [int]$TimeoutSec = 20,

        [scriptblock]$Rollback,

        [switch]$NoRollback,

        [switch]$PassThru
    )
    if ($Rollback -and $NoRollback) { throw 'Pass -Rollback or -NoRollback, not both.' }
    if (-not $Rollback -and -not $NoRollback) {
        throw 'A failed smoke check rolls back: pass -Rollback with what puts the previous release back, or -NoRollback for a deploy with nothing to undo.'
    }
    if (($Version -or $EntryScript) -and -not $SiteUrl) { throw '-Version and -EntryScript check the site at -SiteUrl: pass it too.' }
    if (-not $DeployId) {
        $DeployId = '{0}-{1}' -f [datetime]::UtcNow.ToString('yyyyMMddHHmmss', [cultureinfo]::InvariantCulture), [guid]::NewGuid().ToString('N').Substring(0, 8)
    }
    $ProgressPreference = 'SilentlyContinue'
    $checks = [System.Collections.Generic.List[hashtable]]::new()
    foreach ($address in $Url) { $checks.Add(@{ Url = $address }) }
    foreach ($entry in $Check) { $checks.Add($entry) }
    if ($SiteUrl) {
        $site = $SiteUrl.TrimEnd('/')
        if ($Version) { $checks.Add(@{ Url = "$site/healthz"; Version = $Version }) }
        if ($EntryScript) { $checks.Add(@{ Url = "$site/"; Contains = $EntryScript }) }
    }
    if ($checks.Count -eq 0) { throw 'Nothing to check: pass -Url, -Check, or -SiteUrl with -Version or -EntryScript.' }

    $results = foreach ($entry in $checks) {
        if (-not $entry['Url']) { throw 'Every smoke check needs a Url.' }
        $method = if ($entry['Method']) { [string]$entry['Method'] } else { 'GET' }
        $expected = if ($entry.ContainsKey('Status')) { @($entry['Status'] | ForEach-Object { [int]$_ }) } else { @(200) }
        $text = [string]$entry['Contains']
        $wantVersion = [string]$entry['Version']
        $address = [string]$entry['Url']
        $bust = -not ($entry.ContainsKey('CacheBust') -and -not $entry['CacheBust'])
        # A redirect is the answer itself, never followed: a check passes on what the URL
        # answers, not on wherever it sends the request.
        $request = @{
            Method             = $method
            TimeoutSec         = $TimeoutSec
            SkipHttpErrorCheck = $true
            MaximumRedirection = 0
            ErrorAction        = 'SilentlyContinue'
        }
        if ($entry.ContainsKey('Body')) { $request.Body = $entry['Body'] }
        if ($entry.ContainsKey('ContentType')) { $request.ContentType = $entry['ContentType'] }

        $status = $null
        $reason = $null
        for ($attempt = 1; $attempt -le $Attempts; $attempt++) {
            $request.Uri = if ($bust) { Add-DeployToken -Uri $address -Token "$DeployId-$attempt" } else { $address }
            try {
                $response = Invoke-WebRequest @request
                $status = [int]$response.StatusCode
                $content = if ($response.Content -is [byte[]]) { [System.Text.Encoding]::UTF8.GetString($response.Content) } else { [string]$response.Content }
                $reported = if ($wantVersion -and $status -in $expected) { Test-ReportedVersion -Content $content -Version $wantVersion } else { $null }
                $reason = if ($status -notin $expected) {
                    "answered $status, expected $($expected -join ' or ')"
                } elseif ($text -and -not $content.Contains($text)) {
                    "answered $status but does not contain '$text'"
                } elseif ($reported -and -not $reported.Ok) {
                    if ($reported.Found) { "answered $status but reports $($reported.Found), not $wantVersion" } else { "answered $status but does not report $wantVersion" }
                } else {
                    $null
                }
            } catch {
                $status = $null
                $reason = "could not be fetched: $($_.Exception.Message)"
            }
            if (-not $reason) { break }
            if ($attempt -lt $Attempts) { Start-Sleep -Seconds $DelaySeconds }
        }

        if ($reason) {
            Write-Host "    FAILED: $method $address $reason" -ForegroundColor Red
        } else {
            $detail = if ($text) { ", contains '$text'" } elseif ($wantVersion) { ", reports $wantVersion" } else { '' }
            Write-Ok "$method $address -> $status$detail"
        }
        [pscustomobject]@{
            Url    = $address
            Method = $method
            Status = $status
            Ok     = -not $reason
            Reason = $reason
        }
    }

    $failed = @($results | Where-Object { -not $_.Ok })
    if ($failed.Count -gt 0 -and $Rollback) {
        Write-Host '    The smoke check failed; rolling back...' -ForegroundColor Yellow
        & $Rollback | Out-Host
    }
    if ($PassThru) { return $results }
    if ($failed.Count -gt 0) {
        $list = ($failed | ForEach-Object { "$($_.Method) $($_.Url) $($_.Reason)" }) -join "`n  - "
        $after = if ($Rollback) { 'It was rolled back.' } else { 'Nothing was rolled back (-NoRollback).' }
        throw "Smoke check failed:`n  - $list`n$after"
    }
}

#endregion

Export-ModuleMember -Alias 'Fail' -Function @(
    'Write-Step'
    'Write-Ok'
    'Exit-Deploy'
    'Resolve-DeploySetting'
    'Resolve-PuttyTool'
    'Resolve-TarTool'
    'Resolve-DeployConnection'
    'Open-DeployConnection'
    'Close-DeployConnection'
    'Invoke-RemoteWithRetry'
    'Invoke-Remote'
    'Invoke-RemoteStep'
    'Format-RemoteScript'
    'Expand-DeployTemplate'
    'Compress-DeployArchive'
    'Invoke-Upload'
    'Send-File'
    'Get-File'
    'Send-FileVerified'
    'Restore-Env'
    'Invoke-GoBuild'
    'Invoke-NpmBuild'
    'Invoke-PluginBuild'
    'Assert-CleanWorkingTree'
    'Get-ReleaseTag'
    'Get-DeployRelease'
    'Get-DeployedRelease'
    'Set-DeployedRelease'
    'New-ReleaseTree'
    'Remove-ReleaseTree'
    'Invoke-DeployBundle'
    'Install-ServiceBinary'
    'Restore-ServiceBinary'
    'Switch-RemoteDirectory'
    'Restore-RemoteDirectory'
    'Switch-RemoteItemSet'
    'Restore-RemoteItemSet'
    'Install-PythonEnvironment'
    'Backup-RemoteDatabase'
    'Export-PluginRepository'
    'Publish-PluginRepository'
    'Install-HostConfig'
    'Restore-HostConfig'
    'Install-BackupTimer'
    'Remove-BackupTimer'
    'Copy-LiveDatabase'
    'Remove-LiveCopy'
    'Copy-LiveFolder'
    'Sync-LiveFolder'
    'Get-ServiceMemory'
    'Test-RemotePermission'
    'Invoke-SmokeCheck'
)
