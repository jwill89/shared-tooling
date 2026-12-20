#Requires -Version 7.4
# The module's transfers and dev-machine copies end to end, against a Linux host as root: its
# two transport functions, mocked inside its scope, run each remote script and stream there,
# so the PowerShell side and the host's shell both run for real. Uploads and downloads below
# and above 1 MB, Send-FileVerified keeping a file's owner and mode, the deployed release's
# record, Copy-LiveDatabase as the SSH user and as the database's own, with a damaged download,
# Copy-LiveFolder, and Sync-LiveFolder's fetches, deletions, exclusions and batches.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'transfers'
    $local = Join-Path ([System.IO.Path]::GetTempPath()) ('sd-pester-transfers-{0}' -f [guid]::NewGuid())
    $null = New-Item -ItemType Directory -Path $local

    # What a stream ran, and whether on a connection of its own.
    $streams = [System.Collections.Generic.List[object]]::new()
    $damage = @{ Path = '' }
    Mock -ModuleName SharedDeploy Invoke-SshOnce {
        # A download's probe of a file this test damages: cut it short first, as a disk or a
        # copy on the host might.
        if ($damage.Path -and $Script -like "wc -c < '$($damage.Path)'*") { $null = Invoke-LinuxHost "truncate -s 2000 '$($damage.Path)'" }
        Invoke-LinuxHost -Script $Script
    }
    Mock -ModuleName SharedDeploy Invoke-SshStream {
        $streams.Add([pscustomobject]@{ Command = $Command; Own = [bool]$Own })
        Invoke-LinuxStream -Command $Command -InputFile $InputFile -OutputFile $OutputFile
    }
    $connection = Get-TestConnection
    function Get-Hash([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant() }
    function Get-HostHash([string]$Path) { ((Invoke-LinuxHost "sha256sum '$Path'").Lines[0] -split ' ')[0] }
    function Write-RandomFile([string]$Path, [int]$Bytes) {
        $data = [byte[]]::new($Bytes)
        [System.Random]::new($Bytes).NextBytes($data)
        [System.IO.File]::WriteAllBytes($Path, $data)
    }
}

AfterAll {
    Remove-Item -LiteralPath $local -Recurse -Force -ErrorAction SilentlyContinue
    Close-LinuxHost
}

Describe 'Uploads and downloads through the host' -Tag RemoteShell {
    It 'sends and fetches a <Bytes>-byte file whole, on a connection of its own from 1 MB on plink' -ForEach @(
        @{ Bytes = 10240; Own = $false }
        @{ Bytes = 3145728; Own = $true }
    ) {
        $plink = Get-TestConnection
        $plink.Transport = 'Plink'
        $file = Join-Path $local "up-$Bytes.bin"
        Write-RandomFile -Path $file -Bytes $Bytes
        $streams.Clear()
        Send-File -Path $file -Destination "up/$Bytes.bin" -Connection $plink | Should -BeTrue
        Get-HostHash "$root/home/up/$Bytes.bin" | Should -Be (Get-Hash $file)
        (Invoke-LinuxHost "stat -c '%a' '$root/home/up/$Bytes.bin'").Lines | Should -Be '600'
        Get-File -Source "up/$Bytes.bin" -Destination (Join-Path $local "down-$Bytes.bin") -Connection $plink | Should -BeTrue
        Get-Hash (Join-Path $local "down-$Bytes.bin") | Should -Be (Get-Hash $file)
        $streams.Own | Should -Be $Own, $Own
    }

    It 'rides the held connection for every size on OpenSSH' {
        $file = Join-Path $local 'openssh.bin'
        Write-RandomFile -Path $file -Bytes 2097152
        $streams.Clear()
        (Invoke-Upload -Path $file -Destination 'openssh.bin' -Connection $connection).Ok | Should -BeTrue
        Get-HostHash "$root/home/openssh.bin" | Should -Be (Get-Hash $file)
        $streams.Own | Should -Be $false
    }

    It 'puts a file in with Send-FileVerified, keeping the live file''s owner and mode' {
        $null = Invoke-LinuxHost "mkdir -p '$root/etc' && printf 'old\n' > '$root/etc/app.env' && chown www-data:www-data '$root/etc/app.env' && chmod 640 '$root/etc/app.env'"
        $file = Join-Path $local 'app.env'
        [System.IO.File]::WriteAllText($file, "new`n")
        Send-FileVerified -Path $file -Destination "$root/etc/app.env" -Connection $connection | Should -BeTrue
        (Invoke-LinuxHost "stat -c '%a %U' '$root/etc/app.env'; cat '$root/etc/app.env'; ls -A '$root/etc'").Lines | Should -Be '640 www-data', 'new', 'app.env'
    }

    It 'fails a download of a missing file, leaving nothing here' {
        Get-File -Source 'nothing-here' -Destination (Join-Path $local 'none') -Connection $connection 6>$null | Should -BeFalse
        Join-Path $local 'none' | Should -Not -Exist
        Join-Path $local 'none.part' | Should -Not -Exist
    }

    It 'records the release a deploy left, and reads it back' {
        Get-DeployedRelease -Name 'example' -Connection $connection | Should -BeNullOrEmpty
        Set-DeployedRelease -Name 'example' -Release 'v1.4.2' -Connection $connection
        Get-DeployedRelease -Name 'example' -Connection $connection | Should -Be 'v1.4.2'
    }
}

Describe 'Copy-LiveDatabase through the host' -Tag RemoteShell {
    BeforeAll {
        $setup = Invoke-LinuxHost @"
set -e
rm -rf '$root/db'
mkdir -p '$root/db/pull'
chown www-data:www-data '$root/db/pull'
sqlite3 '$root/db/live.sqlite' "create table t(id integer primary key, b blob, s text); with recursive n(i) as (select 1 union all select i+1 from n where i < 3000) insert into t(b, s) select randomblob(800), printf('row %d', i) from n;"
chown www-data:www-data '$root/db/live.sqlite'
sqlite3 '$root/db/live.sqlite' 'select count(*), sum(length(b)) from t'
"@
        $want = $setup.Lines[-1]
        $dev = Join-Path $local 'devdata'
        $db = Join-Path $dev 'live.sqlite'
        $null = New-Item -ItemType Directory -Path $dev -Force
        [System.IO.File]::WriteAllText($db, 'the previous local copy')
        # What the local copy holds, read by the host's sqlite3 from a copy sent there.
        function Get-LocalRow {
            $null = Send-File -Path $db -Destination 'check.sqlite' -Connection $connection
            (Invoke-LinuxHost "sqlite3 `"`$HOME/check.sqlite`" 'select count(*), sum(length(b)) from t'").Lines[-1]
        }
    }

    It 'pulls a consistent copy as the SSH user, keeps the previous one, and leaves nothing on the host' {
        $plink = Get-TestConnection
        $plink.Transport = 'Plink'
        $streams.Clear()
        Copy-LiveDatabase -Database "$root/db/live.sqlite" -Destination $db -Connection $plink -NoRetry 6>$null | Should -BeTrue
        Get-LocalRow | Should -Be $want
        $streams.Own | Should -Contain $true -Because 'the compressed snapshot is over 1 MB'
        (Invoke-LinuxHost "ls -A '$root/db'").Lines | Should -Be 'live.sqlite', 'pull'
        @(Get-ChildItem -LiteralPath $dev -Filter 'live.sqlite.bak-*').Count | Should -Be 1
        "$db.download", "$db.download.gz" | Should -Not -Exist
    }

    It 'pulls as the database''s own user with -Owner, into a folder only it can write' {
        Start-Sleep -Seconds 1
        Copy-LiveDatabase -Database "$root/db/live.sqlite" -Snapshot "$root/db/pull/live.pull" -Owner 'www-data' -Destination $db -Connection $connection -NoRetry 6>$null | Should -BeTrue
        Get-LocalRow | Should -Be $want
        (Invoke-LinuxHost "ls -A '$root/db/pull'").Lines | Should -BeNullOrEmpty
    }

    It 'fails a damaged download, saying so, and leaves the local copy as it was' {
        $before = Get-Hash $db
        $damage.Path = "$root/db/live.sqlite.pull.gz"
        try {
            { Copy-LiveDatabase -Database "$root/db/live.sqlite" -Destination $db -Connection $connection -NoRetry 6>$null } |
                Should -Throw -ExpectedMessage '*the local database was not changed*'
        } finally {
            $damage.Path = ''
        }
        Get-Hash $db | Should -Be $before
        "$db.download", "$db.download.gz" | Should -Not -Exist
    }

    It 'keeps the newest three previous copies' {
        foreach ($i in 1..3) {
            Start-Sleep -Seconds 1
            $null = Copy-LiveDatabase -Database "$root/db/live.sqlite" -Destination $db -Connection $connection -NoRetry 6>$null
        }
        @(Get-ChildItem -LiteralPath $dev -Filter 'live.sqlite.bak-*').Count | Should -Be 3
    }

    It 'blanks the secrets on the host, leaving nothing of them in the copy' {
        $null = Invoke-LinuxHost "mkdir '$root/secret' && sqlite3 '$root/secret/live.sqlite' `"pragma journal_mode=wal; create table a(name text, token text not null); insert into a values('kept', 'sekrit-value');`" && chown -R www-data:www-data '$root/secret'"
        $copy = Join-Path $dev 'secret.sqlite'
        Copy-LiveDatabase -Database "$root/secret/live.sqlite" -Snapshot "$root/secret/live.pull" -Owner 'www-data' -Destination $copy -Connection $connection -NoRetry 6>$null `
            -Blank "-- the tokens`nUPDATE a SET token = ''; -- every one" | Should -BeTrue
        $null = Send-File -Path $copy -Destination 'secret.sqlite' -Connection $connection
        (Invoke-LinuxHost "sqlite3 `"`$HOME/secret.sqlite`" 'select name, length(token) from a'; grep -c sekrit-value `"`$HOME/secret.sqlite`"").Lines | Should -Be 'kept|0', '0'
        (Invoke-LinuxHost "sqlite3 '$root/secret/live.sqlite' 'select token from a'").Lines | Should -Be 'sekrit-value'
        (Invoke-LinuxHost "ls -A '$root/secret' | grep pull").Lines | Should -BeNullOrEmpty
    }

    It 'downloads nothing, and leaves no snapshot, when the secrets can''t be blanked' {
        $copy = Join-Path $dev 'unblanked.sqlite'
        { Copy-LiveDatabase -Database "$root/secret/live.sqlite" -Snapshot "$root/secret/live.pull" -Owner 'www-data' -Destination $copy -Connection $connection -NoRetry 6>$null `
                -Blank "UPDATE a SET token = ''; UPDATE gone SET x = 1;" } | Should -Throw
        $copy | Should -Not -Exist
        (Invoke-LinuxHost "ls -A '$root/secret' | grep pull").Lines | Should -BeNullOrEmpty
    }

    It 'skips the pull when the host has no database yet' {
        Copy-LiveDatabase -Database "$root/db/none.sqlite" -Destination (Join-Path $dev 'none.sqlite') -Connection $connection 6>$null | Should -BeFalse
    }
}

Describe 'Copy-LiveFolder and Sync-LiveFolder through the host' -Tag RemoteShell {
    BeforeAll {
        $media = "$root/media"
        # A folder and a file named with letters outside ASCII.
        $folderName = "$([char]0x00FC)n$([char]0x00EF)"
        $fileName = "caf$([char]0x00E9).txt"
        $null = Invoke-LinuxHost @"
set -e
rm -rf '$media'
mkdir -p '$media/sub' '$media/cache' "$media/$folderName"
cd '$media'
printf 'lower\n' > a.txt
printf 'upper\n' > A.txt
printf 'colon\n' > 'colon:name.txt'
printf 'cafe\n' > "$folderName/$fileName"
printf 'sub\n' > sub/x.txt
printf 'skip\n' > cache/skip.tmp
head -c 1572864 /dev/urandom > big1.bin
head -c 1572864 /dev/urandom > big2.bin
chown -R www-data:www-data '$media'
chmod -R go-rwx '$media'
"@
        $dest = Join-Path $local 'media'
        # On Windows a name it can't hold, and one of two that differ only in case, are skipped.
        $fetchable = if ($IsWindows) { 5 } else { 7 }
    }

    It 'archives the folder as its own user, keeps the archive here, and leaves none on the host' {
        $archive = Copy-LiveFolder -Folder $media -Destination (Join-Path $local 'archives') -Owner 'www-data' -Connection $connection 6>$null
        $archive | Should -Exist
        (& (Resolve-TarTool) -tzf $archive) -replace '\\', '/' | Should -Contain 'media/sub/x.txt'
        (Invoke-LinuxHost 'ls -A "$HOME/.shared-deploy" 2>/dev/null; true').Lines | Should -Not -Match 'pull\.tar\.gz'
    }

    It 'fetches every file it can hold, leaving out what -Exclude names' {
        $s = Sync-LiveFolder -Folder $media -Destination $dest -Owner 'www-data' -Exclude 'cache' -Connection $connection 6>$null 3>$null
        $s.Fetched | Should -Be $fetchable
        $s.Failed | Should -Be 0
        Join-Path $dest 'cache' | Should -Not -Exist
        Get-Hash (Join-Path $dest 'big2.bin') | Should -Be (Get-HostHash "$media/big2.bin")
        Get-Content -LiteralPath (Join-Path $dest "$folderName/$fileName") | Should -Be 'cafe'
    }

    It 'fetches nothing that is current, then only what changed, in batches of -BatchSize' {
        (Sync-LiveFolder -Folder $media -Destination $dest -Owner 'www-data' -Exclude 'cache' -Connection $connection 6>$null 3>$null).Fetched | Should -Be 0
        $null = Invoke-LinuxHost "sleep 1; head -c 1572864 /dev/urandom > '$media/big1.bin'; head -c 1572864 /dev/urandom > '$media/big2.bin'"
        $streams.Clear()
        $s = Sync-LiveFolder -Folder $media -Destination $dest -Owner 'www-data' -Exclude 'cache' -BatchSize 1MB -Connection $connection 6>$null 3>$null
        $s.Fetched | Should -Be 2
        @($streams | Where-Object { $_.Command -like '*tar --format=pax*' }).Count | Should -Be 2 -Because 'each file over the batch size goes alone'
        Get-Hash (Join-Path $dest 'big1.bin') | Should -Be (Get-HostHash "$media/big1.bin")
    }

    It 'keeps a file the host no longer has, unless -Delete removes it' {
        Set-Content -LiteralPath (Join-Path $dest 'extra.txt') -Value 'local only'
        (Sync-LiveFolder -Folder $media -Destination $dest -Exclude 'cache' -Owner 'www-data' -Connection $connection 6>$null 3>$null).Extra | Should -Be 1
        Join-Path $dest 'extra.txt' | Should -Exist
        (Sync-LiveFolder -Folder $media -Destination $dest -Exclude 'cache' -Owner 'www-data' -Delete -Connection $connection 6>$null 3>$null).Deleted | Should -Be 1
        Join-Path $dest 'extra.txt' | Should -Not -Exist
    }

    It 'skips the pull when the host has no such folder' {
        Sync-LiveFolder -Folder "$root/none" -Destination (Join-Path $local 'none') -Connection $connection 6>$null | Should -BeNullOrEmpty
    }
}
