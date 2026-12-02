#Requires -Version 7.4
# What every remote step is built from: the checks a value bound for the host passes first,
# the shell quoting that carries it there as one value, templates and their placeholders, and
# the small helpers the transfers and messages use.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force

    function Invoke-InModule {
        # Runs a block inside the module, so its private functions can be called.
        param([scriptblock]$ScriptBlock, [object[]]$ArgumentList = @())
        & (Get-Module SharedDeploy) $ScriptBlock @ArgumentList
    }
}

Describe 'Assert-RemotePath' {
    It 'takes <Value>' -TestCases @(
        @{ Value = '/var/www/example.com' }
        @{ Value = 'example-deploy.tgz' }
        @{ Value = '/var/www/example.com/my folder' }
        @{ Value = '/opt/example/' }
    ) {
        { Invoke-InModule { param($Value) Assert-RemotePath -Value $Value -What 'Live' } $Value } | Should -Not -Throw
    }

    It 'refuses <Name>' -TestCases @(
        @{ Name = 'an empty path'; Value = '' }
        @{ Name = 'the filesystem root'; Value = '/' }
        @{ Name = 'the root written twice'; Value = '//' }
        @{ Name = 'a path on two lines'; Value = "/var/www`n/etc" }
        @{ Name = 'a path with a carriage return'; Value = "/var/www`r" }
    ) {
        { Invoke-InModule { param($Value) Assert-RemotePath -Value $Value -What 'Live' } $Value } | Should -Throw "Live '*' must be a path on one line, and not the filesystem root."
    }
}

Describe 'Assert-SafeRemoteName' {
    It 'takes <Value>' -TestCases @(
        @{ Value = 'app' }
        @{ Value = 'config.php' }
        @{ Value = '.htaccess' }
        @{ Value = 'example@2.service' }
    ) {
        { Invoke-InModule { param($Value) Assert-SafeRemoteName -Value $Value -What 'Item' } $Value } | Should -Not -Throw
    }

    It 'takes a path inside the folder only with -AllowSlash' {
        { Invoke-InModule { Assert-SafeRemoteName -Value 'deploy/example.service' -What 'Unit' -AllowSlash } } | Should -Not -Throw
        { Invoke-InModule { Assert-SafeRemoteName -Value 'deploy/example.service' -What 'Item' } } | Should -Throw "Item 'deploy/example.service' must be a plain relative name (letters, digits, . _ - @), not empty, '.' or '..', and with no part starting with -."
    }

    It 'refuses <Name> even with -AllowSlash' -TestCases @(
        @{ Name = 'an empty name'; Value = '' }
        @{ Name = 'an absolute path'; Value = '/etc/passwd' }
        @{ Name = 'the folder itself'; Value = '.' }
        @{ Name = 'its parent'; Value = '..' }
        @{ Name = 'a path through its parent'; Value = 'deploy/../../etc' }
        @{ Name = 'a space'; Value = 'my file' }
        @{ Name = 'a quote'; Value = "it's" }
        @{ Name = 'a shell expansion'; Value = '$(id)' }
        @{ Name = 'a glob'; Value = '*.php' }
        @{ Name = 'an option'; Value = '--remove-files' }
        @{ Name = 'a part that reads as an option'; Value = 'deploy/-x.service' }
    ) {
        { Invoke-InModule { param($Value) Assert-SafeRemoteName -Value $Value -What 'File' -AllowSlash } $Value } | Should -Throw '*must be a plain relative name (letters, digits, . _ - @ and /)*'
    }

    It 'refuses a name with an empty part, a // or a trailing /' {
        foreach ($value in 'deploy//x', 'deploy/') {
            { Invoke-InModule { param($Value) Assert-SafeRemoteName -Value $Value -What 'File' -AllowSlash } $value } | Should -Throw '*must be a plain relative name*'
        }
    }
}

Describe 'Split-Owner' {
    It 'splits <Owner> into <User> and <Group>' -TestCases @(
        @{ Owner = ''; NoDefaultGroup = $false; User = ''; Group = '' }
        @{ Owner = 'www-data'; NoDefaultGroup = $false; User = 'www-data'; Group = 'www-data' }
        @{ Owner = 'example:www-data'; NoDefaultGroup = $false; User = 'example'; Group = 'www-data' }
        @{ Owner = 'www-data'; NoDefaultGroup = $true; User = 'www-data'; Group = '' }
        @{ Owner = 'example:www-data'; NoDefaultGroup = $true; User = 'example'; Group = 'www-data' }
        @{ Owner = '_apt'; NoDefaultGroup = $false; User = '_apt'; Group = '_apt' }
    ) {
        $user, $group = Invoke-InModule { param($Owner, $NoDefaultGroup) Split-Owner -Owner $Owner -NoDefaultGroup:$NoDefaultGroup } $Owner, $NoDefaultGroup
        $user | Should -BeExactly $User
        $group | Should -BeExactly $Group
    }

    It 'refuses <Owner>' -TestCases @(
        @{ Owner = 'www data' }
        @{ Owner = ':www-data' }
        @{ Owner = 'example:' + 'a:b' }
        @{ Owner = '-oops' }
        @{ Owner = 'root;id' }
    ) {
        { Invoke-InModule { param($Owner) Split-Owner -Owner $Owner } $Owner } | Should -Throw "Owner '$Owner' is not a user or user:group."
    }
}

Describe 'Assert-ServiceName' {
    It 'takes <Value>' -TestCases @(
        @{ Value = 'example' }
        @{ Value = 'example-worker.service' }
        @{ Value = 'example@1' }
        @{ Value = '_example' }
    ) {
        Invoke-InModule { param($Value) Assert-ServiceName -Value $Value } $Value | Should -BeTrue
    }

    It 'refuses <Value>, which could read as an option, a hidden name or two words' -TestCases @(
        @{ Value = '-example' }
        @{ Value = '.example' }
        @{ Value = 'example worker' }
        @{ Value = "example`n" }
        @{ Value = '' }
    ) {
        { Invoke-InModule { param($Value) Assert-ServiceName -Value $Value } $Value } | Should -Throw '*is not a service name*'
    }
}

Describe 'Test-WindowsName' {
    It 'answers <Expected> for <Path>' -TestCases @(
        @{ Path = 'photos/2026/a.jpg'; Expected = $true }
        @{ Path = 'CONSOLE.txt'; Expected = $true }
        @{ Path = 'con-tract.pdf'; Expected = $true }
        @{ Path = 'a:b.txt'; Expected = $false }
        @{ Path = 'what?.txt'; Expected = $false }
        @{ Path = 'x/y|z'; Expected = $false }
        @{ Path = 'CON'; Expected = $false }
        @{ Path = 'docs/con.txt'; Expected = $false }
        @{ Path = 'COM1.log'; Expected = $false }
        @{ Path = 'lpt9'; Expected = $false }
        @{ Path = 'trailing.'; Expected = $false }
        @{ Path = 'trailing /a.txt'; Expected = $false }
        @{ Path = 'a//b.txt'; Expected = $false }
        @{ Path = "tab`tname"; Expected = $false }
        @{ Path = 'back\slash'; Expected = $false }
    ) {
        Invoke-InModule { param($Path) Test-WindowsName -Path $Path } $Path | Should -Be $Expected
    }
}

Describe 'ConvertTo-ShellLiteral and Join-ShellScript' {
    It 'quotes <Name> as one shell word' -TestCases @(
        @{ Name = 'a plain value'; Value = '/var/www/example.com'; Expected = "'/var/www/example.com'" }
        @{ Name = 'a single quote'; Value = "it's"; Expected = "'it'\''s'" }
        @{ Name = 'an expansion'; Value = '$(rm -rf /) `id` $HOME'; Expected = "'`$(rm -rf /) ``id`` `$HOME'" }
        @{ Name = 'an empty value'; Value = ''; Expected = "''" }
        @{ Name = 'nothing'; Value = $null; Expected = "''" }
    ) {
        Invoke-InModule { param($Value) ConvertTo-ShellLiteral -Value $Value } $Value | Should -BeExactly $Expected
    }

    It 'builds a subshell: set -e, each value quoted, then the body, empty parts dropped and CRs removed' {
        $script = Invoke-InModule {
            Join-ShellScript -Variable ([ordered]@{ live = "/var/www/it's"; empty = '' }) -Body @("echo `"`$live`"`r", '', $null, 'echo done')
        }
        $script | Should -BeExactly ("(`nset -e`nlive='/var/www/it'\''s'`nempty=''`necho `"`$live`"`necho done`n)")
    }

    It 'leaves the subshell out with -Outer' {
        $script = Invoke-InModule { Join-ShellScript -Variable ([ordered]@{ a = '1' }) -Body 'echo $a' -Outer }
        $script | Should -BeExactly "set -e`na='1'`necho `$a"
    }
}

Describe 'Format-RemoteScript' {
    It 'fills __NAME__ and {{NAME}} literally, so a $ in a value stays a $, and drops CRs' {
        $text = Format-RemoteScript -Template "cd `"__WEB__`"`r`necho {{WEB}} {{PRICE}} __OTHER__" -Value @{ WEB = '/var/www/example.com'; PRICE = '$5 & $(x)' }
        $text | Should -BeExactly "cd `"/var/www/example.com`"`necho /var/www/example.com `$5 & `$(x) __OTHER__"
    }
}

Describe 'Expand-DeployTemplate' {
    BeforeAll {
        $template = Join-Path $TestDrive 'example.cron'
        [System.IO.File]::WriteAllText($template, "*/5 * * * * {{USER}} cd {{WEB_ROOT}} && php artisan schedule:run`r`n`r`n`r`n")
    }

    It 'fills the template, drops its CRs and ends it with one newline' {
        $out = Expand-DeployTemplate -Path $template -Value @{ USER = 'www-data'; WEB_ROOT = '/var/www/example.com' } -Destination (Join-Path $TestDrive 'out/example.cron')
        [System.IO.File]::ReadAllText($out) | Should -BeExactly "*/5 * * * * www-data cd /var/www/example.com && php artisan schedule:run`n"
    }

    It 'refuses a template with a placeholder left unfilled, naming each once' {
        $partial = Join-Path $TestDrive 'partial.service'
        Set-Content -LiteralPath $partial -Value 'User={{USER}}', 'WorkingDirectory=__WEB_ROOT__', 'ExecStart={{BIN}} --root __WEB_ROOT__', 'Environment=lower=__kept__'
        $thrown = { Expand-DeployTemplate -Path $partial -Value @{ USER = 'example' } -Destination (Join-Path $TestDrive 'partial.out') } | Should -Throw -PassThru
        $thrown.Exception.Message | Should -Match ([regex]::Escape('still has placeholders after filling: __WEB_ROOT__, {{BIN}}.'))
        Test-Path -LiteralPath (Join-Path $TestDrive 'partial.out') | Should -BeFalse
    }

    It 'writes to a folder of its own for each filled text, under the temp folder, by the template''s name' {
        $first = Expand-DeployTemplate -Path $template -Value @{ USER = 'www-data'; WEB_ROOT = '/var/www/example.com' }
        $again = Expand-DeployTemplate -Path $template -Value @{ USER = 'www-data'; WEB_ROOT = '/var/www/example.com' }
        $other = Expand-DeployTemplate -Path $template -Value @{ USER = 'www-data'; WEB_ROOT = '/var/www/example.org' }
        Split-Path -Path $first -Leaf | Should -Be 'example.cron'
        $first | Should -Be $again
        $other | Should -Not -Be $first
        $folder = Invoke-InModule { $script:TemplateFolder }
        $first.StartsWith($folder) | Should -BeTrue
        [System.IO.File]::ReadAllText($other) | Should -Match 'example\.org'
    }

    It 'writes into a folder of this process''s own with a name no one can guess, which no other user can open, never one already there' {
        $guessed = Join-Path ([System.IO.Path]::GetTempPath()) "shared-deploy-$PID"
        $null = New-Item -ItemType Directory -Path $guessed -Force
        try {
            $out = Expand-DeployTemplate -Path $template -Value @{ USER = 'www-data'; WEB_ROOT = '/var/www/example.net' }
            $folder = Invoke-InModule { $script:TemplateFolder }
            $out.StartsWith($guessed + [System.IO.Path]::DirectorySeparatorChar) | Should -BeFalse
            Split-Path -Path $folder -Parent | Should -Be ([System.IO.Path]::GetTempPath().TrimEnd([System.IO.Path]::DirectorySeparatorChar))
            Split-Path -Path $folder -Leaf | Should -Match "^shared-deploy-$PID-[0-9a-f]{16}`$"
            if (-not $IsWindows) { [System.IO.File]::GetUnixFileMode($folder) | Should -Be ([System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute') }
        } finally {
            Remove-Item -LiteralPath $guessed -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

Describe 'ConvertTo-HealthScript' {
    It 'sets an empty health URL when there is none' {
        Invoke-InModule { ConvertTo-HealthScript -Template '' } | Should -BeExactly "health=''"
    }

    It 'quotes a URL with no settings in it' {
        Invoke-InModule { ConvertTo-HealthScript -Template 'http://127.0.0.1:8000/healthz' } | Should -BeExactly "health='http://127.0.0.1:8000/healthz'"
    }

    It 'reads each {NAME} from the env file, with a default where one is given and a stop where not' {
        $lines = Invoke-InModule {
            ConvertTo-HealthScript -Template 'http://{EXAMPLE_ADDR}/healthz?key={EXAMPLE_KEY}' -Default @{ EXAMPLE_ADDR = 'localhost:8080' } -EnvFile '/etc/example/example.env'
        }
        $lines | Should -Match ([regex]::Escape("health_part1=`$(sed -n 's/^EXAMPLE_ADDR=//p' `"`$env_file`""))
        $lines | Should -Match ([regex]::Escape("[ -n `"`$health_part1`" ] || health_part1='localhost:8080'"))
        $lines | Should -Match ([regex]::Escape("if [ -z `"`$health_part3`" ]; then echo `"EXAMPLE_KEY is not set in `$env_file"))
        $lines | Should -Match ([regex]::Escape("health='http://'`"`$health_part1`"'/healthz?key='`"`$health_part3`""))
    }

    It 'refuses a URL with settings in braces when no env file says where they are' {
        { Invoke-InModule { ConvertTo-HealthScript -Template 'http://{EXAMPLE_ADDR}/healthz' } } | Should -Throw '*-EnvFile must say where they are*'
    }
}

Describe 'The vhost''s name and paths' {
    It 'names the vhost file after <Name> in lower case' -TestCases @(
        @{ Name = 'Example.COM'; Expected = '/etc/apache2/sites-available/example.com.conf' }
        @{ Name = 'example'; Expected = '/etc/apache2/sites-available/example.conf' }
        @{ Name = 'a'; Expected = '/etc/apache2/sites-available/a.conf' }
    ) {
        Invoke-InModule { param($Name) Get-VhostPath -Name $Name -What 'ServerName' } $Name | Should -Be $Expected
    }

    It 'refuses to name a vhost file after <Name>' -TestCases @(
        @{ Name = '../example' }
        @{ Name = 'example.com.' }
        @{ Name = '-example' }
        @{ Name = 'example com' }
        @{ Name = '' }
    ) {
        { Invoke-InModule { param($Name) Get-VhostPath -Name $Name -What 'ServerName' } $Name } | Should -Throw "ServerName '$Name' must be a host or service name*"
    }

    It 'gives the file, its link in sites-enabled and the ServerName it must declare' {
        $variable = Invoke-InModule { Get-VhostVariable -Path '/etc/apache2/sites-available/example.com.conf' -Vhost 'deploy/apache-vhost.conf' -ServerName 'Example.com' }
        $variable.vhost | Should -Be 'deploy/apache-vhost.conf'
        $variable.vhost_live | Should -Be '/etc/apache2/sites-available/example.com.conf'
        $variable.vhost_link | Should -Be '/etc/apache2/sites-enabled/example.com.conf'
        $variable.vhost_target | Should -Be '../sites-available/example.com.conf'
        $variable.vhost_server | Should -BeExactly 'example.com'
    }

    It 'refuses a vhost file outside sites-available, or not a .conf there' -TestCases @(
        @{ Path = '/etc/apache2/example.conf' }
        @{ Path = '/etc/apache2/sites-available/sub/example.conf' }
        @{ Path = '/etc/apache2/sites-available/example' }
        @{ Path = '/etc/apache2/sites-available/../example.conf' }
    ) {
        { Invoke-InModule { param($Path) Get-VhostVariable -Path $Path } $Path } | Should -Throw '*must be a .conf file directly in /etc/apache2/sites-available*'
    }

    It 'refuses a vhost in the upload that is not a plain path inside it' {
        { Invoke-InModule { Get-VhostVariable -Path '/etc/apache2/sites-available/example.conf' -Vhost '../apache.conf' } } | Should -Throw "Vhost '../apache.conf' must be a plain relative name*"
    }
}

Describe 'A backup''s paths and exclusions' {
    It 'takes the unit path <Value>' -TestCases @(
        @{ Value = '/var/www/example.com/db/example.db' }
        @{ Value = '/opt/example/' }
    ) {
        { Invoke-InModule { param($Value) Assert-UnitPath -Value $Value -What 'Database' } $Value } | Should -Not -Throw
    }

    It 'refuses the unit path <Value>, which a unit file cannot hold as one value' -TestCases @(
        @{ Value = 'var/www/example.db' }
        @{ Value = '/var/www/my site/example.db' }
        @{ Value = "/var/www/it's.db" }
        @{ Value = '/var/www/"x".db' }
        @{ Value = '/var/www/a\b.db' }
        @{ Value = '/var/www/50%.db' }
        @{ Value = '/' }
        @{ Value = '' }
    ) {
        { Invoke-InModule { param($Value) Assert-UnitPath -Value $Value -What 'Database' } $Value } | Should -Throw '*must be an absolute path with no spaces, quotes, backslashes or %*'
    }

    It 'takes the exclude patterns <Pattern>' -TestCases @(
        @{ Pattern = @('cache') }
        @{ Pattern = @('*.tmp', 'cache/thumbs', 'a?c') }
    ) {
        { Invoke-InModule { param($Pattern) Assert-ExcludePattern -Pattern $Pattern } (, $Pattern) } | Should -Not -Throw
    }

    It 'refuses the exclude pattern <Pattern>' -TestCases @(
        @{ Pattern = '' }
        @{ Pattern = '/cache' }
        @{ Pattern = 'cache/' }
        @{ Pattern = '../media' }
        @{ Pattern = 'a/./b' }
        @{ Pattern = "cache`nthumbs" }
    ) {
        { Invoke-InModule { param($Pattern) Assert-ExcludePattern -Pattern @($Pattern) } $Pattern } | Should -Throw '*must be a name, such as cache or *.tmp, or a path inside the folder*'
    }

    It 'refuses an exclude pattern that is not a valid wildcard' {
        { Invoke-InModule { Assert-ExcludePattern -Pattern '[cache' } } | Should -Throw "*Exclude pattern '``[cache' is not a valid wildcard*"
    }

    It 'answers <Expected> for <Path> against <Pattern>' -TestCases @(
        @{ Path = 'cache/a.jpg'; Pattern = @('cache'); Expected = $true }
        @{ Path = 'photos/cache/a.jpg'; Pattern = @('cache'); Expected = $true }
        @{ Path = 'photos/a.tmp'; Pattern = @('*.tmp'); Expected = $true }
        @{ Path = 'Cache/a.jpg'; Pattern = @('cache'); Expected = $false }
        @{ Path = 'cache/thumbs/a.jpg'; Pattern = @('cache/thumbs'); Expected = $true }
        @{ Path = 'photos/cache/thumbs/a.jpg'; Pattern = @('cache/thumbs'); Expected = $false }
        @{ Path = 'cache/thumbs'; Pattern = @('cache/thumbs/small'); Expected = $false }
        @{ Path = 'cache/x/a.jpg'; Pattern = @('cache/*'); Expected = $true }
        @{ Path = 'photos/a.jpg'; Pattern = @('*.tmp', 'cache'); Expected = $false }
        @{ Path = 'photos/a.jpg'; Pattern = @('photos/*.jpg'); Expected = $true }
    ) {
        Invoke-InModule { param($Path, $Pattern) Test-ExcludedPath -Path $Path -Pattern $Pattern } $Path, $Pattern | Should -Be $Expected
    }

    It 'gives tar each name unanchored and each path anchored at the folder, wildcards never across a /' {
        $arguments = Invoke-InModule { Get-TarExcludeArgument -Base 'media' -Pattern 'cache', 'thumbs/small' }
        $arguments | Should -Be @('--no-wildcards-match-slash', '--no-anchored', '--exclude=cache', '--anchored', '--exclude=media/thumbs/small')
        Invoke-InModule { Get-TarExcludeArgument -Base 'media' -Pattern @() } | Should -BeNullOrEmpty
    }
}

Describe 'Small helpers' {
    It 'names a remote path by the first 16 hex digits of its SHA-256' {
        $key = Invoke-InModule { Get-PathKey -Value '/var/www/example.com/dist' }
        $key | Should -Match '^[0-9a-f]{16}$'
        $expected = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes('/var/www/example.com/dist'))).Substring(0, 16).ToLowerInvariant()
        $key | Should -Be $expected
        Invoke-InModule { Get-PathKey -Value '/var/www/example.com/dist/' } | Should -Not -Be $key
    }

    It 'writes a size as <Expected>' -TestCases @(
        @{ Bytes = 0; Expected = '0 bytes' }
        @{ Bytes = 1023; Expected = '1023 bytes' }
        @{ Bytes = 2048; Expected = '{0:N0} KB'; Value = 2 }
        @{ Bytes = 1572864; Expected = '{0:N1} MB'; Value = 1.5 }
        @{ Bytes = 3221225472; Expected = '{0:N1} GB'; Value = 3 }
    ) {
        $want = if ($Expected.Contains('{0')) { $Expected -f $Value } else { $Expected }
        Invoke-InModule { param($Bytes) Format-ByteSize -Bytes $Bytes } $Bytes | Should -Be $want
    }

    It 'joins arguments for Start-Process, quoting those with spaces or quotes' {
        $line = Invoke-InModule { Join-ProcessArgument -Argument @('-batch', 'C:\Keys\my key.ppk', '', 'say "hi"', 'C:\a b\', 'deploy@host.example.com') }
        $line | Should -BeExactly '-batch "C:\Keys\my key.ppk" "" "say \"hi\"" "C:\a b\\" deploy@host.example.com'
    }

    It 'splits output into lines as PowerShell does for a native command' {
        @(Invoke-InModule { Split-OutputLine -Text "one`r`ntwo`n`nfour`n" }) | Should -Be @('one', 'two', '', 'four')
        @(Invoke-InModule { Split-OutputLine -Text '' }).Count | Should -Be 0
    }

    It 'reads the first AssemblyVersion from a manifest, or nothing' {
        Invoke-InModule { Get-AssemblyVersion -Text '{ "Name": "Example", "AssemblyVersion" : "1.2.3.4", "x": { "AssemblyVersion": "9.9" } }' } | Should -Be '1.2.3.4'
        Invoke-InModule { Get-AssemblyVersion -Text '{ "Name": "Example" }' } | Should -BeExactly ''
    }

    It 'runs a transfer on a connection of its own on plink from 1 MB, never on OpenSSH' -TestCases @(
        @{ Transport = 'Plink'; Bytes = 1048576; Expected = $true }
        @{ Transport = 'Plink'; Bytes = 1048575; Expected = $false }
        @{ Transport = 'OpenSSH'; Bytes = 1073741824; Expected = $false }
    ) {
        $connection = [pscustomobject]@{ Transport = $Transport }
        Invoke-InModule { param($Connection, $Bytes) Test-OwnConnection -Connection $Connection -Bytes $Bytes } $connection, $Bytes | Should -Be $Expected
    }

    It 'decompresses a .gz file over whatever was there' {
        $data = [System.Text.Encoding]::UTF8.GetBytes(('example row' * 200))
        $gz = Join-Path $TestDrive 'data.gz'
        $file = [System.IO.File]::Create($gz)
        try {
            $zip = [System.IO.Compression.GZipStream]::new($file, [System.IO.Compression.CompressionMode]::Compress)
            try { $zip.Write($data, 0, $data.Length) } finally { $zip.Dispose() }
        } finally { $file.Dispose() }
        $out = Join-Path $TestDrive 'data.out'
        Set-Content -LiteralPath $out -Value ('stale' * 5000)
        Invoke-InModule { param($Path, $Destination) Expand-GzipFile -Path $Path -Destination $Destination } $gz, $out
        [System.IO.File]::ReadAllBytes($out) | Should -Be $data
    }

    It 'finds the local tar by its full path: Windows'' own on Windows' {
        $tar = Resolve-TarTool
        [System.IO.Path]::IsPathRooted($tar) | Should -BeTrue
        if ($IsWindows) { $tar | Should -Be (Join-Path $env:SystemRoot 'System32\tar.exe') }
    }

    It 'finds a tool on PATH by its full path' {
        $found = Resolve-PuttyTool -Name 'pwsh'
        [System.IO.Path]::IsPathRooted($found) | Should -BeTrue
    }

    It 'names how to install a tool it cannot find' {
        { Resolve-PuttyTool -Name 'no-such-putty-tool' } | Should -Throw '*no-such-putty-tool not found. Install PuTTY*'
    }

    It 'removes the filled templates a PowerShell that has ended left, and keeps this one''s' {
        $temp = [System.IO.Path]::GetTempPath()
        $stale = Join-Path $temp 'shared-deploy-2147483647-0123456789abcdef'
        # An earlier release's name, with no random part.
        $staleBare = Join-Path $temp 'shared-deploy-2147483646'
        # Past a process ID's range, so left behind; and past ten digits, so not this module's.
        $outOfRange = Join-Path $temp 'shared-deploy-9999999999-0123456789abcdef'
        $tooLong = Join-Path $temp 'shared-deploy-99999999999-0123456789abcdef'
        $mine = Join-Path $temp "shared-deploy-$PID-0123456789abcdef"
        $other = Join-Path $temp 'shared-deploy-notes'
        foreach ($folder in $stale, $staleBare, $outOfRange, $tooLong, $mine, $other) { $null = New-Item -ItemType Directory -Path (Join-Path $folder 'x') -Force }
        try {
            Invoke-InModule { Remove-TemplateFolder -StaleOnly -Confirm:$false }
            Test-Path -LiteralPath $stale | Should -BeFalse
            Test-Path -LiteralPath $staleBare | Should -BeFalse
            Test-Path -LiteralPath $outOfRange | Should -BeFalse
            Test-Path -LiteralPath $tooLong | Should -BeTrue
            Test-Path -LiteralPath $mine | Should -BeTrue
            Test-Path -LiteralPath $other | Should -BeTrue
        } finally {
            Remove-Item -LiteralPath $stale, $staleBare, $outOfRange, $tooLong, $mine, $other -Recurse -Force -ErrorAction SilentlyContinue
        }
    }

    It 'puts an environment variable back, or removes it when it was not set' {
        $env:SHARED_DEPLOY_TEST = 'changed'
        try {
            Restore-Env -Name 'SHARED_DEPLOY_TEST' -Value 'saved'
            $env:SHARED_DEPLOY_TEST | Should -Be 'saved'
            Restore-Env -Name 'SHARED_DEPLOY_TEST' -Value $null
            Test-Path -LiteralPath 'Env:SHARED_DEPLOY_TEST' | Should -BeFalse
        } finally {
            Remove-Item -LiteralPath 'Env:SHARED_DEPLOY_TEST' -ErrorAction SilentlyContinue
        }
    }

    It 'prints a step heading and an indented line' {
        Mock -ModuleName SharedDeploy Write-Host { }
        Write-Step 'Uploading...'
        Write-Ok 'Upload finished.'
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Object -eq "`n==> Uploading..." -and $ForegroundColor -eq 'Cyan' }
        Should -Invoke Write-Host -ModuleName SharedDeploy -Times 1 -Exactly -ParameterFilter { $Object -eq '    Upload finished.' -and $ForegroundColor -eq 'Green' }
    }
}
