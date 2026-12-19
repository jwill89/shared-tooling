#Requires -Version 7.4
# Install-HostConfig's -PhpPool and its way back, replayed as root on a Linux host: a site's
# PHP-FPM pool installed, checked and listening; every refusal before anything changes; a
# failure, a cut-off run and Restore-HostConfig each putting the previous pool back and
# PHP-FPM on it. PHP-FPM itself is a stand-in, php-fpm9.9 and its service, which listens on
# the socket of every pool in its pool.d, so the suite needs no PHP on the host.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'php-pool'

    $prelude = "root='$root'`n" + @'
pools=/etc/php/9.9/fpm/pool.d
record=/var/lib/shared-deploy/sdt-pool/rollback
# pool <rev> [<setting> <value>]...: the site's pool file, a setting changed or added.
pool() {
  rev=$1; name=sdt-pool; user=sdt-site; group=sdt-site; listen=/run/sdt-pool.sock; extra=
  shift
  while [ $# -gt 0 ]; do
    case "$1" in name) name=$2 ;; user) user=$2 ;; group) group=$2 ;; listen) listen=$2 ;; extra) extra=$2 ;; esac
    shift 2
  done
  printf '; %s\n[%s]\nuser = %s\ngroup = %s ; its own\nlisten = %s\nlisten.owner = www-data\npm = ondemand\n%s\n' "$rev" "$name" "$user" "$group" "$listen" "$extra"
}
'@
    $clear = @'
systemctl stop php9.9-fpm 2>/dev/null || true
rm -rf /etc/php/9.9 /usr/local/sbin/php-fpm9.9 /etc/systemd/system/php9.9-fpm.service /var/lib/shared-deploy/sdt-pool /run/sdt-pool.sock /run/sdt-www.sock
systemctl daemon-reload
systemctl reset-failed php9.9-fpm 2>/dev/null || true
rmdir /etc/php 2>/dev/null || true
for u in sdt-site sdt-other; do if id -u "$u" >/dev/null 2>&1; then userdel "$u"; fi; done
'@
    # The host before the deploy: PHP-FPM running its www pool, and with $live the site's pool
    # at rev1.
    $setup = @'
set -e
rm -rf "$root/up" "$HOME/.shared-deploy" "$HOME/pool.tgz" "$root/starts"
rm -f "$root"/killed-*
for u in sdt-site sdt-other; do useradd --system --no-create-home --shell /usr/sbin/nologin "$u"; done
mkdir -p "$pools"
echo On > /etc/php/9.9/validate
cat > /usr/local/sbin/php-fpm9.9 <<'FPM'
#!/bin/bash
case "$1" in
  -i) echo "opcache.validate_permission => $(cat /etc/php/9.9/validate) => $(cat /etc/php/9.9/validate)" ;;
  -t) if grep -ls '^broken' /etc/php/9.9/fpm/pool.d/*.conf >/dev/null; then echo "ERROR: unknown entry 'broken'" >&2; exit 78; fi; echo 'NOTICE: test is successful' >&2 ;;
  *) exec python3 - "$2" <<'PY'
import glob, os, re, signal, socket, sys
with open(sys.argv[1], 'a') as log: log.write('start\n')
again = lambda *_: os.execv('/usr/local/sbin/php-fpm9.9', ['/usr/local/sbin/php-fpm9.9', '-F', sys.argv[1]])
signal.signal(signal.SIGUSR2, again)
held = []
for path in glob.glob('/etc/php/9.9/fpm/pool.d/*.conf'):
    text = open(path).read()
    where = re.search(r'^listen = (\S+)', text, re.M)
    if where and 'deaf' not in text:
        if os.path.exists(where[1]): os.remove(where[1])
        s = socket.socket(socket.AF_UNIX); s.bind(where[1]); s.listen(); held.append(s)
while True: signal.pause()
PY
  ;;
esac
FPM
chmod 755 /usr/local/sbin/php-fpm9.9
printf '[Service]\nExecStart=/usr/local/sbin/php-fpm9.9 -F %s\nExecReload=/bin/kill -USR2 $MAINPID\n' "$root/starts" > /etc/systemd/system/php9.9-fpm.service
printf '[www]\nuser = www-data\ngroup = www-data\nlisten = /run/sdt-www.sock\n' > "$pools/www.conf"
if [ -n "$live" ]; then pool rev1 > "$pools/sdt-pool.conf"; fi
systemctl daemon-reload
systemctl start php9.9-fpm
sleep 1
'@
    # One line: the live pool's revision, whether something listens on its socket, whether
    # PHP-FPM runs, and the record.
    $state = $prelude + "`n" + @'
p=-
if [ -f "$pools/sdt-pool.conf" ]; then p=$(head -n 1 "$pools/sdt-pool.conf" | sed 's/^; //'); fi
l=no
if grep -q ' /run/sdt-pool.sock$' /proc/net/unix; then l=yes; fi
rec=-
if [ -f "$record" ]; then rec=$(tail -n +2 "$record" | sed "s#$pools/##" | tr '\n' ','); fi
echo "pool=$p listening=$l fpm=$(systemctl is-active php9.9-fpm) record=$rec"
'@

    function Initialize-Host {
        param([switch]$Live)
        $r = Invoke-LinuxHost (@($prelude, $clear, "live='$(if ($Live) { '1' })'", $setup) -join "`n")
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    function Initialize-Upload {
        # The deploy's archive: the pool file -Pool writes, and with -Unit a worker's unit that
        # exits at once.
        param([string]$Pool = 'pool rev2', [switch]$BadWorker)
        $lines = @($prelude, 'set -e', 'rm -rf "$root/up"', 'mkdir -p "$root/up/deploy"', "{ $Pool; } | sed 's/`$/\r/' > `"`$root/up/deploy/php-fpm.conf`"")
        if ($BadWorker) { $lines += 'printf "[Service]\nExecStart=/bin/false\n" > "$root/up/deploy/sdt-pool-worker.service"' }
        $lines += 'cd "$root/up" && tar -czf "$HOME/pool.tgz" * && sha256sum "$HOME/pool.tgz" | cut -d" " -f1 && find . -type f | wc -l'
        $r = Invoke-LinuxHost ($lines -join "`n")
        if ($r.ExitCode) { throw "upload failed: $($r.Output)" }
        @{ Archive = 'pool.tgz'; Sha256 = $r.Lines[-2]; ExpectedFileCount = [int]$r.Lines[-1] }
    }
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }
    function Get-HostValue { param([string]$Command) (Invoke-LinuxHost ($prelude + "`n" + $Command)).Output.Trim() }

    $config = @{ Name = 'sdt-pool'; PhpPool = 'deploy/php-fpm.conf'; PhpVersion = '9.9' }
    $none = 'pool=- listening=no fpm=active record=-'
    $rev1 = 'pool=rev1 listening=yes fpm=active record=-'
}

AfterAll {
    $null = Invoke-LinuxHost ($prelude + "`n" + $clear)
    Close-LinuxHost
}

Describe 'Install-HostConfig -PhpPool' -Tag RemoteShell {
    It 'installs a new pool LF-only as root''s and reloads PHP-FPM, which listens on its socket' {
        Initialize-Host
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'PHP runs as sdt-site on /run/sdt-pool\.sock'
        Get-State | Should -Be 'pool=rev2 listening=yes fpm=active record=file new sdt-pool.conf,done,'
        Get-HostValue 'pool rev2 | cmp - "$pools/sdt-pool.conf" && stat -c "%U:%G %a" "$pools/sdt-pool.conf"' | Should -Be 'root:root 644'
    }

    It 'leaves the pool and PHP-FPM alone when nothing differs' {
        Initialize-Host -Live
        $up = Initialize-Upload -Pool 'pool rev1'
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'pool=rev1 listening=yes fpm=active record=done,'
        Get-HostValue 'grep -c start "$root/starts"' | Should -Be '1' -Because 'a reload cuts off the requests every site is answering'
    }

    It 'refuses before anything changes when <Why>' -ForEach @(
        @{ Why = 'the shared OPcache does not check who may read a file'; Before = 'echo Off > /etc/php/9.9/validate'; Message = 'opcache\.validate_permission off, so one site''s account can read another''s cached files' }
        @{ Why = 'the pool''s user does not exist'; Pool = 'pool rev2 user sdt-no-user'; Message = 'runs as sdt-no-user, who does not exist on the host' }
        @{ Why = 'the pool''s group does not exist'; Pool = 'pool rev2 group sdt-no-group'; Message = 'runs in the group sdt-no-group, which does not exist' }
        @{ Why = 'the pool runs as root'; Pool = 'pool rev2 user root'; Message = 'runs as root, and a site''s pool runs as an account of its own' }
        @{ Why = 'the pool runs as Apache''s user'; Pool = 'pool rev2 user www-data'; Message = 'runs as www-data, and a site''s pool' }
        @{ Why = 'another pool runs as the same user'; Before = 'pool other name other listen /run/sdt-other.sock > "$pools/other.conf"'; Message = 'other\.conf runs as sdt-site too' }
        @{ Why = 'another pool listens on the same socket'; Pool = 'pool rev2 listen /run/sdt-www.sock'; Message = 'www\.conf listens on /run/sdt-www\.sock too' }
        @{ Why = 'the pool has another name'; Pool = 'pool rev2 name www'; Message = 'must hold the one pool \[sdt-pool\]' }
        @{ Why = 'the file holds a second pool'; Pool = 'pool rev2 extra "[second]"'; Message = 'must hold the one pool \[sdt-pool\]' }
        @{ Why = 'the pool listens on a port'; Pool = 'pool rev2 listen 127.0.0.1:9000'; Message = 'must listen on a socket''s full path' }
        @{ Why = 'that PHP-FPM is not installed'; Version = '9.8'; Message = 'PHP-FPM 9\.8 is not installed on the host' }
    ) {
        Initialize-Host
        if ($Before) { $null = Get-HostValue $Before }
        $up = if ($Pool) { Initialize-Upload -Pool $Pool } else { Initialize-Upload }
        $with = $config.Clone()
        if ($Version) { $with.PhpVersion = $Version }
        $r = Invoke-LinuxHost (Install-HostConfig @up @with -AsScript)
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $r.Output | Should -Match $Message
        $r.Output | Should -Match 'nothing was changed'
        Get-State | Should -Be $none
    }

    It 'puts the previous pool back when <Why>' -ForEach @(
        @{ Why = 'PHP-FPM refuses the new one'; Pool = 'pool rev2 extra "broken = 1"'; Message = 'unknown entry ''broken''' }
        @{ Why = 'nothing listens on its socket'; Pool = 'pool rev2 extra "; deaf"'; Message = 'php9\.9-fpm is not listening on /run/sdt-pool\.sock' }
    ) {
        Initialize-Host -Live
        $up = Initialize-Upload -Pool $Pool
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match $Message
        $r.Output | Should -Match 'Put back /etc/php/9\.9/fpm/pool\.d/sdt-pool\.conf'
        Start-Sleep -Seconds 1
        Get-State | Should -Be $rev1
    }

    It 'removes a new pool, and PHP-FPM stops listening for it, when a worker then fails' {
        Initialize-Host
        $up = Initialize-Upload -BadWorker
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -Unit 'deploy/sdt-pool-worker.service' -Service 'sdt-pool-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 1 -Because $r.Output
        Start-Sleep -Seconds 1
        Get-State | Should -Be $none
    }

    It 'puts the previous pool back on the retry when cut off before PHP-FPM reloads, then installs again' {
        Initialize-Host -Live
        $up = Initialize-Upload
        $script = Install-HostConfig @up @config -AsScript
        (Invoke-LinuxHost $script -KillBefore 'systemctl reload "$cfg_fpm"').ExitCode | Should -Be 137
        Get-State | Should -Be 'pool=rev2 listening=yes fpm=active record=file changed sdt-pool.conf,'
        $r = Invoke-LinuxHost $script -KillBefore 'systemctl reload "$cfg_fpm"'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'cut off part way; putting back what it changed first'
        Get-State | Should -Be 'pool=rev2 listening=yes fpm=active record=file changed sdt-pool.conf,done,'
    }
}

Describe 'Restore-HostConfig after -PhpPool' -Tag RemoteShell {
    It 'puts back the previous pool and reloads PHP-FPM on it' {
        Initialize-Host -Live
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-pool' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Start-Sleep -Seconds 1
        Get-State | Should -Be $rev1
        Get-HostValue 'grep -c start "$root/starts"' | Should -Be '3' -Because 'PHP-FPM starts, reloads on the new pool, then on the old one'
    }

    It 'removes a pool the deploy added' {
        Initialize-Host
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-pool' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Start-Sleep -Seconds 1
        Get-State | Should -Be $none
    }
}
