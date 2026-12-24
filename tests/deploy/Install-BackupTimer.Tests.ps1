#Requires -Version 7.6
# Install-BackupTimer's shell, replayed as root on a Linux host with real systemd units: a
# database's and a folder's backup timer installed and their job run once and checked, nothing
# changed when nothing differs, the backup folder's checks, a failed first run putting the
# previous units back, and a first run cut off, done again by the next run. The job's service
# runs with PrivateTmp=yes, which hides /var/tmp, where the suite's files live, so a drop-in of
# the suite's own turns that off for its two services.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'backup-timer'
    $db = "$root/db/app.sqlite"

    $prelude = @"
root='$root'
db='$db'
units=/etc/systemd/system
jobs=/usr/local/libexec/shared-deploy
"@
    # Both timers, their jobs and records gone, whatever a cut-off run left; the drop-ins stay.
    $clear = $prelude + "`n" + @'
for n in sdt-bt-db sdt-bt-files; do
  for u in "$n-backup.timer" "$n-backup.service"; do
    systemctl stop "$u" 2>/dev/null || true
    systemctl disable --quiet "$u" 2>/dev/null || true
  done
  rm -f "$units/$n-backup.timer" "$units/$n-backup.service" "$units"/*.wants/"$n"-backup.* "$jobs/$n-backup"
  rm -rf "/var/lib/shared-deploy/$n-backup.timer"
  # When the timer last ran: with an old one, a persistent timer runs its job as it starts.
  rm -f "/var/lib/systemd/timers/stamp-$n-backup.timer"
done
systemctl daemon-reload
systemctl reset-failed 'sdt-bt-*' 2>/dev/null || true
'@
    # The database (one row, 'before') and the folder, both the user daemon's: the folder holds
    # a file at its top, caches at two depths, a .tmp file, and keep/drafts beside keep/d.txt.
    $setup = @'
set -e
rm -rf "$root/db" "$root/media" "$root/media-backups"
rm -f "$root"/killed-*
chmod 755 "$root"
mkdir -p "$root/db" "$root/media/cache" "$root/media/keep/drafts" "$root/media/sub/cache"
sqlite3 "$db" "create table t(v text); insert into t values('before');"
echo a > "$root/media/a.txt"
echo b > "$root/media/keep/b.tmp"
echo c > "$root/media/cache/c.txt"
echo d > "$root/media/keep/d.txt"
echo e > "$root/media/keep/drafts/e.txt"
echo f > "$root/media/sub/cache/f.txt"
chown -R daemon:daemon "$root/db" "$root/media"
'@
    # One line: each unit's and the job's owner and mode, whether the timer is enabled and
    # active, the backup folder's owner and mode, what it holds (today's date as today), and
    # the record.
    $look = $prelude + "`n" + @'
show() {
  today=$(date -u +%Y-%m-%d)
  f() { if [ -L "$1" ]; then echo link; elif [ -e "$1" ]; then stat -c '%U:%G %a' "$1"; else echo -; fi; }
  e=$(systemctl is-enabled "$1-backup.timer" 2>/dev/null) || true
  case "$e" in ''|not-found) e=- ;; esac
  a=$(systemctl is-active "$1-backup.timer" 2>/dev/null) || true
  if [ ! -f "$units/$1-backup.timer" ] && [ "$a" != active ]; then a=-; fi
  copies=-
  if [ -d "$2" ]; then copies=$(ls -A "$2" | sed "s/$today/today/" | LC_ALL=C sort | tr '\n' ','); fi
  rec=-
  if [ -f "/var/lib/shared-deploy/$1-backup.timer/rollback" ]; then rec=$(tail -n +2 "/var/lib/shared-deploy/$1-backup.timer/rollback" | tr '\n' ','); fi
  echo "service=$(f "$units/$1-backup.service") timer=$(f "$units/$1-backup.timer")/$e/$a job=$(f "$jobs/$1-backup") dir=$(f "$2") copies=$copies record=$rec"
}
'@
    function Initialize-Host {
        $r = Invoke-LinuxHost ($clear + "`n" + $setup)
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    function Get-State {
        param([string]$Name = 'sdt-bt-db', [string]$Directory = "$root/db/backups")
        (Invoke-LinuxHost ($look + "`nshow '$Name' '$Directory'")).Output.Trim()
    }
    function Get-HostValue { param([string]$Command) (Invoke-LinuxHost ($prelude + "`n" + $Command)).Output.Trim() }

    $dropIn = $prelude + "`n" + @'
for n in sdt-bt-db sdt-bt-files; do
  mkdir -p "$units/$n-backup.service.d"
  printf '[Service]\nPrivateTmp=no\n' > "$units/$n-backup.service.d/sd-pester.conf"
done
systemctl daemon-reload
'@
    $null = Invoke-LinuxHost $clear
    $r = Invoke-LinuxHost $dropIn
    if ($r.ExitCode) { throw "the drop-ins were not written: $($r.Output)" }

    $database = @{ Name = 'sdt-bt-db'; Database = $db; Owner = 'daemon' }
    $folder = @{ Name = 'sdt-bt-files'; Folder = "$root/media"; Directory = "$root/media-backups"; Owner = 'daemon'; Exclude = 'cache', '*.tmp', 'keep/drafts' }
    $installed = 'service=root:root 644 timer=root:root 644/enabled/active job=root:root 755 dir=daemon:daemon 700 copies=sdt-bt-db-today.sqlite.gz, record=-'
    $nothing = 'service=- timer=-/-/- job=- dir=- copies=- record=-'
    # The day's copy: its owner and mode, and the row it holds.
    $copy = 'c="$root/db/backups/sdt-bt-db-$(date -u +%Y-%m-%d).sqlite.gz"; gunzip -c "$c" > "$root/check.db" && echo "$(stat -c "%U:%G %a" "$c") $(sqlite3 "$root/check.db" "select v from t")"; rm -f "$root/check.db"'
    $mtimes = 'stat -c %y "$units/sdt-bt-db-backup.service" "$units/sdt-bt-db-backup.timer" "$jobs/sdt-bt-db-backup"'
}

AfterAll {
    $null = Invoke-LinuxHost ($clear + "`n" + 'rm -rf "$units"/sdt-bt-db-backup.service.d "$units"/sdt-bt-files-backup.service.d && systemctl daemon-reload')
    Close-LinuxHost
}

Describe 'Install-BackupTimer for a database' -Tag RemoteShell {
    BeforeEach { Initialize-Host }

    It 'makes the backup folder, installs the units and the job, runs the job once, and enables and starts the timer' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Running sdt-bt-db-backup once to check it'
        $r.Output | Should -Match 'Backup timer sdt-bt-db-backup: installed; next run '
        Get-State | Should -Be $installed
        Get-HostValue $copy | Should -Be 'daemon:daemon 600 before'
        Get-HostValue 'grep -c "^ReadWritePaths=$root/db$" "$units/sdt-bt-db-backup.service"' | Should -Be '1'
    }

    It 'prints the first run''s own log line: the day''s copy, its sizes, and how many copies it removed and compressed' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Backup: .*sdt-bt-db-\d{4}-\d{2}-\d{2}\.sqlite\.gz \(.* compressed, .* uncompressed\); 0 older removed\.'
    }

    It 'prints the first run''s own log line, never an earlier run''s' {
        $command = @{ Name = 'sdt-bt-db'; ReadWritePath = "$root/db"; Owner = 'daemon' }
        $r = Invoke-LinuxHost (Install-BackupTimer @command -Command '/bin/echo sdt-earlier-run' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        # The earlier run's line is in the journal, the newest under the job's name.
        $newest = ''
        foreach ($try in 1..10) {
            $newest = Get-HostValue 'journalctl -t sdt-bt-db-backup -n 1 -o cat --no-pager'
            if ($newest -eq 'sdt-earlier-run') { break }
            Start-Sleep -Milliseconds 500
        }
        $newest | Should -Be 'sdt-earlier-run'
        $r = Invoke-LinuxHost (Install-BackupTimer @command -Command '/bin/true' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Running sdt-bt-db-backup once to check it'
        $r.Output | Should -Not -Match 'sdt-earlier-run'
    }

    It 'changes nothing and runs nothing when the units and the job match the live ones' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $before = Get-HostValue ($mtimes + '; rm -f "$root"/db/backups/*')
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Not -Match 'Running sdt-bt-db-backup once'
        $r.Output | Should -Match 'Backup timer sdt-bt-db-backup: unchanged; next run '
        Get-HostValue $mtimes | Should -Be $before
        Get-State | Should -Be ($installed -replace 'copies=[^ ]*', 'copies=')
    }

    It 'installs a changed job and runs it once, and its job prunes the dated copies past -Keep in both forms' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $null = Get-HostValue @'
cd "$root/db/backups"
printf x | gzip > sdt-bt-db-2000-01-01.sqlite.gz
printf x > sdt-bt-db-2000-01-02.sqlite
cp "$db" "sdt-bt-db-$(date -u -d '2 days ago' +%Y-%m-%d).sqlite"
printf x > sdt-bt-db-notes.txt
chown daemon:daemon *
'@
        $r = Invoke-LinuxHost (Install-BackupTimer @database -Keep 7 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Running sdt-bt-db-backup once'
        $r.Output | Should -Match 'Backup timer sdt-bt-db-backup: updated; next run '
        Get-HostValue 'grep -c "7 days kept" "$jobs/sdt-bt-db-backup"' | Should -Be '1'
        $twoDays = (Get-HostValue 'date -u -d "2 days ago" +%Y-%m-%d')
        Get-State | Should -Be ($installed -replace 'copies=[^ ]*', "copies=sdt-bt-db-$twoDays.sqlite.gz,sdt-bt-db-notes.txt,sdt-bt-db-today.sqlite.gz,")
    }

    It 'removes the deploys'' snapshots past -SnapshotDays, and leaves them alone without it' {
        $null = Get-HostValue @'
cd "$root/db"
old=$(date -u -d '15 days ago' +%Y%m%d)
edge=$(date -u -d '14 days ago' +%Y%m%d)
for f in "app.sqlite.pre-$old-101500.gz" "app.sqlite.pre-$old-090000" "app.sqlite.pre-$edge-101500.gz" "app.sqlite.pre-$old-101500.gz.partial" app.sqlite.pre-notes; do printf x > "$f"; done
chown daemon:daemon *
'@
        $list = 'cd "$root/db" && ls -d app.sqlite.pre-* | sed -e "s/$(date -u -d "15 days ago" +%Y%m%d)/old/" -e "s/$(date -u -d "14 days ago" +%Y%m%d)/edge/" | LC_ALL=C sort | tr "\n" " "'
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Not -Match 'deploy snapshots'
        Get-HostValue $list | Should -Be 'app.sqlite.pre-edge-101500.gz app.sqlite.pre-notes app.sqlite.pre-old-090000 app.sqlite.pre-old-101500.gz app.sqlite.pre-old-101500.gz.partial'

        $r = Invoke-LinuxHost (Install-BackupTimer @database -SnapshotDays 14 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match '0 older removed; 2 deploy snapshots past 14 days removed\.'
        Get-HostValue $list | Should -Be 'app.sqlite.pre-edge-101500.gz app.sqlite.pre-notes app.sqlite.pre-old-101500.gz.partial'
        Get-State | Should -Be $installed
    }

    It 'refuses before anything changes when the backup folder <Why>' -ForEach @(
        @{ Why = 'belongs to another user'; Make = 'mkdir -m 700 "$root/db/backups"'; Shown = 'root:root 700'; Message = 'belongs to root with mode 700, and must be daemon''s alone \(0700\), as the deploy makes it; nothing was changed' }
        @{ Why = 'is open to others'; Make = 'mkdir -m 750 "$root/db/backups" && chown daemon:daemon "$root/db/backups"'; Shown = 'daemon:daemon 750'; Message = 'belongs to daemon with mode 750, and must be daemon''s alone \(0700\)' }
        @{ Why = 'is a symbolic link'; Make = 'mkdir -m 700 "$root/elsewhere" && chown daemon:daemon "$root/elsewhere" && ln -s "$root/elsewhere" "$root/db/backups"'; Shown = 'link'; Message = 'backups is a symbolic link, and the backups go only into a real folder; nothing was changed' }
        @{ Why = 'is a file'; Make = 'touch "$root/db/backups"'; Shown = 'root:root 644'; Message = 'backups is not a folder; nothing was changed' }
    ) {
        $null = Get-HostValue "rm -rf `"`$root/elsewhere`"; $Make"
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match $Message
        Get-State | Should -Match ('^service=- timer=-/-/- job=- dir=' + [regex]::Escape($Shown) + ' ')
        $null = Get-HostValue 'rm -rf "$root/elsewhere"'
    }

    It 'puts the previous units and job back, and leaves the timer running, when the first run of a change fails' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $job = Get-HostValue 'sha256sum "$jobs/sdt-bt-db-backup"'
        $r = Invoke-LinuxHost (Install-BackupTimer @database -Database "$root/db/missing.sqlite" -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'No database at .*missing\.sqlite'
        $r.Output | Should -Match 'sdt-bt-db-backup failed its first run, so the previous timer is back'
        Get-HostValue 'sha256sum "$jobs/sdt-bt-db-backup"' | Should -Be $job
        Get-State | Should -Be $installed
    }

    It 'installs nothing when the first run of a first install fails' {
        $r = Invoke-LinuxHost (Install-BackupTimer @database -Database "$root/db/missing.sqlite" -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'sdt-bt-db-backup failed its first run, so no timer was installed'
        Get-State | Should -Be 'service=- timer=-/-/- job=- dir=daemon:daemon 700 copies= record=-'
    }

    It 'installs and runs the job again on the next run when the first run was cut off' {
        $at = 'echo "Running $unit once to check it..."'
        (Invoke-LinuxHost (Install-BackupTimer @database -AsScript) -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Be 'service=root:root 644 timer=root:root 644/disabled/inactive job=root:root 755 dir=daemon:daemon 700 copies= record=first-run pending,file new /etc/systemd/system/sdt-bt-db-backup.service,file new /etc/systemd/system/sdt-bt-db-backup.timer,file new /usr/local/libexec/shared-deploy/sdt-bt-db-backup,'
        $r = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier deploy was cut off part way and never finished'
        $r.Output | Should -Match 'Running sdt-bt-db-backup once to check it'
        $r.Output | Should -Match 'Backup timer sdt-bt-db-backup: installed'
        Get-State | Should -Be $installed
    }

    It 'installs and runs the job again on a retry cut off after the first run, before the timer was enabled' {
        $s = Install-BackupTimer @database -AsScript
        $at = 'systemctl enable --quiet "$unit.timer"'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Match '^service=root:root 644 timer=root:root 644/disabled/inactive job=root:root 755 dir=daemon:daemon 700 copies=sdt-bt-db-today.sqlite.gz, record=first-run pending,'
        $null = Get-HostValue 'rm -f "$root"/db/backups/*'
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Running sdt-bt-db-backup once to check it'
        Get-State | Should -Be $installed
    }
}

Describe 'Install-BackupTimer for a folder' -Tag RemoteShell {
    BeforeEach { Initialize-Host }

    It 'archives the folder as its owner without what -Exclude names, and enables and starts the timer' {
        $r = Invoke-LinuxHost (Install-BackupTimer @folder -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State -Name 'sdt-bt-files' -Directory "$root/media-backups" | Should -Be 'service=root:root 644 timer=root:root 644/enabled/active job=root:root 755 dir=daemon:daemon 700 copies=sdt-bt-files-today.tar.gz, record=-'
        $archive = '"$root/media-backups/sdt-bt-files-$(date -u +%Y-%m-%d).tar.gz"'
        Get-HostValue "stat -c '%U:%G %a' $archive; tar -tzf $archive | LC_ALL=C sort | tr '\n' ,; echo; grep -c 'The archive leaves out: cache, \*.tmp, keep/drafts.' `"`$jobs/sdt-bt-files-backup`"" | Should -Be "daemon:daemon 600`nmedia/,media/a.txt,media/keep/,media/keep/d.txt,media/sub/,`n1"
    }

    It 'changes nothing on a second run with the same settings' {
        $r = Invoke-LinuxHost (Install-BackupTimer @folder -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Install-BackupTimer @folder -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Backup timer sdt-bt-files-backup: unchanged'
    }
}

Describe 'Remove-BackupTimer' -Tag RemoteShell {
    BeforeEach { Initialize-Host }

    It 'removes the timer, its service and its job, and leaves the copies, naming their folder' {
        $null = Invoke-LinuxHost (Install-BackupTimer @folder -AsScript)
        $r = Invoke-LinuxHost (Remove-BackupTimer -Name 'sdt-bt-files' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Removed the backup timer sdt-bt-files-backup'
        $r.Output | Should -Match ([regex]::Escape("still in $root/media-backups ("))
        Get-State 'sdt-bt-files' "$root/media-backups" | Should -Be 'service=- timer=-/-/- job=- dir=daemon:daemon 700 copies=sdt-bt-files-today.tar.gz, record=-'
    }

    It 'says and changes nothing when there is no such timer' {
        $r = Invoke-LinuxHost (Remove-BackupTimer -Name 'sdt-bt-files' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output.Trim() | Should -BeNullOrEmpty
    }

    It 'leaves another timer alone, and refuses a service it didn''t write' {
        $null = Invoke-LinuxHost (Install-BackupTimer @database -AsScript)
        $null = Invoke-LinuxHost ($prelude + "`nprintf '[Service]\nExecStart=/bin/true\n' > `"`$units/sdt-bt-files-backup.service`"")
        $r = Invoke-LinuxHost (Remove-BackupTimer -Name 'sdt-bt-files' -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'was not written by Install-BackupTimer, so nothing was changed'
        Get-HostValue 'test -f "$units/sdt-bt-files-backup.service" && echo there' | Should -Be 'there'
        Get-State | Should -Be $installed
    }

    It 'clears up a first run that was cut off' {
        $null = Invoke-LinuxHost (Install-BackupTimer @database -AsScript) -KillBefore 'systemctl enable --quiet "$unit.timer"'
        $r = Invoke-LinuxHost (Remove-BackupTimer -Name 'sdt-bt-db' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Match '^service=- timer=-/-/- job=- .* record=-$'
    }
}
