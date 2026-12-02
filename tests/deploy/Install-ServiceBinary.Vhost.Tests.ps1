#Requires -Version 7.4
# Install-ServiceBinary's and Restore-ServiceBinary's vhost, replayed as root on a Linux host
# against its real Apache, whose /etc/apache2 is copied first and put back after: the
# service's vhost installed and enabled with the binary, an older site serving its name
# disabled in the same change, both put back when the service fails to start or on a
# restore, the refusal of a site that would lose a name, and a retry cut off after Apache
# changed. The service is a unit of the suite's own, sdt-vhost.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'service-vhost'
    $bin = "$root/opt/sdt-vhost"
    $sites = '/etc/apache2/sites-available'
    $enabled = '/etc/apache2/sites-enabled'
    $copy = Invoke-LinuxHost "cp -a /etc/apache2 '$root/apache2' && echo copied"
    if ($copy.Lines -notcontains 'copied') { throw "Could not copy /etc/apache2: $($copy.Output)" }

    $clean = @"
systemctl disable --now sdt-vhost.service >/dev/null 2>&1 || true
systemctl stop sdt-vhost-reload.service >/dev/null 2>&1 || true
rm -f /etc/systemd/system/sdt-vhost.service /etc/systemd/system/sdt-vhost-reload.service '$root/loaded' '$root/fail'
systemctl daemon-reload
systemctl reset-failed sdt-vhost.service >/dev/null 2>&1 || true
rm -rf /var/lib/shared-deploy/sdt-vhost.service
"@
    # Apache as it was, with an older site serving the service's name enabled; the service
    # installed and running v1, with no vhost of its own.
    $reset = @"
set -e
$clean
rm -rf /etc/apache2 && cp -a '$root/apache2' /etc/apache2
printf '<VirtualHost *:80>\n  ServerName vh.example.com\n  ServerAlias {alias}\n  DocumentRoot /var/www/html\n</VirtualHost>\n' > '$sites/old-vh.conf'
ln -s ../sites-available/old-vh.conf '$enabled/old-vh.conf'
rm -rf '$root/opt' '$root/up' "`$HOME/.shared-deploy" "`$HOME/svc.tgz"
rm -f '$root'/killed-*
mkdir -p '$root/opt' '$root/up'
printf '#!/bin/sh\n# v1\nexec sleep infinity\n' > '$bin'
chmod 755 '$bin'
printf '[Unit]\nDescription=sdt-vhost\n[Service]\nExecStart=$bin\n[Install]\nWantedBy=multi-user.target\n' > /etc/systemd/system/sdt-vhost.service
systemctl daemon-reload
systemctl enable --now sdt-vhost.service >/dev/null 2>&1
"@
    function Initialize-Service {
        param([string]$Alias = 'www.vh.example.com')
        $r = Invoke-LinuxHost $reset.Replace('{alias}', $Alias)
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    # The upload: v2 of the binary (one that fails to start when told), its unit and the vhost;
    # prints its SHA-256.
    function Initialize-Upload {
        param([switch]$Failing, [string]$Alias = 'www.vh.example.com')
        $body = if ($Failing) { 'exit 1' } else { 'exec sleep infinity' }
        $r = Invoke-LinuxHost @"
set -e
rm -rf '$root/up' && mkdir -p '$root/up'
printf '#!/bin/sh\n# v2\n$body\n' > '$root/up/sdt-vhost'
cp /etc/systemd/system/sdt-vhost.service '$root/up/sdt-vhost.service'
printf '<VirtualHost *:80>\n  ServerName vh.example.com\n  ServerAlias $Alias\n  DocumentRoot /var/www/html\n</VirtualHost>\n' > '$root/up/site.conf'
(cd '$root/up' && tar -czf "`$HOME/svc.tgz" sdt-vhost sdt-vhost.service site.conf)
sha256sum "`$HOME/svc.tgz" | cut -d' ' -f1
"@
        if ($r.ExitCode) { throw "upload failed: $($r.Output)" }
        $r.Lines[-1]
    }
    function Get-Install {
        param([string]$Sha256, [hashtable]$Extra = @{})
        Install-ServiceBinary -Archive 'svc.tgz' -Sha256 $Sha256 -ExpectedFileCount 3 -ServiceName 'sdt-vhost' -Binary $bin -Unit 'sdt-vhost.service' -Vhost 'site.conf' -SettleSeconds 2 @Extra -AsScript
    }
    # A service standing in for Apache, whose reload notes the sites enabled at that moment:
    # what Apache would serve after it.
    $reloader = @"
set -e
cat > /etc/systemd/system/sdt-vhost-reload.service <<'UNIT'
[Unit]
Description=sdt-vhost-reload
[Service]
ExecStart=/bin/sleep infinity
ExecReload=/bin/sh -c 'ls /etc/apache2/sites-enabled | tr "\n" , > $root/loaded'
UNIT
systemctl daemon-reload
systemctl restart sdt-vhost-reload.service
systemctl reload sdt-vhost-reload.service
"@
    $enabledNow = "ls /etc/apache2/sites-enabled | tr '\n' ,"
    $state = "echo `"svc=`$(systemctl is-active sdt-vhost.service) bin=`$(sed -n 2p '$bin' | cut -c3-) new=`$(test -f '$sites/sdt-vhost.conf' && echo yes || echo -) on=`$(test -L '$enabled/sdt-vhost.conf' && echo yes || echo -) old=`$(test -L '$enabled/old-vh.conf' && echo on || echo off)`""
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }
    $before = 'svc=active bin=v1 new=- on=- old=on'
    $installed = 'svc=active bin=v2 new=yes on=yes old=off'
}

AfterAll {
    $back = Invoke-LinuxHost "$clean`nrm -rf /etc/apache2 && cp -a '$root/apache2' /etc/apache2 && echo restored"
    Close-LinuxHost
    if ($back.Lines -notcontains 'restored') { throw "/etc/apache2 was not put back: $($back.Output)" }
}

Describe 'Install-ServiceBinary with a vhost' -Tag RemoteShell {
    BeforeEach { Initialize-Service }

    It 'installs and enables the service''s vhost, disabling the older site that served its name' {
        $r = Invoke-LinuxHost (Get-Install (Initialize-Upload))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $installed
    }

    It 'puts the binary, the vhost and the older site back when the service fails to start' {
        $r = Invoke-LinuxHost (Get-Install (Initialize-Upload -Failing))
        $r.ExitCode | Should -Not -Be 0
        Get-State | Should -Be $before
    }

    It 'refuses, changing nothing, when the older site also serves a name the new vhost drops' {
        Initialize-Service -Alias 'extra.example.com'
        $r = Invoke-LinuxHost (Get-Install (Initialize-Upload))
        $r.ExitCode | Should -Not -Be 0
        $r.Output | Should -Match 'extra\.example\.com'
        Get-State | Should -Be $before
    }

    It 'installs the vhost again on a retry cut off after Apache changed, and finishes' {
        $s = Get-Install (Initialize-Upload)
        # Just after the vhost went in, before the services stop.
        $cut = 'sb_stopped=1'
        (Invoke-LinuxHost $s -KillBefore $cut).ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $s -KillBefore $cut
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $installed
    }

    It 'puts back what a deploy cut off part way changed in Apache before a new deploy, so Restore-ServiceBinary still brings the older site back' {
        $s = Get-Install (Initialize-Upload)
        (Invoke-LinuxHost $s -KillBefore 'sb_stopped=1').ExitCode | Should -Be 137
        $r = Invoke-LinuxHost (Get-Install (Initialize-Upload))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier deploy was cut off after changing Apache and never finished'
        Get-State | Should -Be $installed
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-vhost' -Binary $bin -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $before
    }

    It 'leaves Apache on the previous vhost when a retry fails after its cut-off attempt had Apache take the new one' {
        $r = Invoke-LinuxHost $reloader
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $s = Get-Install (Initialize-Upload) @{ ReloadService = 'sdt-vhost-reload'; BeforeStart = "if [ -e '$root/fail' ]; then exit 7; fi" }
        $cut = 'for name in $sb_changed_units; do'
        (Invoke-LinuxHost $s -KillBefore $cut).ExitCode | Should -Be 137
        Get-State | Should -Be $installed
        (Invoke-LinuxHost "cat '$root/loaded'").Output.Trim() | Should -Match 'sdt-vhost\.conf'
        $null = Invoke-LinuxHost "touch '$root/fail'"
        $r = Invoke-LinuxHost $s -KillBefore $cut
        $r.ExitCode | Should -Be 7
        Get-State | Should -Be $before
        (Invoke-LinuxHost "cat '$root/loaded'").Output.Trim() | Should -Be (Invoke-LinuxHost $enabledNow).Output.Trim()
    }

    It 'puts the binary, the vhost and the older site back on Restore-ServiceBinary' {
        (Invoke-LinuxHost (Get-Install (Initialize-Upload))).ExitCode | Should -Be 0
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-vhost' -Binary $bin -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $before
    }
}
