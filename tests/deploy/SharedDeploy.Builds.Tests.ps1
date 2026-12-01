#Requires -Version 7.4
# The builds before a deploy: Invoke-GoBuild, Invoke-NpmBuild and Invoke-PluginBuild, run
# against stand-in go, npm and dotnet tools first on PATH, which record the arguments and
# build settings they were run with, make the file a build would, and exit as told.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Mock -ModuleName SharedDeploy Write-Host { }

    $tools = Join-Path $TestDrive 'tools'
    $null = New-Item -ItemType Directory -Path $tools -Force
    $windowsTool = @'
@echo off
>"%~dp0call.txt" echo %GOOS%^|%GOARCH%^|%CGO_ENABLED%^|%*
if exist "%~dp0creates" (
  for /f "usebackq delims=" %%f in ("%~dp0creates") do (
    if not exist "%%~dpf" mkdir "%%~dpf"
    >"%%f" echo built
  )
)
set code=0
if exist "%~dp0exitcode" set /p code=<"%~dp0exitcode"
exit /b %code%
'@
    $unixTool = @'
#!/bin/sh
d=$(dirname "$0")
printf '%s|%s|%s|%s\n' "$GOOS" "$GOARCH" "$CGO_ENABLED" "$*" > "$d/call.txt"
if [ -f "$d/creates" ]; then f=$(cat "$d/creates"); mkdir -p "$(dirname "$f")"; echo built > "$f"; fi
if [ -f "$d/exitcode" ]; then exit "$(cat "$d/exitcode")"; fi
exit 0
'@
    foreach ($name in 'go', 'npm', 'dotnet') {
        if ($IsWindows) {
            [System.IO.File]::WriteAllText((Join-Path $tools "$name.cmd"), $windowsTool.Replace("`r", '').Replace("`n", "`r`n"))
        } else {
            $path = Join-Path $tools $name
            [System.IO.File]::WriteAllText($path, $unixTool.Replace("`r", ''))
            [System.IO.File]::SetUnixFileMode($path, [System.IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
        }
    }
    $savedPath = $env:PATH
    $env:PATH = $tools + [System.IO.Path]::PathSeparator + $env:PATH

    function Use-FakeTool {
        # What the next run of a stand-in tool makes (a path from where it runs) and its exit code.
        param([string]$Creates, [int]$ExitCode = 0)
        foreach ($leaf in 'call.txt', 'creates', 'exitcode') { Remove-Item -LiteralPath (Join-Path $tools $leaf) -Force -ErrorAction SilentlyContinue }
        if ($Creates) { [System.IO.File]::WriteAllText((Join-Path $tools 'creates'), $Creates.Replace('/', [System.IO.Path]::DirectorySeparatorChar)) }
        if ($ExitCode) { [System.IO.File]::WriteAllText((Join-Path $tools 'exitcode'), "$ExitCode") }
    }
    function Get-FakeCall {
        # How the stand-in was run: GOOS|GOARCH|CGO_ENABLED|arguments, quotes dropped.
        [System.IO.File]::ReadAllText((Join-Path $tools 'call.txt')).Trim().Replace('"', '')
    }
}

AfterAll {
    $env:PATH = $savedPath
}

Describe 'Invoke-GoBuild' {
    BeforeAll {
        $project = Join-Path $TestDrive 'go-project'
        $null = New-Item -ItemType Directory -Path $project -Force
    }
    BeforeEach {
        $savedGo = @{ GOOS = $env:GOOS; GOARCH = $env:GOARCH; CGO_ENABLED = $env:CGO_ENABLED }
        $env:GOOS = 'windows'
        Remove-Item -LiteralPath 'Env:GOARCH' -ErrorAction SilentlyContinue
        $env:CGO_ENABLED = '1'
        Remove-Item -LiteralPath (Join-Path $project 'example') -Force -ErrorAction SilentlyContinue
    }
    AfterEach {
        foreach ($name in $savedGo.Keys) { Restore-Env -Name $name -Value $savedGo[$name] }
    }

    It 'builds a static, stripped linux/amd64 binary, those settings for the build alone, and returns its path' {
        Use-FakeTool -Creates 'example'
        $binary = Invoke-GoBuild -Path $project -Output 'example'
        $binary | Should -Be (Join-Path $project 'example')
        Get-FakeCall | Should -BeExactly 'linux|amd64|0|build -ldflags=-s -w -o example .'
        $env:GOOS | Should -Be 'windows'
        Test-Path -LiteralPath 'Env:GOARCH' | Should -BeFalse
        $env:CGO_ENABLED | Should -Be '1'
    }

    It 'rebuilds every package with -ForceRebuild' {
        Use-FakeTool -Creates 'example'
        $null = Invoke-GoBuild -Path $project -Output 'example' -ForceRebuild
        Get-FakeCall | Should -BeExactly 'linux|amd64|0|build -a -ldflags=-s -w -o example .'
    }

    It 'throws when the build fails, with the settings put back' {
        Use-FakeTool -ExitCode 2
        { Invoke-GoBuild -Path $project -Output 'example' } | Should -Throw 'go build failed (exit 2). Nothing was deployed.'
        $env:GOOS | Should -Be 'windows'
        $env:CGO_ENABLED | Should -Be '1'
    }

    It 'throws when the build leaves no binary' {
        Use-FakeTool
        { Invoke-GoBuild -Path $project -Output 'example' } | Should -Throw "Binary not found at $(Join-Path $project 'example') after the build."
    }

    It 'refuses to build without go on PATH' {
        Mock -ModuleName SharedDeploy Get-Command { $null } -ParameterFilter { $Name -eq 'go' }
        { Invoke-GoBuild -Path $project -Output 'example' } | Should -Throw 'Go toolchain not found (go). Install Go or add it to PATH.'
    }
}

Describe 'Invoke-NpmBuild' {
    BeforeEach {
        $web = Join-Path $TestDrive "web-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path $web -Force
        $index = Join-Path $web 'dist/index.html'
    }

    It 'runs npm run build in the folder, and checks the build left its output' {
        Use-FakeTool -Creates 'dist/index.html'
        { $null = Invoke-NpmBuild -Path $web -Output $index } | Should -Not -Throw
        Get-FakeCall | Should -BeLike '*|run build'
        Test-Path -LiteralPath $index | Should -BeTrue
    }

    It 'throws when the build leaves no output' {
        Use-FakeTool
        { $null = Invoke-NpmBuild -Path $web -Output $index } | Should -Throw "$index is missing after the build - nothing to deploy."
    }

    It 'throws when npm fails' {
        Use-FakeTool -ExitCode 1
        { $null = Invoke-NpmBuild -Path $web -Output $index } | Should -Throw 'npm run build failed (exit 1). Nothing was deployed.'
    }
}

Describe 'Invoke-PluginBuild' {
    BeforeEach {
        $plugin = Join-Path $TestDrive "plugin-$([guid]::NewGuid().ToString('N'))"
        $null = New-Item -ItemType Directory -Path (Join-Path $plugin 'bin/Release'), (Join-Path $plugin 'obj') -Force
        [System.IO.File]::WriteAllText((Join-Path $plugin 'bin/Release/latest.zip'), 'stale')
        $csproj = Join-Path $plugin 'Example.csproj'
        [System.IO.File]::WriteAllText($csproj, '<Project Sdk="Dalamud.NET.Sdk/13.0.0" />')
    }

    It 'deletes bin/ and obj/, then builds the project in Release' {
        Use-FakeTool
        Invoke-PluginBuild -Project $csproj
        Test-Path -LiteralPath (Join-Path $plugin 'bin') | Should -BeFalse
        Test-Path -LiteralPath (Join-Path $plugin 'obj') | Should -BeFalse
        Get-FakeCall | Should -BeLike "*|build $csproj -c Release --nologo -v minimal"
    }

    It 'takes the folder that holds the project' {
        Use-FakeTool
        Invoke-PluginBuild -Project $plugin
        Test-Path -LiteralPath (Join-Path $plugin 'obj') | Should -BeFalse
        Get-FakeCall | Should -BeLike "*|build $plugin -c Release*"
    }

    It 'throws when the build fails' {
        Use-FakeTool -ExitCode 1
        { Invoke-PluginBuild -Project $csproj } | Should -Throw 'Plugin build failed (exit 1). Nothing was published.'
    }

    It 'refuses a project that is not there' {
        { Invoke-PluginBuild -Project (Join-Path $plugin 'Missing.csproj') } | Should -Throw 'Plugin project not found: *Missing.csproj'
    }

    It 'refuses to build without dotnet on PATH' {
        Mock -ModuleName SharedDeploy Get-Command { $null } -ParameterFilter { $Name -eq 'dotnet' }
        { Invoke-PluginBuild -Project $csproj } | Should -Throw '.NET SDK not found (dotnet). Install it or add it to PATH.'
    }
}
