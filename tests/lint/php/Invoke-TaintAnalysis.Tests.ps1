#Requires -Version 7.4
# lint/php/Invoke-TaintAnalysis.ps1, run in this process on scratch projects whose path holds a
# space and a letter outside ASCII. The first cases run the real Psalm, which the script installs
# from its lock file, on a few lines of PHP each, and are skipped where Composer or a PHP Psalm
# runs on isn't on PATH. The rest have stand-ins for both, and check what the script makes of what Psalm says.

BeforeDiscovery {
    $noPhp = -not (Get-Command php -CommandType Application -ErrorAction SilentlyContinue) -or
        -not (Get-Command composer -ErrorAction SilentlyContinue) -or
        [version] (php -r 'echo PHP_MAJOR_VERSION, ".", PHP_MINOR_VERSION, ".", PHP_RELEASE_VERSION;') -lt '8.3.16'
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Scratch.psm1') -Force
    $analysis = Join-Path $PSScriptRoot '../../../lint/php/Invoke-TaintAnalysis.ps1'
    $scratch = Get-ScratchFolder -Name 'taint-test'

    # A project whose src/page.php holds the PHP given, and whose autoloader finds nothing.
    function Initialize-Project {
        param([string] $Php = '', [System.Collections.IDictionary] $File = @{})
        $folder = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        Add-ScratchFile -Repo $folder -File (@{
                'vendor/autoload.php' = "<?php`n"
                'src/page.php'        = "<?php`n`ndeclare(strict_types=1);`n`n$Php`n"
            } + $File)
        $folder
    }

    # Runs the script in this process; returns its exit code, what it printed, and the error it
    # stopped with.
    function Invoke-Analysis {
        param([string] $Path, [hashtable] $With = @{ Source = 'src' })
        $global:LASTEXITCODE = 0
        $failure = $null
        $output = @(try {
                & $analysis -Path $Path @With
            } catch {
                $failure = "$_"
            })
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output -join "`n"; Error = $failure }
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-TaintAnalysis.ps1 with Psalm' -Skip:$noPhp {
    It 'fails where a request reaches a query, a page or a file''s path, and says where' {
        $run = Invoke-Analysis -Path (Initialize-Project -Php (@(
                    '(new PDO("sqlite::memory:"))->query("select " . $_GET["what"]);'
                    'echo "<p>" . $_SERVER["HTTP_USER_AGENT"] . "</p>";'
                    'readfile("/srv/" . $_POST["file"]);'
                    '// Under a web server, getenv() gives a request''s headers too.'
                    'echo getenv("HTTP_REFERER");'
                ) -join "`n"))
        $run.Error | Should -BeNullOrEmpty
        $run.Output | Should -Match '(?m)^src/page\.php:5:\d+: TaintedSql: '
        $run.Output | Should -Match '(?m)^src/page\.php:6:\d+: TaintedHtml: '
        $run.Output | Should -Match '(?m)^src/page\.php:7:\d+: TaintedFile: '
        $run.Output | Should -Match '(?m)^src/page\.php:9:\d+: TaintedHtml: '
        $run.Code | Should -Be 1
    }

    It 'passes what is escaped, and what the server''s own settings hold' {
        $run = Invoke-Analysis -Path (Initialize-Project -Php 'echo htmlspecialchars($_GET["q"], ENT_QUOTES); readfile((string) getenv("NOTES_FILE")); readfile($_ENV["NOTES_FILE"]); readfile($argv[1]);')
        $run.Error | Should -BeNullOrEmpty
        $run.Output | Should -Match '^Taint analysis: nothing a request brings'
        $run.Code | Should -Be 0
    }

    It 'fails on a class it can''t find, past which it would follow nothing' {
        $run = Invoke-Analysis -Path (Initialize-Project -Php 'echo Missing\Framework::input("q");')
        $run.Output | Should -Match '(?m)^src/page\.php:5: .*Missing\\Framework'
        $run.Code | Should -Be 1
    }

    It 'follows what a framework hands over, by the autoloader and the stub given' {
        $class = 'namespace Frame; class Request { public function query($name) { return apcu_fetch($name); } }'
        $project = Initialize-Project -Php 'echo (new Frame\Request())->query("q");' -File @{
            'lib/Request.php'  = "<?php`n$class`n"
            'lib/autoload.php' = "<?php`nrequire_once __DIR__ . '/Request.php';`n"
            'request.phpstub'  = "<?php`nnamespace Frame; class Request { /** @psalm-taint-source input */ public function query(`$name) {} }`n"
        }
        (Invoke-Analysis -Path $project -With @{ Source = 'src'; Autoload = 'lib/autoload.php' }).Code | Should -Be 0
        $run = Invoke-Analysis -Path $project -With @{ Source = 'src'; Autoload = 'lib/autoload.php'; Stub = 'request.phpstub' }
        $run.Output | Should -Match 'TaintedHtml'
        $run.Code | Should -Be 1
    }
}

Describe 'Invoke-TaintAnalysis.ps1' {
    BeforeAll {
        # The real lock's stamp, so no case installs anything.
        $tool = Join-Path $PSScriptRoot '../../../lint/php/psalm'
        $stamp = Join-Path $tool 'vendor/installed-lock.txt'
        $stamped = Test-Path -LiteralPath $stamp
        $fake = @{}
        function composer {
            $fake.Composer = @($args | ForEach-Object { "$_" })
            $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stamp)
            $global:LASTEXITCODE = $fake.ComposerCode
        }
        function php {
            $fake.Php = @($args | ForEach-Object { "$_" })
            $fake.Folder = (Get-Location).ProviderPath
            $config = ($fake.Php | Where-Object { $_ -like '--config=*' }) -replace '^--config='
            $fake.Config = [xml] (Get-Content -LiteralPath $config -Raw)
            $global:LASTEXITCODE = $fake.Code
            $fake.Says
        }
        $before = if ($stamped) { [IO.File]::ReadAllText($stamp) }
    }

    BeforeEach {
        $fake.Clear()
        $fake.Code = 0
        $fake.ComposerCode = 0
        $fake.Says = '[]'
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $stamp)
        Set-Content -LiteralPath $stamp -Value (Get-FileHash -LiteralPath (Join-Path $tool 'composer.lock') -Algorithm SHA256).Hash
    }

    AfterAll {
        # As it was, so that the next real run installs Psalm only when it has to.
        if ($stamped) { [IO.File]::WriteAllText($stamp, $before) } else { Remove-Item -LiteralPath $stamp -Force -ErrorAction SilentlyContinue }
    }

    It 'gives Psalm each folder and file named, from the project''s own folder' {
        $project = Initialize-Project -File @{ 'public/index.php' = "<?php`n" }
        (Invoke-Analysis -Path $project -With @{ Source = 'src public/index.php' }).Code | Should -Be 0
        $fake.Folder | Should -Be (Resolve-Path -LiteralPath $project).ProviderPath
        $fake.Config.psalm.projectFiles.directory.name | Should -Be 'src'
        $fake.Config.psalm.projectFiles.file.name | Should -Be 'public/index.php'
        $fake.Config.psalm.autoloader | Should -Be 'vendor/autoload.php'
        $fake.Composer | Should -BeNullOrEmpty
    }

    It 'installs Psalm again when its lock file has changed, running nothing the packages bring' {
        Set-Content -LiteralPath $stamp -Value 'another'
        (Invoke-Analysis -Path (Initialize-Project)).Code | Should -Be 0
        $fake.Composer | Should -Contain '--no-scripts'
        $fake.Composer | Should -Contain '--no-plugins'
        Set-Content -LiteralPath $stamp -Value 'another'
        $fake.ComposerCode = 1
        (Invoke-Analysis -Path (Initialize-Project)).Error | Should -Match "composer couldn't install Psalm"
    }

    It 'stops when <Name>' -ForEach @(
        @{ Name = 'Psalm falls over'; Code = 1; Says = 'Fatal error' }
        @{ Name = 'Psalm says nothing it can read'; Code = 0; Says = '' }
        @{ Name = 'a framework''s plugin didn''t start'; Code = 0; Says = "Laravel plugin has been disabled`n[]" }
    ) {
        $fake.Code = $Code
        $fake.Says = $Says
        (Invoke-Analysis -Path (Initialize-Project)).Error | Should -Match "Psalm couldn't analyze"
    }

    It 'stops when the project has no <Name>' -ForEach @(
        @{ Name = 'packages'; With = @{ Source = 'src'; Autoload = 'none/autoload.php' }; Says = 'has no none/autoload\.php' }
        @{ Name = 'such folder'; With = @{ Source = 'src app' }; Says = "app isn't in" }
        @{ Name = 'such stub'; With = @{ Source = 'src'; Stub = 'none.phpstub' }; Says = "none\.phpstub isn't in" }
    ) {
        (Invoke-Analysis -Path (Initialize-Project) -With $With).Error | Should -Match $Says
    }
}
