#Requires -Version 7.4
# What each flow function hands the host: its -AsScript or -AsStep output carries the values
# given, each as one quoted shell value, and a name or path the steps cannot use safely is
# refused before anything is sent. The shell itself is replayed on a real host by the
# RemoteShell suites; here Invoke-SshOnce stands in for the client when a flow runs.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Mock -ModuleName SharedDeploy Write-Host { }
    # A retry after a dropped connection never waits out the rate limit here.
    Mock -ModuleName SharedDeploy Start-Sleep { }

    $sha = '0123456789ABCDEF' * 4
    $bundle = @{ Archive = 'example-deploy.tgz'; Sha256 = $sha; ExpectedFileCount = 3 }

    function Invoke-InModule {
        # Runs a block inside the module, so its private functions can be called.
        param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
        & (Get-Module SharedDeploy) $ScriptBlock @ArgumentList
    }
    function Get-ShellValue {
        # The value a name='...' line of a remote script sets, read as the shell reads it.
        param([string]$Script, [string]$Name)
        $pattern = '(?m)^' + [regex]::Escape($Name) + "='((?:[^']|'\\'')*)'`$"
        $match = [regex]::Match($Script, $pattern)
        if (-not $match.Success) { return $null }
        $match.Groups[1].Value.Replace("'\''", "'")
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
    function Get-RemoteKey {
        # The name the module gives a remote path's state.
        param([string]$Value)
        Invoke-InModule { param($Value) Get-PathKey -Value $Value } $Value
    }
}

Describe 'Invoke-DeployBundle' {
    It 'checks the upload first, then runs each step once, in a subshell of its own without the lock' {
        $script = Invoke-DeployBundle @bundle -Step 'echo one', 'echo two' -AsScript
        ($script -split "`n")[0] | Should -Be 'set -e'
        Get-ShellValue $script 'archive' | Should -Be 'example-deploy.tgz'
        Get-ShellValue $script 'sha' | Should -BeExactly $sha.ToLowerInvariant()
        Get-ShellValue $script 'expect' | Should -Be '3'
        Get-ShellValue $script 'key' | Should -Be (Get-RemoteKey 'example-deploy.tgz')
        Get-ShellValue $script 'token' | Should -Match '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
        $step0 = "if [ `"`$(cat `"`$base/`$key.step0`" 2>/dev/null)`" != `"`$token`" ]; then`n(`necho one`n) 9>&-`nprintf '%s' `"`$token`" > `"`$base/`$key.step0`"`nfi"
        $step1 = $step0.Replace('step0', 'step1').Replace('echo one', 'echo two')
        $script.IndexOf($step0) | Should -BeGreaterThan $script.IndexOf('sha256sum -c')
        $script.IndexOf($step1) | Should -BeGreaterThan $script.IndexOf($step0)
        $script.IndexOf('flock -n 9') | Should -BeLessThan $script.IndexOf('sha256sum -c')
        $script.TrimEnd() | Should -Match "echo 'Deploy finished on the host.'$"
    }

    It 'drops empty steps, numbering those left' {
        $script = Invoke-DeployBundle @bundle -Step '', 'echo one', '' -AsScript
        $script | Should -Match ([regex]::Escape('.step0'))
        $script | Should -Not -Match ([regex]::Escape('.step1'))
    }

    It 'gives each run a token of its own' {
        $first = Get-ShellValue (Invoke-DeployBundle @bundle -Step 'true' -AsScript) 'token'
        $second = Get-ShellValue (Invoke-DeployBundle @bundle -Step 'true' -AsScript) 'token'
        $first | Should -Not -Be $second
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the filesystem root as the archive'; Change = @{ Archive = '/' }; Message = "Archive '/' must be a path on one line*" }
        @{ Name = 'an archive path on two lines'; Change = @{ Archive = "x.tgz`nrm" }; Message = '*must be a path on one line*' }
        @{ Name = 'a SHA-256 that is not one'; Change = @{ Sha256 = 'abc' }; Message = '*Sha256*' }
        @{ Name = 'no files'; Change = @{ ExpectedFileCount = 0 }; Message = '*ExpectedFileCount*' }
    ) {
        $call = $bundle.Clone()
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Invoke-DeployBundle @call -Step 'true' -AsScript } | Should -Throw $Message
    }

    It 'refuses a run with every step empty' {
        { Invoke-DeployBundle @bundle -Step '', '' -AsScript } | Should -Throw 'Nothing to run: every -Step is empty.'
    }

    Context 'run on the host' {
        BeforeAll {
            Mock -ModuleName SharedDeploy Invoke-SshOnce {
                $script:Sent.Add($Script)
                $script:Answer
            }
        }
        BeforeEach { $script:Sent = [System.Collections.Generic.List[string]]::new() }

        It 'sends the whole run as one script' {
            $script:Answer = Get-RunResult -Line 'Deploy finished on the host.'
            Invoke-DeployBundle @bundle -Step 'echo one' -Connection (Get-TestConnection)
            $script:Sent.Count | Should -Be 1
            $script:Sent[0] | Should -Match ([regex]::Escape("(`necho one`n) 9>&-"))
        }

        It 'throws saying the lines above tell how far it got when the run fails on the host' {
            $script:Answer = Get-RunResult -ExitCode 3 -Line 'The upload does not match its SHA-256; nothing was changed.'
            { Invoke-DeployBundle @bundle -Step 'true' -Connection (Get-TestConnection) } |
                Should -Throw 'The deploy failed on the host; the lines above say how far it got and what was rolled back (exit 3)'
        }

        It 'says none of it ran when the host never started the run' {
            $script:Answer = Get-RunResult -ExitCode 255 -ClientError 'FATAL ERROR: Remote side unexpectedly closed network connection' -NotStarted
            { Invoke-DeployBundle @bundle -Step 'true' -Connection (Get-TestConnection) -NoRetry } | Should -Throw 'The step never started on the host, so none of it ran: *'
        }
    }
}

Describe 'Install-ServiceBinary' {
    BeforeAll {
        $one = @{ ServiceName = 'example'; Binary = '/opt/example/example' }
        $set = @{
            ServiceName               = 'example', 'example-worker'
            Binary                    = '/opt/example/example'
            Owner                     = 'example'
            Umask                     = '077'
            Unit                      = 'deploy/example.service', 'deploy/example-worker.service'
            UnitMode                  = '600'
            Vhost                     = 'deploy/apache-vhost.conf'
            EnvFile                   = '/etc/example/example.env'
            HealthUrl                 = 'http://{EXAMPLE_ADDR}/healthz'
            HealthDefault             = @{ EXAMPLE_ADDR = 'localhost:8080' }
            HealthTimeoutSeconds      = 45
            Database                  = '/opt/example/data/example.sqlite'
            RestoreDatabaseOnRollback = $true
            NoBackup                  = $true
        }
    }

    It 'carries one service''s binary and its record, as a subshell step' {
        $step = Install-ServiceBinary @one -AsStep
        ($step -split "`n")[0] | Should -Be '('
        ($step -split "`n")[-1] | Should -Be ')'
        $expected = [ordered]@{
            services = 'example'; main = 'example'; bin = '/opt/example/example'; src = 'example'; mode = '755'; owner = ''; group = ''
            units = ''; unit_mode = '644'; cfg_state = '/var/lib/shared-deploy/example.service'; cfg_record = '/var/lib/shared-deploy/example.service/rollback'
            reload_svc = 'apache2'; health_wait = '30'; settle = '2'; umask_value = ''; db = ''; snap_keep = '3'; restore_db = ''; no_backup = ''
        }
        foreach ($name in $expected.Keys) { Get-ShellValue $step $name | Should -BeExactly $expected[$name] -Because $name }
        Get-ShellValue $step 'health' | Should -BeExactly ''
        $step | Should -Not -Match 'snapshot_take\(\)'
        $step | Should -Not -Match 'vhost_install\(\)'
    }

    It 'carries a set of services, their units, a vhost named after the first, a health URL and a snapshot' {
        $step = Install-ServiceBinary @set -AsStep
        $expected = [ordered]@{
            services = 'example example-worker'; main = 'example'; owner = 'example'; group = 'example'; umask_value = '077'
            units = 'deploy/example.service deploy/example-worker.service'; unit_mode = '600'; env_file = '/etc/example/example.env'; health_wait = '45'
            db = '/opt/example/data/example.sqlite'; snap_prefix = '/opt/example/data/example.sqlite.pre-'; snap_suffix = ''; restore_db = '1'; no_backup = '1'
            vhost = 'deploy/apache-vhost.conf'; vhost_live = '/etc/apache2/sites-available/example.conf'; vhost_link = '/etc/apache2/sites-enabled/example.conf'
        }
        foreach ($name in $expected.Keys) { Get-ShellValue $step $name | Should -BeExactly $expected[$name] -Because $name }
        $step | Should -Match ([regex]::Escape("[ -n `"`$health_part1`" ] || health_part1='localhost:8080'"))
        $step | Should -Match ([regex]::Escape("health='http://'`"`$health_part1`"'/healthz'"))
        $step | Should -Match 'snapshot_take\(\)'
        $step | Should -Match 'vhost_install\(\)'
    }

    It 'keeps the snapshot''s prefix and suffix as given' {
        $step = Install-ServiceBinary @one -Database '/opt/example/data/example.sqlite' -SnapshotPrefix '/opt/example/backups/example-pre-' -SnapshotSuffix '.sqlite' -AsStep
        Get-ShellValue $step 'snap_prefix' | Should -Be '/opt/example/backups/example-pre-'
        Get-ShellValue $step 'snap_suffix' | Should -Be '.sqlite'
    }

    It 'takes the vhost''s live path from -VhostPath, for a deploy written before it was named after the service' {
        $step = Install-ServiceBinary @one -Vhost 'apache-vhost.conf' -VhostPath '/etc/apache2/sites-available/example-site.conf' -AsStep
        Get-ShellValue $step 'vhost_live' | Should -Be '/etc/apache2/sites-available/example-site.conf'
    }

    It 'runs the hooks it is given, in their places' {
        $step = Install-ServiceBinary @one -AfterStop 'echo after-stop' -BeforeStart 'echo before-start' -OnRollback 'echo on-rollback' -AfterSuccess 'echo after-success' -AsStep
        $order = 'echo on-rollback', 'echo after-stop', 'echo before-start', 'echo after-success' | ForEach-Object { $step.IndexOf($_) }
        $order | Should -Not -Contain -1
        ($order | Sort-Object) | Should -Be $order
    }

    It 'wraps the step in the deploy''s one remote run with -AsScript' {
        $script = Install-ServiceBinary @one @bundle -AsScript
        Get-ShellValue $script 'archive' | Should -Be 'example-deploy.tgz'
        Get-ShellValue $script 'bin' | Should -Be '/opt/example/example'
    }

    It 'warns that -UnitBackupDirectory is no longer used' {
        $null = Install-ServiceBinary @one -UnitBackupDirectory '/root/units' -AsStep -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should -Match 'no longer used.*/var/lib/shared-deploy/example\.service'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root as the binary'; Change = @{ Binary = '/' }; Message = "Binary '/' must be an absolute path to a file*" }
        @{ Name = 'a relative binary'; Change = @{ Binary = 'opt/example/example' }; Message = "Binary 'opt/example/example' must be an absolute path to a file*" }
        @{ Name = 'a binary that ends in /'; Change = @{ Binary = '/opt/example/' }; Message = "Binary '/opt/example/' must be an absolute path to a file*" }
        @{ Name = 'a binary with a .. part'; Change = @{ Binary = '/opt/example/../example' }; Message = "Binary '/opt/example/../example' must be an absolute path to a file*" }
        @{ Name = 'a source outside the upload'; Change = @{ Source = '../example' }; Message = "Source '../example' must be a plain relative name*" }
        @{ Name = 'a unit outside the upload'; Change = @{ Unit = 'deploy/../x.service' }; Message = "Unit 'deploy/../x.service' must be a plain relative name*" }
        @{ Name = 'two units of one name'; Change = @{ Unit = 'a/example.service', 'b/example.service' }; Message = 'Two -Unit files have the same name.' }
        @{ Name = 'a vhost path without a vhost'; Change = @{ VhostPath = '/etc/apache2/sites-available/example.conf' }; Message = '-VhostPath goes with -Vhost.' }
        @{ Name = 'a vhost path outside sites-available'; Change = @{ Vhost = 'v.conf'; VhostPath = '/etc/apache2/example.conf' }; Message = '*must be a .conf file directly in /etc/apache2/sites-available*' }
        @{ Name = 'a vhost outside the upload'; Change = @{ Vhost = '../v.conf' }; Message = "Vhost '../v.conf' must be a plain relative name*" }
        @{ Name = 'a health URL with settings and no env file'; Change = @{ HealthUrl = 'http://{EXAMPLE_ADDR}/healthz' }; Message = '*-EnvFile must say where they are*' }
        @{ Name = 'an env file path on two lines'; Change = @{ EnvFile = "/etc/example`n.env" }; Message = 'EnvFile*must be a path on one line*' }
        @{ Name = 'an owner that is not a user'; Change = @{ Owner = 'example user' }; Message = "Owner 'example user' is not a user or user:group." }
        @{ Name = 'the root as the database'; Change = @{ Database = '/' }; Message = "Database '/' must be an absolute path to a file*" }
        @{ Name = 'a relative database'; Change = @{ Database = 'data/example.sqlite' }; Message = "Database 'data/example.sqlite' must be an absolute path to a file*" }
        @{ Name = 'a database that ends in /'; Change = @{ Database = '/opt/example/data/' }; Message = "Database '/opt/example/data/' must be an absolute path to a file*" }
        @{ Name = 'a snapshot path with a quote'; Change = @{ Database = '/opt/example/example.db'; SnapshotPrefix = "/opt/it's/pre-" }; Message = '*cannot hold a single quote*' }
        @{ Name = 'a relative snapshot prefix'; Change = @{ Database = '/opt/example/example.db'; SnapshotPrefix = 'backups/pre-' }; Message = "SnapshotPrefix 'backups/pre-' must be an absolute path*" }
        @{ Name = 'a snapshot prefix with a .. part'; Change = @{ Database = '/opt/example/example.db'; SnapshotPrefix = '/opt/example/../pre-' }; Message = "SnapshotPrefix '/opt/example/../pre-' must be an absolute path*" }
        @{ Name = 'a snapshot prefix on two lines'; Change = @{ Database = '/opt/example/example.db'; SnapshotPrefix = "/opt/example`n/pre-" }; Message = 'SnapshotPrefix*must be an absolute path*' }
        @{ Name = 'a snapshot suffix with a slash'; Change = @{ Database = '/opt/example/example.db'; SnapshotSuffix = '.d/x' }; Message = '*SnapshotSuffix*' }
        @{ Name = 'a service name that reads as an option'; Change = @{ ServiceName = '-example' }; Message = '*is not a service name*' }
        @{ Name = 'a reload service that reads as an option'; Change = @{ ReloadService = '-apache2' }; Message = '*is not a service name*' }
        @{ Name = 'a mode that is not octal'; Change = @{ Mode = '789' }; Message = '*Mode*' }
    ) {
        $call = $one.Clone()
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Install-ServiceBinary @call -AsStep } | Should -Throw $Message
    }

    It 'runs the deploy on the host when not asked for its script' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { $script:Ran = $Script; Get-RunResult }
        Install-ServiceBinary @one @bundle -Connection (Get-TestConnection)
        $script:Ran | Should -Match ([regex]::Escape("bin='/opt/example/example'"))
        Get-ShellValue $script:Ran 'archive' | Should -Be 'example-deploy.tgz'
    }
}

Describe 'Restore-ServiceBinary' {
    It 'puts back the record of the service the vhost and record are named after' {
        $script = Restore-ServiceBinary -ServiceName 'example', 'example-worker' -Binary '/opt/example/example' -Owner 'example:example' -AsScript
        $expected = [ordered]@{
            services = 'example example-worker'; main = 'example'; bin = '/opt/example/example'; mode = '755'; owner = 'example'; group = 'example'
            cfg_state = '/var/lib/shared-deploy/example.service'; cfg_record = '/var/lib/shared-deploy/example.service/rollback'
            vhost_live = '/etc/apache2/sites-available/example.conf'; vhost_link = '/etc/apache2/sites-enabled/example.conf'; db = ''; settle = '2'
        }
        foreach ($name in $expected.Keys) { Get-ShellValue $script $name | Should -BeExactly $expected[$name] -Because $name }
        $script | Should -Not -Match 'snapshot_put_back\(\)'
    }

    It 'can put the newest snapshot back, by the deploy''s default prefix' {
        $script = Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' -Database '/opt/example/data/example.sqlite' -OnRollback 'echo rolled' -AsScript
        Get-ShellValue $script 'snap_prefix' | Should -Be '/opt/example/data/example.sqlite.pre-'
        $script | Should -Match 'snapshot_put_back\(\)'
        $script | Should -Match 'echo rolled'
    }

    It 'takes the vhost''s path from -VhostPath' {
        $script = Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' -VhostPath '/etc/apache2/sites-available/example-site.conf' -AsScript
        Get-ShellValue $script 'vhost_live' | Should -Be '/etc/apache2/sites-available/example-site.conf'
    }

    It 'warns that -UnitBackupDirectory is no longer used' {
        $null = Restore-ServiceBinary -ServiceName 'example' -Binary '/opt/example/example' -UnitBackupDirectory '/root/units' -AsScript -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should -Match 'no longer used'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root as the binary'; Change = @{ Binary = '/' }; Message = "Binary '/' must be an absolute path to a file*" }
        @{ Name = 'a relative binary'; Change = @{ Binary = 'example' }; Message = "Binary 'example' must be an absolute path to a file*" }
        @{ Name = 'a binary that ends in /'; Change = @{ Binary = '/opt/example/' }; Message = "Binary '/opt/example/' must be an absolute path to a file*" }
        @{ Name = 'a unit outside the upload'; Change = @{ Unit = '../x.service' }; Message = "Unit '../x.service' must be a plain relative name*" }
        @{ Name = 'a vhost outside sites-available'; Change = @{ VhostPath = '/etc/example.conf' }; Message = '*must be a .conf file directly in*' }
        @{ Name = 'an owner that is not a user'; Change = @{ Owner = 'a b' }; Message = "Owner 'a b' is not a user or user:group." }
        @{ Name = 'the root as the database'; Change = @{ Database = '/' }; Message = "Database '/' must be an absolute path to a file*" }
        @{ Name = 'a relative database'; Change = @{ Database = 'example.sqlite' }; Message = "Database 'example.sqlite' must be an absolute path to a file*" }
        @{ Name = 'a relative snapshot prefix'; Change = @{ Database = '/opt/example/example.db'; SnapshotPrefix = 'pre-' }; Message = "SnapshotPrefix 'pre-' must be an absolute path*" }
        @{ Name = 'a snapshot suffix with a slash'; Change = @{ Database = '/opt/example/example.db'; SnapshotSuffix = '/x' }; Message = '*SnapshotSuffix*' }
        @{ Name = 'a service named like an option'; Change = @{ ServiceName = '-x' }; Message = '*is not a service name*' }
    ) {
        $call = @{ ServiceName = 'example'; Binary = '/opt/example/example' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Restore-ServiceBinary @call -AsScript } | Should -Throw $Message
    }

    It 'throws naming the services when the rollback fails on the host' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { Get-RunResult -ExitCode 1 }
        { Restore-ServiceBinary -ServiceName 'example', 'example-worker' -Binary '/opt/example/example' -Connection (Get-TestConnection) } |
            Should -Throw 'Rolling example, example-worker back failed on the host (exit 1)'
    }
}

Describe 'Switch-RemoteDirectory' {
    It 'swaps the folder, with its files, owner and hooks' {
        $step = Switch-RemoteDirectory -Live '/var/www/example.com/dist/' -Owner 'www-data' -NoBackup -AsStep `
            -File ([ordered]@{ '.htaccess' = '/var/www/example.com/.htaccess'; 'conf/robots.txt' = "/var/www/example.com/it's.txt" }) `
            -BeforeSwap 'echo before-swap' -AfterSwap 'echo after-swap' -OnRestore 'echo on-restore'
        Get-ShellValue $step 'live' | Should -Be '/var/www/example.com/dist'
        Get-ShellValue $step 'item' | Should -Be 'dist'
        Get-ShellValue $step 'owner' | Should -Be 'www-data'
        Get-ShellValue $step 'group' | Should -Be 'www-data'
        Get-ShellValue $step 'no_backup' | Should -Be '1'
        Get-ShellValue $step 'swap_key' | Should -Be (Get-RemoteKey '/var/www/example.com/dist')
        $step | Should -Match ([regex]::Escape("if [ -f `"`$bundle`"/'.htaccess' ]; then cfg_put `"`$bundle`"/'.htaccess' '/var/www/example.com/.htaccess' 644 `"`$owner`" `"`$group`"; fi"))
        $step | Should -Match ([regex]::Escape("cfg_put `"`$bundle`"/'conf/robots.txt' '/var/www/example.com/it'\''s.txt' 644"))
        $step.IndexOf('echo before-swap') | Should -BeLessThan $step.IndexOf('echo after-swap')
        $step | Should -Match 'echo on-restore'
        $step | Should -Not -Match 'vhost_install\(\)'
    }

    It 'swaps a folder of another name in the upload with -Item' {
        Get-ShellValue (Switch-RemoteDirectory -Live '/var/www/example.com/site' -Item 'build/site' -AsStep) 'item' | Should -Be 'build/site'
    }

    It 'names the vhost after <Name> and checks it declares <Server>' -TestCases @(
        @{ Name = 'the site'; Change = @{ ServerName = 'Example.com' }; Live = '/etc/apache2/sites-available/example.com.conf'; Server = 'example.com' }
        @{ Name = 'the service'; Change = @{ ServiceName = 'example' }; Live = '/etc/apache2/sites-available/example.conf'; Server = '' }
    ) {
        $step = Switch-RemoteDirectory -Live '/var/www/example.com/site' -Vhost 'apache-vhost.conf' @Change -AsStep
        Get-ShellValue $step 'vhost' | Should -Be 'apache-vhost.conf'
        Get-ShellValue $step 'vhost_live' | Should -Be $Live
        Get-ShellValue $step 'vhost_server' | Should -BeExactly $Server
        Get-ShellValue $step 'reload_svc' | Should -Be 'apache2'
        $step | Should -Match 'vhost_install\(\)'
    }

    It 'wraps the step in the deploy''s one remote run with -AsScript' {
        $script = Switch-RemoteDirectory -Live '/var/www/example.com/dist' @bundle -AsScript
        Get-ShellValue $script 'archive' | Should -Be 'example-deploy.tgz'
        Get-ShellValue $script 'live' | Should -Be '/var/www/example.com/dist'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root'; Change = @{ Live = '/' }; Message = "Live '' must be a path*" }
        @{ Name = 'an item outside the upload'; Change = @{ Item = '../dist' }; Message = "Item '../dist' must be a plain relative name*" }
        @{ Name = 'a vhost with no name for it'; Change = @{ Vhost = 'v.conf' }; Message = 'Pass -Vhost with -ServerName*' }
        @{ Name = 'a server name with no vhost'; Change = @{ ServerName = 'example.com' }; Message = 'Pass -Vhost with -ServerName*' }
        @{ Name = 'a service name with no vhost'; Change = @{ ServiceName = 'example' }; Message = 'Pass -Vhost with -ServerName*' }
        @{ Name = 'both names'; Change = @{ Vhost = 'v.conf'; ServerName = 'example.com'; ServiceName = 'example' }; Message = 'Pass -ServerName or -ServiceName, not both*' }
        @{ Name = 'a server name the vhost file cannot be named after'; Change = @{ Vhost = 'v.conf'; ServerName = 'example com' }; Message = "ServerName 'example com' must be a host or service name*" }
        @{ Name = 'a file outside the upload'; Change = @{ File = @{ '../x' = '/var/www/x' } }; Message = "File '../x' must be a plain relative name*" }
        @{ Name = 'a file put at the root'; Change = @{ File = @{ '.htaccess' = '/' } }; Message = "File destination '/' must be a path*" }
        @{ Name = 'a service named like an option'; Change = @{ Vhost = 'v.conf'; ServiceName = '-example' }; Message = '*is not a service name*' }
    ) {
        $call = @{ Live = '/var/www/example.com/dist' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Switch-RemoteDirectory @call -AsStep } | Should -Throw $Message
    }
}

Describe 'Restore-RemoteDirectory' {
    It 'puts back the folder the swap of the same path recorded' {
        $script = Restore-RemoteDirectory -Live '/var/www/example.com/dist/' -OnRestore 'echo on-restore' -AsScript
        Get-ShellValue $script 'live' | Should -Be '/var/www/example.com/dist'
        Get-ShellValue $script 'swap_key' | Should -Be (Get-ShellValue (Switch-RemoteDirectory -Live '/var/www/example.com/dist' -AsStep) 'swap_key')
        $script | Should -Match 'echo on-restore'
        $script | Should -Not -Match '(?m)^vhost_restore$'
    }

    It 'puts the vhost back with <Name>' -TestCases @(
        @{ Name = '-ServerName'; Change = @{ ServerName = 'example.com' }; Live = '/etc/apache2/sites-available/example.com.conf' }
        @{ Name = '-ServiceName'; Change = @{ ServiceName = 'example' }; Live = '/etc/apache2/sites-available/example.conf' }
    ) {
        $script = Restore-RemoteDirectory -Live '/var/www/example.com/dist' @Change -AsScript
        Get-ShellValue $script 'vhost_live' | Should -Be $Live
        $script | Should -Match '(?m)^vhost_restore$'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root'; Change = @{ Live = '/' }; Message = "Live '' must be a path*" }
        @{ Name = 'a file at the root'; Change = @{ File = '/' }; Message = "File '/' must be a path*" }
        @{ Name = 'both names'; Change = @{ ServerName = 'example.com'; ServiceName = 'example' }; Message = 'Pass -ServerName or -ServiceName, not both*' }
    ) {
        $call = @{ Live = '/var/www/example.com/dist' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Restore-RemoteDirectory @call -AsScript } | Should -Throw $Message
    }

    It 'throws naming the folder when the rollback fails on the host' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { Get-RunResult -ExitCode 2 }
        { Restore-RemoteDirectory -Live '/var/www/example.com/dist' -Connection (Get-TestConnection) } | Should -Throw 'Rolling /var/www/example.com/dist back failed on the host (exit 2)'
    }
}

Describe 'Switch-RemoteItemSet' {
    It 'swaps the items through the staging folder, keeping the old ones in the backup' {
        $step = Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app', 'config.php', 'routes' -Prepare 'echo prepare' -AfterSwap 'echo after-swap' -OnRestore 'echo on-restore' -AsStep
        $expected = [ordered]@{ root = '/var/www/example.com'; source = '.'; stage = '.deploy-next'; backup = '.deploy-backup'; items = 'app config.php routes'; no_backup = '' }
        foreach ($name in $expected.Keys) { Get-ShellValue $step $name | Should -BeExactly $expected[$name] -Because $name }
        Get-ShellValue $step 'items_key' | Should -Be (Invoke-InModule { Get-ItemSetKey -Root '/var/www/example.com' -Backup '.deploy-backup' })
        $step.IndexOf('echo prepare') | Should -BeLessThan $step.IndexOf('echo after-swap')
        $step | Should -Match 'echo on-restore'
        $step | Should -Not -Match '(?m)^vhost_install$'
    }

    It 'names its state the same with or without a trailing / on the root' {
        $with = Get-ShellValue (Switch-RemoteItemSet -Root '/var/www/example.com/' -Item 'app' -AsStep) 'items_key'
        $without = Get-ShellValue (Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -AsStep) 'items_key'
        $with | Should -Be $without
    }

    It 'takes the items from a folder inside the upload, its own staging and backup folders, and -NoBackup' {
        $step = Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -Source 'build/out' -Staging '.next' -Backup '.previous' -NoBackup -AsStep
        Get-ShellValue $step 'source' | Should -Be 'build/out'
        Get-ShellValue $step 'stage' | Should -Be '.next'
        Get-ShellValue $step 'backup' | Should -Be '.previous'
        Get-ShellValue $step 'no_backup' | Should -Be '1'
    }

    It 'installs the vhost named after the site with it' {
        $step = Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -Vhost 'apache-vhost.conf' -ServerName 'example.com' -AsStep
        Get-ShellValue $step 'vhost_live' | Should -Be '/etc/apache2/sites-available/example.com.conf'
        Get-ShellValue $step 'vhost_server' | Should -Be 'example.com'
        $step | Should -Match '(?m)^vhost_install$'
    }

    It 'wraps the step in the deploy''s one remote run with -AsScript' {
        Get-ShellValue (Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app' @bundle -AsScript) 'archive' | Should -Be 'example-deploy.tgz'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root'; Change = @{ Root = '/' }; Message = "Root '/' must be a path*" }
        @{ Name = 'an item below the top'; Change = @{ Item = 'app/Http' }; Message = "Item 'app/Http' must be a plain relative name*" }
        @{ Name = 'the root''s parent as an item'; Change = @{ Item = '..' }; Message = "Item '..' must be a plain relative name*" }
        @{ Name = 'an item that reads as an option'; Change = @{ Item = '-rf' }; Message = "Item '-rf' must be a plain relative name*" }
        @{ Name = 'a staging folder outside the root'; Change = @{ Staging = '../next' }; Message = "Staging '../next' must be a plain relative name*" }
        @{ Name = 'an absolute backup folder'; Change = @{ Backup = '/tmp/backup' }; Message = "Backup '/tmp/backup' must be a plain relative name*" }
        @{ Name = 'a source outside the upload'; Change = @{ Source = '../x' }; Message = "Source '../x' must be a plain relative name*" }
        @{ Name = 'a vhost with no server name'; Change = @{ Vhost = 'v.conf' }; Message = 'Pass -Vhost and -ServerName together*' }
        @{ Name = 'a server name with no vhost'; Change = @{ ServerName = 'example.com' }; Message = 'Pass -Vhost and -ServerName together*' }
    ) {
        $call = @{ Root = '/var/www/example.com'; Item = 'app' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Switch-RemoteItemSet @call -AsStep } | Should -Throw $Message
    }
}

Describe 'Restore-RemoteItemSet' {
    It 'puts back the backup the swap of the same root and backup kept' {
        $script = Restore-RemoteItemSet -Root '/var/www/example.com' -Item 'app', 'config.php' -OnRestore 'echo on-restore' -AsScript
        Get-ShellValue $script 'items' | Should -Be 'app config.php'
        Get-ShellValue $script 'items_key' | Should -Be (Get-ShellValue (Switch-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -AsStep) 'items_key')
        $script | Should -Match 'echo on-restore'
        $script | Should -Not -Match '(?m)^vhost_restore$'
    }

    It 'puts the vhost back with -ServerName' {
        $script = Restore-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -ServerName 'example.com' -AsScript
        Get-ShellValue $script 'vhost_live' | Should -Be '/etc/apache2/sites-available/example.com.conf'
        $script | Should -Match '(?m)^vhost_restore$'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'the root'; Change = @{ Root = '/' }; Message = "Root '/' must be a path*" }
        @{ Name = 'an item below the top'; Change = @{ Item = 'app/x' }; Message = "Item 'app/x' must be a plain relative name*" }
        @{ Name = 'an absolute backup folder'; Change = @{ Backup = '/tmp/b' }; Message = "Backup '/tmp/b' must be a plain relative name*" }
        @{ Name = 'a server name the vhost cannot be named after'; Change = @{ ServerName = 'a b' }; Message = "ServerName 'a b' must be a host or service name*" }
    ) {
        $call = @{ Root = '/var/www/example.com'; Item = 'app' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Restore-RemoteItemSet @call -AsScript } | Should -Throw $Message
    }

    It 'throws naming the root when the rollback fails on the host' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { Get-RunResult -ExitCode 1 }
        { Restore-RemoteItemSet -Root '/var/www/example.com' -Item 'app' -Connection (Get-TestConnection) } | Should -Throw 'Rolling the items in /var/www/example.com back failed on the host (exit 1)'
    }
}

Describe 'Install-PythonEnvironment' {
    It 'carries the app folder, its owner and the files it reads, as a subshell' {
        $block = Install-PythonEnvironment -AppDir '/opt/example/' -Owner 'example:www-data'
        ($block -split "`n")[0] | Should -Be '('
        Get-ShellValue $block 'py_app' | Should -Be '/opt/example'
        Get-ShellValue $block 'py_owner' | Should -Be 'example'
        Get-ShellValue $block 'py_group' | Should -Be 'www-data'
        Get-ShellValue $block 'py_requirements' | Should -Be 'requirements.txt'
        Get-ShellValue $block 'py_version_file' | Should -Be '.python-version'
    }

    It 'takes other requirements and version files inside the folder' {
        $block = Install-PythonEnvironment -AppDir '/opt/example' -Requirements 'deploy/requirements.lock' -VersionFile 'deploy/.python-version'
        Get-ShellValue $block 'py_requirements' | Should -Be 'deploy/requirements.lock'
        Get-ShellValue $block 'py_version_file' | Should -Be 'deploy/.python-version'
        Get-ShellValue $block 'py_owner' | Should -BeExactly ''
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'a relative app folder'; Change = @{ AppDir = 'opt/example' }; Message = "AppDir 'opt/example' must be an absolute path." }
        @{ Name = 'the root'; Change = @{ AppDir = '/' }; Message = "AppDir '/' must be a path*" }
        @{ Name = 'requirements outside the folder'; Change = @{ Requirements = '../requirements.txt' }; Message = "Requirements '../requirements.txt' must be a plain relative name*" }
        @{ Name = 'an absolute version file'; Change = @{ VersionFile = '/etc/.python-version' }; Message = "VersionFile '/etc/.python-version' must be a plain relative name*" }
        @{ Name = 'an owner that is not a user'; Change = @{ Owner = 'a b' }; Message = "Owner 'a b' is not a user or user:group." }
    ) {
        $call = @{ AppDir = '/opt/example' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Install-PythonEnvironment @call } | Should -Throw $Message
    }
}

Describe 'Backup-RemoteDatabase' {
    It 'names the snapshot by the clock, beside the database, made as -Owner, with the command that puts it back' {
        $block = Backup-RemoteDatabase -Database '/var/www/example.com/db/example.db' -Owner 'www-data'
        $stamp = Get-ShellValue $block 'snapshot_stamp'
        $stamp | Should -Match '^\d{8}-\d{6}$'
        $block | Should -Match ([regex]::Escape("snapshot_db='/var/www/example.com/db/example.db'"))
        Get-ShellValue $block 'snapshot_user' | Should -Be 'www-data'
        Get-ShellValue $block 'snapshot_group' | Should -BeExactly ''
        Get-ShellValue $block 'snapshot_keep' | Should -Be '3'
        Get-ShellValue $block 'snapshot_prefix' | Should -BeExactly ''
        $block.Database | Should -Be '/var/www/example.com/db/example.db'
        $block.Snapshot | Should -Be "/var/www/example.com/db/example.db.pre-$stamp.gz"
        $block.Restore | Should -Be "rm -f /var/www/example.com/db/example.db-wal /var/www/example.com/db/example.db-shm && gunzip -c /var/www/example.com/db/example.db.pre-$stamp.gz > /var/www/example.com/db/example.db"
    }

    It 'puts a relative prefix beside the database, keeps -Keep and stops and starts -Service around the restore' {
        $block = Backup-RemoteDatabase -Database '/var/www/example.com/db/example.db' -SnapshotPrefix '.backups/example-' -SnapshotSuffix '.db' -Keep 5 -Service 'php8.3-fpm', 'example-queue'
        $stamp = Get-ShellValue $block 'snapshot_stamp'
        $block.Snapshot | Should -Be "/var/www/example.com/db/.backups/example-$stamp.db.gz"
        $block.Restore | Should -BeLike 'systemctl stop php8.3-fpm example-queue && rm -f * && systemctl start php8.3-fpm example-queue'
        Get-ShellValue $block 'snapshot_keep' | Should -Be '5'
        Get-ShellValue $block 'snapshot_services' | Should -Be 'php8.3-fpm example-queue'
        Get-ShellValue $block 'snapshot_suffix' | Should -Be '.db'
    }

    It 'takes an absolute prefix as it is' {
        $block = Backup-RemoteDatabase -Database '/var/www/example.com/db/example.db' -SnapshotPrefix '/var/backups/example/example-'
        $block.Snapshot | Should -Be "/var/backups/example/example-$(Get-ShellValue $block 'snapshot_stamp').gz"
    }

    It 'quotes a path the shell needs quoted in the restore command' {
        $block = Backup-RemoteDatabase -Database '/srv/my site/example.db'
        $block.Restore | Should -BeLike "rm -f '/srv/my site/example.db-wal' '/srv/my site/example.db-shm' && gunzip -c '/srv/my site/example.db.pre-*.gz' > '/srv/my site/example.db'"
    }

    It 'reads the database from a shell variable at run time, with nothing known here' {
        $block = Backup-RemoteDatabase -DatabaseVariable 'DB' -Owner 'example:www-data'
        $block | Should -Match ([regex]::Escape('snapshot_db="${DB:-}"'))
        Get-ShellValue $block 'snapshot_from' | Should -Be 'DB'
        Get-ShellValue $block 'snapshot_group' | Should -Be 'www-data'
        $block.Snapshot | Should -BeNullOrEmpty
        $block.Restore | Should -BeNullOrEmpty
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'a relative database'; Change = @{ Database = 'db/example.db' }; Message = "Database 'db/example.db' must be an absolute path; use -DatabaseVariable*" }
        @{ Name = 'a database path with a quote'; Change = @{ Database = "/srv/it's.db" }; Message = 'The database path cannot hold a single quote*' }
        @{ Name = 'the root as the database'; Change = @{ Database = '/' }; Message = "Database '/' must be a path*" }
        @{ Name = 'a relative prefix outside the folder'; Change = @{ SnapshotPrefix = '../backups/x-' }; Message = "SnapshotPrefix '../backups/x-' must be a plain relative name*" }
        @{ Name = 'a prefix with a quote'; Change = @{ SnapshotPrefix = "/srv/it's-" }; Message = 'The snapshot path cannot hold a single quote*' }
        @{ Name = 'a suffix with a space'; Change = @{ SnapshotSuffix = '.d b' }; Message = '*SnapshotSuffix*' }
        @{ Name = 'no snapshots kept'; Change = @{ Keep = 0 }; Message = '*Keep*' }
        @{ Name = 'an owner that is not a user'; Change = @{ Owner = 'a b' }; Message = "Owner 'a b' is not a user or user:group." }
        @{ Name = 'a service named like an option'; Change = @{ Service = '-x' }; Message = '*is not a service name*' }
    ) {
        $call = @{ Database = '/var/www/example.com/db/example.db' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Backup-RemoteDatabase @call } | Should -Throw $Message
    }

    It 'refuses a variable name the shell cannot hold' {
        { Backup-RemoteDatabase -DatabaseVariable '1DB' } | Should -Throw '*DatabaseVariable*'
    }
}

Describe 'Publish-PluginRepository' {
    It 'checks the version before it swaps the repository in' {
        $step = Publish-PluginRepository -Live '/var/www/example.com/plugins' -Version '1.2.3.4' -IndexPath 'pluginmaster.json' -Owner 'www-data' -AsStep
        Get-ShellValue $step 'live' | Should -Be '/var/www/example.com/plugins'
        Get-ShellValue $step 'item' | Should -Be 'plugins'
        Get-ShellValue $step 'index' | Should -Be 'pluginmaster.json'
        Get-ShellValue $step 'version' | Should -Be '1.2.3.4'
        Get-ShellValue $step 'owner' | Should -Be 'www-data'
        $step | Should -Match ([regex]::Escape('echo "Publishing $version (published now: ${published:-none})."'))
    }

    It 'wraps the step in the deploy''s one remote run with -AsScript' {
        Get-ShellValue (Publish-PluginRepository -Live '/var/www/example.com/plugins' -Version '1.2' -IndexPath 'repo.json' @bundle -AsScript) 'archive' | Should -Be 'example-deploy.tgz'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'a version Dalamud cannot compare'; Change = @{ Version = 'v1.2.3' }; Message = '*Version*' }
        @{ Name = 'an index outside the folder'; Change = @{ IndexPath = '../pluginmaster.json' }; Message = "IndexPath '../pluginmaster.json' must be a plain relative name*" }
        @{ Name = 'the root'; Change = @{ Live = '/' }; Message = "Live '' must be a path*" }
    ) {
        $call = @{ Live = '/var/www/example.com/plugins'; Version = '1.2.3.4'; IndexPath = 'pluginmaster.json' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Publish-PluginRepository @call -AsStep } | Should -Throw $Message
    }
}

Describe 'Install-HostConfig' {
    It 'carries the cron file, the units and the workers, its record named after -Name' {
        $step = Install-HostConfig -Name 'example' -CronFile 'deploy/example.cron' -Unit 'deploy/example-queue.service' -Service 'example-queue.service' -AsStep
        $expected = [ordered]@{
            cfg_state = '/var/lib/shared-deploy/example'; cfg_record = '/var/lib/shared-deploy/example/rollback'; cfg_cron = 'deploy/example.cron'
            cfg_cron_live = '/etc/cron.d/example'; cfg_units = 'deploy/example-queue.service'; cfg_unit_mode = '644'; cfg_services = 'example-queue'
            cfg_settle = '2'; cfg_no_backup = ''; health_wait = '60'
        }
        foreach ($name in $expected.Keys) { Get-ShellValue $step $name | Should -BeExactly $expected[$name] -Because $name }
        Get-ShellValue $step 'health' | Should -BeExactly ''
    }

    It 'names the cron file -CronName, and checks a health URL read from the env file' {
        $step = Install-HostConfig -Name 'example' -CronFile 'example.cron' -CronName 'example_jobs' -Service 'example' -HealthUrl 'http://127.0.0.1:{PORT}/healthz' `
            -EnvFile '/etc/example/example.env' -HealthTimeoutSeconds 90 -NoBackup -UnitMode '600' -AsStep
        Get-ShellValue $step 'cfg_cron_live' | Should -Be '/etc/cron.d/example_jobs'
        Get-ShellValue $step 'env_file' | Should -Be '/etc/example/example.env'
        Get-ShellValue $step 'health_wait' | Should -Be '90'
        Get-ShellValue $step 'cfg_no_backup' | Should -Be '1'
        Get-ShellValue $step 'cfg_unit_mode' | Should -Be '600'
        $step | Should -Match ([regex]::Escape("health='http://127.0.0.1:'`"`$health_part1`"'/healthz'"))
    }

    It 'takes a unit of each kind systemd starts: <Unit>' -TestCases @(
        @{ Unit = 'example.timer' }
        @{ Unit = 'example.path' }
        @{ Unit = 'example.socket' }
        @{ Unit = 'example.target' }
    ) {
        Get-ShellValue (Install-HostConfig -Name 'example' -Unit $Unit -AsStep) 'cfg_units' | Should -Be $Unit
    }

    It 'wraps the step in the deploy''s one remote run with -AsScript' {
        Get-ShellValue (Install-HostConfig -Name 'example' -Service 'example' @bundle -AsScript) 'archive' | Should -Be 'example-deploy.tgz'
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'nothing to install'; Change = @{}; Message = 'Nothing to install: pass -CronFile, -PhpPool, -Unit or -Service.' }
        @{ Name = 'a pool with no PHP version'; Change = @{ PhpPool = 'deploy/php-fpm.conf' }; Message = 'Pass -PhpPool and -PhpVersion together*' }
        @{ Name = 'a PHP version with no pool'; Change = @{ PhpVersion = '8.5'; Service = 'example' }; Message = 'Pass -PhpPool and -PhpVersion together*' }
        @{ Name = 'a PHP version that is not one'; Change = @{ PhpPool = 'php-fpm.conf'; PhpVersion = '8.5/..' }; Message = '*PhpVersion*' }
        @{ Name = 'a pool outside the upload'; Change = @{ PhpPool = '../php-fpm.conf'; PhpVersion = '8.5' }; Message = "PhpPool '../php-fpm.conf' must be a plain relative name*" }
        @{ Name = 'a name in capitals'; Change = @{ Name = 'Example'; Service = 'example' }; Message = '*Name*' }
        @{ Name = 'a unit systemd does not start'; Change = @{ Unit = 'deploy/example.conf' }; Message = "Unit 'deploy/example.conf' must be a .service, .timer, .path, .socket or .target file." }
        @{ Name = 'a unit outside the upload'; Change = @{ Unit = '../example.service' }; Message = "Unit '../example.service' must be a plain relative name*" }
        @{ Name = 'two units of one name'; Change = @{ Unit = 'a/example.service', 'b/example.service' }; Message = 'Two -Unit files have the same name.' }
        @{ Name = 'a health URL with no service'; Change = @{ CronFile = 'example.cron'; HealthUrl = 'http://127.0.0.1/healthz' }; Message = '-HealthUrl checks the first -Service, so it needs one.' }
        @{ Name = 'a cron file outside the upload'; Change = @{ CronFile = '../example.cron' }; Message = "CronFile '../example.cron' must be a plain relative name*" }
        @{ Name = 'a cron name cron skips'; Change = @{ CronFile = 'example.cron'; CronName = 'example.jobs' }; Message = '*CronName*' }
        @{ Name = 'an env file on two lines'; Change = @{ Service = 'example'; EnvFile = "/etc/x`n" }; Message = 'EnvFile*must be a path on one line*' }
        @{ Name = 'a service named like an option'; Change = @{ Service = '-example' }; Message = '*is not a service name*' }
    ) {
        $call = @{ Name = 'example' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Install-HostConfig @call -AsStep } | Should -Throw $Message
    }
}

Describe 'Restore-HostConfig' {
    It 'puts back the record of the same name and restarts the workers' {
        $script = Restore-HostConfig -Name 'example' -Service 'example-queue.service', 'example-worker' -SettleSeconds 5 -AsScript
        Get-ShellValue $script 'cfg_state' | Should -Be '/var/lib/shared-deploy/example'
        Get-ShellValue $script 'cfg_record' | Should -Be '/var/lib/shared-deploy/example/rollback'
        Get-ShellValue $script 'cfg_services' | Should -Be 'example-queue example-worker'
        Get-ShellValue $script 'cfg_settle' | Should -Be '5'
    }

    It 'refuses a name in capitals' {
        { Restore-HostConfig -Name 'Example' -AsScript } | Should -Throw '*Name*'
    }

    It 'throws naming the files when putting them back fails on the host' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { Get-RunResult -ExitCode 1 }
        { Restore-HostConfig -Name 'example' -Connection (Get-TestConnection) } | Should -Throw "Putting example's host config back failed on the host (exit 1)"
    }
}

Describe 'Install-BackupTimer' {
    It 'backs a database up with the shared job, into backups beside it, as -Owner' {
        $script = Install-BackupTimer -Name 'example' -Database '/var/www/example.com/db/example.db' -Owner 'www-data' -AsScript
        Get-ShellValue $script 'unit' | Should -Be 'example-backup'
        Get-ShellValue $script 'job' | Should -Be '/usr/local/libexec/shared-deploy/example-backup'
        Get-ShellValue $script 'dir' | Should -Be '/var/www/example.com/db/backups'
        Get-ShellValue $script 'owner' | Should -Be 'www-data'
        Get-ShellValue $script 'group' | Should -Be 'www-data'
        Get-ShellValue $script 'cfg_state' | Should -Be '/var/lib/shared-deploy/example-backup.timer'
        $service = Get-ShellValue $script 'service_text'
        $service | Should -Match '(?m)^Description=example daily database backup$'
        $service | Should -Match '(?m)^User=www-data$'
        $service | Should -Match '(?m)^Group=www-data$'
        $service | Should -Match '(?m)^ExecStart=/usr/local/libexec/shared-deploy/example-backup$'
        $service | Should -Match '(?m)^ReadWritePaths=/var/www/example\.com/db$'
        $service | Should -Match '(?m)^ProtectSystem=strict$'
        $service | Should -Match '(?m)^UMask=0077$'
        $service | Should -Not -Match 'EnvironmentFile='
        $timer = Get-ShellValue $script 'timer_text'
        $timer | Should -Match '(?m)^OnCalendar=\*-\*-\* 10:00:00 UTC$'
        $timer | Should -Match '(?m)^RandomizedDelaySec=15min$'
        $timer | Should -Match '(?m)^Persistent=true$'
        $job = Get-ShellValue $script 'job_text'
        $job | Should -Match "(?m)^prefix='example-'$"
        $job | Should -Match "(?m)^suffix='\.db'$"
        $job | Should -Match "(?m)^keep='28'$"
        $job | Should -Match ([regex]::Escape('#   rm -f /var/www/example.com/db/example.db-wal /var/www/example.com/db/example.db-shm && gunzip -c /var/www/example.com/db/backups/example-<YYYY-MM-DD>.db.gz > /var/www/example.com/db/example.db'))
    }

    It 'opens the backup folder to the service too when it is outside the database''s folder' {
        $script = Install-BackupTimer -Name 'example' -Database '/var/lib/example/example.sqlite' -Directory '/var/backups/example/' -Owner 'example' -Keep 14 -OnCalendar '*-*-* 03:00:00 UTC' -RandomizedDelay '5min' -AsScript
        Get-ShellValue $script 'dir' | Should -Be '/var/backups/example'
        Get-ShellValue $script 'service_text' | Should -Match '(?m)^ReadWritePaths=/var/lib/example /var/backups/example$'
        Get-ShellValue $script 'job_text' | Should -Match "(?m)^keep='14'$"
        Get-ShellValue $script 'timer_text' | Should -Match '(?m)^OnCalendar=\*-\*-\* 03:00:00 UTC$'
        Get-ShellValue $script 'timer_text' | Should -Match '(?m)^RandomizedDelaySec=5min$'
    }

    It 'gives a database with no extension the suffix .sqlite, and keeps a prefix given as empty' {
        $script = Install-BackupTimer -Name 'example' -Database '/var/lib/example/data' -Prefix '' -Owner 'example' -AsScript
        Get-ShellValue $script 'job_text' | Should -Match "(?m)^suffix='\.sqlite'$"
        Get-ShellValue $script 'job_text' | Should -Match "(?m)^prefix=''$"
    }

    It 'backs a folder up as an archive outside it, leaving out what -Exclude names' {
        $script = Install-BackupTimer -Name 'example-media' -Folder '/var/www/example.com/media/' -Directory '/var/backups/example/media' -Owner 'www-data' -Exclude 'cache', 'thumbs/small' -AsScript
        $job = Get-ShellValue $script 'job_text'
        $job | Should -Match "(?m)^src='/var/www/example\.com/media'$"
        $job | Should -Match "(?m)^suffix='\.tar'$"
        $job | Should -Match "(?m)^prefix='example-media-'$"
        $job | Should -Match ([regex]::Escape("excludes=('--no-wildcards-match-slash' '--no-anchored' '--exclude=cache' '--anchored' '--exclude=media/thumbs/small')"))
        $job | Should -Match ([regex]::Escape('-czf "$part" "${excludes[@]}" "$(basename "$src")"'))
        $job | Should -Match '(?m)^# The archive leaves out: cache, thumbs/small\.$'
        $job | Should -Match ([regex]::Escape('#   mv /var/www/example.com/media /var/www/example.com/media.before-restore && tar -xzf /var/backups/example/media/example-media-<YYYY-MM-DD>.tar.gz -C /var/www/example.com'))
        $service = Get-ShellValue $script 'service_text'
        $service | Should -Match '(?m)^Description=example-media daily folder backup$'
        $service | Should -Match '(?m)^ReadWritePaths=/var/backups/example/media$'
    }

    It 'leaves a folder job with no exclusions as it was' {
        $job = Get-ShellValue (Install-BackupTimer -Name 'example-media' -Folder '/var/www/example.com/media' -Directory '/var/backups/media' -Owner 'www-data' -AsScript) 'job_text'
        $job | Should -Not -Match 'excludes='
        $job | Should -Match ([regex]::Escape('-czf "$part" "$(basename "$src")"'))
    }

    It 'runs a project''s own backup command, with its env file and working folder' {
        $script = Install-BackupTimer -Name 'example' -Command '/opt/example/example backup' -EnvironmentFile '/etc/example/example.env' -WorkingDirectory '/opt/example' `
            -ReadWritePath '/opt/example/', '/opt/example' -Owner 'example' -Description 'example backup' -AsScript
        Get-ShellValue $script 'job' | Should -BeExactly ''
        Get-ShellValue $script 'job_text' | Should -BeExactly ''
        Get-ShellValue $script 'dir' | Should -BeExactly ''
        $service = Get-ShellValue $script 'service_text'
        $service | Should -Match '(?m)^ExecStart=/opt/example/example backup$'
        $service | Should -Match '(?m)^EnvironmentFile=-/etc/example/example\.env$'
        $service | Should -Match '(?m)^WorkingDirectory=/opt/example$'
        $service | Should -Match '(?m)^ReadWritePaths=/opt/example$'
        $service | Should -Match '(?m)^Description=example backup$'
    }

    It 'waits for another run''s lock longer than that run''s first run of the job may take' {
        $script = Install-BackupTimer -Name 'example' -Database '/var/lib/example/x.db' -Owner 'example' -AsScript
        (Get-ShellValue $script 'service_text') -match '(?m)^TimeoutStartSec=(\d+)min$' | Should -BeTrue
        $firstRun = [int]$Matches[1] * 60
        $script -match '(?m)^\s*(?:if ! flock -w|cfg_lock) (\d+)\b' | Should -BeTrue
        [int]$Matches[1] | Should -BeGreaterThan $firstRun
    }

    It 'gives each run a token of its own, for its record' {
        $first = Get-ShellValue (Install-BackupTimer -Name 'example' -Database '/var/lib/example/x.db' -Owner 'example' -AsScript) 'token'
        $second = Get-ShellValue (Install-BackupTimer -Name 'example' -Database '/var/lib/example/x.db' -Owner 'example' -AsScript) 'token'
        $first | Should -Not -Be $second
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'a database path with a space'; Change = @{ Database = '/var/lib/my app/x.db' }; Message = "Database '/var/lib/my app/x.db' must be an absolute path with no spaces*" }
        @{ Name = 'a database at the root'; Change = @{ Database = '/x.db' }; Message = "Database '/x.db' must name a file inside a folder." }
        @{ Name = 'a relative backup folder'; Change = @{ Database = '/var/lib/example/x.db'; Directory = 'backups' }; Message = "Directory 'backups' must be an absolute path*" }
        @{ Name = 'a folder at the root'; Change = @{ Folder = '/media'; Directory = '/var/backups/media' }; Message = "Folder '/media' must be a folder inside another, not one at the root." }
        @{ Name = 'a backup folder inside the folder'; Change = @{ Folder = '/var/www/media'; Directory = '/var/www/media/backups' }; Message = "Directory '/var/www/media/backups' must sit outside the folder it backs up*" }
        @{ Name = 'the folder as its own backup folder'; Change = @{ Folder = '/var/www/media'; Directory = '/var/www/media/' }; Message = "Directory '/var/www/media' must sit outside the folder it backs up*" }
        @{ Name = 'an exclusion that matches the folder itself'; Change = @{ Folder = '/var/www/media'; Directory = '/var/backups/media'; Exclude = 'med*' }; Message = "Exclude pattern 'med*' matches the folder's own name*" }
        @{ Name = 'an exclusion outside the folder'; Change = @{ Folder = '/var/www/media'; Directory = '/var/backups/media'; Exclude = '../x' }; Message = "Exclude pattern '../x' must be a name*" }
        @{ Name = 'a relative command'; Change = @{ Command = 'example backup'; ReadWritePath = '/opt/example' }; Message = '*Command*' }
        @{ Name = 'an env file with a space'; Change = @{ Command = '/opt/example/example backup'; ReadWritePath = '/opt/example'; EnvironmentFile = '/etc/my app.env' }; Message = "EnvironmentFile '/etc/my app.env' must be an absolute path*" }
        @{ Name = 'a working folder that is relative'; Change = @{ Command = '/opt/example/example backup'; ReadWritePath = '/opt/example'; WorkingDirectory = 'opt' }; Message = "WorkingDirectory 'opt' must be an absolute path*" }
        @{ Name = 'a writable path with a %'; Change = @{ Database = '/var/lib/example/x.db'; ReadWritePath = '/var/%h' }; Message = "ReadWritePath '/var/%h' must be an absolute path*" }
        @{ Name = 'a prefix with a slash'; Change = @{ Database = '/var/lib/example/x.db'; Prefix = '../x' }; Message = '*Prefix*' }
        @{ Name = 'a name in capitals'; Change = @{ Name = 'Example'; Database = '/var/lib/example/x.db' }; Message = '*Name*' }
        @{ Name = 'a calendar with a quote'; Change = @{ Database = '/var/lib/example/x.db'; OnCalendar = "daily'" }; Message = '*OnCalendar*' }
        @{ Name = 'an owner that is not a user'; Change = @{ Database = '/var/lib/example/x.db'; Owner = 'a b' }; Message = "Owner 'a b' is not a user or user:group." }
    ) {
        $call = @{ Name = 'example'; Owner = 'example' }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Install-BackupTimer @call -AsScript } | Should -Throw $Message
    }

    It 'throws naming the timer when it was not installed' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce { Get-RunResult -ExitCode 1 }
        { Install-BackupTimer -Name 'example' -Database '/var/lib/example/x.db' -Owner 'example' -Connection (Get-TestConnection) } |
            Should -Throw 'The backup timer example-backup was not installed (exit 1)'
    }
}

Describe 'Get-ServiceMemory' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Sent = $Script
            Get-RunResult -Line $script:Shown
        }
        $twoDaysAgo = [DateTimeOffset]::UtcNow.AddDays(-2).ToUnixTimeSeconds()
    }

    It 'reads each service''s memory now, at its peak and its cap, and suggests twice the peak in 16M steps' {
        $script:Shown = @(
            'unit=example.service', 'LoadState=loaded', 'ActiveState=active', "ActiveEnterTimestamp=@$twoDaysAgo",
            'MemoryCurrent=52428800', 'MemoryPeak=104857600', 'MemoryMax=infinity'
            'unit=example-worker.service', 'LoadState=loaded', 'ActiveState=active', "ActiveEnterTimestamp=@$twoDaysAgo",
            'MemoryCurrent=1048576', 'MemoryPeak=[not set]', 'MemoryMax=268435456', 'CgroupPeak=20971520'
        )
        $memory = @(Get-ServiceMemory -ServiceName 'example', 'example-worker.service' -Connection (Get-TestConnection))
        Get-ShellValue $script:Sent 'units' | Should -Be 'example.service example-worker.service'
        $memory.Count | Should -Be 2
        $memory[0].Service | Should -Be 'example'
        $memory[0].Current | Should -Be 52428800
        $memory[0].Peak | Should -Be 104857600
        $memory[0].Max | Should -BeNullOrEmpty
        $memory[0].Suggested | Should -Be '208M'
        $memory[0].Days | Should -Be 2
        $memory[0].Since.ToUnixTimeSeconds() | Should -Be $twoDaysAgo
        $memory[1].Service | Should -Be 'example-worker'
        $memory[1].Peak | Should -Be 20971520
        $memory[1].Max | Should -Be 268435456
        $memory[1].Suggested | Should -Be '48M'
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*example: peak * over 2 days, * now, no cap; twice the peak is MemoryMax=208M.' }
    }

    It 'gives the hours a service has run when it started less than a day ago' {
        $script:Shown = @('unit=example.service', 'LoadState=loaded', 'ActiveState=active', "ActiveEnterTimestamp=@$([DateTimeOffset]::UtcNow.AddHours(-3).ToUnixTimeSeconds())",
            'MemoryCurrent=1048576', 'MemoryPeak=2097152', 'MemoryMax=67108864')
        $memory = Get-ServiceMemory -ServiceName 'example' -Connection (Get-TestConnection)
        $memory.Suggested | Should -Be '16M'
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*over 3 hours*, cap *' }
    }

    It 'warns of a service that is not on the host, and returns nothing for it' {
        $script:Shown = @('unit=missing.service', 'LoadState=not-found', 'ActiveState=inactive', 'MemoryCurrent=[not set]')
        $memory = @(Get-ServiceMemory -ServiceName 'missing' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue)
        $memory.Count | Should -Be 0
        "$warned" | Should -Be 'missing is not a service on the host (not-found).'
    }

    It 'warns that a service not running says nothing of normal use, and still returns it' {
        $script:Shown = @('unit=example.service', 'LoadState=loaded', 'ActiveState=inactive', 'ActiveEnterTimestamp=', 'MemoryCurrent=[not set]', 'MemoryPeak=[not set]', 'MemoryMax=infinity')
        $memory = @(Get-ServiceMemory -ServiceName 'example' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue)
        $memory.Count | Should -Be 1
        $memory[0].Days | Should -BeNullOrEmpty
        $memory[0].Suggested | Should -BeNullOrEmpty
        "$warned" | Should -Match 'example is inactive'
    }

    It 'warns of a running service with no memory figures' {
        $script:Shown = @('unit=example.service', 'LoadState=loaded', 'ActiveState=active', "ActiveEnterTimestamp=@$twoDaysAgo", 'MemoryCurrent=[not set]', 'MemoryPeak=[not set]', 'MemoryMax=infinity')
        $null = Get-ServiceMemory -ServiceName 'example' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should -Match 'has no memory figures'
    }

    It 'refuses a service name that reads as an option' {
        { Get-ServiceMemory -ServiceName '-example' -Connection (Get-TestConnection) } | Should -Throw '*is not a service name*'
    }
}

Describe 'Export-PluginRepository' {
    BeforeAll {
        $built = Join-Path $TestDrive 'built'
        $null = New-Item -ItemType Directory -Path $built -Force
        $manifest = Join-Path $built 'Example.json'
        [System.IO.File]::WriteAllText($manifest, '{ "Author": "example", "Name": "Example", "InternalName": "Example", "AssemblyVersion": "1.2.3.4" }')
        $zip = Join-Path $built 'latest.zip'
        [System.IO.File]::WriteAllBytes($zip, [byte[]](80, 75, 5, 6))
        $icon = Join-Path $built 'icon.png'
        [System.IO.File]::WriteAllBytes($icon, [byte[]](137, 80, 78, 71))
        $htaccess = Join-Path $built 'plugin.htaccess'
        [System.IO.File]::WriteAllText($htaccess, 'Header set Cache-Control "no-cache"')
        $index = Join-Path $built 'pluginmaster.json'
        [System.IO.File]::WriteAllText($index, '[{ "AssemblyVersion": "1.2.3.4", "DownloadLinkInstall": "https://example.com/plugins/Example/latest.zip?v=1.2.3.3", "DownloadLinkUpdate": "https://example.com/plugins/Example/latest.zip" }]')
        $files = [ordered]@{ 'Example/latest.zip' = $zip; 'Example/icon.png' = $icon; '.htaccess' = $htaccess }
    }

    It 'lays the repository out and points every download link at this version' {
        $destination = Join-Path $TestDrive 'repo-index'
        $repo = Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File $files -Destination $destination
        $repo.Version | Should -Be '1.2.3.4'
        $repo.Path | Should -Be $destination
        $repo.IndexPath | Should -Be 'pluginmaster.json'
        [System.IO.File]::ReadAllBytes((Join-Path $destination 'Example/latest.zip')) | Should -Be ([byte[]](80, 75, 5, 6))
        Test-Path -LiteralPath (Join-Path $destination '.htaccess') | Should -BeTrue
        $written = [System.IO.File]::ReadAllText((Join-Path $destination 'pluginmaster.json'))
        ([regex]::Matches($written, [regex]::Escape('latest.zip?v=1.2.3.4'))).Count | Should -Be 2
        $written | Should -Not -Match '1\.2\.3\.3'
    }

    It 'replaces what an earlier run left at the destination' {
        $destination = Join-Path $TestDrive 'repo-again'
        $null = New-Item -ItemType Directory -Path $destination -Force
        Set-Content -LiteralPath (Join-Path $destination 'stale.txt') -Value 'old'
        $null = Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File $files -Destination $destination
        Test-Path -LiteralPath (Join-Path $destination 'stale.txt') | Should -BeFalse
    }

    It 'writes an index from the manifest, with this version''s links and the icon''s' {
        $destination = Join-Path $TestDrive 'repo-generated'
        $null = Export-PluginRepository -Manifest $manifest -IndexPath 'repo.json' -BaseUrl 'https://example.com/plugins/' -IconPath 'Example/icon.png' -File $files -Destination $destination
        $entries = @(Get-Content -LiteralPath (Join-Path $destination 'repo.json') -Raw | ConvertFrom-Json)
        $entries.Count | Should -Be 1
        $entries[0].InternalName | Should -Be 'Example'
        foreach ($link in 'DownloadLinkInstall', 'DownloadLinkUpdate', 'DownloadLinkTesting') {
            $entries[0].$link | Should -Be 'https://example.com/plugins/Example/latest.zip?v=1.2.3.4'
        }
        $entries[0].IconUrl | Should -Be 'https://example.com/plugins/Example/icon.png'
    }

    It 'lays the repository out in the temp folder by default' {
        $repo = Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File $files
        try {
            Split-Path -Path $repo.Path -Leaf | Should -Match '^plugin-repo-[0-9a-f-]{36}$'
        } finally {
            Remove-Item -LiteralPath $repo.Path -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses an index whose version is not the built one' {
        $older = Join-Path $built 'older.json'
        [System.IO.File]::WriteAllText($older, '[{ "AssemblyVersion": "1.2.3.3" }]')
        { Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $older -File $files -Destination (Join-Path $TestDrive 'x') } |
            Should -Throw "Version mismatch: the built package is 1.2.3.4 but older.json says '1.2.3.3'*"
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'a manifest not built'; Change = @{ Manifest = 'missing.json' }; Message = 'Not built: *' }
        @{ Name = 'an index outside the folder'; Change = @{ IndexPath = '../pluginmaster.json' }; Message = "IndexPath '../pluginmaster.json' must be a plain relative name*" }
        @{ Name = 'the index among the files'; Change = @{ IndexPath = '.htaccess' }; Message = '.htaccess is written from the index; leave it out of -File.' }
        @{ Name = 'a package not among the files'; Change = @{ PackagePath = 'Example/other.zip' }; Message = 'Name the plugin package (.zip) in -File, or pass -PackagePath.' }
        @{ Name = 'an index that is not there'; Change = @{ IndexSource = 'missing-index.json' }; Message = 'Index not found: *' }
    ) {
        $call = @{ Manifest = $manifest; IndexPath = 'pluginmaster.json'; IndexSource = $index; File = $files; Destination = (Join-Path $TestDrive 'refused') }
        foreach ($key in $Change.Keys) {
            $call[$key] = if ($Change[$key] -like '*.json' -and $key -in 'Manifest', 'IndexSource') { Join-Path $built $Change[$key] } else { $Change[$key] }
        }
        { Export-PluginRepository @call } | Should -Throw $Message
    }

    It 'refuses a manifest with no version it can use' {
        $bad = Join-Path $built 'bad.json'
        [System.IO.File]::WriteAllText($bad, '{ "Name": "Example", "AssemblyVersion": "latest" }')
        { Export-PluginRepository -Manifest $bad -IndexPath 'pluginmaster.json' -IndexSource $index -File $files } | Should -Throw "The built manifest has no usable AssemblyVersion: 'latest'*"
    }

    It 'refuses a file that is not there, or outside the repository' {
        { Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File @{ 'Example/latest.zip' = (Join-Path $built 'none.zip') } } |
            Should -Throw 'Not found: *none.zip (for Example/latest.zip).'
        { Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File @{ '../latest.zip' = $zip } } |
            Should -Throw "Repository path '../latest.zip' must be a plain relative name*"
    }

    It 'refuses files with no package, and an icon not among them' {
        { Export-PluginRepository -Manifest $manifest -IndexPath 'pluginmaster.json' -IndexSource $index -File @{ 'Example/icon.png' = $icon } } |
            Should -Throw 'Name the plugin package (.zip) in -File, or pass -PackagePath.'
        { Export-PluginRepository -Manifest $manifest -IndexPath 'repo.json' -BaseUrl 'https://example.com/plugins' -IconPath 'Example/missing.png' -File $files } |
            Should -Throw '-IconPath Example/missing.png is not in -File.'
    }
}
