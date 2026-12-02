#Requires -Version 7.4
# The deploy's one archive, packed by the local tar and read back here, and the uploads and
# downloads that stream through the SSH client, with Invoke-SshOnce and Invoke-SshStream
# standing in for it.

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
    function Get-PlinkConnection {
        $connection = Get-TestConnection
        $connection.Transport = 'Plink'
        $connection.Client = 'plink'
        $connection
    }
    function Get-ArchiveEntry {
        # The entries of a .tar.gz, read here rather than by the tar that wrote it.
        param([string]$Path)
        $file = [System.IO.File]::OpenRead($Path)
        try {
            $gzip = [System.IO.Compression.GZipStream]::new($file, [System.IO.Compression.CompressionMode]::Decompress)
            try {
                $reader = [System.Formats.Tar.TarReader]::new([System.IO.Stream]$gzip, $false)
                try {
                    while ($null -ne ($entry = $reader.GetNextEntry())) {
                        [pscustomobject]@{ Name = $entry.Name; Format = "$($entry.Format)"; File = "$($entry.EntryType)" -in 'RegularFile', 'V7RegularFile' }
                    }
                } finally { $reader.Dispose() }
            } finally { $gzip.Dispose() }
        } finally { $file.Dispose() }
    }
    function Get-ArchiveFile {
        param([string]$Path)
        @(Get-ArchiveEntry -Path $Path | Where-Object { $_.File } | ForEach-Object { $_.Name } | Sort-Object)
    }
    function Write-TestFile {
        param([string]$Path, [string]$Text = 'example')
        $parent = Split-Path -Path $Path -Parent
        if (-not (Test-Path -LiteralPath $parent)) { $null = New-Item -ItemType Directory -Path $parent -Force }
        [System.IO.File]::WriteAllText($Path, $Text)
        $Path
    }
    function Get-Sha256 {
        param([byte[]]$Bytes)
        [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData($Bytes)).ToLowerInvariant()
    }

    $cafe = "caf$([char]0x00E9).txt"
    $small = Write-TestFile -Path (Join-Path $TestDrive 'up/small.tgz') -Text 'not really a tar'
    $big = Join-Path $TestDrive 'up/big.tgz'
    [System.IO.File]::WriteAllBytes($big, [byte[]]::new(1MB))
}

Describe 'Compress-DeployArchive' {
    BeforeAll {
        $src = Join-Path $TestDrive 'src'
        $null = Write-TestFile -Path (Join-Path $src 'dist/index.html') -Text '<!doctype html>'
        $null = Write-TestFile -Path (Join-Path $src 'dist/assets/app.js') -Text 'console.log(1)'
        $null = Write-TestFile -Path (Join-Path $src "dist/$cafe") -Text 'menu'
        $null = Write-TestFile -Path (Join-Path $src 'deploy/htaccess') -Text 'Options -Indexes'
        $null = Write-TestFile -Path (Join-Path $src 'deploy/example.service') -Text '[Service]'
        $null = Write-TestFile -Path (Join-Path $src 'app/main.py') -Text 'print(1)'
        $null = Write-TestFile -Path (Join-Path $src 'app/__pycache__/main.cpython-313.pyc') -Text 'compiled'
        $null = Write-TestFile -Path (Join-Path $src 'app/lib/__pycache__/x.pyc') -Text 'compiled'
        $null = Write-TestFile -Path (Join-Path $src 'app/lib/x.py') -Text 'x = 1'
        $null = Write-TestFile -Path (Join-Path $src 'config.php') -Text '<?php'
        $null = Write-TestFile -Path (Join-Path $src 'notes.txt') -Text 'left out'
    }

    It 'packs each piece where -Content puts it, as ustar, and counts the files packed' {
        $archive = Compress-DeployArchive -Destination (Join-Path $TestDrive 'content.tgz') -Content ([ordered]@{
                'dist'                   = Join-Path $src 'dist'
                '.htaccess'              = Join-Path $src 'deploy/htaccess'
                'deploy/example.service' = Join-Path $src 'deploy/example.service'
            })
        $archive.FileCount | Should -Be 5
        Get-ArchiveFile -Path $archive.Path | Should -Be @('.htaccess', 'deploy/example.service', 'dist/assets/app.js', "dist/$cafe", 'dist/index.html')
        @(Get-ArchiveEntry -Path $archive.Path | Where-Object { $_.Format -ne 'Ustar' }).Count | Should -Be 0
        $archive.Path | Should -Be (Join-Path $TestDrive 'content.tgz')
        $archive.Size | Should -Be (Get-Item -LiteralPath $archive.Path).Length
        $archive.Sha256 | Should -BeExactly (Get-FileHash -LiteralPath $archive.Path -Algorithm SHA256).Hash.ToLowerInvariant()
    }

    It 'keeps a name outside ASCII as its UTF-8' {
        $archive = Compress-DeployArchive -Destination (Join-Path $TestDrive 'utf8.tgz') -Content @{ 'site' = Join-Path $src 'dist' }
        Get-ArchiveFile -Path $archive.Path | Should -Contain "site/$cafe"
    }

    It 'packs a folder already laid out with -Root and -Item, and only those items' {
        $archive = Compress-DeployArchive -Destination (Join-Path $TestDrive 'root.tgz') -Root $src -Item 'config.php', 'deploy'
        $archive.FileCount | Should -Be 3
        Get-ArchiveFile -Path $archive.Path | Should -Be @('config.php', 'deploy/example.service', 'deploy/htaccess')
    }

    It 'leaves out what -Exclude names at any depth, counting from the archive' {
        $archive = Compress-DeployArchive -Destination (Join-Path $TestDrive 'exclude.tgz') -Content @{ 'app' = Join-Path $src 'app' } -Exclude '__pycache__'
        $archive.FileCount | Should -Be 2
        Get-ArchiveFile -Path $archive.Path | Should -Be @('app/lib/x.py', 'app/main.py')
    }

    It 'writes a new file in a folder of this process''s own under the temp folder, which no other user can open, when no destination is given' {
        $archive = Compress-DeployArchive -Content @{ 'config.php' = Join-Path $src 'config.php' }
        try {
            $folder = Split-Path -Path $archive.Path -Parent
            Split-Path -Path $folder -Parent | Should -Be ([System.IO.Path]::GetTempPath().TrimEnd([System.IO.Path]::DirectorySeparatorChar))
            Split-Path -Path $folder -Leaf | Should -Match "^shared-deploy-$PID-[0-9a-f]{16}`$"
            Split-Path -Path $archive.Path -Leaf | Should -Match '^deploy-[0-9a-f-]{36}\.tgz$'
            if (-not $IsWindows) { [System.IO.File]::GetUnixFileMode($folder) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
            $archive.FileCount | Should -Be 1
        } finally {
            Remove-Item -LiteralPath $archive.Path -Force -ErrorAction SilentlyContinue
        }
    }

    It 'refuses the -Item <Item>, as -Content refuses its names' -TestCases @(
        @{ Item = '--remove-files' }
        @{ Item = 'deploy/-x' }
        @{ Item = '../escape' }
        @{ Item = '/etc' }
        @{ Item = 'my site' }
    ) {
        { Compress-DeployArchive -Destination (Join-Path $TestDrive 'item.tgz') -Root $src -Item 'config.php', $Item } | Should -Throw "Item '$Item' must be a plain relative name*"
        Test-Path -LiteralPath (Join-Path $TestDrive 'item.tgz') | Should -BeFalse
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'an empty -Content'; Key = $null; Message = 'Nothing to pack: -Content is empty.' }
        @{ Name = 'a path out of the archive'; Key = '../escape'; Message = "Archive path '../escape' must be a plain relative name*" }
        @{ Name = 'an absolute path'; Key = '/etc/passwd'; Message = "Archive path '/etc/passwd' must be a plain relative name*" }
        @{ Name = 'a name with a space'; Key = 'my site'; Message = "Archive path 'my site' must be a plain relative name*" }
        @{ Name = 'a name tar would read as an option'; Key = '--remove-files'; Message = "Archive path '--remove-files' must be a plain relative name*" }
        @{ Name = 'a part starting with -'; Key = 'site/-x'; Message = "Archive path 'site/-x' must be a plain relative name*" }
    ) {
        $content = [ordered]@{}
        if ($Key) { $content[$Key] = Join-Path $src 'config.php' }
        { Compress-DeployArchive -Destination (Join-Path $TestDrive 'refused.tgz') -Content $content } | Should -Throw $Message
        Test-Path -LiteralPath (Join-Path $TestDrive 'refused.tgz') | Should -BeFalse
    }

    It 'refuses a piece that is not there' {
        $missing = Join-Path $src 'missing'
        { Compress-DeployArchive -Destination (Join-Path $TestDrive 'missing.tgz') -Content @{ 'dist' = $missing } } | Should -Throw "Not found: $missing (for dist in the archive)."
    }

    It 'throws when tar cannot pack what it was given' {
        { Compress-DeployArchive -Destination (Join-Path $TestDrive 'broken.tgz') -Root $src -Item 'config.php', 'missing.php' } | Should -Throw "Could not pack $src into *broken.tgz (tar exit *)."
    }

    It 'refuses a path that lands in the archive twice' {
        {
            Compress-DeployArchive -Destination (Join-Path $TestDrive 'twice.tgz') -Content ([ordered]@{
                    'dist'            = Join-Path $src 'dist'
                    'dist/index.html' = Join-Path $src 'config.php'
                })
        } | Should -Throw 'dist/index.html is in the archive twice.'
    }
}

Describe 'Invoke-Upload' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            $script:Streams.Add([pscustomobject]@{ Command = $Command; InputFile = $InputFile; OutputFile = $OutputFile; Activity = $Activity; Status = $Status; TimeoutSeconds = $TimeoutSeconds; Own = [bool]$Own })
            [pscustomobject]@{ Ok = $script:StreamOk; Err = $(if ($script:StreamOk) { '' } else { 'cat: write error: No space left on device' }); Elapsed = [timespan]::FromSeconds(2) }
        }
    }
    BeforeEach {
        $script:Streams = [System.Collections.Generic.List[object]]::new()
        $script:StreamOk = $true
    }

    It 'streams the archive into cat on the host, under umask 077, its folder made first' {
        $result = Invoke-Upload -Path $small -Destination 'example-deploy.tgz' -Activity 'Uploading example' -FileCount 3 -Connection (Get-TestConnection)
        $result.Ok | Should -BeTrue
        $script:Streams.Count | Should -Be 1
        $stream = $script:Streams[0]
        $stream.Command | Should -BeExactly "umask 077; mkdir -p `"`$(dirname 'example-deploy.tgz')`" && cat > 'example-deploy.tgz'"
        $stream.InputFile | Should -Be $small
        $stream.OutputFile | Should -BeNullOrEmpty
        $stream.Activity | Should -Be 'Uploading example'
        $stream.Status | Should -Be '3 files, 0 KB'
        $stream.TimeoutSeconds | Should -Be 900
    }

    It 'names the file in the progress bar without a file count, and takes a time limit' {
        $null = Invoke-Upload -Path $small -Destination 'x.tgz' -TimeoutSeconds 60 -Connection (Get-TestConnection)
        $script:Streams[0].Status | Should -Be 'small.tgz, 0 KB'
        $script:Streams[0].TimeoutSeconds | Should -Be 60
    }

    It 'carries a destination with a space or a quote as one word' {
        $null = Invoke-Upload -Path $small -Destination "my site/it's.tgz" -Connection (Get-TestConnection)
        $script:Streams[0].Command | Should -BeExactly "umask 077; mkdir -p `"`$(dirname 'my site/it'\''s.tgz')`" && cat > 'my site/it'\''s.tgz'"
    }

    It 'goes on a connection of its own: <Expected> for <Transport> and the <File> file' -TestCases @(
        @{ Transport = 'Plink'; File = 'big'; Expected = $true }
        @{ Transport = 'Plink'; File = 'small'; Expected = $false }
        @{ Transport = 'OpenSSH'; File = 'big'; Expected = $false }
    ) {
        $connection = if ($Transport -eq 'Plink') { Get-PlinkConnection } else { Get-TestConnection }
        $path = if ($File -eq 'big') { $big } else { $small }
        $null = Invoke-Upload -Path $path -Destination 'x.tgz' -Connection $connection
        $script:Streams[0].Own | Should -Be $Expected
    }

    It 'returns a failed transfer with its error' {
        $script:StreamOk = $false
        $result = Invoke-Upload -Path $small -Destination 'x.tgz' -Connection (Get-TestConnection) -NoRetry
        $result.Ok | Should -BeFalse
        $result.Err | Should -Be 'cat: write error: No space left on device'
    }

    It 'refuses the filesystem root as the destination, sending nothing' {
        { Invoke-Upload -Path $small -Destination '/' -Connection (Get-TestConnection) } | Should -Throw "Destination '/' must be a path on one line*"
        $script:Streams.Count | Should -Be 0
    }
}

Describe 'Send-File' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            $script:Streams.Add([pscustomobject]@{ Command = $Command; InputFile = $InputFile; Own = [bool]$Own })
            $ok = $script:Answers.Count -eq 0 -or $script:Answers.Dequeue()
            [pscustomobject]@{ Ok = $ok; Err = $(if ($ok) { '' } else { 'Permission denied' }); Elapsed = [timespan]::Zero }
        }
        $a = Write-TestFile -Path (Join-Path $TestDrive 'send/a.txt')
        $b = Write-TestFile -Path (Join-Path $TestDrive 'send/b.txt')
    }
    BeforeEach {
        $script:Streams = [System.Collections.Generic.List[object]]::new()
        $script:Answers = [System.Collections.Generic.Queue[bool]]::new()
    }

    It 'sends one file to the path given' {
        Send-File -Path $a -Destination '/var/www/example.com/a.txt' -Connection (Get-TestConnection) | Should -BeTrue
        $script:Streams[0].Command | Should -Match ([regex]::Escape("cat > '/var/www/example.com/a.txt'"))
        $script:Streams[0].InputFile | Should -Be $a
    }

    It 'sends several files into the folder given, each by its name' {
        Send-File -Path $a, $b -Destination 'uploads' -Connection (Get-TestConnection) | Should -BeTrue
        $script:Streams[0].Command | Should -Match ([regex]::Escape("cat > 'uploads/a.txt'"))
        $script:Streams[1].Command | Should -Match ([regex]::Escape("cat > 'uploads/b.txt'"))
    }

    It 'sends one file into a folder named with a trailing /' {
        $null = Send-File -Path $a -Destination 'uploads/' -Connection (Get-TestConnection)
        $script:Streams[0].Command | Should -Match ([regex]::Escape("cat > 'uploads/a.txt'"))
    }

    It 'stops at the first file that fails, saying which' {
        $script:Answers.Enqueue($false)
        Send-File -Path $a, $b -Destination 'uploads' -Connection (Get-TestConnection) -NoRetry | Should -BeFalse
        $script:Streams.Count | Should -Be 1
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like "*Upload of $a failed: Permission denied" }
    }

    It 'refuses a folder, which goes in an archive' {
        { Send-File -Path (Join-Path $TestDrive 'send') -Destination 'x' -Connection (Get-TestConnection) } | Should -Throw 'Not a file:*(folders go in a deploy archive).'
        $script:Streams.Count | Should -Be 0
    }

    It 'sends a file of 1 MB or more on a connection of its own on plink alone' {
        $null = Send-File -Path $big, $a -Destination 'up/' -Connection (Get-PlinkConnection)
        $null = Send-File -Path $big -Destination 'up/' -Connection (Get-TestConnection)
        $script:Streams.Own | Should -Be @($true, $false, $false)
    }
}

Describe 'Get-File' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Probes.Add($Script)
            $script:Probe
        }
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            $script:Streams.Add([pscustomobject]@{ Command = $Command; OutputFile = $OutputFile; Status = $Status; Own = [bool]$Own; PartThere = (Test-Path -LiteralPath $OutputFile) })
            [System.IO.File]::WriteAllBytes($OutputFile, $script:Payload)
            [pscustomobject]@{ Ok = $script:StreamOk; Err = $(if ($script:StreamOk) { '' } else { 'Network error: Connection reset by peer' }); Elapsed = [timespan]::Zero }
        }
        $data = [System.Text.Encoding]::UTF8.GetBytes('example data')
        $dataHash = Get-Sha256 -Bytes $data
    }
    BeforeEach {
        $script:Probes = [System.Collections.Generic.List[string]]::new()
        $script:Streams = [System.Collections.Generic.List[object]]::new()
        $script:Payload = $data
        $script:StreamOk = $true
        $script:Probe = Get-RunResult -Line "     $($data.Length)", "$dataHash  -"
        $destination = Join-Path $TestDrive "pull/$([guid]::NewGuid().ToString('N'))/data.bin"
    }

    It 'reads the size and SHA-256 on the host first, then downloads and keeps a copy that matches' {
        Get-File -Source 'remote dir/data.bin' -Destination $destination -Connection (Get-TestConnection) | Should -BeTrue
        $script:Probes | Should -Be @("wc -c < 'remote dir/data.bin' && sha256sum < 'remote dir/data.bin'")
        $script:Streams[0].Command | Should -BeExactly "cat 'remote dir/data.bin'"
        $script:Streams[0].OutputFile | Should -Be "$destination.part"
        $script:Streams[0].Status | Should -Be 'data.bin, 12 bytes'
        [System.IO.File]::ReadAllBytes($destination) | Should -Be $data
        Test-Path -LiteralPath "$destination.part" | Should -BeFalse
    }

    It 'removes a .part left by an earlier download before it starts' {
        $null = Write-TestFile -Path "$destination.part" -Text 'stale'
        $null = Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection)
        $script:Streams[0].PartThere | Should -BeFalse
    }

    It 'downloads on a connection of its own on plink when the host says the file is 1 MB or more' {
        $script:Probe = Get-RunResult -Line '2097152', "$dataHash  -"
        Get-File -Source 'data.bin' -Destination $destination -Connection (Get-PlinkConnection) | Should -BeTrue
        $script:Streams[0].Own | Should -BeTrue
        $script:Streams[0].Status | Should -Be ('data.bin, {0:N1} MB' -f 2)
    }

    It 'rides the held connection on OpenSSH whatever the size' {
        $script:Probe = Get-RunResult -Line '2097152', "$dataHash  -"
        $null = Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection)
        $script:Streams[0].Own | Should -BeFalse
    }

    It 'discards a download that does not match the host''s SHA-256' {
        $script:Payload = [System.Text.Encoding]::UTF8.GetBytes('example dat!')
        Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection) | Should -BeFalse
        Test-Path -LiteralPath $destination | Should -BeFalse
        Test-Path -LiteralPath "$destination.part" | Should -BeFalse
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like "*does not match the host's SHA-256; it was discarded." }
    }

    It 'discards what a failed download left' {
        $script:StreamOk = $false
        Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection) -NoRetry | Should -BeFalse
        Test-Path -LiteralPath "$destination.part" | Should -BeFalse
        Test-Path -LiteralPath $destination | Should -BeFalse
    }

    It 'downloads nothing when the file is not on the host, saying what the host said' {
        $script:Probe = Get-RunResult -ExitCode 2 -Line "sh: 1: cannot open remote/missing.db: No such file"
        Get-File -Source 'remote/missing.db' -Destination $destination -Connection (Get-TestConnection) | Should -BeFalse
        $script:Streams.Count | Should -Be 0
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*remote/missing.db could not be read on the host: sh: 1: cannot open remote/missing.db: No such file' }
    }

    It 'downloads nothing when the host gives no SHA-256' {
        $script:Probe = Get-RunResult -Line '12'
        Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection) | Should -BeFalse
        $script:Streams.Count | Should -Be 0
    }

    It 'says the probe never started when the host never ran it' {
        $script:Probe = Get-RunResult -ExitCode 255 -ClientError 'FATAL ERROR: Remote side unexpectedly closed network connection' -NotStarted
        Get-File -Source 'data.bin' -Destination $destination -Connection (Get-TestConnection) -NoRetry | Should -BeFalse
        Should -Invoke Write-Host -ModuleName SharedDeploy -ParameterFilter { $Object -like '*The step never started on the host*' }
    }

    It 'refuses the filesystem root as the source' {
        { Get-File -Source '/' -Destination $destination -Connection (Get-TestConnection) } | Should -Throw "Source '/' must be a path on one line*"
    }
}

Describe 'Send-FileVerified' {
    BeforeAll {
        Mock -ModuleName SharedDeploy Invoke-SshStream {
            $script:Streams.Add($Command)
            [pscustomobject]@{ Ok = $script:UploadOk; Err = $(if ($script:UploadOk) { '' } else { 'Permission denied' }); Elapsed = [timespan]::Zero }
        }
        Mock -ModuleName SharedDeploy Invoke-SshOnce {
            $script:Runs.Add($Script)
            $script:Answers.Dequeue()
        }
        $robots = Write-TestFile -Path (Join-Path $TestDrive 'verified/robots.txt') -Text "User-agent: *`nDisallow:`n"
        $robotsHash = (Get-FileHash -LiteralPath $robots -Algorithm SHA256).Hash.ToLowerInvariant()
    }
    BeforeEach {
        $script:Streams = [System.Collections.Generic.List[string]]::new()
        $script:Runs = [System.Collections.Generic.List[string]]::new()
        $script:Answers = [System.Collections.Generic.Queue[object]]::new()
        $script:UploadOk = $true
    }

    It 'uploads beside the live file, checks it on the host, and renames it in with the live file''s mode and owner' {
        $script:Answers.Enqueue((Get-RunResult))
        Send-FileVerified -Path $robots -Destination '/var/www/example.com/robots.txt' -Connection (Get-TestConnection) | Should -BeTrue
        $script:Streams[0] | Should -Match ([regex]::Escape("cat > '/var/www/example.com/robots.txt.new'"))
        $script:Runs.Count | Should -Be 1
        $check = $script:Runs[0]
        $check | Should -Match ([regex]::Escape("hash='$robotsHash'"))
        $check | Should -Match ([regex]::Escape("staged='/var/www/example.com/robots.txt.new'"))
        $check | Should -Match ([regex]::Escape("live='/var/www/example.com/robots.txt'"))
        $check | Should -Match ([regex]::Escape('chmod --reference="$live" "$staged"'))
        $check | Should -Match ([regex]::Escape('chown --reference="$live" "$staged"'))
        $check | Should -Match ([regex]::Escape('mv -f "$staged" "$live"'))
    }

    It 'clears the staged copy and leaves the live file when the upload fails' {
        $script:UploadOk = $false
        $script:Answers.Enqueue((Get-RunResult))
        Send-FileVerified -Path $robots -Destination '/var/www/example.com/robots.txt' -Connection (Get-TestConnection) | Should -BeFalse
        $script:Runs.Count | Should -Be 1
        $script:Runs[0] | Should -Match ([regex]::Escape("staged='/var/www/example.com/robots.txt.new'"))
        $script:Runs[0] | Should -Match ([regex]::Escape('rm -f "$staged"'))
        $script:Runs[0] | Should -Not -Match 'mv -f'
    }

    It 'clears the staged copy when the check on the host fails' {
        $script:Answers.Enqueue((Get-RunResult -ExitCode 1 -Line 'sha256sum: WARNING: 1 computed checksum did NOT match'))
        $script:Answers.Enqueue((Get-RunResult))
        Send-FileVerified -Path $robots -Destination '/var/www/example.com/robots.txt' -Connection (Get-TestConnection) | Should -BeFalse
        $script:Runs.Count | Should -Be 2
        $script:Runs[1] | Should -Match ([regex]::Escape('rm -f "$staged"'))
    }

    It 'refuses the filesystem root, sending nothing' {
        { Send-FileVerified -Path $robots -Destination '/' -Connection (Get-TestConnection) } | Should -Throw "Destination '/' must be a path on one line*"
        $script:Streams.Count | Should -Be 0
    }
}
