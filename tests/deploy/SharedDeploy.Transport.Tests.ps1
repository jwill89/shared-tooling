#Requires -Version 7.4
# The SSH client's arguments for each transport, the count of connections the host's rate
# limit allows, and what a remote step does when its connection drops, its host key is
# refused or it never starts: with the two transport seams, Invoke-SshOnce and
# Invoke-SshStream, standing in for the client.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Mock -ModuleName SharedDeploy Write-Host { }

    $edFingerprint = 'SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8'
    $edKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAICYWAbaOnT2nCv2XUcC4yUG5+BUnm668JSz+yj91Orra'

    function Invoke-InModule {
        # Runs a block inside the module, so its private functions can be called.
        param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
        & (Get-Module SharedDeploy) $ScriptBlock @ArgumentList
    }
    function Get-RunResult {
        # What Invoke-SshOnce returns for one run.
        param([int]$ExitCode = 0, [string[]]$Line = @(), [string[]]$ClientError = @(), [switch]$NotStarted)
        [pscustomobject]@{
            ExitCode    = $ExitCode
            Lines       = [string[]]@(@($Line) + @($ClientError))
            ClientError = [string[]]@($ClientError)
            Started     = -not $NotStarted
        }
    }
    function Get-StreamResult {
        # What Invoke-SshStream returns for one transfer.
        param([switch]$Failed, [string]$Err = '')
        [pscustomobject]@{ Ok = -not $Failed; Err = $Err; Elapsed = [timespan]::FromSeconds(1) }
    }
    function Get-PlinkConnection {
        $connection = Get-TestConnection
        $connection.Transport = 'Plink'
        $connection.Client = 'plink'
        $connection.Plink = 'plink'
        $connection.Ssh = $null
        $connection.KeyPath = 'C:\Keys\deploy.ppk'
        $connection
    }
    function Get-PinnedConnection {
        # An OpenSSH connection with its host key pinned.
        param([string]$Pin)
        $connection = Get-TestConnection
        $connection.KeyPath = '/home/deploy/.ssh/deploy-key'
        $connection.HostKey = $Pin
        $connection.HostKeyPin = Invoke-InModule { param($Pin) ConvertFrom-HostKeyPin -Pin $Pin } $Pin
        $connection
    }
    function Get-OptionValue {
        # The -o values of an ssh argument list.
        param([string[]]$Argument)
        for ($i = 0; $i -lt $Argument.Count - 1; $i++) {
            if ($Argument[$i] -ceq '-o') { $Argument[$i + 1] }
        }
    }
}

Describe 'Get-OpenSshOption' {
    It 'runs every call in batch mode with the key alone, checking the host key strictly and never against DNS, one connection a try, with no forwarding' {
        $connection = Get-TestConnection
        $connection.KeyPath = '/home/deploy/.ssh/deploy-key'
        $options = Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection
        $values = Get-OptionValue -Argument $options
        foreach ($want in 'BatchMode=yes', 'IdentitiesOnly=yes', 'StrictHostKeyChecking=yes', 'UpdateHostKeys=no', 'VerifyHostKeyDNS=no', 'ConnectionAttempts=1', 'ConnectTimeout=30',
            'ServerAliveInterval=15', 'ServerAliveCountMax=4', 'ForwardAgent=no', 'ForwardX11=no', 'ClearAllForwardings=yes', 'PermitLocalCommand=no') {
            $values | Should -Contain $want
        }
        $values | Should -Not -Contain 'GlobalKnownHostsFile=/dev/null'
        @($values | Where-Object { $_ -like 'KnownHostsCommand=*' }).Count | Should -Be 0
        $options[-2..-1] | Should -Be @('-i', '/home/deploy/.ssh/deploy-key')
    }

    It 'checks a fingerprint pin against the key the host offers, of the type the pin names' {
        $connection = Get-PinnedConnection -Pin "256 $edFingerprint host.example.com (ED25519)"
        $values = Get-OptionValue -Argument (Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection)
        $values | Should -Contain 'GlobalKnownHostsFile=/dev/null'
        $values | Should -Contain 'UserKnownHostsFile=/dev/null'
        $values | Should -Contain "KnownHostsCommand=/bin/sh -c 'test `"`$1`" = $edFingerprint && echo `"`$2 `$3 `$4`"; exit 0' shared-deploy %f %H %t %K"
        $values | Should -Contain 'HostKeyAlgorithms=ssh-ed25519'
    }

    It 'names no algorithms for a bare fingerprint' {
        $connection = Get-PinnedConnection -Pin $edFingerprint
        $values = Get-OptionValue -Argument (Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection)
        @($values | Where-Object { $_ -like 'HostKeyAlgorithms=*' }).Count | Should -Be 0
    }

    It 'writes a pinned key to a known_hosts of the connection''s own, for any name, once' {
        $folder = Join-Path $TestDrive 'ssh'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Mock -ModuleName SharedDeploy Get-SshFolder { $folder }
        $connection = Get-PinnedConnection -Pin "$edKey host.example.com"
        $values = Get-OptionValue -Argument (Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection)
        $file = Join-Path $folder 'known_hosts'
        [System.IO.File]::ReadAllText($file) | Should -BeExactly "* $edKey`n"
        $values | Should -Contain "UserKnownHostsFile=$file"
        $values | Should -Contain 'GlobalKnownHostsFile=/dev/null'
        $values | Should -Contain 'HostKeyAlgorithms=ssh-ed25519'

        [System.IO.File]::WriteAllText($file, "kept`n")
        $null = Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection
        [System.IO.File]::ReadAllText($file) | Should -BeExactly "kept`n"
    }

    It 'turns off a KnownHostsCommand of the user''s own for a pinned key on OpenSSH <Version>: <Expected>' -TestCases @(
        @{ Version = '9.6'; Expected = $true }
        @{ Version = '8.5'; Expected = $true }
        @{ Version = '8.4'; Expected = $false }
    ) {
        $folder = Join-Path $TestDrive 'ssh-version'
        $null = New-Item -ItemType Directory -Path $folder -Force
        Mock -ModuleName SharedDeploy Get-SshFolder { $folder }
        $connection = Get-PinnedConnection -Pin $edKey
        $connection | Add-Member -NotePropertyName SshVersion -NotePropertyValue ([version]$Version) -Force
        $values = Get-OptionValue -Argument (Invoke-InModule { param($Connection) Get-OpenSshOption -Connection $Connection } $connection)
        ($values -contains 'KnownHostsCommand=none') | Should -Be $Expected
        @($values | Where-Object { $_ -like 'KnownHostsCommand=*' -and $_ -ne 'KnownHostsCommand=none' }).Count | Should -Be 0
    }
}

Describe 'Get-SshArgument' {
    Context 'on OpenSSH' {
        It 'opens a connection of its own, sharing none, before the master is held' {
            $connection = Get-TestConnection
            $call = Invoke-InModule { param($Connection) Get-SshArgument -Connection $Connection -Command 'echo hi' } $connection
            $call.NewConnection | Should -BeTrue
            $call.Arguments[0] | Should -Be '-T'
            Get-OptionValue -Argument $call.Arguments | Should -Contain 'ControlPath=none'
            $call.Arguments[-3..-1] | Should -Be @('--', 'root@host.example.com', 'echo hi')
        }

        It 'rides the held master, with a guard in place of a connection of its own if the master is gone' {
            $connection = Get-TestConnection
            $connection.Opened = $true
            $connection.ControlPath = '/run/user/1000/shared-deploy-ssh-1-abcdef01/master'
            $call = Invoke-InModule { param($Connection) Get-SshArgument -Connection $Connection -Command 'echo hi' } $connection
            $call.NewConnection | Should -BeFalse
            $values = Get-OptionValue -Argument $call.Arguments
            $values | Should -Contain 'ControlMaster=no'
            $values | Should -Contain 'ControlPath=/run/user/1000/shared-deploy-ssh-1-abcdef01/master'
            $values | Should -Contain ('ProxyCommand=' + (Invoke-InModule { $script:SshGuardCommand }))
        }

        It 'opens a connection of its own with -Own while the master is held' {
            $connection = Get-TestConnection
            $connection.Opened = $true
            $connection.ControlPath = '/tmp/master'
            $call = Invoke-InModule { param($Connection) Get-SshArgument -Connection $Connection -Command 'cat x' -Own } $connection
            $call.NewConnection | Should -BeTrue
            Get-OptionValue -Argument $call.Arguments | Should -Contain 'ControlPath=none'
        }

        It 'carries a command of any length' {
            $connection = Get-TestConnection
            $long = 'x' * 20000
            (Invoke-InModule { param($Connection, $Command) Get-SshArgument -Connection $Connection -Command $Command } $connection, $long).Arguments[-1] | Should -Be $long
        }
    }

    Context 'on plink' {
        It 'rides the shared connection with the pin and key' {
            $connection = Get-PlinkConnection
            $connection.Opened = $true
            $connection.HostKeyArgs = [string[]]@('-hostkey', $edFingerprint)
            $call = Invoke-InModule { param($Connection) Get-SshArgument -Connection $Connection -Command 'echo hi' } $connection
            $call.Arguments | Should -Be @('-batch', '-share', '-hostkey', $edFingerprint, '-i', 'C:\Keys\deploy.ppk', 'root@host.example.com', 'echo hi')
            $call.NewConnection | Should -BeFalse
        }

        It 'counts a new connection when none is held yet' {
            $call = Invoke-InModule { param($Connection) Get-SshArgument -Connection $Connection -Command 'echo hi' } (Get-PlinkConnection)
            $call.NewConnection | Should -BeTrue
            $call.Arguments[0..1] | Should -Be @('-batch', '-share')
        }

        It 'runs plink alone on a connection of its own with -Own, forwarding off' {
            $connection = Get-PlinkConnection
            $connection.Opened = $true
            $long = 'x' * 20000
            $call = Invoke-InModule { param($Connection, $Command) Get-SshArgument -Connection $Connection -Command $Command -Own } $connection, $long
            $call.Arguments[0..3] | Should -Be @('-batch', '-noshare', '-a', '-x')
            $call.Arguments[-1] | Should -Be $long
            $call.NewConnection | Should -BeTrue
        }

        It 'carries a command of 8 KB on the shared connection' {
            $call = Invoke-InModule { param($Connection, $Command) Get-SshArgument -Connection $Connection -Command $Command } (Get-PlinkConnection), ('x' * 8192)
            $call.Arguments[-1].Length | Should -Be 8192
        }

        It 'refuses, sending nothing, a command over 8 KB in UTF-8 on the shared connection' {
            $wide = [string][char]0x00E9 * 4097
            { Invoke-InModule { param($Connection, $Command) Get-SshArgument -Connection $Connection -Command $Command } (Get-PlinkConnection), $wide } |
                Should -Throw '*The remote command is 8194 bytes, over the 8192*Nothing was sent.'
        }
    }
}

Describe 'Invoke-SshOnce' {
    It 'refuses a script over the 128 KB a host runs as one command, before starting the client' {
        $connection = Get-TestConnection
        $connection.Client = Join-Path $TestDrive 'no-such-client'
        $script = 'x' * (128KB)
        { Invoke-InModule { param($Connection, $Script) Invoke-SshOnce -Connection $Connection -Script $Script } $connection, $script } |
            Should -Throw '*The remote script is 131072 bytes, over the 131071*Nothing was sent*'
    }
}

Describe 'Wait-ConnectionSlot' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Start-Sleep {
            $script:Slept.Add($Seconds)
            # The wait passes: the oldest connection leaves the window.
            & (Get-Module SharedDeploy) { $script:ConnectionTimes.RemoveAt(0) }
        }
        function Initialize-ConnectionTime {
            # The times the module opened its recent connections, so many seconds ago.
            param([double[]]$SecondsAgo)
            & (Get-Module SharedDeploy) {
                param($SecondsAgo)
                $script:ConnectionTimes.Clear()
                foreach ($ago in $SecondsAgo) { $script:ConnectionTimes.Add([datetime]::UtcNow.AddSeconds(-$ago)) }
            } $SecondsAgo
        }
        function Get-ConnectionCount { & (Get-Module SharedDeploy) { $script:ConnectionTimes.Count } }
    }
    BeforeEach { $script:Slept = [System.Collections.Generic.List[int]]::new() }
    AfterAll { Initialize-ConnectionTime -SecondsAgo @() }

    It 'counts a new connection at once while under the budget of four in 30 seconds' {
        Initialize-ConnectionTime -SecondsAgo 20, 10, 1
        Invoke-InModule { Wait-ConnectionSlot }
        $script:Slept.Count | Should -Be 0
        Get-ConnectionCount | Should -Be 4
    }

    It 'forgets connections older than the window' {
        Initialize-ConnectionTime -SecondsAgo 120, 60, 31, 30.5
        Invoke-InModule { Wait-ConnectionSlot }
        $script:Slept.Count | Should -Be 0
        Get-ConnectionCount | Should -Be 1
    }

    It 'waits for the oldest to leave the window before a fifth, saying why' {
        Initialize-ConnectionTime -SecondsAgo 20, 15, 10, 5
        Invoke-InModule { Wait-ConnectionSlot }
        $script:Slept.Count | Should -Be 1
        $script:Slept[0] | Should -BeIn 10, 11
        Get-ConnectionCount | Should -Be 4
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*before the next SSH connection*ufw limit ssh*' }
    }

    It 'waits at least a second' {
        Initialize-ConnectionTime -SecondsAgo 29.5, 20, 10, 5
        Invoke-InModule { Wait-ConnectionSlot }
        $script:Slept[0] | Should -Be 1
    }
}

Describe 'Test-ConnectionDropped' {
    It 'takes the client''s own <Name> for a dropped connection' -TestCases @(
        @{ Name = 'network error'; Text = 'FATAL ERROR: Network error: Software caused connection abort' }
        @{ Name = 'refusal'; Text = 'ssh: connect to host host.example.com port 22: Connection refused' }
        @{ Name = 'timeout'; Text = 'ssh: connect to host host.example.com port 22: Connection timed out' }
        @{ Name = 'reset'; Text = 'kex_exchange_identification: read: Connection reset by peer' }
        @{ Name = 'closed connection'; Text = 'Connection to host.example.com closed by remote host.' }
        @{ Name = 'lost channel'; Text = 'client_loop: send disconnect: Broken pipe' }
        @{ Name = 'lost master'; Text = 'mux_client_request_session: read from master failed: Broken pipe' }
        @{ Name = 'guard''s message'; Text = 'shared-deploy: the held SSH connection is gone, so nothing was sent' }
        @{ Name = 'server not responding'; Text = 'Timeout, server host.example.com not responding.' }
    ) {
        Invoke-InModule { param($Connection, $Text) Test-ConnectionDropped -Connection $Connection -ClientError $Text } (Get-TestConnection), $Text | Should -BeTrue
    }

    It 'never takes a host name the client could not resolve for a dropped connection: <Text>' -TestCases @(
        @{ Text = 'ssh: Could not resolve hostname host.example.com: Name or service not known' }
        @{ Text = 'ssh: Could not resolve hostname host.example.com: Temporary failure in name resolution' }
        @{ Text = 'FATAL ERROR: Host does not exist' }
    ) {
        Invoke-InModule { param($Connection, $Text) Test-ConnectionDropped -Connection $Connection -ClientError $Text } (Get-TestConnection), $Text | Should -BeFalse
    }

    It 'never takes a refused host key for a dropped connection, even with the master gone' {
        Mock -ModuleName SharedDeploy Test-SharedUpstream { $false }
        $connection = Get-TestConnection
        $connection.Opened = $true
        Invoke-InModule { param($Connection) Test-ConnectionDropped -Connection $Connection -ClientError 'Host key verification failed.' } $connection | Should -BeFalse
    }

    It 'takes a held connection whose master has gone for a dropped one, whatever the client said' {
        Mock -ModuleName SharedDeploy Test-SharedUpstream { $false }
        $connection = Get-TestConnection
        $connection.Opened = $true
        Invoke-InModule { param($Connection) Test-ConnectionDropped -Connection $Connection -ClientError @() } $connection | Should -BeTrue
    }

    It 'answers false for a step that failed on the host with its connection up' {
        Mock -ModuleName SharedDeploy Test-SharedUpstream { $true }
        $connection = Get-TestConnection
        $connection.Opened = $true
        Invoke-InModule { param($Connection) Test-ConnectionDropped -Connection $Connection -ClientError 'The script reached the host incomplete, so none of it ran.' } $connection | Should -BeFalse
    }
}

Describe 'Invoke-RemoteCore' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Start-Sleep { }
        Mock -ModuleName SharedDeploy Connect-SharedUpstream { $Connection.Opened = $true }
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Sent.Add($Script)
            $script:Answers.Dequeue()
        }
        $drop = 'FATAL ERROR: Network error: Software caused connection abort'
    }
    BeforeEach {
        $script:Sent = [System.Collections.Generic.List[string]]::new()
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        $script:Upstream = [System.Collections.Generic.Queue[bool]]::new()
        Mock -ModuleName SharedDeploy Test-SharedUpstream { if ($script:Upstream.Count) { $script:Upstream.Dequeue() } else { $true } }
    }

    It 'runs a step once when it succeeds, with its CRs removed' {
        $script:Answers.Enqueue((Get-RunResult -Line 'ok'))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script "echo a`r`necho b" } (Get-TestConnection)
        $result.ExitCode | Should -Be 0
        $script:Sent | Should -Be @("echo a`necho b")
    }

    It 'reconnects at once and runs the step once more when the held connection dropped' {
        $connection = Get-TestConnection
        $connection.Opened = $true
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError $drop))
        $script:Answers.Enqueue((Get-RunResult -Line 'ok'))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } $connection
        $result.ExitCode | Should -Be 0
        $script:Sent.Count | Should -Be 2
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Reconnect }
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'waits out the rate limit''s window before the retry when no connection is held' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError 'ssh: connect to host host.example.com port 22: Connection refused' -NotStarted))
        $script:Answers.Enqueue((Get-RunResult))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } (Get-TestConnection)
        $result.ExitCode | Should -Be 0
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Seconds -eq 35 }
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 0
    }

    It 'retries when the held connection''s master has gone, though the client said nothing' {
        $connection = Get-TestConnection
        $connection.Opened = $true
        # Up before the step, gone after it.
        $script:Upstream.Enqueue($true)
        $script:Upstream.Enqueue($false)
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255))
        $script:Answers.Enqueue((Get-RunResult))
        (Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } $connection).ExitCode | Should -Be 0
        $script:Sent.Count | Should -Be 2
    }

    It 'reconnects before the step when the held connection had already closed' {
        $connection = Get-TestConnection
        $connection.Opened = $true
        $script:Upstream.Enqueue($false)
        $script:Answers.Enqueue((Get-RunResult))
        $null = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } $connection
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Reconnect }
        $script:Sent.Count | Should -Be 1
    }

    It 'never retries a step that failed on the host, whatever its own output says' {
        $connection = Get-TestConnection
        $connection.Opened = $true
        $script:Answers.Enqueue((Get-RunResult -ExitCode 1 -Line 'curl: (7) Failed to connect to 127.0.0.1 port 8080: Connection refused'))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } $connection
        $result.ExitCode | Should -Be 1
        $script:Sent.Count | Should -Be 1
    }

    It 'throws at once, never retrying, when the client refused the host key' {
        $connection = Get-TestConnection
        $connection.HostKey = $edFingerprint
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError 'Host key verification failed.' -NotStarted))
        { Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } $connection } |
            Should -Throw "ssh refused the host key of root@host.example.com, which is not the pinned key ($edFingerprint), so nothing was sent: Host key verification failed.*"
        $script:Sent.Count | Should -Be 1
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'returns a run that never started without a retry when its connection did not drop' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 125 -ClientError 'The script reached the host incomplete, so none of it ran.' -NotStarted))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' } (Get-TestConnection)
        $result.Started | Should -BeFalse
        $script:Sent.Count | Should -Be 1
    }

    It 'never retries with -NoRetry' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError $drop))
        $result = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' -NoRetry } (Get-TestConnection)
        $result.ExitCode | Should -Be 255
        $script:Sent.Count | Should -Be 1
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'prints both attempts'' lines indented with -Echo, skipping blank ones' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -Line 'first', '' -ClientError $drop))
        $script:Answers.Enqueue((Get-RunResult -Line '  ', 'second'))
        $null = Invoke-InModule { param($Connection) Invoke-RemoteCore -Connection $Connection -Script 'step' -Echo } (Get-TestConnection)
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Object -ceq '    first' }
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Object -ceq '    second' }
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 0 -ParameterFilter { $Object -match '^\s+$' }
    }
}

Describe 'Connect-SharedUpstream' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Start-Sleep { }
        Mock -ModuleName SharedDeploy Disconnect-SharedUpstream { }
        Mock -ModuleName SharedDeploy Connect-UpstreamOnce { $script:Tries.Dequeue() }
        function Get-TryResult {
            param([switch]$Ok, [switch]$HostKey, [switch]$Refused, [string]$Message = '')
            [pscustomobject]@{ Ok = [bool]$Ok; HostKey = [bool]$HostKey; Refused = [bool]$Refused; Message = $Message }
        }
    }
    BeforeEach { $script:Tries = [System.Collections.Generic.Queue[object]]::new() }

    It 'holds the connection when it comes up at once' {
        $connection = Get-TestConnection
        $script:Tries.Enqueue((Get-TryResult -Ok))
        Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } $connection
        $connection.Opened | Should -BeTrue
        Should -Invoke Disconnect-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'tries once more after 35 seconds when refused, as the rate limit refuses' {
        $connection = Get-TestConnection
        $script:Tries.Enqueue((Get-TryResult -Refused -Message 'Connection refused'))
        $script:Tries.Enqueue((Get-TryResult -Ok))
        Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection -Reconnect } $connection
        $connection.Opened | Should -BeTrue
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Seconds -eq 35 }
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*Reconnected to root@host.example.com*' }
    }

    It 'throws the host key message at once, never waiting' {
        $connection = Get-PlinkConnection
        $connection.Opened = $true
        $script:Tries.Enqueue((Get-TryResult -HostKey -Message 'FATAL ERROR: Host key did not appear in manually configured list'))
        { Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } $connection } | Should -Throw "plink refused the host key of root@host.example.com, which is not PuTTY's cached key*"
        $connection.Opened | Should -BeFalse
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'throws the host key message when the second try meets it' {
        $script:Tries.Enqueue((Get-TryResult -Refused -Message 'Connection refused'))
        $script:Tries.Enqueue((Get-TryResult -HostKey -Message 'Host key verification failed.'))
        { Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } (Get-TestConnection) } | Should -Throw 'ssh refused the host key*'
    }

    It 'names <Agent> for a key with a passphrase when it cannot connect' -TestCases @(
        @{ Transport = 'OpenSSH'; Agent = 'ssh-agent' }
        @{ Transport = 'Plink'; Agent = 'Pageant' }
    ) {
        $connection = if ($Transport -eq 'Plink') { Get-PlinkConnection } else { Get-TestConnection }
        $script:Tries.Enqueue((Get-TryResult -Refused -Message 'Connection refused'))
        $script:Tries.Enqueue((Get-TryResult -Refused -Message 'Connection refused'))
        { Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } $connection } |
            Should -Throw "Could not open the SSH connection to root@host.example.com: Connection refused*must be loaded into $Agent first*"
        $connection.Opened | Should -BeFalse
    }

    It 'fails at once, saying so, when the client cannot resolve the host''s name' {
        $script:Tries.Enqueue((Get-TryResult -Refused -Message 'ssh: Could not resolve hostname host.example.com: Name or service not known'))
        { Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } (Get-TestConnection) } |
            Should -Throw '*could not resolve the host name host.example.com*Name or service not known*VpsHost*'
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
        Should -Invoke Connect-UpstreamOnce -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'does not wait when the failure was not a refusal' {
        $script:Tries.Enqueue((Get-TryResult -Message 'No shared connection after 30s.'))
        { Invoke-InModule { param($Connection) Connect-SharedUpstream -Connection $Connection } (Get-TestConnection) } | Should -Throw '*No shared connection after 30s.*'
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
        Should -Invoke Connect-UpstreamOnce -ModuleName SharedDeploy -Times 1 -Exactly
    }
}

Describe 'Invoke-StreamWithRetry' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Start-Sleep { }
        Mock -ModuleName SharedDeploy Confirm-SharedUpstream { }
        Mock -ModuleName SharedDeploy Resume-DeployConnection { }
        Mock -ModuleName SharedDeploy Invoke-SshStream { $script:Streams.Dequeue() }
        function Invoke-Stream {
            param([object]$Connection, [switch]$Own, [switch]$NoRetry)
            $stream = @{ Connection = $Connection; Command = 'cat > x'; InputFile = 'x'; Activity = 'Uploading'; Status = 'x'; TimeoutSeconds = 900; Own = [bool]$Own }
            Invoke-InModule { param($Stream, $NoRetry) Invoke-StreamWithRetry -Stream $Stream -NoRetry:$NoRetry } $stream, ([bool]$NoRetry)
        }
    }
    BeforeEach { $script:Streams = [System.Collections.Generic.Queue[object]]::new() }

    It 'tries a transfer on a connection of its own once more after 35 seconds when its connection failed' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'FATAL ERROR: Network error: Connection refused'))
        $script:Streams.Enqueue((Get-StreamResult))
        (Invoke-Stream -Connection (Get-PlinkConnection) -Own).Ok | Should -BeTrue
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Seconds -eq 35 }
        Should -Invoke Confirm-SharedUpstream -ModuleName SharedDeploy -Times 0
    }

    It 'does not retry a transfer on a connection of its own whose host name did not resolve' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'ssh: Could not resolve hostname host.example.com: Temporary failure in name resolution'))
        (Invoke-Stream -Connection (Get-PlinkConnection) -Own).Ok | Should -BeFalse
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
        Should -Invoke Invoke-SshStream -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'does not retry a transfer that failed on the host' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'cat: x: Permission denied'))
        (Invoke-Stream -Connection (Get-PlinkConnection) -Own).Err | Should -Be 'cat: x: Permission denied'
        Should -Invoke Invoke-SshStream -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'never retries a refused host key, and says what to check' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'FATAL ERROR: Host key not in manually configured list'))
        $result = Invoke-Stream -Connection (Get-PlinkConnection) -Own
        $result.Ok | Should -BeFalse
        $result.Err | Should -BeLike 'plink refused the host key of root@host.example.com*Host key not in manually configured list*'
        Should -Invoke Invoke-SshStream -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'does not retry with -NoRetry' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'Network error: Connection reset by peer'))
        (Invoke-Stream -Connection (Get-PlinkConnection) -Own -NoRetry).Ok | Should -BeFalse
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'checks the held connection first, and reconnects and retries a transfer on it that dropped' {
        $connection = Get-TestConnection
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'client_loop: send disconnect: Broken pipe'))
        $script:Streams.Enqueue((Get-StreamResult))
        (Invoke-Stream -Connection $connection).Ok | Should -BeTrue
        Should -Invoke Confirm-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly
        Should -Invoke Resume-DeployConnection -ModuleName SharedDeploy -Times 1 -Exactly
    }

    It 'leaves a transfer on the held connection that failed on the host' {
        $script:Streams.Enqueue((Get-StreamResult -Failed -Err 'No space left on device'))
        (Invoke-Stream -Connection (Get-TestConnection)).Ok | Should -BeFalse
        Should -Invoke Resume-DeployConnection -ModuleName SharedDeploy -Times 0
    }
}

Describe 'Resume-DeployConnection and Confirm-SharedUpstream' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Start-Sleep { }
        Mock -ModuleName SharedDeploy Connect-SharedUpstream { }
    }

    It 'reconnects at once when the connection is held' {
        $connection = Get-TestConnection
        $connection.Opened = $true
        Invoke-InModule { param($Connection) Resume-DeployConnection -Connection $Connection } $connection
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Reconnect }
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 0
    }

    It 'waits out the window when no connection is held' {
        Invoke-InModule { param($Connection) Resume-DeployConnection -Connection $Connection } (Get-TestConnection)
        Should -Invoke Start-Sleep -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Seconds -eq 35 }
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 0
    }

    It 'leaves a connection never opened alone before a step' {
        Mock -ModuleName SharedDeploy Test-SharedUpstream { $false }
        Invoke-InModule { param($Connection) Confirm-SharedUpstream -Connection $Connection } (Get-TestConnection)
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 0
    }

    It 'leaves a held connection that is still up alone' {
        Mock -ModuleName SharedDeploy Test-SharedUpstream { $true }
        $connection = Get-TestConnection
        $connection.Opened = $true
        Invoke-InModule { param($Connection) Confirm-SharedUpstream -Connection $Connection } $connection
        Should -Invoke Connect-SharedUpstream -ModuleName SharedDeploy -Times 0
    }
}

Describe 'The remote commands' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Sent.Add($Script)
            $script:Answers.Dequeue()
        }
        function Clear-DefaultConnection { & (Get-Module SharedDeploy) { $script:DefaultConnection = $null } }
    }
    BeforeEach {
        $script:Sent = [System.Collections.Generic.List[string]]::new()
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        Clear-DefaultConnection
    }
    AfterAll { Clear-DefaultConnection }

    It 'Invoke-RemoteWithRetry answers whether the command succeeded' {
        $script:Answers.Enqueue((Get-RunResult -Line 'active'))
        $script:Answers.Enqueue((Get-RunResult -ExitCode 3 -Line 'inactive'))
        Invoke-RemoteWithRetry 'systemctl is-active example' -Connection (Get-TestConnection) | Should -BeTrue
        Invoke-RemoteWithRetry 'systemctl is-active example' -Connection (Get-TestConnection) | Should -BeFalse
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -ceq '    inactive' }
    }

    It 'Invoke-RemoteWithRetry says when the command never started' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError 'FATAL ERROR: Remote side unexpectedly closed network connection' -NotStarted))
        Invoke-RemoteWithRetry 'true' -Connection (Get-TestConnection) -NoRetry | Should -BeFalse
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*never started on the host, so none of it ran.' }
    }

    It 'rides the default connection when none is passed' {
        $default = Get-TestConnection
        & (Get-Module SharedDeploy) { param($Connection) $script:DefaultConnection = $Connection } $default
        $script:Answers.Enqueue((Get-RunResult -Line 'v1.2.0'))
        Invoke-Remote 'cat VERSION' | Should -Be 'v1.2.0'
    }

    It 'refuses to run with no connection at all' {
        { Invoke-Remote 'true' } | Should -Throw 'No deploy connection. Call Open-DeployConnection first, or pass -Connection.'
        $script:Sent.Count | Should -Be 0
    }

    It 'Invoke-Remote returns the output lines' {
        $script:Answers.Enqueue((Get-RunResult -Line 'one', 'two'))
        Invoke-Remote 'ls' -Connection (Get-TestConnection) | Should -Be @('one', 'two')
    }

    It 'Invoke-Remote prints the output and throws with the exit code when the command fails' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 3 -Line 'No such file'))
        { Invoke-Remote 'cat missing' -Connection (Get-TestConnection) } | Should -Throw 'Remote command failed (3)'
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -ceq 'No such file' }
    }

    It 'Invoke-Remote says a command that never started ran none of it, with the client''s reason' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 255 -ClientError 'FATAL ERROR: Remote side unexpectedly closed network connection', ' ' -NotStarted))
        { Invoke-Remote 'true' -Connection (Get-TestConnection) -NoRetry } |
            Should -Throw 'The step never started on the host, so none of it ran: FATAL ERROR: Remote side unexpectedly closed network connection'
    }

    It 'gives the exit code of a run that never started and said nothing' {
        $message = Invoke-InModule { Get-NotStartedMessage -Result ([pscustomobject]@{ ExitCode = 255; Lines = [string[]]@('', ' ') }) }
        $message | Should -BeExactly 'The step never started on the host, so none of it ran (exit 255).'
    }

    It 'Invoke-RemoteStep joins the blocks under set -e, its CRs removed' {
        $text = Invoke-RemoteStep -Script "echo one`r", 'echo two' -AsScript
        $text | Should -BeExactly "set -e`necho one`necho two"
    }

    It 'Invoke-RemoteStep runs the blocks as one script' {
        $script:Answers.Enqueue((Get-RunResult))
        Invoke-RemoteStep -Script 'echo one', 'echo two' -Connection (Get-TestConnection)
        $script:Sent | Should -Be @("set -e`necho one`necho two")
    }

    It 'Invoke-RemoteStep throws its message with the exit code when a block fails' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 4))
        { Invoke-RemoteStep -Script 'false' -FailureMessage 'Rolling back failed' -Connection (Get-TestConnection) } | Should -Throw 'Rolling back failed (exit 4)'
    }

    It 'Invoke-RemoteStep says the blocks never started when the host never ran them' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 125 -ClientError 'The script reached the host incomplete, so none of it ran.' -NotStarted))
        { Invoke-RemoteStep -Script 'true' -Connection (Get-TestConnection) } | Should -Throw 'The step never started on the host*'
    }
}

Describe 'Get-HostKeyMessage' {
    It 'names the pin, or where the key is looked up, for <Name>' -TestCases @(
        @{ Name = 'OpenSSH with a pin'; Transport = 'OpenSSH'; Pinned = $true; Expected = 'ssh refused the host key of root@host.example.com, which is not the pinned key (SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8), so nothing was sent: changed' }
        @{ Name = 'OpenSSH without one'; Transport = 'OpenSSH'; Pinned = $false; Expected = 'ssh refused the host key of root@host.example.com, which is not a key in ~/.ssh/known_hosts, so nothing was sent: changed' }
        @{ Name = 'plink with a pin'; Transport = 'Plink'; Pinned = $true; Expected = 'plink refused the host key of root@host.example.com, which is not the pinned key (SHA256:sHncjr94ObbnO1BnXvHaTN9FKXsyUvWYAFlfUFr/CK8), so nothing was sent: changed' }
        @{ Name = 'plink without one'; Transport = 'Plink'; Pinned = $false; Expected = "plink refused the host key of root@host.example.com, which is not PuTTY's cached key, so nothing was sent: changed" }
    ) {
        $connection = if ($Transport -eq 'Plink') { Get-PlinkConnection } else { Get-TestConnection }
        if ($Pinned) {
            $connection.HostKey = $edFingerprint
            $connection.HostKeyArgs = [string[]]@('-hostkey', $edFingerprint)
        }
        $message = Invoke-InModule { param($Connection) Get-HostKeyMessage -Connection $Connection -Reason 'changed' } $connection
        ($message -split "`r?`n")[0] | Should -BeExactly $Expected
        $message | Should -Match 'a reason to stop and find out why'
    }
}

