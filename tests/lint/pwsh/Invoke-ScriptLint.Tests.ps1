#Requires -Version 7.6
# lint/pwsh/Invoke-ScriptLint.ps1, run in this process with the real PSScriptAnalyzer (1.25.0,
# the version pwsh.yml pins, where it is installed; else the newest) on scratch repos whose
# path holds a space and a letter outside ASCII, git reading none of this machine's settings.
# Where PSScriptAnalyzer isn't installed (WSL Ubuntu here) the suite is skipped. A crash is
# made by mocking Invoke-ScriptAnalyzer to throw as 1.25.0 does when it races with itself;
# the retry it starts runs the real analyzer in a pwsh of its own.

BeforeDiscovery {
    $noAnalyzer = -not (Get-Module -ListAvailable PSScriptAnalyzer)
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../Scratch.psm1') -Force
    $lint = Join-Path $PSScriptRoot '../../../lint/pwsh/Invoke-ScriptLint.ps1'
    $scratch = Get-ScratchFolder -Name 'script-lint-test'
    $git = Enter-ScratchGit -Folder $scratch
    $installed = @(Get-Module -ListAvailable PSScriptAnalyzer)
    $version = if ($installed | Where-Object { "$($_.Version)" -eq '1.25.0' }) { '1.25.0' } else { "$(($installed | Sort-Object Version -Descending | Select-Object -First 1).Version)" }
    if ($installed) {
        Import-Module PSScriptAnalyzer -RequiredVersion $version
    }
    $folder = "Scripts $([char]0xDC)n$([char]0xEF)"

    $clean = [ordered]@{
        'clean.ps1'             = "param([string] `$Name = 'x')`nWrite-Output `"Hello, `$Name`"`n"
        'data.psd1'             = "@{`n    Answer = 42`n}`n"
        # A suite's BeforeAll variable, read in its It, which each block read alone takes for unused.
        'tests/Thing.Tests.ps1' = "BeforeAll {`n    `$want = 1`n}`n`nDescribe 'Thing' {`n    It 'reads it' {`n        `$want | Should -Be 1`n    }`n}`n"
    }

    # A repo tracking the files given, and one tracked file deleted since and one git ignores.
    function Initialize-Repo {
        param([System.Collections.IDictionary] $File)
        $all = [ordered]@{}
        foreach ($item in $File.GetEnumerator()) {
            $all[$item.Key] = $item.Value
        }
        $all['gone.ps1'] = "gci`n"
        $repo = Initialize-ScratchRepo -Path (Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))) -File $all
        Remove-Item -LiteralPath (Join-Path $repo 'gone.ps1')
        Add-ScratchFile -Repo $repo -File @{ 'ignored.ps1' = "gci`n" }
        Add-Content -LiteralPath (Join-Path $repo '.git/info/exclude') -Value 'ignored.ps1'
        $repo
    }

    # Runs the script in this process from the folder given, the repo linted by default;
    # returns its exit code, every line it printed, and the error it stopped with.
    function Invoke-Lint {
        param([hashtable] $Parameters, [string] $In = $Parameters.Path)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        Push-Location -LiteralPath $In
        try {
            & $lint @Parameters *>&1 | ForEach-Object { $lines.Add(("$_" -replace '\x1b\[[0-9;]*m', '')) }
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-ScriptLint.ps1' -Skip:$noAnalyzer {
    It 'passes a repo whose tracked scripts have no findings, skipping one deleted and one git ignores' {
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $clean); AnalyzerVersion = $version }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -Be '3 files, 0 findings'
    }

    It 'lints a script not yet added to git' {
        $repo = Initialize-Repo -File $clean
        Add-ScratchFile -Repo $repo -File @{ 'new.ps1' = "gci`n" }
        $run = Invoke-Lint -Parameters @{ Path = $repo; AnalyzerVersion = $version }
        $run.Code | Should -Be 1 -Because $run.Output
        $run.Lines[-1] | Should -Be '4 files, 1 findings'
    }

    It 'prints each finding as path:line:col: severity rule: message, and fails' {
        $files = [ordered]@{} + $clean
        $files["$folder/messy.ps1"] = "`$items = gci`n`$items`n"
        $files['Tools.psm1'] = "function Get-Thing {`n    gci`n}`n`nExport-ModuleMember -Function Get-Thing`n"
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $files); AnalyzerVersion = $version }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain "Tools.psm1:2:5: Warning PSAvoidUsingCmdletAliases: 'gci' is an alias of 'Get-ChildItem'. Alias can introduce possible problems and make scripts hard to maintain. Please consider changing alias to its full content."
        $run.Lines | Should -Contain "Tools.psm1:1:10: Information PSProvideCommentHelp: The cmdlet 'Get-Thing' does not have a help comment."
        @($run.Lines | Where-Object { $_ -like "$folder/messy.ps1:1:10: Warning PSAvoidUsingCmdletAliases: *" }) | Should -HaveCount 1
        $run.Lines[-1] | Should -Be '5 files, 3 findings'
        $run.Output | Should -Not -BeLikeExactly '*PSUseDeclaredVarsMoreThanAssignments*'
    }

    It 'lints a script''s casing in a pass of its own' {
        $files = [ordered]@{ 'casing.ps1' = "write-output 'x'`n" }
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $files); AnalyzerVersion = $version }
        $run.Lines | Should -Contain "casing.ps1:1:1: Information PSUseCorrectCasing: Function/Cmdlet 'write-output' does not match its exact casing 'Write-Output'."
    }

    It 'names each file by its path from the folder it runs in' {
        $repo = Initialize-Repo -File ([ordered]@{ 'casing.ps1' = "write-output 'x'`n" })
        $run = Invoke-Lint -Parameters @{ Path = $repo; AnalyzerVersion = $version } -In (Split-Path -Parent $repo)
        $run.Lines[0] | Should -BeLikeExactly "$(Split-Path -Leaf $repo)/casing.ps1:1:1: Information PSUseCorrectCasing: *"
    }

    It 'refuses a version that isn''t installed, with the command that installs it' {
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $clean); AnalyzerVersion = '0.0.1' }
        $run.Thrown | Should -BeExactly 'PSScriptAnalyzer 0.0.1 is not installed: Install-PSResource PSScriptAnalyzer -Version 0.0.1 -Scope CurrentUser'
    }

    It 'says how to install PSScriptAnalyzer where there is none' {
        Mock Get-Module { @() } -ParameterFilter { $ListAvailable }
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $clean) }
        $run.Thrown | Should -BeExactly 'PSScriptAnalyzer is not installed: Install-PSResource PSScriptAnalyzer -Scope CurrentUser'
    }

    It 'lints with the newest one installed when no version is given' {
        $run = Invoke-Lint -Parameters @{ Path = (Initialize-Repo -File $clean) }
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -Be '3 files, 0 findings'
    }

    It 'runs the whole lint again in a fresh process after a crash, on the same version, and ends as that run does' {
        $repo = Initialize-Repo -File ([ordered]@{ 'clean.ps1' = $clean['clean.ps1']; 'casing.ps1' = "write-output 'x'`n" })
        Mock Invoke-ScriptAnalyzer { throw [NullReferenceException]::new('Object reference not set to an instance of an object.') }
        $run = Invoke-Lint -Parameters @{ Path = $repo; AnalyzerVersion = $version }
        $run.Lines | Should -Contain 'PSScriptAnalyzer crashed on casing.ps1, in UseCorrectCasing (attempt 1 of 6): Object reference not set to an instance of an object. Trying again in a fresh process.'
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain '2 files, 1 findings'
    }

    It 'stops after the sixth crash, naming the rule a module''s pass was in' {
        $repo = Initialize-Repo -File ([ordered]@{ 'Tools.psm1' = "function Get-Thing {`n    'thing'`n}`n`nExport-ModuleMember -Function Get-Thing`n" })
        Mock Invoke-ScriptAnalyzer { throw 'more than one dynamic module in each dynamic assembly' } -ParameterFilter { $Path -like '*.psm1' }
        $run = Invoke-Lint -Parameters @{ Path = $repo; AnalyzerVersion = $version; Attempt = 6 }
        $run.Thrown | Should -BeLikeExactly 'PSScriptAnalyzer crashed on Tools.psm1, in PS* (attempt 6 of 6): more than one dynamic module in each dynamic assembly'
    }
}
