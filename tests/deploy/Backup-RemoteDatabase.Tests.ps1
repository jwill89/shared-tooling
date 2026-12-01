#Requires -Version 7.4
# Backup-RemoteDatabase's block, replayed as root on a Linux host inside a deploy step of
# Invoke-DeployBundle, as a project's own step and as Switch-RemoteItemSet's -AfterSwap: the
# snapshot and the variables it leaves for the lines after it, the snapshots it keeps, whose
# they are, each way it stops the step, and a step cut off after it, then retried.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'backup-database'
    $db = "$root/db/app.db"

    # The database (one row, 'before') in a folder of its own, both the user daemon's, and the
    # deploy's upload, app/a.txt, in the SSH user's home as bd.tgz.
    $reset = @"
set -e
root='$root'
db='$db'
"@ + "`n" + @'
rm -rf "$root/db" "$root/site" "$root/snaps" "$root/up" "$HOME/.shared-deploy" "$HOME/bd.tgz"
rm -f "$root"/killed-*
chmod 755 "$root"
mkdir -p "$root/db" "$root/up/app"
sqlite3 "$db" "create table t(v text); insert into t values('before');"
chown -R daemon:daemon "$root/db"
chmod 640 "$db"
echo new > "$root/up/app/a.txt"
(cd "$root/up" && tar -czf "$HOME/bd.tgz" app)
sha256sum "$HOME/bd.tgz" | cut -d' ' -f1
'@
    # One line: what is in a snapshot folder (any snapshot named for this year as new), the
    # newest snapshot's owner, mode and row, and the database's.
    $look = "root='$root'`n" + @'
show() {
  cd "$1" || { echo "no $1"; return; }
  snaps=$(ls -A | sed "s/^$2"'20[0-9]\{6\}-[0-9]\{6\}/new/' | LC_ALL=C sort | tr '\n' ',')
  new=$(ls -At | grep "^$2"'20[0-9]\{6\}-[0-9]\{6\}' | head -n 1)
  snap=-
  if [ -n "$new" ]; then
    gunzip -c "$new" > "$root/check.db"
    snap="$(stat -c '%U:%G %a' "$new") $(sqlite3 "$root/check.db" 'select v from t')"
    rm -f "$root/check.db"
  fi
  echo "snaps=$snaps snap=$snap db=$(stat -c '%U:%G %a' "$3") $(sqlite3 "$3" 'select v from t')"
}
'@
    $script:sha = $null
    function Initialize-Database {
        $r = Invoke-LinuxHost $reset
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
        $script:sha = $r.Lines[-1]
    }
    function Get-Snapshot {
        param([string]$Folder = "$root/db", [string]$Prefix = 'app\.db\.pre-', [string]$Database = $db)
        (Invoke-LinuxHost ($look + "`nshow '$Folder' '$Prefix' '$Database'")).Output.Trim()
    }
    function Get-StepScript {
        # The deploy's whole script, with this step as its one step.
        param([string]$Step)
        Invoke-DeployBundle -Archive 'bd.tgz' -Sha256 $script:sha -ExpectedFileCount 1 -Step $Step -AsScript
    }
    # The lines after the block, saying what it left them.
    $report = 'echo "snapshot=$snapshot"; echo "snapshot_db=$snapshot_db"; echo "snapshot_restore=$snapshot_restore"; echo "umask=$(umask)"'
    $migrate = 'sqlite3 "$snapshot_db" "update t set v=''migrated''"'
}

AfterAll {
    Close-LinuxHost
}

Describe 'Backup-RemoteDatabase' -Tag RemoteShell {
    BeforeEach { Initialize-Database }

    It 'snapshots the database as its owner, 0600, and leaves the lines after it the snapshot, the database and a command that puts it back' {
        $block = Backup-RemoteDatabase -Database $db
        $r = Invoke-LinuxHost (Get-StepScript -Step ("umask 027`n" + $block + "`n" + $report))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ('Database snapshot: ' + [regex]::Escape($block.Snapshot))
        $r.Lines | Should -Contain "snapshot=$($block.Snapshot)"
        $r.Lines | Should -Contain "snapshot_db=$db"
        $r.Lines | Should -Contain "snapshot_restore=$($block.Restore)"
        $r.Lines | Should -Contain 'umask=0027' -Because 'the block puts the umask back after its own work'
        $block.Restore | Should -Be "rm -f $db-wal $db-shm && gunzip -c $($block.Snapshot) > $db"
        Get-Snapshot | Should -Be 'snaps=app.db,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
    }

    It 'puts the database back in place, keeping its owner and mode, with the restore command or snapshot_put_back' {
        $block = Backup-RemoteDatabase -Database $db -Service 'sdt-bd-none'
        $block.Restore | Should -Be "systemctl stop sdt-bd-none && rm -f $db-wal $db-shm && gunzip -c $($block.Snapshot) > $db && systemctl start sdt-bd-none"
        $after = @"
$migrate
snapshot_put_back "`$snapshot" "`$snapshot_db"
echo "put back: `$(sqlite3 "`$snapshot_db" 'select v from t')"
$migrate
eval "`$(printf '%s' "`$snapshot_restore" | sed -e 's/^systemctl stop [^&]*&& //' -e 's/ && systemctl start .*//')"
"@
        $r = Invoke-LinuxHost (Get-StepScript -Step ($block + "`n" + $after))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Lines | Should -Contain 'put back: before'
        Get-Snapshot | Should -Be 'snaps=app.db,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
    }

    It 'keeps the newest -Keep snapshots across both forms, and touches nothing else that shares the prefix' {
        $null = Invoke-LinuxHost @"
cd '$root/db'
printf x | gzip > app.db.pre-19990101-000000.gz && touch -d 1999-01-01 app.db.pre-19990101-000000.gz
printf x > app.db.pre-19990102-000000 && touch -d 1999-01-02 app.db.pre-19990102-000000
printf x | gzip > app.db.pre-19990103-000000.gz && touch -d 1999-01-03 app.db.pre-19990103-000000.gz
printf x > app.db.pre-notes
chown daemon:daemon app.db.pre-*
"@
        $r = Invoke-LinuxHost (Get-StepScript -Step (Backup-RemoteDatabase -Database $db -Keep 2))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Snapshot | Should -Be 'snaps=app.db,app.db.pre-19990103-000000.gz,app.db.pre-notes,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
    }

    It 'says there is nothing to snapshot, and sets no snapshot, when there is no database yet' {
        $null = Invoke-LinuxHost "rm -f '$db'"
        $r = Invoke-LinuxHost (Get-StepScript -Step ((Backup-RemoteDatabase -Database $db) + "`n" + $report))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("No database at $db yet, so there is nothing to snapshot"))
        $r.Lines | Should -Contain 'snapshot='
        $r.Lines | Should -Contain 'snapshot_restore='
    }

    It 'stops the step with 3 when the database is a symbolic link' {
        $null = Invoke-LinuxHost "mv '$db' '$root/db/real.db' && ln -s real.db '$db'"
        $r = Invoke-LinuxHost (Get-StepScript -Step ((Backup-RemoteDatabase -Database $db) + "`necho after"))
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match ([regex]::Escape("$db is a symbolic link, so it is not snapshotted"))
        $r.Lines | Should -Not -Contain 'after'
    }

    It 'writes the snapshot as <Why>' -ForEach @(
        @{ Why = 'the database file''s own user and group'; Owner = ''; Files = 'daemon:daemon'; Folder = 'daemon:daemon'; Expect = 'daemon:daemon 600' }
        @{ Why = 'the SSH user itself, with no runuser, when it owns the database'; Owner = ''; Files = 'root:root'; Folder = 'root:root'; Expect = 'root:root 600' }
        @{ Why = '-Owner, with that user''s own group when -Owner names none'; Owner = 'www-data'; Files = 'daemon:daemon'; Folder = 'www-data:www-data'; Expect = 'www-data:www-data 600' }
        @{ Why = '-Owner''s user and group when it names both'; Owner = 'www-data:daemon'; Files = 'daemon:daemon'; Folder = 'www-data:www-data'; Expect = 'www-data:daemon 600' }
    ) {
        $null = Invoke-LinuxHost "chmod 644 '$db' && chown $Files '$db' && mkdir -p '$root/snaps' && chown $Folder '$root/snaps' && chmod 700 '$root/snaps'"
        $parameter = @{ Database = $db; SnapshotPrefix = "$root/snaps/app-" }
        if ($Owner) { $parameter.Owner = $Owner }
        $r = Invoke-LinuxHost (Get-StepScript -Step (Backup-RemoteDatabase @parameter))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Snapshot -Folder "$root/snaps" -Prefix 'app-' | Should -Be "snaps=new.gz, snap=$Expect before db=$Files 644 before"
    }

    It 'stops the step with 3 when the snapshot''s user cannot write its folder' {
        $null = Invoke-LinuxHost "mkdir -p '$root/snaps' && chmod 700 '$root/snaps'"
        $r = Invoke-LinuxHost (Get-StepScript -Step ((Backup-RemoteDatabase -Database $db -SnapshotPrefix "$root/snaps/app-") + "`necho after"))
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match ([regex]::Escape("daemon cannot write $root/snaps, where the snapshot of $db goes"))
        $r.Lines | Should -Not -Contain 'after'
        Get-Snapshot -Folder "$root/snaps" -Prefix 'app-' | Should -Be 'snaps= snap=- db=daemon:daemon 640 before'
    }

    It 'stops the step with 4 when the snapshot fails its integrity check, leaving no partial file and the earlier snapshots as they were' {
        $null = Invoke-LinuxHost @"
cd '$root/db'
sqlite3 app.db "with recursive n(i) as (select 1 union all select i+1 from n where i<3000) insert into t select printf('%0100d', i) from n; create index ti on t(v);"
printf '\377%.0s' `$(seq 1 2000) | dd of=app.db bs=1 seek=`$((4096 * 6 + 100)) conv=notrunc 2>/dev/null
printf x | gzip > app.db.pre-19990101-000000.gz
chown daemon:daemon app.db app.db.pre-19990101-000000.gz
"@
        $r = Invoke-LinuxHost (Get-StepScript -Step ((Backup-RemoteDatabase -Database $db) + "`necho after"))
        $r.ExitCode | Should -Be 4
        $r.Output | Should -Match 'The database snapshot failed its integrity check, so the step stops here'
        $r.Lines | Should -Not -Contain 'after'
        (Invoke-LinuxHost "ls -A '$root/db' | tr '\n' ,").Output | Should -Be 'app.db,app.db.pre-19990101-000000.gz,'
    }

    It 'takes the database from -DatabaseVariable, relative to the step''s folder, and a relative -SnapshotPrefix from the database''s folder' {
        $block = Backup-RemoteDatabase -DatabaseVariable 'DB' -SnapshotPrefix '.backups/app-' -SnapshotSuffix '.db'
        $block.Snapshot | Should -BeNullOrEmpty
        $r = Invoke-LinuxHost (Get-StepScript -Step ("cd '$root'`nDB=db/app.db`n" + $block + "`n" + $report))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Lines | Should -Contain "snapshot_db=$db"
        $r.Output | Should -Match ('snapshot=' + [regex]::Escape("$root/db/.backups/app-") + '\d{8}-\d{6}\.db\.gz')
        Get-Snapshot -Folder "$root/db/.backups" -Prefix 'app-' | Should -Be 'snaps=new.db.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 before'
        (Invoke-LinuxHost "stat -c '%U:%G %a' '$root/db/.backups'").Output | Should -Be 'daemon:daemon 700'
    }

    It 'stops the step with 3 when -DatabaseVariable is empty' {
        $r = Invoke-LinuxHost (Get-StepScript -Step ("DB=`n" + (Backup-RemoteDatabase -DatabaseVariable 'DB') + "`necho after"))
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match '\$DB names no database, so it cannot be snapshotted'
        $r.Lines | Should -Not -Contain 'after'
    }

    It 'keeps the snapshot its cut-off attempt took, on the retry, rather than one of the database that attempt migrated' {
        $block = Backup-RemoteDatabase -Database $db
        $s = Get-StepScript -Step ($block + "`n" + $migrate + "`n" + (Get-KillOnceLine -Name 'migrated'))
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-Snapshot | Should -Be 'snaps=app.db,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 migrated'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("Keeping $($block.Snapshot), which this deploy's cut-off attempt took"))
        Get-Snapshot | Should -Be 'snaps=app.db,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 migrated'
    }

    It 'runs in Switch-RemoteItemSet''s -AfterSwap from Root, and the items go back when the migration after it fails' {
        $null = Invoke-LinuxHost "mkdir -p '$root/site/app' && echo old > '$root/site/app/a.txt' && mv '$root/db' '$root/site/db'"
        $after = "DB=db/app.db`n" + (Backup-RemoteDatabase -DatabaseVariable 'DB') + "`n" + $migrate + "`n" + 'echo "The migration failed. To put the database back: $snapshot_restore" >&2; exit 5'
        $r = Invoke-LinuxHost (Switch-RemoteItemSet -Archive 'bd.tgz' -Sha256 $script:sha -ExpectedFileCount 1 -Root "$root/site" -Item 'app' -AfterSwap $after -AsScript)
        $r.ExitCode | Should -Be 5
        $r.Output | Should -Match ('To put the database back: ' + [regex]::Escape("rm -f $root/site/db/app.db-wal $root/site/db/app.db-shm && gunzip -c $root/site/db/app.db.pre-") + '\d{8}-\d{6}\.gz' + [regex]::Escape(" > $root/site/db/app.db"))
        (Invoke-LinuxHost "cat '$root/site/app/a.txt'").Output | Should -Be 'old'
        Get-Snapshot -Folder "$root/site/db" -Database "$root/site/db/app.db" | Should -Be 'snaps=app.db,new.gz, snap=daemon:daemon 600 before db=daemon:daemon 640 migrated'
    }
}
