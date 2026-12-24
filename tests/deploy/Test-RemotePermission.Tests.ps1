#Requires -Version 7.6
# Test-RemotePermission's shell, replayed as root on a Linux host: an app's tree that is as it
# should be, then each way it can go wrong (a file of the service's own, a file its group can
# write, a folder above that the service owns, a private file open to everyone, a missing
# path, more problems than it lists), a private folder inside a root-owned tree, a file open to
# others inside a private folder they can't enter, and a link given as the path. The suite's folder sits in /var/tmp, which everyone may write with the
# sticky bit, so every case also checks that such a folder above passes. Its PowerShell side
# is checked for the paths it refuses.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
}

Describe 'Test-RemotePermission on the host' -Tag RemoteShell {
    BeforeAll {
        Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
        $root = Initialize-LinuxHost -Name 'remote-permission'
        $app = "$root/opt/app"

        # The app as it should be: root's tree with its binary and plugin package, the service's
        # data folder inside it (daemon's, 0700, a database 0600 and a log 0640), and an env file
        # root:daemon 0640 beside it.
        $setup = @"
set -e
root='$root'
app='$app'
"@ + "`n" + @'
rm -rf "$root/opt" "$root/etc"
mkdir -p "$app/plugin" "$app/data/logs" "$root/etc"
printf 'bin' > "$app/app"
printf 'zip' > "$app/plugin/package.zip"
printf 'db' > "$app/data/app.db"
printf 'log' > "$app/data/logs/app.log"
printf 'KEY=' > "$root/etc/app.env"
chown -R root:root "$root/opt" "$root/etc"
chmod 755 "$root/opt" "$app" "$app/plugin" "$app/app"
chmod 644 "$app/plugin/package.zip"
chown -R daemon:daemon "$app/data"
chmod 700 "$app/data" "$app/data/logs"
chmod 600 "$app/data/app.db"
chmod 640 "$app/data/logs/app.log"
chown root:daemon "$root/etc/app.env"
chmod 640 "$root/etc/app.env"
'@

        # Sets the app up as it should be, then runs the shell given on it.
        function Initialize-App {
            param([string] $Change = '')
            $r = Invoke-LinuxHost ($setup + "`n" + $Change)
            $r.ExitCode | Should -Be 0 -Because $r.Output
        }

        $checked = @{ RootOwned = $app; Private = "$app/data", "$root/etc/app.env" }
    }

    AfterAll {
        Close-LinuxHost
    }

    It 'passes an app whose owners and modes are as they should be, its data folder inside root''s tree' {
        Initialize-App
        $r = Invoke-LinuxHost (Test-RemotePermission @checked -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Lines | Should -Be @('Owners and modes are as they should be in the 3 paths checked.')
    }

    It 'finds <Name>' -ForEach @(
        @{ Name = 'a file of the service''s own in root''s tree'; Change = 'chown daemon "$app/plugin/package.zip"'; Line = '  {app}/plugin/package.zip is daemon:root, mode 644: it must be root''s, and no one else may write it.' }
        @{ Name = 'a file its group can write'; Change = 'chgrp daemon "$app/app"; chmod 775 "$app/app"'; Line = '  {app}/app is root:daemon, mode 775: it must be root''s, and no one else may write it.' }
        @{ Name = 'a folder above that the service owns'; Change = 'chown daemon "$root/opt"'; Line = '  {root}/opt, a folder above {app}, is daemon:root, mode 755: it must be root''s, and no one else may write it, or {app} can be replaced.' }
        @{ Name = 'a private folder others can enter'; Change = 'chmod 701 "$app/data"'; Line = '  {app}/data is daemon:daemon, mode 701: every account on the host can reach it; it must be closed to others (chmod o-rwx).' }
        @{ Name = 'an env file open to everyone'; Change = 'chmod 644 "$root/etc/app.env"'; Line = '  {root}/etc/app.env is root:daemon, mode 644: every account on the host can reach it; it must be closed to others (chmod o-rwx).' }
        @{ Name = 'a path that isn''t there'; Change = 'rm "$root/etc/app.env"'; Line = '  {root}/etc/app.env isn''t on the host.' }
    ) {
        Initialize-App -Change $Change
        $r = Invoke-LinuxHost (Test-RemotePermission @checked -AsScript)
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $r.Lines | Should -Be @($Line.Replace('{app}', $app).Replace('{root}', $root), 'Owners and modes: 1 problem in the 3 paths checked; nothing was changed.')
    }

    It 'finds what others reach through a private folder they can enter, and nothing in a folder they can''t' {
        Initialize-App -Change 'chmod 701 "$app/data"; chmod 644 "$app/data/app.db"; chmod 604 "$app/data/logs/app.log"'
        $r = Invoke-LinuxHost (Test-RemotePermission -Private "$app/data" -AsScript)
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $r.Lines | Should -Be @(
            "  $app/data is daemon:daemon, mode 701: every account on the host can reach it; it must be closed to others (chmod o-rwx)."
            "  $app/data/app.db is daemon:daemon, mode 644: every account on the host can reach it; it must be closed to others (chmod o-rwx)."
            'Owners and modes: 2 problems in the 1 path checked; nothing was changed.'
        )
    }

    It 'passes files open to others inside a private folder they can''t enter' {
        Initialize-App -Change 'chmod 644 "$app/data/app.db"; chmod 755 "$app/data/logs"; chmod 644 "$app/data/logs/app.log"'
        $r = Invoke-LinuxHost (Test-RemotePermission @checked -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Lines | Should -Be @('Owners and modes are as they should be in the 3 paths checked.')
    }

    It 'lists ten problems under a path, and counts the rest' {
        Initialize-App -Change 'chmod 701 "$app/data"; for i in $(seq 1 13); do printf x > "$app/data/f$i"; chmod 604 "$app/data/f$i"; done'
        $r = Invoke-LinuxHost (Test-RemotePermission -Private "$app/data" -AsScript)
        $r.ExitCode | Should -Be 3
        @($r.Lines | Where-Object { $_ -like '*every account on the host can reach it*' }) | Should -HaveCount 10
        $r.Lines | Should -Contain "  ...and 4 more under $app/data."
        $r.Lines[-1] | Should -Be 'Owners and modes: 11 problems in the 1 path checked; nothing was changed.'
    }

    It 'checks the service''s data folder in root''s tree when it isn''t named private' {
        Initialize-App
        $r = Invoke-LinuxHost (Test-RemotePermission -RootOwned $app -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Lines | Should -Contain "  $app/data is daemon:daemon, mode 700: it must be root's, and no one else may write it."
    }

    It 'follows a link given as the path, and checks the folders above where it leads' {
        Initialize-App -Change 'mkdir -p "$root/opt/releases"; mv "$app" "$root/opt/releases/1"; ln -s "$root/opt/releases/1" "$app"; chown daemon "$root/opt/releases"'
        $r = Invoke-LinuxHost (Test-RemotePermission -RootOwned $app -Private "$app/data" -AsScript)
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $r.Lines | Should -Be @(
            "  $root/opt/releases, a folder above $app, is daemon:root, mode 755: it must be root's, and no one else may write it, or $app can be replaced."
            'Owners and modes: 1 problem in the 2 paths checked; nothing was changed.'
        )
    }

    It 'changes nothing' {
        Initialize-App -Change 'chmod 644 "$app/data/app.db"; chown daemon "$app/app"'
        $before = (Invoke-LinuxHost "find '$root/opt' '$root/etc' -printf '%p %u:%g %m\n' | sort").Output
        $null = Invoke-LinuxHost (Test-RemotePermission @checked -AsScript)
        (Invoke-LinuxHost "find '$root/opt' '$root/etc' -printf '%p %u:%g %m\n' | sort").Output | Should -BeExactly $before
    }
}

Describe 'Test-RemotePermission''s paths' {
    It 'refuses <Name>' -ForEach @(
        @{ Name = 'a relative path'; Parameters = @{ RootOwned = 'opt/app' } }
        @{ Name = 'a path with a .. part'; Parameters = @{ Private = '/opt/app/../etc' } }
        @{ Name = 'a path ending in /'; Parameters = @{ Private = '/opt/app/' } }
        @{ Name = 'a path on two lines'; Parameters = @{ RootOwned = "/opt/app`n/etc" } }
    ) {
        { Test-RemotePermission @Parameters -AsScript } | Should -Throw '*must be an absolute path to a file, on one line*'
    }

    It 'refuses to check nothing' {
        { Test-RemotePermission -AsScript } | Should -Throw 'Give Test-RemotePermission a -RootOwned or a -Private path to check.'
    }

    It 'throws when the host finds problems, saying nothing was changed' {
        Mock -ModuleName SharedDeploy Invoke-RemoteCore { [pscustomobject]@{ ExitCode = 3; Started = $true; Lines = @() } }
        Mock -ModuleName SharedDeploy Get-ActiveConnection { [pscustomobject]@{} }
        { Test-RemotePermission -Private '/opt/app/data' } | Should -Throw "Owners or modes on the host aren't as they should be, as listed above; nothing was changed (exit 3)"
    }
}
