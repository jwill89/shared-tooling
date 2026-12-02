#Requires -Version 7.4
# test/go/Invoke-GoCoverage.ps1, run in this process with the real Go on a scratch module whose
# path holds a space and a letter outside ASCII: one package whose test runs one of its two
# functions, a quarter of its statements. Where Go isn't on PATH the suite is skipped and CI,
# whose ubuntu-24.04 has Go, runs it. The race detector's case runs a test with a data race,
# and is skipped where Go has no C compiler for cgo, which the detector needs.

BeforeDiscovery {
    $noGo = -not (Get-Command go -CommandType Application -ErrorAction SilentlyContinue)
    $noRace = $noGo -or ((go env CGO_ENABLED) -ne '1')
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Scratch.psm1') -Force
    $coverage = Join-Path $PSScriptRoot '../../../test/go/Invoke-GoCoverage.ps1'
    $scratch = Get-ScratchFolder -Name 'go-coverage-test'
    $saved = Save-Environment -Name 'GOFLAGS', 'GOTOOLCHAIN', 'GOWORK'
    $env:GOTOOLCHAIN = 'local'
    $env:GOWORK = 'off'
    Write-EnvironmentVariable -Name GOFLAGS -Value $null

    # A module of its own for each case, its tests passing unless -Failing; with -Racy, one
    # more test writes a variable from two goroutines, which passes unless the race detector
    # runs.
    function Initialize-Module {
        param([switch] $Failing, [switch] $Racy)
        $folder = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $files = [ordered]@{
            'go.mod'       = "module example.com/cov`n`ngo 1.21`n"
            'calc.go'      = "package cov`n`n// Add adds.`nfunc Add(a, b int) int {`n`treturn a + b`n}`n`n// Distance is how far apart two numbers are.`nfunc Distance(a, b int) int {`n`tif a > b {`n`t`treturn a - b`n`t}`n`treturn b - a`n}`n"
            'calc_test.go' = "package cov`n`nimport `"testing`"`n`nfunc TestAdd(t *testing.T) {`n`tif Add(1, 2) != 3 {`n`t`tt.Fatal(`"1 + 2`")`n`t}`n}`n"
        }
        if ($Failing) {
            $files['fail_test.go'] = "package cov`n`nimport `"testing`"`n`nfunc TestFails(t *testing.T) {`n`tt.Fatal(`"made to fail`")`n}`n"
        }
        if ($Racy) {
            $files['race_test.go'] = "package cov`n`nimport `"testing`"`n`nfunc TestRace(t *testing.T) {`n`tn := 0`n`tdone := make(chan bool)`n`tgo func() {`n`t`tn++`n`t`tdone <- true`n`t}()`n`tn++`n`t<-done`n`tif n == 0 {`n`t`tt.Fatal(`"no writes`")`n`t}`n}`n"
        }
        Add-ScratchFile -Repo $folder -File $files
        $folder
    }

    # Runs the script in this process; returns its exit code, every line it printed, and the
    # error it stopped with.
    function Invoke-Coverage {
        param([hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        $culture = [Globalization.CultureInfo]::CurrentCulture
        [Globalization.CultureInfo]::CurrentCulture = [Globalization.CultureInfo]::GetCultureInfo('en-US')
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $coverage @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        } finally {
            [Globalization.CultureInfo]::CurrentCulture = $culture
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }

    # The coverage profiles in the temp folder.
    function Get-Profile {
        @(Get-ChildItem -LiteralPath ([IO.Path]::GetTempPath()) -Filter 'coverage-*.out' -ErrorAction SilentlyContinue | ForEach-Object FullName)
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-GoCoverage.ps1' -Skip:$noGo {
    It 'runs the module''s tests and passes a floor its coverage reaches, leaving no profile behind' {
        $before = Get-Profile
        $run = Invoke-Coverage -Parameters @{ Path = (Initialize-Module); Floor = 25 }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines[-1] | Should -Be 'statements  25.0% (floor 25.0%)'
        Get-Profile | Should -Be $before
    }

    It 'fails a floor its coverage misses' {
        $run = Invoke-Coverage -Parameters @{ Path = (Initialize-Module); Floor = 50 }
        $run.Code | Should -Be 1
        $run.Lines[-1] | Should -Be 'statements  25.0% (floor 50.0%)  BELOW THE FLOOR'
    }

    It 'leaves out the files -Exclude names, several to a value, one a line' {
        $run = Invoke-Coverage -Parameters @{ Path = (Initialize-Module); Floor = 25; Exclude = @("nothing-matches`n  calc\.go$  ") }
        $run.Code | Should -Be 1
        $run.Lines[-1] | Should -Be 'statements: none counted (floor 25.0%)  BELOW THE FLOOR'
    }

    It 'counts the packages -CoverPkg names' {
        $run = Invoke-Coverage -Parameters @{ Path = (Initialize-Module); Floor = 25; CoverPkg = './...' }
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines[-1] | Should -Be 'statements  25.0% (floor 25.0%)'
    }

    It 'fails when the tests fail, saying so, and leaves no profile behind' {
        $before = Get-Profile
        $run = Invoke-Coverage -Parameters @{ Path = (Initialize-Module -Failing); Floor = 0 }
        $run.Code | Should -Be 1
        $run.Output | Should -BeLikeExactly '*made to fail*'
        $run.Lines[-1] | Should -Be 'The tests failed.'
        Get-Profile | Should -Be $before
    }

    It 'runs the tests under the race detector with -Race, and without it otherwise' -Skip:$noRace {
        $module = Initialize-Module -Racy
        $plain = Invoke-Coverage -Parameters @{ Path = $module; Floor = 0 }
        $plain.Code | Should -Be 0 -Because $plain.Output
        $raced = Invoke-Coverage -Parameters @{ Path = $module; Floor = 0; Race = $true }
        $raced.Code | Should -Be 1
        $raced.Output | Should -BeLikeExactly '*DATA RACE*'
        $raced.Lines[-1] | Should -Be 'The tests failed.'
    }

    It 'runs in the current folder when no path is given' {
        Push-Location -LiteralPath (Initialize-Module)
        try {
            $run = Invoke-Coverage -Parameters @{ Floor = 0 }
        } finally {
            Pop-Location
        }
        $run.Lines[-1] | Should -Be 'statements  25.0% (floor  0.0%)'
    }
}
