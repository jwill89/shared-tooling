#Requires -Version 7.6
# test/go/Invoke-GoFuzz.ps1, run in this process with the real Go on scratch modules whose path
# holds a space and a letter outside ASCII. Each fuzz test runs for a second. Where Go isn't on
# PATH the suite is skipped and CI, whose ubuntu-24.04 has Go, runs it.

BeforeDiscovery {
    $noGo = -not (Get-Command go -CommandType Application -ErrorAction SilentlyContinue)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Scratch.psm1') -Force
    $fuzz = Join-Path $PSScriptRoot '../../../test/go/Invoke-GoFuzz.ps1'
    $scratch = Get-ScratchFolder -Name 'go-fuzz-test'
    $saved = Save-Environment -Name 'GOFLAGS', 'GOTOOLCHAIN', 'GOWORK', 'GOMAXPROCS'
    $env:GOTOOLCHAIN = 'local'
    $env:GOWORK = 'off'
    $env:GOMAXPROCS = '2'
    Write-EnvironmentVariable -Name GOFLAGS -Value $null

    # A module with a fuzz test that holds, FuzzFirst, one in a _test package in more/, and an
    # ordinary test that fails, which a fuzz run has no business with. With -Crashing, FuzzFirst
    # falls over on any input longer than its seed.
    function Initialize-Module {
        param([switch] $Crashing, [switch] $Empty)
        $folder = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $most = if ($Crashing) { 1 } else { 1000000000 }
        $file = [ordered]@{ 'go.mod' = "module example.com/fuzzed`n`ngo 1.21`n"; 'first.go' = @"
package fuzzed

// First is the first byte.
func First(s string) byte {
	if len(s) > $most {
		panic("too long")
	}
	if s == "" {
		return 0
	}
	return s[0]
}
"@
        }
        if (-not $Empty) {
            $file['first_test.go'] = @'
package fuzzed

import "testing"

func TestFails(t *testing.T) {
	t.Fatal("made to fail")
}

func FuzzFirst(f *testing.F) {
	f.Add("a")
	f.Fuzz(func(t *testing.T, s string) {
		First(s)
	})
}
'@
            $file['more/more.go'] = "package more`n"
            $file['more/more_test.go'] = @'
package more_test

import "testing"

func FuzzMore(f *testing.F) {
	f.Fuzz(func(t *testing.T, n int) {})
}
'@
        }
        Add-ScratchFile -Repo $folder -File $file
        $folder
    }

    # Runs the script in this process; returns its exit code, what it printed, and the error it
    # stopped with.
    function Invoke-Fuzz {
        param([string] $Path, [hashtable] $With = @{})
        $global:LASTEXITCODE = 0
        $failure = $null
        $output = @(try {
                & $fuzz -Path $Path -Seconds 1 @With
            } catch {
                $failure = "$_"
            })
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output -join "`n"; Error = $failure }
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-GoFuzz.ps1' -Skip:$noGo {
    It 'runs every fuzz test of the module, a _test package''s too, and no other test' {
        $run = Invoke-Fuzz -Path (Initialize-Module)
        $run.Error | Should -BeNullOrEmpty
        $run.Output | Should -Match 'FuzzFirst in example\.com/fuzzed, for 1s'
        $run.Output | Should -Match 'FuzzMore in example\.com/fuzzed/more, for 1s'
        $run.Output | Should -Match 'Fuzz tests: 2, none found a crash\.'
        $run.Code | Should -Be 0
    }

    It 'fails when one finds a crash, runs the rest, and leaves the input for go test' {
        $module = Initialize-Module -Crashing
        $run = Invoke-Fuzz -Path $module
        $run.Code | Should -Be 1
        $run.Output | Should -Match 'FuzzMore in example\.com/fuzzed/more, for 1s'
        $run.Output | Should -Match "(?s)These failed:\n  FuzzFirst in example\.com/fuzzed$"
        Join-Path $module 'testdata/fuzz/FuzzFirst/*' | Should -Exist
    }

    It 'runs only what -Run and -Package name' {
        $module = Initialize-Module
        (Invoke-Fuzz -Path $module -With @{ Run = 'First' }).Output | Should -Match 'Fuzz tests: 1, none'
        (Invoke-Fuzz -Path $module -With @{ Package = './more' }).Output | Should -Not -Match 'FuzzFirst'
    }

    It 'stops when there is none to run, and when the packages can''t be listed' {
        (Invoke-Fuzz -Path (Initialize-Module) -With @{ Run = 'Nothing' }).Error | Should -Match 'no fuzz test whose name matches Nothing'
        (Invoke-Fuzz -Path (Initialize-Module -Empty)).Error | Should -Match 'has no fuzz test\.'
        (Invoke-Fuzz -Path (Initialize-Module) -With @{ Package = './missing' }).Error | Should -Match "couldn't list the packages"
    }
}
