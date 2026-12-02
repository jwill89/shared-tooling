#Requires -Version 7.4
# test/go/Test-CoverageFloor.ps1, run in this process on coverage profiles written here as
# go test -coverprofile writes them, in a scratch folder whose path holds a space and a letter
# outside ASCII. Each case checks the line it prints, under en-US so the numbers read the
# same on any machine, and its exit code.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Scratch.psm1') -Force
    $floor = Join-Path $PSScriptRoot '../../../test/go/Test-CoverageFloor.ps1'
    $scratch = Get-ScratchFolder -Name 'coverage-floor-test'
    $null = New-Item -ItemType Directory -Path $scratch

    # A profile of the blocks given, each 'file:start,end statements count'.
    function Write-Profile {
        param([string[]] $Block)
        $path = Join-Path $scratch "coverage $([guid]::NewGuid().ToString('N').Substring(0, 8)).out"
        [IO.File]::WriteAllText($path, ((@('mode: atomic') + $Block) -join "`n") + "`n")
        $path
    }

    # Runs the script in this process; returns its exit code, every line it printed, and the
    # error it stopped with.
    function Invoke-Floor {
        param([hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        $culture = [Globalization.CultureInfo]::CurrentCulture
        [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $floor @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            [Globalization.CultureInfo]::CurrentCulture = $culture
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Thrown = $thrown }
    }

    # Three statements of four covered in main.go, one of two in db/queries.go.
    $blocks = @(
        'example.com/app/main.go:5.13,7.2 2 1'
        'example.com/app/main.go:9.13,11.2 1 3'
        'example.com/app/main.go:13.13,15.2 1 0'
        'example.com/app/internal/db/queries.go:3.20,5.2 1 1'
        'example.com/app/internal/db/queries.go:7.20,9.2 1 0'
    )
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Test-CoverageFloor.ps1' {
    It 'passes a profile at or over the floor' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block $blocks); Floor = 66.6 }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Code | Should -Be 0
        $run.Lines | Should -Be 'statements  66.7% (floor 66.6%)'
    }

    It 'fails a profile under the floor, saying so' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block $blocks); Floor = 70 }
        $run.Code | Should -Be 1
        $run.Lines | Should -Be 'statements  66.7% (floor 70.0%)  BELOW THE FLOOR'
    }

    It 'leaves out the files -Exclude matches' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block $blocks); Floor = 75; Exclude = @('/internal/db/', 'gen\.go$') }
        $run.Code | Should -Be 0
        $run.Lines | Should -Be 'statements  75.0% (floor 75.0%)'
    }

    It 'counts a block covered when any of the test binaries that list it ran it' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block ($blocks + 'example.com/app/main.go:13.13,15.2 1 2' + 'example.com/app/main.go:5.13,7.2 2 0')); Floor = 0 }
        $run.Lines | Should -Be 'statements  83.3% (floor  0.0%)'
    }

    It 'passes over a line that isn''t a block' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block ($blocks + 'not a block' + '')); Floor = 0 }
        $run.Lines | Should -Be 'statements  66.7% (floor  0.0%)'
    }

    It 'fails a floor above 0 when the profile counts nothing' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block $blocks); Floor = 50; Exclude = @('\.go$') }
        $run.Code | Should -Be 1
        $run.Lines | Should -Be 'statements: none counted (floor 50.0%)  BELOW THE FLOOR'
    }

    It 'passes no floor when the profile counts nothing' {
        $run = Invoke-Floor -Parameters @{ ProfilePath = (Write-Profile -Block @()); Floor = 0 }
        $run.Code | Should -Be 0
        $run.Lines | Should -Be 'statements: none counted (no floor)'
    }

    It 'stops when there is no profile, naming the path' {
        $missing = Join-Path $scratch 'no such.out'
        $run = Invoke-Floor -Parameters @{ ProfilePath = $missing; Floor = 50 }
        "$($run.Thrown)$($run.Lines)" | Should -BeLikeExactly "*No coverage profile at '$missing'.*"
    }
}
