#Requires -Version 7.4
# Install-ServiceBinary's and Restore-ServiceBinary's shell, replayed as root on a Linux host
# with real systemd units: a first install and an update of a set of services, units installed
# only where they differ, the database snapshot, every failure it rolls back, the checks that
# refuse before anything stops, and a run cut off at each point that matters, then retried.
# Get-ServiceMemory then reads a running service, its remote call swapped for one that runs
# the same shell on the host. The "binary" is a shell script whose second line names its
# version; the web one serves its folder with python3 for -HealthUrl.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'service-binary'
    $opt = "$root/opt"
    $bin = "$opt/sdt-sb-main"
    $db = "$root/data/app.db"
    $prefix = "$root/backups/app-pre-"
    $port = 18431

    # The paths every host script below names, and the files a deploy ships: unit <name> <rev>
    # writes a unit, binary <kind> the service's binary.
    $prelude = @"
root='$root'
opt='$opt'
bin='$bin'
db='$db'
port='$port'
record=/var/lib/shared-deploy/sdt-sb-main.service/rollback
units=/etc/systemd/system
"@ + "`n" + @'
unit() {
  case "$1" in
    *.timer) printf '[Unit]\nDescription=%s %s\n\n[Timer]\nOnCalendar=yearly\n\n[Install]\nWantedBy=timers.target\n' "$1" "$2" ;;
    sdt-sb-tick.service) printf '[Unit]\nDescription=%s %s\n\n[Service]\nType=oneshot\nExecStart=/bin/true\n' "$1" "$2" ;;
    *) printf '[Unit]\nDescription=%s %s\n\n[Service]\nExecStart=%s %s\n\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2" "$bin" "${1%.service}" ;;
  esac
}
binary() {
  case "$1" in
    bad) printf '#!/bin/sh\n# version bad\nexit 1\n' ;;
    web) printf '#!/bin/sh\n# version web\nexec python3 -m http.server --bind 127.0.0.1 %s --directory %s\n' "$port" "$root" ;;
    *) printf '#!/bin/sh\n# version %s\nexec sleep infinity\n' "$1" ;;
  esac
}
'@
    # Every unit and record of this suite gone, whatever a cut-off run left.
    $clear = @'
for u in sdt-sb-main.service sdt-sb-worker.service sdt-sb-tick.timer sdt-sb-tick.service sdt-sb-mem.service; do
  systemctl stop "$u" 2>/dev/null || true
  systemctl disable --quiet "$u" 2>/dev/null || true
done
rm -f "$units"/sdt-sb-* "$units"/*.wants/sdt-sb-*
systemctl daemon-reload
systemctl reset-failed 'sdt-sb-*' 2>/dev/null || true
rm -rf /var/lib/shared-deploy/sdt-sb-main.service
'@
    # The previous deploy, live: binary v1, and each unit in $live at rev1, enabled and
    # running; with $with_db, the database (one row, 'before') and three older snapshots
    # beside a file that only shares their prefix, all the database user's.
    $setup = @'
set -e
rm -rf "$opt" "$root/data" "$root/backups" "$root/up" "$root/log" "$root/app.env" "$HOME/.shared-deploy" "$HOME/sb.tgz"
rm -f "$root"/killed-*
chmod 755 "$root"
if [ -n "$live" ]; then
  mkdir -p "$opt"
  binary v1 > "$bin"
  chmod 755 "$bin"
fi
for u in $live; do unit "$u" rev1 > "$units/$u"; done
systemctl daemon-reload
for u in $live; do
  case "$u" in
    sdt-sb-tick.service) ;;
    *) systemctl enable --quiet "$u"; systemctl start "$u" ;;
  esac
done
if [ -n "$with_db" ]; then
  mkdir -p "$root/data" "$root/backups"
  sqlite3 "$db" "create table t(v text); insert into t values('before');"
  printf x | gzip > "$root/backups/app-pre-19990101-000000.sqlite.gz"
  printf x > "$root/backups/app-pre-19990102-000000.sqlite"
  printf x | gzip > "$root/backups/app-pre-19990103-000000.sqlite.gz"
  printf x > "$root/backups/app-pre-notes.txt"
  touch -d 1999-01-01 "$root/backups/app-pre-19990101-000000.sqlite.gz"
  touch -d 1999-01-02 "$root/backups/app-pre-19990102-000000.sqlite"
  touch -d 1999-01-03 "$root/backups/app-pre-19990103-000000.sqlite.gz"
  chown -R daemon:daemon "$root/data" "$root/backups"
  chmod 640 "$db"
  chmod 700 "$root/backups"
fi
'@
    # One line: each binary's version, each service's unit revision, whether it is enabled
    # and active, and the step's record, its paths shortened.
    $state = $prelude + "`n" + @'
v() { if [ -L "$1" ]; then echo link; elif [ -f "$1" ]; then sed -n 's/^# version //p' "$1"; else echo -; fi; }
u() {
  r=-
  if [ -f "$units/$1" ]; then r=$(sed -n 's/^Description=[^ ]* //p' "$units/$1"); fi
  e=$(systemctl is-enabled "$1" 2>/dev/null) || true
  case "$e" in ''|not-found) e=- ;; esac
  a=$(systemctl is-active "$1" 2>/dev/null) || true
  if [ "$r" = - ] && [ "$a" != active ]; then a=-; fi
  echo "$r/$e/$a"
}
rec=-
if [ -f "$record" ]; then rec=$(tail -n +2 "$record" | sed -e "s#$units/##" -e "s#$opt/##" -e 's#^snapshot .*#snapshot#' | tr '\n' ','); fi
echo "bin=$(v "$bin") old=$(v "$bin.old") main=$(u sdt-sb-main.service) worker=$(u sdt-sb-worker.service) record=$rec"
'@
    # One line: the snapshots (one this run took named new), the newest one's owner, mode and
    # row, and the database's.
    $snapshots = $prelude + "`n" + @'
cd "$root/backups" || exit 1
snaps=$(ls -A | sed 's/^app-pre-20[0-9]\{6\}-[0-9]\{6\}/new/' | LC_ALL=C sort | tr '\n' ',')
new=$(ls -A | grep '^app-pre-20' | head -n 1)
snap=-
if [ -n "$new" ]; then
  gunzip -c "$new" > "$root/check.db"
  snap="$(stat -c '%U:%G %a' "$new") $(sqlite3 "$root/check.db" 'select v from t')"
  rm -f "$root/check.db"
fi
echo "snaps=$snaps snap=$snap db=$(stat -c '%U:%G %a' "$db") $(sqlite3 "$db" 'select v from t')"
'@

    function Initialize-Host {
        param([string[]]$Live = @('sdt-sb-main.service', 'sdt-sb-worker.service'), [switch]$Database)
        $text = @($prelude, $clear, "live='$($Live -join ' ')'", "with_db='$(if ($Database) { '1' })'", $setup) -join "`n"
        $r = Invoke-LinuxHost $text
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    function Initialize-Upload {
        # The deploy's archive in the SSH user's home: the binary and the units given as
        # name = revision, those named in -Crlf with Windows line endings.
        param([string]$Binary = 'v2', [System.Collections.IDictionary]$Unit = [ordered]@{}, [string[]]$Crlf = @())
        $lines = [System.Collections.Generic.List[string]]@($prelude, 'set -e', 'rm -rf "$root/up"', 'mkdir -p "$root/up/units"', "binary $Binary > `"`$root/up/sdt-sb-main`"")
        foreach ($name in $Unit.Keys) {
            $ending = if ($Crlf -contains $name) { " | sed 's/`$/\r/'" } else { '' }
            $lines.Add("unit $name $($Unit[$name])$ending > `"`$root/up/units/$name`"")
        }
        $lines.Add('cd "$root/up" && tar -czf "$HOME/sb.tgz" * && sha256sum "$HOME/sb.tgz" | cut -d" " -f1 && find . -type f | wc -l')
        $r = Invoke-LinuxHost ($lines -join "`n")
        if ($r.ExitCode) { throw "upload failed: $($r.Output)" }
        @{ Archive = 'sb.tgz'; Sha256 = $r.Lines[-2]; ExpectedFileCount = [int]$r.Lines[-1] }
    }
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }
    function Get-Snapshot { (Invoke-LinuxHost $snapshots).Output.Trim() }
    function Get-HostValue { param([string]$Command) (Invoke-LinuxHost ($prelude + "`n" + $Command)).Output.Trim() }

    $null = Invoke-LinuxHost ($prelude + "`n" + $clear)
    $set = @{
        ServiceName   = 'sdt-sb-main', 'sdt-sb-worker'
        Binary        = $bin
        Unit          = 'units/sdt-sb-main.service', 'units/sdt-sb-worker.service'
        SettleSeconds = 1
    }
    $bothRev2 = [ordered]@{ 'sdt-sb-main.service' = 'rev2'; 'sdt-sb-worker.service' = 'rev2' }
    $withDatabase = @{ Database = $db; SnapshotPrefix = $prefix; SnapshotSuffix = '.sqlite' }
    $migrate = 'sqlite3 "$db" "update t set v=''migrated''"'
    $updated = 'bin=v2 old=v1 main=rev2/enabled/active worker=rev2/enabled/active record=file changed sdt-sb-main.service,file changed sdt-sb-worker.service,binary changed sdt-sb-main,done,'
    $previous = 'bin=v1 old=v1 main=rev1/enabled/active worker=rev1/enabled/active record=-'
    $mainPid = 'systemctl show -p MainPID --value sdt-sb-main.service'
}

AfterAll {
    $null = Invoke-LinuxHost ($prelude + "`n" + $clear)
    Close-LinuxHost
}

Describe 'Install-ServiceBinary' -Tag RemoteShell {
    It 'installs one service on a first deploy: its binary and unit, enabled and active, each change recorded first' {
        Initialize-Host -Live @()
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-sb-main.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-ServiceBinary @up -ServiceName 'sdt-sb-main' -Binary $bin -Unit 'units/sdt-sb-main.service' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Active: sdt-sb-main'
        Get-State | Should -Be 'bin=v2 old=- main=rev2/enabled/active worker=-/-/- record=file new sdt-sb-main.service,enabled sdt-sb-main.service,binary new sdt-sb-main,done,'
    }

    It 'replaces the binary and the units of a set with its owner and mode, keeping the previous copies for root alone' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -Owner 'daemon' -Mode '750' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $updated
        Get-HostValue 'stat -c "%U:%G %a" "$bin"; stat -c %a "${record%/*}"; ls "${record%/*}" | tr "\n" ,' | Should -Be "daemon:daemon 750`n700`n_etc_systemd_system_sdt-sb-main.service.old,_etc_systemd_system_sdt-sb-worker.service.old,lock,rollback,"
    }

    It 'installs only the units that differ, a CRLF copy of the live one counting as the same, and restarts a timer only when its unit changed' {
        Initialize-Host -Live 'sdt-sb-main.service', 'sdt-sb-worker.service', 'sdt-sb-tick.timer', 'sdt-sb-tick.service'
        $look = 'echo "$(stat -c %y "$units/sdt-sb-main.service") $(systemctl show -p ActiveEnterTimestampMonotonic --value sdt-sb-tick.timer)"'
        $before = Get-HostValue $look
        $tick = $set.Clone()
        $tick.Unit = 'units/sdt-sb-main.service', 'units/sdt-sb-worker.service', 'units/sdt-sb-tick.timer', 'units/sdt-sb-tick.service'
        $files = [ordered]@{ 'sdt-sb-main.service' = 'rev1'; 'sdt-sb-worker.service' = 'rev1'; 'sdt-sb-tick.timer' = 'rev2'; 'sdt-sb-tick.service' = 'rev1' }

        $up = Initialize-Upload -Unit $files -Crlf 'sdt-sb-main.service'
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @tick -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        @($r.Lines -match '^Installed ') | Should -Be @('Installed /etc/systemd/system/sdt-sb-tick.timer.')
        Get-State | Should -Be 'bin=v2 old=v1 main=rev1/enabled/active worker=rev1/enabled/active record=file changed sdt-sb-tick.timer,binary changed sdt-sb-main,done,'
        $first = Get-HostValue $look
        ($first -split ' ')[-1] | Should -Not -Be ($before -split ' ')[-1] -Because 'the changed timer is restarted'
        ($first -split ' ')[0..2] -join ' ' | Should -Be (($before -split ' ')[0..2] -join ' ') -Because 'the unchanged unit is left as it was'

        $up = Initialize-Upload -Unit $files -Crlf 'sdt-sb-main.service'
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @tick -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        @($r.Lines -match '^Installed ') | Should -BeNullOrEmpty
        Get-State | Should -Be 'bin=v2 old=v2 main=rev1/enabled/active worker=rev1/enabled/active record=binary changed sdt-sb-main,done,'
        Get-HostValue $look | Should -Be $first -Because 'a deploy whose units match restarts no timer'
    }

    It 'snapshots the database as its owner, 0600, before anything is installed, and keeps the newest three' {
        Initialize-Host -Database
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ('Database snapshot: ' + [regex]::Escape($prefix) + '\d{8}-\d{6}\.sqlite\.gz')
        Get-Snapshot | Should -Be 'snaps=app-pre-19990102-000000.sqlite,app-pre-19990103-000000.sqlite.gz,app-pre-notes.txt,new.sqlite.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
        Get-State | Should -Be ($updated -replace 'record=', 'record=snapshot,')
    }

    It 'puts the binary, the units and the services it enabled back, and starts them, when the new binary fails to start' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $up = Initialize-Upload -Binary 'bad' -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'sdt-sb-main did not stay active'
        $r.Output | Should -Match 'Disabled sdt-sb-worker.service again'
        $r.Output | Should -Match 'Removed /etc/systemd/system/sdt-sb-worker.service \(new in the deploy\)'
        Get-State | Should -Be 'bin=v1 old=v1 main=rev1/enabled/active worker=-/-/- record=-'
    }

    It 'puts the database snapshot back on a rollback with -RestoreDatabaseOnRollback' {
        Initialize-Host -Database
        $up = Initialize-Upload -Binary 'bad' -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -BeforeStart $migrate -RestoreDatabaseOnRollback -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'The database is back as the snapshot before the deploy left it'
        Get-Snapshot | Should -Be 'snaps=app-pre-19990102-000000.sqlite,app-pre-19990103-000000.sqlite.gz,app-pre-notes.txt,new.sqlite.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
        Get-State | Should -Be $previous
    }

    It 'leaves the migrated database and prints the command to put it back without -RestoreDatabaseOnRollback' {
        Initialize-Host -Database
        $up = Initialize-Upload -Binary 'bad' -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -BeforeStart $migrate -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match ([regex]::Escape("put the snapshot back: systemctl stop sdt-sb-main && rm -f $db-wal $db-shm && gunzip -c $prefix") + '\d{8}-\d{6}\.sqlite\.gz')
        Get-Snapshot | Should -Match 'snap=daemon:daemon 600 before db=daemon:daemon 640 migrated$'
        Get-State | Should -Be $previous
    }

    It 'rolls back when the first service does not answer -HealthUrl in time' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-sb-main.service' = 'rev2' })
        $s = Install-ServiceBinary @up -ServiceName 'sdt-sb-main' -Binary $bin -Unit 'units/sdt-sb-main.service' -HealthUrl "http://127.0.0.1:$port/" -HealthTimeoutSeconds 3 -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "sdt-sb-main did not answer http://127.0.0.1:$port/ within 3s"
        Get-State | Should -Be 'bin=v1 old=v1 main=rev1/enabled/active worker=-/-/- record=-'
    }

    It 'gives up on -HealthUrl at once when the first service has failed, and rolls back' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $up = Initialize-Upload -Binary 'bad' -Unit ([ordered]@{ 'sdt-sb-main.service' = 'rev2' })
        $s = Install-ServiceBinary @up -ServiceName 'sdt-sb-main' -Binary $bin -Unit 'units/sdt-sb-main.service' -HealthUrl "http://127.0.0.1:$port/" -HealthTimeoutSeconds 60 -AsScript
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "sdt-sb-main failed before it answered http://127.0.0.1:$port/"
        $watch.Elapsed.TotalSeconds | Should -BeLessThan 30
        Get-State | Should -Be 'bin=v1 old=v1 main=rev1/enabled/active worker=-/-/- record=-'
    }

    It 'waits for -HealthUrl, built from the env file, and succeeds once it answers' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $null = Get-HostValue "printf 'SDT_ADDR=`"127.0.0.1:%s`"\n' `"`$port`" > `"`$root/app.env`""
        $up = Initialize-Upload -Binary 'web' -Unit ([ordered]@{ 'sdt-sb-main.service' = 'rev2' })
        $s = Install-ServiceBinary @up -ServiceName 'sdt-sb-main' -Binary $bin -Unit 'units/sdt-sb-main.service' -HealthUrl 'http://{SDT_ADDR}/' -EnvFile "$root/app.env" -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match "sdt-sb-main answered http://127.0.0.1:$port/"
        Get-State | Should -Be 'bin=web old=v1 main=rev2/enabled/active worker=-/-/- record=file changed sdt-sb-main.service,binary changed sdt-sb-main,done,'
    }

    It 'rolls everything back and runs -OnRollback when -BeforeStart fails' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -BeforeStart 'exit 6' -OnRollback "echo onrollback >> '$root/log'" -AsScript)
        $r.ExitCode | Should -Be 6
        Get-State | Should -Be $previous
        Get-HostValue 'cat "$root/log"' | Should -Be 'onrollback'
    }

    It 'rolls everything back and fails when -BeforeStart ends the step with exit 0' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -BeforeStart 'exit 0' -AsScript)
        $r.ExitCode | Should -Be 1
        Get-State | Should -Be $previous
    }

    It 'refuses before anything stops when the binary is a symbolic link' {
        Initialize-Host
        $pid0 = Get-HostValue ('mv "$bin" "$bin.real" && ln -s "$bin.real" "$bin" && ' + $mainPid)
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match ([regex]::Escape("$bin is a symbolic link") + '.*nothing was changed')
        Get-HostValue $mainPid | Should -Be $pid0
        Get-State | Should -Be 'bin=link old=- main=rev1/enabled/active worker=rev1/enabled/active record=-'
    }

    It 'refuses before anything stops when -Owner is not a user on the host' {
        Initialize-Host
        $pid0 = Get-HostValue $mainPid
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -Owner 'sdt-no-user' -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match "The binary's owner sdt-no-user is not a user on the host; nothing was changed"
        Get-HostValue $mainPid | Should -Be $pid0
        Get-State | Should -Be 'bin=v1 old=- main=rev1/enabled/active worker=rev1/enabled/active record=-'
    }

    It 'refuses before anything stops when a unit is missing from the upload' {
        Initialize-Host
        $pid0 = Get-HostValue $mainPid
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-sb-main.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'The upload has no units/sdt-sb-worker.service'
        Get-HostValue $mainPid | Should -Be $pid0
    }

    It 'refuses before anything stops when the database''s owner cannot write the snapshot''s folder' {
        Initialize-Host -Database
        $pid0 = Get-HostValue ('chown root:root "$root/backups" && ' + $mainPid)
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match ([regex]::Escape("daemon, who owns $db, cannot write $root/backups, where its snapshot goes; nothing was changed"))
        Get-HostValue $mainPid | Should -Be $pid0
        Get-State | Should -Be 'bin=v1 old=- main=rev1/enabled/active worker=rev1/enabled/active record=-'
    }

    It 'starts again on the retry when cut off just after the stop, and installs' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set -AfterStop (Get-KillOnceLine -Name 'stop') -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-State | Should -Be 'bin=v1 old=- main=rev1/enabled/inactive worker=rev1/enabled/inactive record='
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $updated
    }

    It 'puts the units back on the retry when cut off after installing them, then installs again' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set -AsScript
        $at = '# The binary in place is kept as <bin>.old'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Be 'bin=v1 old=- main=rev2/enabled/inactive worker=rev2/enabled/inactive record=file changed sdt-sb-main.service,file changed sdt-sb-worker.service,'
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier attempt was cut off part way'
        $r.Output | Should -Match 'Put back /etc/systemd/system/sdt-sb-main.service'
        Get-State | Should -Be $updated
    }

    It 'puts the previous binary back on the retry when cut off after the swap, so the binary''s .old copy stays the previous one' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set -AsScript
        (Invoke-LinuxHost $s -KillBefore 'sb_installed=1').ExitCode | Should -Be 137
        Get-State | Should -Be (($updated -replace 'active', 'inactive') -replace 'done,$', '')
        $r = Invoke-LinuxHost $s -KillBefore 'sb_installed=1'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("Put back $bin from $bin.old"))
        Get-State | Should -Be $updated
    }

    It 'keeps the snapshot its cut-off attempt took when the retry finds the database migrated' {
        Initialize-Host -Database
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set @withDatabase -BeforeStart ($migrate + "`n" + (Get-KillOnceLine -Name 'migrated')) -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-Snapshot | Should -Match 'new\.sqlite\.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 migrated$'
        Start-Sleep -Seconds 1
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match "Keeping the snapshot this deploy's cut-off attempt took before anything was installed"
        Get-Snapshot | Should -Be 'snaps=app-pre-19990102-000000.sqlite,app-pre-19990103-000000.sqlite.gz,app-pre-notes.txt,new.sqlite.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 migrated'
        Get-State | Should -Be ($updated -replace 'record=', 'record=snapshot,')
    }

    It 'finishes a rollback cut off part way on the retry, and fails as that attempt did' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $up = Initialize-Upload -Binary 'bad' -Unit $bothRev2
        $s = Install-ServiceBinary @up @set -AsScript
        $line = "      binary:changed)`n"
        $s | Should -Match ([regex]::Escape($line))
        $cut = $s.Replace($line, $line + '        ' + (Get-KillOnceLine -Name 'undo') + "`n")
        (Invoke-LinuxHost $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'bin=bad old=v1 main=rev2/enabled/failed worker=rev2/enabled/failed record=file changed sdt-sb-main.service,file new sdt-sb-worker.service,enabled sdt-sb-worker.service,binary changed sdt-sb-main,'
        $r = Invoke-LinuxHost $cut
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'An earlier attempt was cut off part way'
        Get-State | Should -Be 'bin=v1 old=v1 main=rev1/enabled/active worker=-/-/- record=-'
    }

    It 'puts back what a deploy cut off part way changed before a new deploy installs, so the binary''s .old copy stays the one before both' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        (Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript) -KillBefore 'sb_installed=1').ExitCode | Should -Be 137
        $up = Initialize-Upload -Binary 'v3' -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier deploy was cut off part way and never finished'
        Get-State | Should -Be ($updated -replace 'bin=v2', 'bin=v3')
    }

    It 'keeps the snapshot a deploy cut off part way took, of the database before it, for the new deploy' {
        Initialize-Host -Database
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set @withDatabase -BeforeStart ($migrate + "`n" + (Get-KillOnceLine -Name 'cut-migrated')) -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Start-Sleep -Seconds 1
        $up = Initialize-Upload -Binary 'bad' -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -RestoreDatabaseOnRollback -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Keeping the snapshot an earlier deploy cut off part way took before it installed anything'
        Get-Snapshot | Should -Be 'snaps=app-pre-19990102-000000.sqlite,app-pre-19990103-000000.sqlite.gz,app-pre-notes.txt,new.sqlite.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
        Get-State | Should -Be $previous
    }

    It 'installs again on a retry cut off after the step finished, ending on the new binary' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $s = Install-ServiceBinary @up @set -AsScript
        $at = 'printf ''%s'' "$token" > "$base/$key.step0"'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Be $updated
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Deploy finished on the host'
        Get-State | Should -Be $updated
    }

    It 'drops the previous binary and the record with -NoBackup, leaving Restore-ServiceBinary nothing to go back to' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -NoBackup -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'bin=v2 old=- main=rev2/enabled/active worker=rev2/enabled/active record=-'
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'No previous binary at .*; nothing to roll back to'
    }
}

Describe 'Restore-ServiceBinary' -Tag RemoteShell {
    It 'puts back the binary and the units after a deploy, and removes and disables the service it added' {
        Initialize-Host -Live 'sdt-sb-main.service'
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'bin=v2 old=v1 main=rev2/enabled/active worker=rev2/enabled/active record=file changed sdt-sb-main.service,file new sdt-sb-worker.service,enabled sdt-sb-worker.service,binary changed sdt-sb-main,done,'
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Back on the previous binary: sdt-sb-main$'
        Get-State | Should -Be 'bin=v1 old=v1 main=rev1/enabled/active worker=-/-/- record=-'
    }

    It 'puts the newest snapshot back into the database, as its owner, with -Database' {
        Initialize-Host -Database
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -BeforeStart $migrate -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Snapshot | Should -Match 'db=daemon:daemon 640 migrated$'
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin @withDatabase -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ('Database restored from ' + [regex]::Escape($prefix) + '\d{8}-\d{6}\.sqlite\.gz')
        Get-Snapshot | Should -Be 'snaps=app-pre-19990102-000000.sqlite,app-pre-19990103-000000.sqlite.gz,app-pre-notes.txt,new.sqlite.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
        Get-State | Should -Be $previous
    }

    It 'leaves the database as it is without -Database' {
        Initialize-Host -Database
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set @withDatabase -BeforeStart $migrate -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Snapshot | Should -Match 'db=daemon:daemon 640 migrated$'
        Get-State | Should -Be $previous
    }

    It 'waits for a run of the same service''s step that holds the record''s lock' {
        Initialize-Host
        $up = Initialize-Upload -Unit $bothRev2
        $r = Invoke-LinuxHost (Install-ServiceBinary @up @set -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $null = Get-HostValue 'exec 8> "${record%/*}/lock"; flock 8; sleep 3 >/dev/null 2>&1 &'
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'waiting for it to end'
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 2
        Get-State | Should -Be $previous
    }

    It 'puts the binary alone back, with -Mode and -Owner, after a deploy that left no record' {
        Initialize-Host
        $null = Get-HostValue 'cp -p "$bin" "$bin.old" && binary v2 > "$bin"'
        $r = Invoke-LinuxHost (Restore-ServiceBinary -ServiceName 'sdt-sb-main', 'sdt-sb-worker' -Binary $bin -Owner 'daemon' -Mode '750' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $previous
        Get-HostValue 'stat -c "%U:%G %a" "$bin"' | Should -Be 'daemon:daemon 750'
    }
}

Describe 'Get-ServiceMemory' -Tag RemoteShell {
    BeforeAll {
        $unit = "[Unit]\nDescription=sdt-sb-mem\n\n[Service]\nExecStart=/bin/sleep infinity\nMemoryMax=64M\n"
        $r = Invoke-LinuxHost "printf '$unit' > /etc/systemd/system/sdt-sb-mem.service && systemctl daemon-reload && systemctl start sdt-sb-mem.service"
        if ($r.ExitCode) { throw "sdt-sb-mem did not start: $($r.Output)" }
        Mock -ModuleName SharedDeploy Invoke-RemoteCore { Invoke-LinuxHost -Script $Script }
        Mock -ModuleName SharedDeploy Write-Ok { }
    }

    It 'reads a running service''s memory now, the most it has held since it started, and its cap' {
        $m = Get-ServiceMemory -ServiceName 'sdt-sb-mem' -Connection (Get-TestConnection)
        $m.Service | Should -Be 'sdt-sb-mem'
        $m.Max | Should -Be 64MB
        $m.Current | Should -BeGreaterThan 0
        $m.Peak | Should -BeGreaterOrEqual $m.Current
        $m.Suggested | Should -Be ('{0}M' -f ([math]::Ceiling(2 * $m.Peak / 16MB) * 16))
        $m.Since | Should -BeOfType [DateTimeOffset]
        $m.Days | Should -BeLessThan 1
    }

    It 'warns that a stopped service''s figures say nothing about normal use' {
        $null = Invoke-LinuxHost 'systemctl stop sdt-sb-mem.service'
        $m = Get-ServiceMemory -ServiceName 'sdt-sb-mem.service' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $m.Service | Should -Be 'sdt-sb-mem'
        $m.Days | Should -BeNullOrEmpty
        "$warned" | Should -Match 'sdt-sb-mem is inactive, so its figures say nothing about normal use'
    }

    It 'warns and returns nothing for a service the host does not have' {
        $m = Get-ServiceMemory -ServiceName 'sdt-sb-none' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $m | Should -BeNullOrEmpty
        "$warned" | Should -Match 'sdt-sb-none is not a service on the host \(not-found\)'
    }
}
