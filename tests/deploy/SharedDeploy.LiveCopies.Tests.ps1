#Requires -Version 7.6
# The local halves of the pulls to the dev machine: Copy-LiveDatabase, Copy-LiveFolder and
# Sync-LiveFolder, with Invoke-SshOnce answering as the host would and Invoke-SshStream
# writing what the host would send (a gzip file, or a real tar of local files).

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Function Get-TestConnection -Force
    Mock -ModuleName SharedDeploy Write-Host { }
    # A retry after a dropped connection never waits out the rate limit here.
    Mock -ModuleName SharedDeploy Start-Sleep { }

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
    function Get-ShellValue {
        # The value a name='...' line of a remote script sets, read as the shell reads it.
        param([string]$Script, [string]$Name)
        $match = [regex]::Match($Script, '(?m)^' + [regex]::Escape($Name) + "='((?:[^']|'\\'')*)'`$")
        if ($match.Success) { $match.Groups[1].Value.Replace("'\''", "'") }
    }
    function Get-Sha256 {
        param([byte[]]$Bytes)
        [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    }
    function ConvertTo-Gzip {
        param([byte[]]$Bytes)
        $memory = [System.IO.MemoryStream]::new()
        $zip = [System.IO.Compression.GZipStream]::new($memory, [System.IO.Compression.CompressionMode]::Compress, $true)
        try { $zip.Write($Bytes, 0, $Bytes.Length) } finally { $zip.Dispose() }
        , $memory.ToArray()
    }
    function Write-TestFile {
        param([string]$Path, [string]$Text = 'example', [datetime]$Time = [datetime]::new(2026, 1, 2, 3, 4, 5, [System.DateTimeKind]::Utc))
        $parent = Split-Path -Path $Path -Parent
        if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        [System.IO.File]::WriteAllText($Path, $Text)
        [System.IO.File]::SetLastWriteTimeUtc($Path, $Time)
        $Path
    }
    function Lock-TestFile {
        # Holds a file open as a running dev server would: on Windows for this process alone,
        # elsewhere from another process, which is what the module looks for there.
        param([string]$Path)
        if ($IsWindows) { return [System.IO.File]::Open($Path, 'Open', 'ReadWrite', 'None') }
        $start = [System.Diagnostics.ProcessStartInfo]::new('tail')
        $start.ArgumentList.Add('-f')
        $start.ArgumentList.Add($Path)
        $start.UseShellExecute = $false
        $start.RedirectStandardOutput = $true
        $process = [System.Diagnostics.Process]::Start($start)
        $full = (Resolve-Path -LiteralPath $Path).ProviderPath
        $deadline = [datetime]::UtcNow.AddSeconds(5)
        while ([datetime]::UtcNow -lt $deadline) {
            $open = foreach ($fd in [System.IO.Directory]::EnumerateFileSystemEntries("/proc/$($process.Id)/fd")) { [System.IO.FileInfo]::new($fd).LinkTarget }
            if ($open -contains $full) { return $process }
            Start-Sleep -Milliseconds 50
        }
        $process.Kill()
        throw "tail did not open $Path within 5 seconds."
    }
    function Unlock-TestFile {
        param([object]$Lock)
        if ($Lock -is [System.IO.Stream]) {
            $Lock.Dispose()
        } else {
            $Lock.Kill()
            $Lock.WaitForExit()
            $Lock.Dispose()
        }
    }
}

Describe 'Test-FileInUse' {
    It 'answers false for a file that is not there' {
        InModuleScope SharedDeploy -Parameters @{ Path = (Join-Path $TestDrive 'none.db') } { param($Path) Test-FileInUse -Path $Path } | Should -BeFalse
    }

    It 'answers false for a file nothing holds open' {
        $path = Write-TestFile -Path (Join-Path $TestDrive 'idle.db')
        InModuleScope SharedDeploy -Parameters @{ Path = $path } { param($Path) Test-FileInUse -Path $Path } | Should -BeFalse
    }

    It 'answers true for a file another holder has open' -Skip:$IsMacOS {
        $path = Write-TestFile -Path (Join-Path $TestDrive 'busy.db')
        $lock = Lock-TestFile -Path $path
        try {
            InModuleScope SharedDeploy -Parameters @{ Path = $path } { param($Path) Test-FileInUse -Path $Path } | Should -BeTrue
        } finally {
            Unlock-TestFile -Lock $lock
        }
    }
}

Describe 'Copy-LiveDatabase' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Runs.Add($Script)
            if ($Script -match 'echo snapshot-ok') { return $script:Take }
            if ($Script -match '^wc -c') { return $script:Probe }
            Get-RunResult
        }
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            $script:Streams.Add($Command)
            [System.IO.File]::WriteAllBytes($OutputFile, $script:Download)
            [pscustomobject]@{ Ok = $script:DownloadOk; Err = $(if ($script:DownloadOk) { '' } else { 'Network error: Connection reset by peer' }); Elapsed = [timespan]::Zero }
        }
        $live = [System.Text.Encoding]::UTF8.GetBytes('SQLite format 3 - the live rows')
        $liveGz = ConvertTo-Gzip -Bytes $live
        function Use-Download {
            # The host's answers for a snapshot of Snapshot whose download is Download.
            param([byte[]]$Snapshot, [byte[]]$Download)
            $script:Take = Get-RunResult -Line "snapshot-sha256 $(Get-Sha256 -Bytes $Snapshot)", 'snapshot-ok'
            $script:Probe = Get-RunResult -Line "$($Download.Length)", "$(Get-Sha256 -Bytes $Download)  -"
            $script:Download = $Download
        }
    }
    BeforeEach {
        $script:Runs = [System.Collections.Generic.List[string]]::new()
        $script:Streams = [System.Collections.Generic.List[string]]::new()
        $script:DownloadOk = $true
        Use-Download -Snapshot $live -Download $liveGz
        $folder = Join-Path $TestDrive "devdata-$([guid]::NewGuid().ToString('N'))"
        $destination = Join-Path $folder 'example.sqlite'
    }

    It 'takes a snapshot as -Owner, checks the download against it, and keeps the three newest earlier copies' {
        $null = Write-TestFile -Path $destination -Text 'the old copy'
        $null = Write-TestFile -Path "$destination-wal" -Text 'stale'
        $null = Write-TestFile -Path "$destination-shm" -Text 'stale'
        foreach ($n in 1..4) { $null = Write-TestFile -Path "$destination.bak-20200101-00000$n" -Text "copy $n" }

        Copy-LiveDatabase -Database '/var/www/example.com/db/example.db' -Destination $destination -Owner 'www-data' -Connection (Get-TestConnection) | Should -BeTrue

        [System.IO.File]::ReadAllBytes($destination) | Should -Be $live
        Test-Path -LiteralPath "$destination-wal" | Should -BeFalse
        Test-Path -LiteralPath "$destination-shm" | Should -BeFalse
        $kept = @(Get-ChildItem -LiteralPath $folder -Filter 'example.sqlite.bak-*' | Sort-Object Name -Descending)
        $kept.Count | Should -Be 3
        $kept[0].Name | Should -Match '^example\.sqlite\.bak-\d{8}-\d{6}$'
        [System.IO.File]::ReadAllText($kept[0].FullName) | Should -Be 'the old copy'
        $kept[1..2].Name | Should -Be @('example.sqlite.bak-20200101-000004', 'example.sqlite.bak-20200101-000003')
        @(Get-ChildItem -LiteralPath $folder -Filter '*.download*').Count | Should -Be 0

        $take = $script:Runs[0]
        Get-ShellValue $take 'db' | Should -Be '/var/www/example.com/db/example.db'
        Get-ShellValue $take 'snap' | Should -Be '/var/www/example.com/db/example.db.pull'
        Get-ShellValue $take 'snapshot_user' | Should -Be 'www-data'
        Get-ShellValue $take 'snapshot_group' | Should -BeExactly ''
        $script:Runs[1] | Should -BeExactly "wc -c < '/var/www/example.com/db/example.db.pull.gz' && sha256sum < '/var/www/example.com/db/example.db.pull.gz'"
        $script:Runs[-1] | Should -BeExactly "rm -f '/var/www/example.com/db/example.db.pull' '/var/www/example.com/db/example.db.pull.gz'"
    }

    It 'makes the snapshot where -Snapshot says, and makes the local folder' {
        Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Snapshot '/home/deploy/pull/example.db' -Connection (Get-TestConnection) | Should -BeTrue
        Get-ShellValue $script:Runs[0] 'snap' | Should -Be '/home/deploy/pull/example.db'
        Get-ShellValue $script:Runs[0] 'snapshot_user' | Should -BeExactly ''
        $script:Streams[0] | Should -BeExactly "cat '/home/deploy/pull/example.db.gz'"
        [System.IO.File]::ReadAllBytes($destination) | Should -Be $live
    }

    It 'skips, before any connection, while the local database is in use' -Skip:$IsMacOS {
        $null = Write-TestFile -Path $destination -Text 'in use'
        $lock = Lock-TestFile -Path $destination
        try {
            Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue | Should -BeFalse
        } finally {
            Unlock-TestFile -Lock $lock
        }
        "$warned" | Should -BeLike 'The local database is in use (stop the dev server to refresh it)*The pull was skipped.'
        $script:Runs.Count | Should -Be 0
        [System.IO.File]::ReadAllText($destination) | Should -Be 'in use'
    }

    It 'warns when the host''s copy could not be removed' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            if ($Script -match 'echo snapshot-ok') { return $script:Take }
            if ($Script -match '^wc -c') { return $script:Probe }
            Get-RunResult -ExitCode 1
        }
        Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue | Should -BeTrue
        "$warned" | Should -Be 'The snapshot on the host could not be removed: /var/lib/example/example.db.pull.gz'
    }

    It 'puts a temporary copy outside the repo, in place of the one before it, and Remove-LiveCopy deletes it' {
        $project = Join-Path $TestDrive "Example Site $([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $project
        $copy = Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'live-copies' -AdditionalChildPath (Split-Path $project -Leaf), 'example.db'
        $null = Write-TestFile -Path $copy -Text 'the copy before it'
        $null = Write-TestFile -Path "$copy-wal" -Text 'stale'
        try {
            Copy-LiveDatabase -Database '/var/lib/example/example.db' -Project $project -Blank "UPDATE account SET token = '';" -Connection (Get-TestConnection) | Should -BeTrue
            @(Get-ChildItem -LiteralPath (Split-Path $copy)).Name | Should -Be 'example.db'
            [System.IO.File]::ReadAllBytes($copy) | Should -Be $live
            Get-ShellValue $script:Runs[0] 'blank' | Should -Be "UPDATE account SET token = '';"
            @(Get-ChildItem -LiteralPath $project).Count | Should -Be 0

            Push-Location $project
            try { Remove-LiveCopy } finally { Pop-Location }
            Test-Path -LiteralPath (Split-Path $copy) | Should -BeFalse
            { Remove-LiveCopy -Project $project } | Should -Not -Throw
        } finally {
            Remove-Item -LiteralPath (Split-Path $copy) -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'deletes nothing while a server has the temporary copy open' -Skip:$IsMacOS {
        $project = Join-Path $TestDrive "Example Site $([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $project
        $copy = Write-TestFile -Path (Join-Path -Path ([System.IO.Path]::GetTempPath()) -ChildPath 'live-copies' -AdditionalChildPath (Split-Path $project -Leaf), 'example.db')
        $lock = Lock-TestFile -Path $copy
        try {
            { Remove-LiveCopy -Project $project } | Should -Throw -ExpectedMessage '*still open, so nothing was deleted*'
            Test-Path -LiteralPath $copy | Should -BeTrue
        } finally {
            Unlock-TestFile -Lock $lock
            Remove-LiveCopy -Project $project
        }
    }

    It 'refuses a temporary copy with nothing to blank' {
        { Copy-LiveDatabase -Database '/var/lib/example/example.db' -Project $TestDrive -Blank ' ' -Connection (Get-TestConnection) } | Should -Throw
        $script:Runs.Count | Should -Be 0
    }

    It 'skips when the host has no database yet' {
        $script:Take = Get-RunResult -Line 'no-database'
        Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) | Should -BeFalse
        $script:Streams.Count | Should -Be 0
        Test-Path -LiteralPath $destination | Should -BeFalse
    }

    It 'refuses a download that is not gzip, leaves the local database as it was, and removes the host''s copy' {
        $null = Write-TestFile -Path $destination -Text 'the old copy'
        $damaged = [System.Text.Encoding]::UTF8.GetBytes('not gzip at all')
        Use-Download -Snapshot $live -Download $damaged
        { Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) } |
            Should -Throw 'The downloaded snapshot could not be decompressed (*); the local database was not changed.'
        [System.IO.File]::ReadAllText($destination) | Should -Be 'the old copy'
        @(Get-ChildItem -LiteralPath $folder -Filter '*.download*').Count | Should -Be 0
        $script:Runs[-1] | Should -BeLike 'rm -f *'
    }

    It 'refuses a download whose content is not the snapshot the host took' {
        $null = Write-TestFile -Path $destination -Text 'the old copy'
        Use-Download -Snapshot $live -Download (ConvertTo-Gzip -Bytes ([System.Text.Encoding]::UTF8.GetBytes('other rows')))
        { Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) } |
            Should -Throw "The decompressed snapshot does not match the host's SHA-256 of it; the local database was not changed."
        [System.IO.File]::ReadAllText($destination) | Should -Be 'the old copy'
        @(Get-ChildItem -LiteralPath $folder | Where-Object Name -NE 'example.sqlite').Count | Should -Be 0
    }

    It 'throws when the download fails, and still removes the host''s copy' {
        $script:DownloadOk = $false
        { Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) -NoRetry } |
            Should -Throw 'The snapshot could not be downloaded; the local database was not changed.'
        $script:Runs[-1] | Should -BeLike 'rm -f *'
        Test-Path -LiteralPath "$destination.download.gz" | Should -BeFalse
    }

    It 'throws when the host gives no SHA-256 of its snapshot' {
        $script:Take = Get-RunResult -Line 'snapshot-ok'
        { Copy-LiveDatabase -Database '/var/lib/example/example.db' -Destination $destination -Connection (Get-TestConnection) } |
            Should -Throw "The host did not give the snapshot's SHA-256; the local database was not changed."
    }

    It 'refuses <Name> before anything is sent' -TestCases @(
        @{ Name = 'a snapshot path with a quote'; Change = @{ Snapshot = "/tmp/it's.db" }; Message = 'The snapshot path cannot hold a single quote*' }
        @{ Name = 'the root as the database'; Change = @{ Database = '/' }; Message = "Database '/' must be a path*" }
        @{ Name = 'an owner that is not a user'; Change = @{ Owner = 'a b' }; Message = "Owner 'a b' is not a user or user:group." }
    ) {
        $call = @{ Database = '/var/lib/example/example.db'; Destination = $destination; Connection = (Get-TestConnection) }
        foreach ($key in $Change.Keys) { $call[$key] = $Change[$key] }
        { Copy-LiveDatabase @call } | Should -Throw $Message
        $script:Runs.Count | Should -Be 0
    }
}

Describe 'Copy-LiveFolder' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Runs.Add($Script)
            if ($Script -match 'echo "archive-ok') { return $script:Take }
            if ($Script -match '^wc -c') { return $script:Probe }
            Get-RunResult
        }
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            [System.IO.File]::WriteAllBytes($OutputFile, $script:Archive)
            [pscustomobject]@{ Ok = $script:DownloadOk; Err = $(if ($script:DownloadOk) { '' } else { 'Network error' }); Elapsed = [timespan]::Zero }
        }
        $archiveBytes = ConvertTo-Gzip -Bytes ([System.Text.Encoding]::UTF8.GetBytes('a tar of the media'))
        $key = InModuleScope SharedDeploy { Get-PathKey -Value '/var/www/example.com/media' }
    }
    BeforeEach {
        $script:Runs = [System.Collections.Generic.List[string]]::new()
        $script:DownloadOk = $true
        $script:Archive = $archiveBytes
        $script:Take = Get-RunResult -Line 'archive-ok 12K'
        $script:Probe = Get-RunResult -Line "$($archiveBytes.Length)", "$(Get-Sha256 -Bytes $archiveBytes)  -"
        $destination = Join-Path $TestDrive "media-$([guid]::NewGuid().ToString('N'))"
    }

    It 'archives the folder on the host as -Owner, downloads it, and keeps the three newest' {
        foreach ($n in 1..4) { $null = Write-TestFile -Path (Join-Path $destination "media-2020010$n-000000.tar.gz") -Text "archive $n" }
        $null = Write-TestFile -Path (Join-Path $destination 'media-notes.tar.gz') -Text 'not one of them'
        $local = Copy-LiveFolder -Folder '/var/www/example.com/media/' -Destination $destination -Owner 'www-data' -Connection (Get-TestConnection)
        Split-Path -Path $local -Leaf | Should -Match '^media-\d{8}-\d{6}\.tar\.gz$'
        [System.IO.File]::ReadAllBytes($local) | Should -Be $archiveBytes
        $names = @(Get-ChildItem -LiteralPath $destination -File | Sort-Object Name -Descending | ForEach-Object Name)
        $names.Count | Should -Be 4
        $names | Should -Contain 'media-notes.tar.gz'
        $names | Should -Contain 'media-20200104-000000.tar.gz'
        $names | Should -Contain 'media-20200103-000000.tar.gz'
        $names | Should -Contain (Split-Path -Path $local -Leaf)

        $take = $script:Runs[0]
        Get-ShellValue $take 'src' | Should -Be '/var/www/example.com/media'
        Get-ShellValue $take 'archive' | Should -Be ".shared-deploy/$key.pull.tar.gz"
        Get-ShellValue $take 'snapshot_user' | Should -Be 'www-data'
        Get-ShellValue $take 'snapshot_group' | Should -BeExactly ''
        $script:Runs[-1] | Should -BeExactly "rm -f '.shared-deploy/$key.pull.tar.gz'"
    }

    It 'warns when the host''s archive could not be removed' {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            if ($Script -match 'echo "archive-ok') { return $script:Take }
            if ($Script -match '^wc -c') { return $script:Probe }
            Get-RunResult -ExitCode 1
        }
        $null = Copy-LiveFolder -Folder '/var/www/example.com/media' -Destination $destination -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        "$warned" | Should -Be "The archive on the host could not be removed: ~/.shared-deploy/$key.pull.tar.gz"
    }

    It 'returns nothing when the folder is not on the host' {
        $script:Take = Get-RunResult -Line 'no-folder'
        Copy-LiveFolder -Folder '/var/www/example.com/media' -Destination $destination -Connection (Get-TestConnection) | Should -BeNullOrEmpty
        $script:Runs.Count | Should -Be 1
        Test-Path -LiteralPath $destination | Should -BeFalse
    }

    It 'throws when the download fails, keeping nothing, and still removes the host''s copy' {
        $script:DownloadOk = $false
        { Copy-LiveFolder -Folder '/var/www/example.com/media' -Destination $destination -Connection (Get-TestConnection) -NoRetry } |
            Should -Throw 'The archive of /var/www/example.com/media could not be downloaded; nothing was kept.'
        @(Get-ChildItem -LiteralPath $destination -File).Count | Should -Be 0
        $script:Runs[-1] | Should -BeExactly "rm -f '.shared-deploy/$key.pull.tar.gz'"
    }

    It 'refuses <Name> before anything is sent' -TestCases @(
        @{ Name = 'a folder whose name has a space'; Folder = '/var/www/example.com/my media'; Message = "Folder's name 'my media' must be a plain relative name*" }
        @{ Name = 'the root'; Folder = '/'; Message = "Folder '' must be a path*" }
    ) {
        { Copy-LiveFolder -Folder $Folder -Destination $destination -Connection (Get-TestConnection) } | Should -Throw $Message
        $script:Runs.Count | Should -Be 0
    }
}

Describe 'Sync-LiveFolder' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Runs.Add($Script)
            if ($Script -match 'echo folder-ok') { return $script:Listing }
            if ($Script -match 'xargs -0 -r sha256sum') {
                if ($script:FailSums) { return Get-RunResult -ExitCode 1 }
                return Get-RunResult -Line (Get-HostSum)
            }
            Get-RunResult
        }
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            if ($InputFile) {
                $script:SentList = @([System.IO.File]::ReadAllText($InputFile).Split([char]0, [System.StringSplitOptions]::RemoveEmptyEntries))
                $script:Batches.Add($script:SentList)
                $script:ListCommand = $Command
                return [pscustomobject]@{ Ok = -not $script:FailList; Err = $(if ($script:FailList) { 'Permission denied' } else { '' }); Elapsed = [timespan]::Zero }
            }
            $script:Fetches.Add([pscustomobject]@{ Command = $Command; Own = [bool]$Own; TimeoutSeconds = $TimeoutSeconds })
            if ($script:Fetches.Count -eq $script:FailFetch) {
                return [pscustomobject]@{ Ok = $false; Err = 'Network error: Connection reset by peer'; Elapsed = [timespan]::Zero }
            }
            Write-TestTar -Root $script:HostRoot -Name $script:SentList -Path $OutputFile
            [pscustomobject]@{ Ok = $true; Err = ''; Elapsed = [timespan]::Zero }
        }
        function Get-HostSum {
            # The host's sha256sum of each listed file: a file that changed while read gets
            # another sum, and one that went gets none.
            foreach ($name in $script:SentList) {
                $file = Join-Path $script:HostRoot $name
                if ($script:Changing -contains $name) {
                    "$('0' * 64)  $name"
                } elseif (Test-Path -LiteralPath $file -PathType Leaf) {
                    "$((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash.ToLowerInvariant())  $name"
                }
            }
        }
        function Write-TestTar {
            # What the host's tar streams for the listed files that are there: a pax archive.
            param([string]$Root, [string[]]$Name, [string]$Path)
            $file = [System.IO.File]::Create($Path)
            try {
                $writer = [System.Formats.Tar.TarWriter]::new($file, [System.Formats.Tar.TarEntryFormat]::Pax, $false)
                try {
                    foreach ($item in $Name) {
                        $source = Join-Path $Root $item
                        if (Test-Path -LiteralPath $source -PathType Leaf) { $writer.WriteEntry($source, $item) }
                    }
                } finally { $writer.Dispose() }
            } finally { $file.Dispose() }
        }
        function Get-HostListing {
            # What the host's find prints for the folder: a line for each file, its size (or
            # the size given) and its modification time.
            param([string]$Root, [hashtable]$Size = @{})
            'folder-ok'
            foreach ($file in Get-ChildItem -LiteralPath $Root -Recurse -File | Sort-Object FullName) {
                $rel = [System.IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\', '/')
                $length = if ($Size.ContainsKey($rel)) { $Size[$rel] } else { $file.Length }
                "f`t$length`t$(([DateTimeOffset]$file.LastWriteTimeUtc).ToUnixTimeSeconds()).2500000000`t$rel"
            }
        }
        function Use-HostFolder {
            # The host's listing of the folder as it stands, with lines of its own after it.
            param([hashtable]$Size = @{}, [string[]]$Extra = @())
            $script:Listing = Get-RunResult -Line (@(Get-HostListing -Root $script:HostRoot -Size $Size) + $Extra)
        }
        $cafe = "caf$([char]0x00E9).txt"
        $listKey = InModuleScope SharedDeploy { Get-PathKey -Value '/var/www/example.com/media' }
    }
    BeforeEach {
        $script:Runs = [System.Collections.Generic.List[string]]::new()
        $script:Batches = [System.Collections.Generic.List[object]]::new()
        $script:Fetches = [System.Collections.Generic.List[object]]::new()
        $script:SentList = @()
        $script:Changing = @()
        $script:FailList = $false
        $script:FailFetch = 0
        $script:FailSums = $false
        $case = Join-Path $TestDrive ([guid]::NewGuid().ToString('N'))
        $script:HostRoot = Join-Path $case 'host'
        $local = Join-Path $case 'copy'
        $null = New-Item -ItemType Directory -Path $script:HostRoot, $local -Force
    }

    It 'fetches what is new or changed with the host''s time, keeps what is current, and counts what only the copy has' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt') -Text 'same'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'sub/b.txt') -Text 'new b' -Time ([datetime]::new(2026, 2, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'new.txt') -Text 'brand new'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot "photos/$cafe") -Text 'menu'
        $null = Write-TestFile -Path (Join-Path $local 'a.txt') -Text 'same'
        $null = Write-TestFile -Path (Join-Path $local 'sub/b.txt') -Text 'old b'
        $null = Write-TestFile -Path (Join-Path $local 'extra.txt') -Text 'only here'
        Use-HostFolder

        $result = Sync-LiveFolder -Folder '/var/www/example.com/media/' -Destination $local -Owner 'www-data' -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue

        $result.Destination | Should -Be (Resolve-Path -LiteralPath $local).ProviderPath
        $result.Files | Should -Be 4
        $result.Fetched | Should -Be 3
        $result.Bytes | Should -Be (5 + 9 + 4)
        $result.Failed | Should -Be 0
        $result.Skipped | Should -Be 0
        $result.Extra | Should -Be 1
        $result.Deleted | Should -Be 0
        @($script:Batches[0]) | Should -Be @('new.txt', "photos/$cafe", 'sub/b.txt')
        [System.IO.File]::ReadAllText((Join-Path $local 'sub/b.txt')) | Should -Be 'new b'
        [System.IO.File]::ReadAllText((Join-Path $local "photos/$cafe")) | Should -Be 'menu'
        [System.IO.File]::GetLastWriteTimeUtc((Join-Path $local 'sub/b.txt')) | Should -Be ([datetime]::new(2026, 2, 1, 0, 0, 0, [System.DateTimeKind]::Utc))
        Test-Path -LiteralPath (Join-Path $local 'extra.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $local '.shared-deploy-sync') | Should -BeFalse
        "$warned" | Should -BeLike '1 files in * are no longer on the host and were kept (-Delete removes them): extra.txt'

        $listing = $script:Runs[0]
        Get-ShellValue $listing 'src' | Should -Be '/var/www/example.com/media'
        Get-ShellValue $listing 'snapshot_user' | Should -Be 'www-data'
        Get-ShellValue $listing 'snapshot_group' | Should -BeExactly ''
        $script:ListCommand | Should -Match ([regex]::Escape("cat > '.shared-deploy/$listKey.sync.list'"))
        $fetch = $script:Fetches[0]
        $fetch.Command | Should -Match ([regex]::Escape("src='/var/www/example.com/media'; u='www-data'; g=''"))
        $fetch.Command | Should -Match ([regex]::Escape('tar --format=pax -C "$src" -cf - --ignore-failed-read --null --verbatim-files-from -T -'))
        $fetch.TimeoutSeconds | Should -Be 1800
        $script:Runs[-1] | Should -BeExactly "rm -f `"`$HOME`"/'.shared-deploy/$listKey.sync.list'"
    }

    It 'fetches nothing, and sends nothing, when the copy is current' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt') -Text 'same'
        $null = Write-TestFile -Path (Join-Path $local 'a.txt') -Text 'same'
        Use-HostFolder
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection)
        $result.Fetched | Should -Be 0
        $result.Extra | Should -Be 0
        $script:Batches.Count | Should -Be 0
        $script:Runs.Count | Should -Be 1
    }

    It 'makes the local folder, and clears what a pull cut short left in it' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt') -Text 'a'
        Use-HostFolder
        $fresh = Join-Path $local 'fresh'
        $first = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $fresh -Connection (Get-TestConnection)
        $first.Fetched | Should -Be 1
        $null = Write-TestFile -Path (Join-Path $fresh '.shared-deploy-sync/files/half.txt') -Text 'half'
        $second = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $fresh -Connection (Get-TestConnection)
        $second.Fetched | Should -Be 0
        $second.Extra | Should -Be 0
        Test-Path -LiteralPath (Join-Path $fresh '.shared-deploy-sync') | Should -BeFalse
    }

    It 'warns when the list of files on the host could not be removed' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt') -Text 'a'
        Use-HostFolder
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            if ($Script -match 'echo folder-ok') { return $script:Listing }
            if ($Script -match 'xargs -0 -r sha256sum') { return Get-RunResult -Line (Get-HostSum) }
            Get-RunResult -ExitCode 1
        }
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $result.Fetched | Should -Be 1
        "$warned" | Should -Be "The list of files on the host could not be removed: ~/.shared-deploy/$listKey.sync.list"
    }

    It 'deletes with -Delete what the host no longer has, and the folders that leaves empty, never what -Exclude names' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'keep.txt') -Text 'keep'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'cache/x.tmp') -Text 'cache'
        $null = Write-TestFile -Path (Join-Path $local 'keep.txt') -Text 'keep'
        $null = Write-TestFile -Path (Join-Path $local 'old/gone.txt') -Text 'gone'
        $null = Write-TestFile -Path (Join-Path $local 'old/deeper/gone.txt') -Text 'gone'
        $null = Write-TestFile -Path (Join-Path $local 'cache/local.tmp') -Text 'mine'
        Use-HostFolder
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Exclude 'cache' -Delete -Connection (Get-TestConnection)
        $result.Files | Should -Be 1
        $result.Fetched | Should -Be 0
        $result.Extra | Should -Be 2
        $result.Deleted | Should -Be 2
        Test-Path -LiteralPath (Join-Path $local 'old') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $local 'cache/local.tmp') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $local 'keep.txt') | Should -BeTrue
    }

    It 'leaves a file that changed or went while it was read for the next pull' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'steady.txt') -Text 'steady'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'changing.txt') -Text 'changing'
        $script:Changing = @('changing.txt')
        Use-HostFolder -Extra "f`t4`t1767323045.0`tgone.txt"
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $result.Fetched | Should -Be 1
        $result.Failed | Should -Be 2
        Test-Path -LiteralPath (Join-Path $local 'steady.txt') | Should -BeTrue
        Test-Path -LiteralPath (Join-Path $local 'changing.txt') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $local 'gone.txt') | Should -BeFalse
        "$warned" | Should -BeLike '*2 files changed or went while they were read, and are left for the next pull: changing.txt, gone.txt'
    }

    It 'fetches in batches of -BatchSize, a batch of 1 MB or more on a connection of its own on plink' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'big.bin') -Text 'large'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 's1.txt') -Text 'one'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 's2.txt') -Text 'two'
        Use-HostFolder -Size @{ 'big.bin' = 1572864; 's1.txt' = 409600; 's2.txt' = 409600 }
        $connection = Get-TestConnection
        $connection.Transport = 'Plink'
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -BatchSize 1MB -Connection $connection
        $result.Fetched | Should -Be 3
        $result.Bytes | Should -Be (1572864 + 409600 + 409600)
        $script:Batches.Count | Should -Be 2
        @($script:Batches[0]) | Should -Be @('big.bin')
        @($script:Batches[1]) | Should -Be @('s1.txt', 's2.txt')
        $script:Fetches.Own | Should -Be @($true, $false)
    }

    It 'skips names Windows cannot hold, and names that differ from another only in case' -Skip:(-not $IsWindows) {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'Dup.txt') -Text 'dup'
        Use-HostFolder -Extra "f`t3`t1767323045.0`tdup.txt", "f`t3`t1767323045.0`tbad:name.txt", 'odd'
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $result.Fetched | Should -Be 1
        $result.Files | Should -Be 1
        $result.Skipped | Should -Be 3
        "$warned" | Should -BeLike "*2 files on the host have names Windows can't hold, or that differ from another only in case, and were skipped: dup.txt, bad:name.txt. 1 more have a newline or a tab in their name.*"
    }

    It 'keeps names apart that differ only in case, and takes a : in a name' -Skip:(-not $IsLinux) {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'Dup.txt') -Text 'upper'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'dup.txt') -Text 'lower'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'bad:name.txt') -Text 'colon'
        Use-HostFolder -Extra 'odd'
        $result = Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -WarningVariable warned -WarningAction SilentlyContinue
        $result.Fetched | Should -Be 3
        $result.Skipped | Should -Be 1
        [System.IO.File]::ReadAllText((Join-Path $local 'Dup.txt')) | Should -Be 'upper'
        [System.IO.File]::ReadAllText((Join-Path $local 'dup.txt')) | Should -Be 'lower'
        "$warned" | Should -BeLike '*0 files on the host have names that differ from another only in case, and were skipped. 1 more have a newline or a tab in their name.*'
    }

    It 'returns nothing when the folder is not on the host' {
        $script:Listing = Get-RunResult -Line 'no-folder'
        Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) | Should -BeNullOrEmpty
        $script:Batches.Count | Should -Be 0
    }

    It 'throws when the listing fails on the host, changing nothing here' {
        $null = Write-TestFile -Path (Join-Path $local 'a.txt')
        $script:Listing = Get-RunResult -ExitCode 4 -Line 'folder-ok', "f`t1`t1.0`ta.txt", 'find could not read all of /var/www/example.com/media as www-data.'
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) } |
            Should -Throw 'Listing /var/www/example.com/media on the host failed (exit 4); nothing here was changed.'
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*find could not read all*' }
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 0 -ParameterFilter { $Object -like "*f`t1*" }
        Test-Path -LiteralPath (Join-Path $local 'a.txt') | Should -BeTrue
    }

    It 'says the listing never started when the host never ran it' {
        $script:Listing = Get-RunResult -ExitCode 255 -ClientError 'FATAL ERROR: Remote side unexpectedly closed network connection' -NotStarted
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -NoRetry } | Should -Throw 'The step never started on the host*'
    }

    It 'keeps the batches it finished when a later one cannot be fetched, and removes the list on the host' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'first.bin') -Text 'first'
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'second.bin') -Text 'second'
        Use-HostFolder -Size @{ 'first.bin' = 1048576; 'second.bin' = 1048576 }
        $script:FailFetch = 2
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -BatchSize 1MB -Connection (Get-TestConnection) -NoRetry } |
            Should -Throw 'The files of batch 2 of 2 could not be fetched: Network error: Connection reset by peer'
        [System.IO.File]::ReadAllText((Join-Path $local 'first.bin')) | Should -Be 'first'
        Test-Path -LiteralPath (Join-Path $local 'second.bin') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $local '.shared-deploy-sync') | Should -BeFalse
        $script:Runs[-1] | Should -BeLike 'rm -f "$HOME"/*'
    }

    It 'throws when the list of files cannot be sent' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt')
        Use-HostFolder
        $script:FailList = $true
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) -NoRetry } |
            Should -Throw 'The list of files for batch 1 of 1 could not be sent: Permission denied'
        $script:Runs[-1] | Should -BeLike 'rm -f "$HOME"/*'
    }

    It 'throws when the host''s checksums cannot be read' {
        $null = Write-TestFile -Path (Join-Path $script:HostRoot 'a.txt')
        Use-HostFolder
        $script:FailSums = $true
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Connection (Get-TestConnection) } |
            Should -Throw "The host's checksums for batch 1 of 1 could not be read (exit 1)."
        Test-Path -LiteralPath (Join-Path $local 'a.txt') | Should -BeFalse
    }

    It 'refuses an exclusion it cannot use before anything is sent' {
        { Sync-LiveFolder -Folder '/var/www/example.com/media' -Destination $local -Exclude '../x' -Connection (Get-TestConnection) } | Should -Throw "Exclude pattern '../x' must be a name*"
        $script:Runs.Count | Should -Be 0
    }
}
