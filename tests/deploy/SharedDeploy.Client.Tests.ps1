#Requires -Version 7.4
# The two transport seams and the held connection, driven for real through stand-in ssh and
# plink scripts that run what the module hands the host here, under /bin/sh: a master or a
# holder is a marker file, and a command is the module's own fixed command, which reads the
# script from standard input and checks its SHA-256 before running it. Linux alone, since the
# stand-ins are shell scripts.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Mock -ModuleName SharedDeploy Write-Host { }
    Mock -ModuleName SharedDeploy Write-Progress { }
    # Every connection a stand-in opens counts here, so the window never makes a test wait.
    Mock -ModuleName SharedDeploy Wait-ConnectionSlot { }

    function Use-StandIn {
        # How the stand-ins behave next: a mode for a new master or holder, and markers.
        param([string]$Mode, [string[]]$Marker = @())
        foreach ($leaf in 'mode', 'up', 'vanish', 'refuse', 'cut', 'ssh-calls') { Remove-Item -LiteralPath (Join-Path $bin $leaf) -Force -ErrorAction SilentlyContinue }
        if ($Mode) { [System.IO.File]::WriteAllText((Join-Path $bin 'mode'), $Mode) }
        foreach ($leaf in $Marker) { [System.IO.File]::WriteAllText((Join-Path $bin $leaf), '') }
    }
    function Get-ClientConnection {
        # A connection whose client is the stand-in ssh, not yet held.
        $connection = Get-TestConnection
        $connection.Ssh = Join-Path $bin 'ssh'
        $connection.Client = $connection.Ssh
        $connection
    }
    function Invoke-InModule {
        param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
        & (Get-Module SharedDeploy) $ScriptBlock @ArgumentList
    }
}

Describe 'Through stand-in SSH clients' -Skip:(-not $IsLinux) {
    BeforeAll {
        $bin = Join-Path $TestDrive 'bin'
        $null = New-Item -ItemType Directory -Path $bin -Force
        $ssh = @'
#!/bin/sh
# ssh: a master is a file at its ControlPath; -O asks it; anything else is a command, run here
# through the master when its file is there, or through ProxyCommand when it is not.
d=$(dirname "$0")
path=; proxy=; op=; master=; prev=; last=
for a; do
  case "$prev" in
    -o) case "$a" in ControlPath=*) path=${a#ControlPath=} ;; ProxyCommand=*) proxy=${a#ProxyCommand=} ;; esac ;;
    -O) op=$a ;;
  esac
  if [ "$a" = -M ]; then master=1; fi
  prev=$a; last=$a
done
printf '%s\n' "$*" >> "$d/ssh-calls"
if [ -n "$op" ]; then
  [ -e "$path" ] || { echo 'Control socket connect: No such file or directory' >&2; exit 255; }
  if [ "$op" = exit ]; then rm -f "$path"; fi
  exit 0
fi
if [ -n "$master" ]; then
  case "$(cat "$d/mode" 2>/dev/null)" in
    hostkey) echo 'Host key verification failed.' >&2; exit 255 ;;
    refused) echo 'ssh: connect to host host.example.com port 22: Connection refused' >&2; exit 255 ;;
    nomaster) exit 0 ;;
    hang) exec sleep 30 ;;
  esac
  : > "$path"
  exit 0
fi
if [ -f "$d/vanish" ]; then rm -f "$d/vanish" "$path"; fi
if [ -n "$path" ] && [ "$path" != none ] && [ ! -e "$path" ]; then exec /bin/sh -c "$proxy"; fi
if [ -f "$d/refuse" ]; then echo 'ssh: connect to host host.example.com port 22: Connection refused' >&2; exit 255; fi
if [ -f "$d/cut" ]; then head -c 5 | /bin/sh -c "$last"; exit $?; fi
exec /bin/sh -c "$last"
'@
        $plink = @'
#!/bin/sh
# plink: the holder (-N) is the file "up" while it runs; -shareexists asks for it; anything
# else is a command, run here.
d=$(dirname "$0")
holder=; exists=; last=
for a; do
  case "$a" in -N) holder=1 ;; -shareexists) exists=1 ;; esac
  last=$a
done
if [ -n "$exists" ]; then [ -e "$d/up" ]; exit $?; fi
if [ -n "$holder" ]; then
  if [ "$(cat "$d/mode" 2>/dev/null)" = hostkey ]; then echo 'FATAL ERROR: Host key not in manually configured list' >&2; exit 1; fi
  : > "$d/up"
  exec sleep 300
fi
exec /bin/sh -c "$last"
'@
        foreach ($tool in @(@('ssh', $ssh), @('plink', $plink))) {
            $path = Join-Path $bin $tool[0]
            [System.IO.File]::WriteAllText($path, $tool[1].Replace("`r", ''))
            [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }

        $key = Join-Path $TestDrive 'deploy-key'
        [System.IO.File]::WriteAllText($key, "made up`n")
        [System.IO.File]::SetUnixFileMode($key, [System.IO.UnixFileMode]'UserRead, UserWrite')
        $runtime = Join-Path $TestDrive 'run'
        $null = New-Item -ItemType Directory -Path $runtime -Force
        $savedRuntime = $env:XDG_RUNTIME_DIR
        $savedPath = $env:PATH
        $env:XDG_RUNTIME_DIR = $runtime
        $env:PATH = $bin + [System.IO.Path]::PathSeparator + $env:PATH
    }
    AfterAll {
        $env:XDG_RUNTIME_DIR = $savedRuntime
        $env:PATH = $savedPath
    }
    BeforeEach { Use-StandIn }

    Context 'Invoke-SshOnce' {
        It 'runs a script whole, its errors merged into its output in order, and gives its exit code' {
            $result = Invoke-InModule { param($Connection) Invoke-SshOnce -Connection $Connection -Script "echo one`necho two >&2`necho three`nexit 3" } (Get-ClientConnection)
            $result.ExitCode | Should -Be 3
            $result.Started | Should -BeTrue
            $result.Lines | Should -Be @('one', 'two', 'three')
            @($result.ClientError).Count | Should -Be 0
        }

        It 'sends the script without its CRs, and reads its output as UTF-8' {
            $word = "caf$([char]0x00E9)"
            $result = Invoke-InModule { param($Connection, $Script) Invoke-SshOnce -Connection $Connection -Script $Script } (Get-ClientConnection), "printf '%s|' a`r`nprintf '%s' '$word'`r`n"
            $result.Lines | Should -Be @("a|$word")
        }

        It 'runs none of a script that arrives incomplete' {
            $mark = Join-Path $TestDrive 'ran'
            Use-StandIn -Marker 'cut'
            $result = Invoke-InModule { param($Connection, $Script) Invoke-SshOnce -Connection $Connection -Script $Script } (Get-ClientConnection), "touch '$mark'"
            $result.ExitCode | Should -Be 125
            $result.Started | Should -BeFalse
            $result.ClientError | Should -Be @('The script reached the host incomplete, so none of it ran.')
            Test-Path -LiteralPath $mark | Should -BeFalse
        }

        It 'keeps the client''s own error output apart, for a run that never started' {
            Use-StandIn -Marker 'refuse'
            $result = Invoke-InModule { param($Connection) Invoke-SshOnce -Connection $Connection -Script 'echo hi' } (Get-ClientConnection)
            $result.ExitCode | Should -Be 255
            $result.Started | Should -BeFalse
            $result.ClientError | Should -Be @('ssh: connect to host host.example.com port 22: Connection refused')
        }

        It 'counts a connection it opens, and none for a channel of the held master' {
            $null = Invoke-InModule { param($Connection) Invoke-SshOnce -Connection $Connection -Script 'true' } (Get-ClientConnection)
            Should -Invoke Wait-ConnectionSlot -ModuleName SharedDeploy -Times 1 -Exactly
            $held = Get-ClientConnection
            $held.Opened = $true
            $held.ControlPath = Join-Path $TestDrive 'master'
            [System.IO.File]::WriteAllText($held.ControlPath, '')
            (Invoke-InModule { param($Connection) Invoke-SshOnce -Connection $Connection -Script 'echo held' } $held).Lines | Should -Be @('held')
            Should -Invoke Wait-ConnectionSlot -ModuleName SharedDeploy -Times 1 -Exactly
        }
    }

    Context 'Invoke-SshStream' {
        BeforeAll {
            $bytes = [byte[]]::new(2MB + 7)
            [System.Random]::new(7).NextBytes($bytes)
            $source = Join-Path $TestDrive 'source.bin'
            [System.IO.File]::WriteAllBytes($source, $bytes)
            $sourceHash = (Get-FileHash -LiteralPath $source -Algorithm SHA256).Hash
            function Invoke-Stream {
                param([hashtable]$Stream)
                $Stream.Connection = Get-ClientConnection
                if (-not $Stream.ContainsKey('TimeoutSeconds')) { $Stream.TimeoutSeconds = 60 }
                Invoke-InModule { param($Stream) Invoke-SshStream @Stream -Activity 'Test' -Status 'test' } $Stream
            }
        }

        It 'uploads a file byte for byte as the command''s standard input' {
            $target = Join-Path $TestDrive 'uploaded.bin'
            $result = Invoke-Stream @{ Command = "cat > '$target'"; InputFile = $source }
            $result.Ok | Should -BeTrue
            $result.Err | Should -BeExactly ''
            (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash | Should -Be $sourceHash
        }

        It 'downloads the command''s standard output byte for byte' {
            $target = Join-Path $TestDrive 'downloaded.bin'
            $result = Invoke-Stream @{ Command = "cat '$source'"; OutputFile = $target }
            $result.Ok | Should -BeTrue
            (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash | Should -Be $sourceHash
        }

        It 'gives the client''s error output when the command fails' {
            $result = Invoke-Stream @{ Command = "cat '$TestDrive/missing.bin'"; OutputFile = (Join-Path $TestDrive 'none.bin') }
            $result.Ok | Should -BeFalse
            $result.Err | Should -Match 'No such file or directory'
        }

        It 'fails an upload the client stopped taking part way, though the command ended well' {
            $target = Join-Path $TestDrive 'truncated.bin'
            $result = Invoke-Stream @{ Command = "head -c 10 > '$target'"; InputFile = $source }
            $result.Ok | Should -BeFalse
            $result.Err | Should -Match 'stopped taking the file part way'
            (Get-Item -LiteralPath $target).Length | Should -Be 10
        }

        It 'stops a transfer that runs past its time' {
            $result = Invoke-Stream @{ Command = 'exec sleep 20'; TimeoutSeconds = 1 }
            $result.Ok | Should -BeFalse
            $result.Err | Should -Be 'The transfer exceeded 1s and was stopped.'
            $result.Elapsed.TotalSeconds | Should -BeLessThan 10
        }
    }

    Context 'Get-File and Invoke-Upload' {
        It 'downloads a file and checks it against the SHA-256 the host gives' {
            $source = Join-Path $TestDrive 'remote.db'
            [System.IO.File]::WriteAllText($source, 'rows' * 1000)
            $target = Join-Path $TestDrive 'pulled/remote.db'
            Get-File -Source $source -Destination $target -Connection (Get-ClientConnection) | Should -BeTrue
            [System.IO.File]::ReadAllText($target) | Should -Be ('rows' * 1000)
        }

        It 'uploads under umask 077, into a folder it makes' {
            $source = Join-Path $TestDrive 'archive.tgz'
            [System.IO.File]::WriteAllText($source, 'archive')
            $target = Join-Path $TestDrive 'deep/er/archive.tgz'
            (Invoke-Upload -Path $source -Destination $target -Connection (Get-ClientConnection)).Ok | Should -BeTrue
            [System.IO.File]::ReadAllText($target) | Should -Be 'archive'
            [System.IO.File]::GetUnixFileMode($target) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite')
        }
    }

    Context 'The held OpenSSH connection' {
        It 'opens a master, runs each step through it, reconnects when it goes mid-step, and closes it' {
            $connection = Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport OpenSSH
            try {
                $connection.Opened | Should -BeTrue
                $connection.SshFolder | Should -BeLike "$runtime/shared-deploy-ssh-*"
                ([System.IO.File]::GetUnixFileMode($connection.SshFolder)) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
                Test-Path -LiteralPath $connection.ControlPath | Should -BeTrue
                Invoke-Remote 'echo first' -Connection $connection | Should -Be 'first'

                Use-StandIn -Marker 'vanish'
                Invoke-Remote 'echo second' -Connection $connection | Should -Be 'second'
                Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*Reconnected to deploy@host.example.com*' }
                Test-Path -LiteralPath $connection.ControlPath | Should -BeTrue
            } finally {
                Close-DeployConnection -Connection $connection
            }
            $connection.Opened | Should -BeFalse
            Test-Path -Path (Join-Path $runtime 'shared-deploy-ssh-*') | Should -BeFalse
        }

        It 'reconnects before a step when the master had gone' {
            $connection = Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport OpenSSH
            try {
                Remove-Item -LiteralPath $connection.ControlPath
                Invoke-Remote 'echo after' -Connection $connection | Should -Be 'after'
                Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*The shared SSH connection had closed.*' }
            } finally {
                Close-DeployConnection -Connection $connection
            }
        }

        It 'says why a master did not come up: <Mode>' -TestCases @(
            @{ Mode = 'hostkey'; HostKey = $true; Refused = $false; Message = 'Host key verification failed.' }
            @{ Mode = 'refused'; HostKey = $false; Refused = $true; Message = 'ssh: connect to host host.example.com port 22: Connection refused' }
            @{ Mode = 'nomaster'; HostKey = $false; Refused = $false; Message = 'ssh exited with code 0, and no master answers on its socket.' }
            @{ Mode = 'hang'; HostKey = $false; Refused = $false; Message = 'No shared connection after 1s.' }
        ) {
            Use-StandIn -Mode $Mode
            $connection = Get-ClientConnection
            $connection.OpenTimeoutSeconds = 1
            try {
                $result = Invoke-InModule { param($Connection) Connect-UpstreamOnce -Connection $Connection } $connection
                $result.Ok | Should -BeFalse
                $result.HostKey | Should -Be $HostKey
                $result.Refused | Should -Be $Refused
                $result.Message | Should -Be $Message
            } finally {
                Invoke-InModule { param($Connection) Remove-SshFolder -Connection $Connection -Confirm:$false } $connection
            }
        }

        It 'refuses to open when the host key is refused, removing the connection''s folder' {
            Use-StandIn -Mode 'hostkey'
            { Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport OpenSSH } | Should -Throw 'ssh refused the host key of deploy@host.example.com*'
            Test-Path -Path (Join-Path $runtime 'shared-deploy-ssh-*') | Should -BeFalse
        }

        It 'ends a master and removes the folder a PowerShell that has ended left behind' {
            $stale = Join-Path $runtime 'shared-deploy-ssh-2147483647-0123abcd'
            $null = New-Item -ItemType Directory -Path $stale -Force
            [System.IO.File]::WriteAllText((Join-Path $stale 'master'), '')
            $mine = Join-Path $runtime "shared-deploy-ssh-$PID-0123abcd"
            $null = New-Item -ItemType Directory -Path $mine -Force
            Invoke-InModule { param($Ssh, $Base) Remove-StaleSshFolder -Ssh $Ssh -Base $Base -Confirm:$false } (Join-Path $bin 'ssh'), $runtime
            Test-Path -LiteralPath $stale | Should -BeFalse
            Test-Path -LiteralPath $mine | Should -BeTrue
            [System.IO.File]::ReadAllText((Join-Path $bin 'ssh-calls')) | Should -Match ([regex]::Escape("-O exit -o BatchMode=yes -o LogLevel=QUIET -o ControlPath=$stale/master -- left-behind"))
            Remove-Item -LiteralPath $mine -Recurse -Force
        }

        It 'leaves a folder named past a process ID''s range to be removed, and one past ten digits alone' {
            $stale = Join-Path $runtime 'shared-deploy-ssh-9999999999-0123abcd'
            $other = Join-Path $runtime 'shared-deploy-ssh-99999999999-0123abcd'
            $null = New-Item -ItemType Directory -Path $stale, $other -Force
            Invoke-InModule { param($Ssh, $Base) Remove-StaleSshFolder -Ssh $Ssh -Base $Base -Confirm:$false } (Join-Path $bin 'ssh'), $runtime
            Test-Path -LiteralPath $stale | Should -BeFalse
            Test-Path -LiteralPath $other | Should -BeTrue
            Remove-Item -LiteralPath $other -Recurse -Force
        }

        It 'passes over a runtime folder <Name>, for the temp folder' -ForEach @(
            @{ Name = 'with a space in its path'; Kind = 'space' }
            @{ Name = 'whose socket path is too long once ssh adds its 17 bytes'; Kind = 'long' }
            @{ Name = 'that others can write, with no sticky bit'; Kind = 'open' }
        ) {
            $unusable = switch ($Kind) {
                'space' { Join-Path $TestDrive 'run time' }
                'open' { Join-Path $TestDrive 'open' }
                'long' {
                    # The connection's folder 88 characters long: a socket's path takes it with
                    # /master after it, but not ssh's temporary name beside that.
                    $name = 'shared-deploy-ssh-{0}-01234567' -f $PID
                    Join-Path $TestDrive ('d' * (86 - $TestDrive.Length - $name.Length))
                }
            }
            $null = New-Item -ItemType Directory -Path $unusable -Force
            if ($Kind -eq 'open') { [System.IO.File]::SetUnixFileMode($unusable, [System.IO.UnixFileMode]511) }
            $env:XDG_RUNTIME_DIR = $unusable
            try {
                $folder = Invoke-InModule { param($Connection) Get-SshFolder -Connection $Connection } (Get-ClientConnection)
                $folder | Should -BeLike (Join-Path ([System.IO.Path]::GetTempPath()) 'shared-deploy-ssh-*')
                Remove-Item -LiteralPath $folder -Recurse -Force
            } finally {
                $env:XDG_RUNTIME_DIR = $runtime
            }
        }
    }

    Context 'The held plink connection' {
        It 'holds a shared connection, runs each step through it, and ends the holder when closed' {
            $connection = Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport Plink
            $holder = $connection.Holder
            try {
                $connection.Opened | Should -BeTrue
                $holder.HasExited | Should -BeFalse
                Invoke-Remote 'echo shared' -Connection $connection | Should -Be 'shared'
            } finally {
                Close-DeployConnection -Connection $connection
            }
            $holder.HasExited | Should -BeTrue
            $connection.Holder | Should -BeNullOrEmpty
        }

        It 'refuses to open when plink refuses the host key' {
            Use-StandIn -Mode 'hostkey'
            { Open-DeployConnection -VpsHost 'host.example.com' -VpsUser 'deploy' -KeyPath $key -Transport Plink -HostKey 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8' } |
                Should -Throw 'plink refused the host key of deploy@host.example.com, which is not the pinned key (SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8)*'
        }
    }
}
