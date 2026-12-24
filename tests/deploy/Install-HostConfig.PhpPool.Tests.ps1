#Requires -Version 7.6
# Install-HostConfig's -PhpPool and its way back, replayed as root on a Linux host: a site's
# PHP-FPM pool installed, checked and listening; every refusal before anything changes; a
# failure, a cut-off run and Restore-HostConfig each putting the previous pool back and
# PHP-FPM on it; and a pool moved from one PHP to another, with every way back. PHP-FPM itself
# is a stand-in, so the suite needs no PHP on the host: php-fpm9.8 and php-fpm9.9, each with
# its service, which treat the sockets of the pools in their pool.d as the real one does
# (sapi/fpm/fpm/fpm_sockets.c). Each keeps its sockets over a reload, ends when one it needs is
# another's, closes and then removes those it no longer needs, and doesn't run without a pool.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'php-pool'

    $prelude = "root='$root'`n" + @'
pools=/etc/php/9.9/fpm/pool.d
old=/etc/php/9.8/fpm/pool.d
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
for v in 9.8 9.9; do
  systemctl disable --now --quiet "php$v-fpm" 2>/dev/null || true
  rm -rf "/etc/php/$v" "/usr/local/sbin/php-fpm$v" "/etc/systemd/system/php$v-fpm.service"
done
rm -rf /var/lib/shared-deploy/sdt-pool /run/sdt-*.sock
systemctl daemon-reload
systemctl reset-failed php9.8-fpm php9.9-fpm 2>/dev/null || true
rmdir /etc/php 2>/dev/null || true
for u in sdt-site sdt-other; do if id -u "$u" >/dev/null 2>&1; then userdel "$u"; fi; done
'@
    # The host before the deploy: each PHP in $phps running its www pool, and with $live, the
    # one PHP that has the site's pool, at rev1. With two, each takes its time over a reload, so
    # a deploy that doesn't wait for the old one meets the socket still held.
    $setup = @'
set -e
rm -rf "$root/up" "$HOME/.shared-deploy" "$HOME/pool.tgz" "$root"/starts-* "$root/slow"
case "$phps" in *' '*) : > "$root/slow" ;; esac
rm -f "$root"/killed-*
for u in sdt-site sdt-other; do useradd --system --no-create-home --shell /usr/sbin/nologin "$u"; done
for v in $phps; do
  mkdir -p "/etc/php/$v/fpm/pool.d"
  echo On > "/etc/php/$v/validate"
  cat > "/usr/local/sbin/php-fpm$v" <<'FPM'
#!/bin/bash
v=${0##*php-fpm}
if [ "$1" = -i ]; then echo "opcache.validate_permission => $(cat "/etc/php/$v/validate") => $(cat "/etc/php/$v/validate")"; exit; fi
if ! ls "/etc/php/$v/fpm/pool.d/"*.conf >/dev/null 2>&1; then echo 'ERROR: No pool defined.' >&2; exit 78; fi
if grep -ls '^broken' "/etc/php/$v/fpm/pool.d/"*.conf >/dev/null; then echo "ERROR: unknown entry 'broken'" >&2; exit 78; fi
if [ "$1" = -t ]; then echo 'NOTICE: test is successful' >&2; exit; fi
exec python3 - "$0" "$v" "$2" <<'PY'
import glob, os, re, signal, socket, sys, time
me, version, starts = sys.argv[1:]
held = {}
def again(*_):
    signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR2])
    os.execve(me, [me, '-F', starts], {**os.environ, 'HELD': ','.join(f'{p}={s.fileno()}' for p, s in held.items())})
signal.pthread_sigmask(signal.SIG_BLOCK, [signal.SIGUSR2])
signal.signal(signal.SIGUSR2, again)
slow = os.path.exists(os.path.dirname(starts) + '/slow')
with open(starts, 'a') as log: log.write('start\n')
kept = dict(item.split('=') for item in os.environ.get('HELD', '').split(',') if item)
if kept and slow: time.sleep(0.7)
for path in sorted(glob.glob(f'/etc/php/{version}/fpm/pool.d/*.conf')):
    text = open(path).read()
    where = re.search(r'^listen = (\S+)', text, re.M)
    if not where or 'deaf' in text: continue
    where = where[1]
    if where in kept:
        s = socket.socket(fileno=int(kept.pop(where)))
    else:
        try:
            socket.socket(socket.AF_UNIX).connect(where)
            sys.exit(f'ERROR: Another FPM instance seems to already listen on {where}')
        except OSError: pass
        if os.path.exists(where): os.remove(where)
        s = socket.socket(socket.AF_UNIX); s.bind(where); s.listen()
    s.set_inheritable(True)
    held[where] = s
for path, fd in kept.items():
    os.close(int(fd))
    if slow: time.sleep(0.2)
    if os.path.exists(path): os.remove(path)
signal.pthread_sigmask(signal.SIG_UNBLOCK, [signal.SIGUSR2])
while True: signal.pause()
PY
FPM
  chmod 755 "/usr/local/sbin/php-fpm$v"
  printf '[Service]\nExecStart=/usr/local/sbin/php-fpm%s -F %s\nExecReload=/bin/kill -USR2 $MAINPID\n[Install]\nWantedBy=multi-user.target\n' "$v" "$root/starts-$v" > "/etc/systemd/system/php$v-fpm.service"
  printf '[www]\nuser = www-data\ngroup = www-data\nlisten = /run/sdt-www-%s.sock\n' "$v" > "/etc/php/$v/fpm/pool.d/www.conf"
done
if [ -n "$live" ]; then pool rev1 > "/etc/php/$live/fpm/pool.d/sdt-pool.conf"; fi
systemctl daemon-reload
for v in $phps; do systemctl enable --now --quiet "php$v-fpm"; done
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

    # Two PHPs, one line: the pool's revision in each, the PHP that listens on its socket and
    # whether the socket's file is there, each PHP-FPM with whether its www pool listens, and the
    # record.
    $both = $prelude + "`n" + @'
listens() { awk -v s="$1" '$4 == "00010000" && $NF == s { print $7 }' /proc/net/unix; }
line=
on=
for v in 9.8 9.9; do
  f="/etc/php/$v/fpm/pool.d/sdt-pool.conf"
  r=-
  if [ -f "$f" ]; then r=$(head -n 1 "$f" | sed 's/^; //'); fi
  pid=$(systemctl show -p MainPID --value "php$v-fpm")
  for i in $(listens /run/sdt-pool.sock); do
    if [ "$pid" != 0 ] && ls -l "/proc/$pid/fd" | grep -q "socket:\[$i\]"; then on="$on$v"; fi
  done
  www=
  if [ -n "$(listens "/run/sdt-www-$v.sock")" ]; then www=+www; fi
  line="$line $v=$r,$(systemctl is-active "php$v-fpm")$www"
done
file=
if [ -S /run/sdt-pool.sock ]; then file=+file; fi
rec=-
if [ -f "$record" ]; then rec=$(tail -n +2 "$record" | sed 's#/etc/php/##; s#/fpm/pool.d/sdt-pool.conf##' | tr '\n' ','); fi
echo "on=${on:-none}$file$line record=$rec"
'@

    function Initialize-Host {
        # -Live: the site's pool runs, on PHP 9.9, or on -On.
        param([switch]$Live, [string]$On = '9.9', [string[]]$Php = '9.9')
        $r = Invoke-LinuxHost (@($prelude, $clear, "live='$(if ($Live) { $On })'", "phps='$Php'", $setup) -join "`n")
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
    function Get-BothState { (Invoke-LinuxHost $both).Output.Trim() }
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
        Get-HostValue 'grep -c start "$root/starts-9.9"' | Should -Be '1' -Because 'a reload cuts off the requests every site is answering'
    }

    It 'refuses before anything changes when <Why>' -ForEach @(
        @{ Why = 'the shared OPcache does not check who may read a file'; Before = 'echo Off > /etc/php/9.9/validate'; Message = 'opcache\.validate_permission off, so one site''s account can read another''s cached files' }
        @{ Why = 'the pool''s user does not exist'; Pool = 'pool rev2 user sdt-no-user'; Message = 'runs as sdt-no-user, who does not exist on the host' }
        @{ Why = 'the pool''s group does not exist'; Pool = 'pool rev2 group sdt-no-group'; Message = 'runs in the group sdt-no-group, which does not exist' }
        @{ Why = 'the pool runs as root'; Pool = 'pool rev2 user root'; Message = 'runs as root, and a site''s pool runs as an account of its own' }
        @{ Why = 'the pool runs as Apache''s user'; Pool = 'pool rev2 user www-data'; Message = 'runs as www-data, and a site''s pool' }
        @{ Why = 'another pool runs as the same user'; Before = 'pool other name other listen /run/sdt-other.sock > "$pools/other.conf"'; Message = 'other\.conf runs as sdt-site too' }
        @{ Why = 'another pool listens on the same socket'; Pool = 'pool rev2 listen /run/sdt-www-9.9.sock'; Message = 'www\.conf listens on /run/sdt-www-9\.9\.sock too' }
        @{ Why = 'the pool has another name'; Pool = 'pool rev2 name www'; Message = 'must hold the one pool \[sdt-pool\]' }
        @{ Why = 'the file holds a second pool'; Pool = 'pool rev2 extra "[second]"'; Message = 'must hold the one pool \[sdt-pool\]' }
        @{ Why = 'the pool listens on a port'; Pool = 'pool rev2 listen 127.0.0.1:9000'; Message = 'must listen on a socket''s full path' }
        @{ Why = 'that PHP-FPM is not installed'; Version = '9.7'; Message = 'PHP-FPM 9\.7 is not installed on the host' }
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
        (Invoke-LinuxHost $script -KillBefore 'systemctl reload-or-restart "$cfg_fpm"').ExitCode | Should -Be 137
        Get-State | Should -Be 'pool=rev2 listening=yes fpm=active record=file changed sdt-pool.conf,'
        $r = Invoke-LinuxHost $script -KillBefore 'systemctl reload-or-restart "$cfg_fpm"'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'cut off part way; putting back what it changed first'
        Get-State | Should -Be 'pool=rev2 listening=yes fpm=active record=file changed sdt-pool.conf,done,'
    }
}

Describe 'Install-HostConfig -PhpPool for a site on another PHP' -Tag RemoteShell {
    BeforeAll {
        $two = '9.8', '9.9'
        $onOld = 'on=9.8+file 9.8=rev1,active+www 9.9=-,active+www record=-'
        $onNew = 'on=9.9+file 9.8=-,active+www 9.9=rev2,active+www record=file new 9.9,file gone 9.8,done,'
    }

    It 'moves the pool: the old PHP lets go of the socket, then the new one takes it, and both keep their other pools' {
        Initialize-Host -Live -On '9.8' -Php $two
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Moving the pool from PHP 9\.8 to PHP 9\.9'
        Start-Sleep -Seconds 1
        Get-BothState | Should -Be $onNew
    }

    It 'leaves the old PHP alone when the new one refuses its config' {
        Initialize-Host -Live -On '9.8' -Php $two
        $up = Initialize-Upload -Pool 'pool rev2 extra "broken = 1"'
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 1 -Because $r.Output
        Start-Sleep -Seconds 2
        Get-BothState | Should -Be $onOld
        Get-HostValue 'grep -c start "$root/starts-9.8"' | Should -Be '1' -Because 'the site never left it'
    }

    It 'moves the pool back when <Why>' -ForEach @(
        @{ Why = 'the new PHP does not listen'; Pool = 'pool rev2 extra "; deaf"'; Message = 'php9\.9-fpm is not listening on /run/sdt-pool\.sock' }
        @{ Why = 'the new PHP ends on a socket another holds'; Break = 'pool other name other user sdt-other listen /run/sdt-www-9.8.sock > "$pools/other.conf"'; Message = 'php9\.9-fpm is not listening on /run/sdt-pool\.sock'; Then = 'on=9.8+file 9.8=rev1,active+www 9.9=-,failed record=-' }
        @{ Why = 'a worker then fails'; BadWorker = $true; Message = 'Did not stay active: sdt-pool-worker' }
    ) {
        Initialize-Host -Live -On '9.8' -Php $two
        if ($Break) { $null = Get-HostValue $Break }
        $up = Initialize-Upload -Pool ($Pool ? $Pool : 'pool rev2') -BadWorker:([bool]$BadWorker)
        $with = $BadWorker ? @{ Unit = 'deploy/sdt-pool-worker.service'; Service = 'sdt-pool-worker'; SettleSeconds = 1 } : @{}
        $r = Invoke-LinuxHost (Install-HostConfig @up @config @with -AsScript)
        $r.ExitCode | Should -Be 1 -Because $r.Output
        $r.Output | Should -Match $Message
        Start-Sleep -Seconds 2
        Get-BothState | Should -Be ($Then ? $Then : $onOld)
    }

    It 'moves the pool on the retry after a run cut off <Where>' -ForEach @(
        @{ Where = 'before the old PHP''s copy goes'; Kill = 'cfg_take "$cfg_pool_was"' }
        @{ Where = 'before the old PHP reloads'; Kill = 'fpm_reload "$cfg_php_was"' }
        @{ Where = 'with the site on neither'; Kill = 'systemctl reload-or-restart "$cfg_fpm"' }
        @{ Where = 'once the new PHP has it'; Kill = 'echo "PHP runs as' }
    ) {
        Initialize-Host -Live -On '9.8' -Php $two
        $up = Initialize-Upload
        $script = Install-HostConfig @up @config -AsScript
        (Invoke-LinuxHost $script -KillBefore $Kill).ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $script -KillBefore $Kill
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'cut off part way; putting back what it changed first'
        Start-Sleep -Seconds 1
        Get-BothState | Should -Be $onNew
    }

    It 'stops the old PHP when that was its last pool, and starts it again on the way back' {
        Initialize-Host -Live -On '9.8' -Php $two
        $null = Get-HostValue 'rm "$old/www.conf" && systemctl restart php9.8-fpm && sleep 1'
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'php9\.8-fpm has no pool left, so it was stopped'
        Start-Sleep -Seconds 1
        Get-BothState | Should -Be 'on=9.9+file 9.8=-,inactive 9.9=rev2,active+www record=file new 9.9,file gone 9.8,done,'
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-pool' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Start-Sleep -Seconds 2
        Get-BothState | Should -Be 'on=9.8+file 9.8=rev1,active 9.9=-,active+www record=-'
    }

    It 'starts the new PHP when it had no pool to run, and stops it again on the way back' {
        Initialize-Host -Live -On '9.8' -Php $two
        $null = Get-HostValue 'rm "$pools/www.conf" && { systemctl restart php9.9-fpm; sleep 1; }'
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-BothState | Should -BeLike 'on=9.9+file 9.8=-,active+www 9.9=rev2,active record=*done,'
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-pool' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Start-Sleep -Seconds 2
        Get-BothState | Should -Be 'on=9.8+file 9.8=rev1,active+www 9.9=-,inactive record=-'
    }

    It 'refuses before anything changes when <Why>' -ForEach @(
        @{ Why = 'both PHPs have the site''s pool'; Before = 'pool rev0 > "$pools/sdt-pool.conf"'; Message = 'in more than one PHP''s folder.*In use: /etc/php/9\.8/fpm/pool\.d/sdt-pool\.conf\.'; Then = 'on=9.8+file 9.8=rev1,active+www 9.9=rev0,active+www record=-' }
        @{ Why = 'another site''s pool on the old PHP runs as the same user'; Before = 'pool other name other listen /run/sdt-other.sock > "$old/other.conf"'; Message = '9\.8/fpm/pool\.d/other\.conf runs as sdt-site too' }
        @{ Why = 'another site''s pool on the old PHP has the same socket'; Before = 'pool other name other user sdt-other > "$old/other.conf"'; Message = '9\.8/fpm/pool\.d/other\.conf listens on /run/sdt-pool\.sock too' }
        @{ Why = 'the new PHP does not start with the host'; Before = 'systemctl disable --quiet php9.9-fpm'; Message = 'php9\.9-fpm does not start with the host' }
        @{ Why = 'the old PHP could not reload'; Before = 'printf "[other]\nbroken = 1\n" > "$old/other.conf"'; Message = 'PHP-FPM 9\.8 refuses its config as it stands' }
    ) {
        Initialize-Host -Live -On '9.8' -Php $two
        $null = Get-HostValue $Before
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 3 -Because $r.Output
        $r.Output | Should -Match $Message
        $r.Output | Should -Match 'nothing was changed'
        Get-BothState | Should -Be ($Then ? $Then : $onOld)
        Get-HostValue 'cat "$root"/starts-* | wc -l' | Should -Be '2' -Because 'neither PHP reloads'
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
        Get-HostValue 'grep -c start "$root/starts-9.9"' | Should -Be '3' -Because 'PHP-FPM starts, reloads on the new pool, then on the old one'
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

    It 'moves the pool back to the PHP the deploy took it from' {
        Initialize-Host -Live -On '9.8' -Php '9.8', '9.9'
        $up = Initialize-Upload
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-pool' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Start-Sleep -Seconds 2
        Get-BothState | Should -Be 'on=9.8+file 9.8=rev1,active+www 9.9=-,active+www record=-'
        Get-HostValue 'pool rev1 | cmp - "$old/sdt-pool.conf" && stat -c "%U:%G %a" "$old/sdt-pool.conf"' | Should -Be 'root:root 644'
    }
}
