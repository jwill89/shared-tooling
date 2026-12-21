#Requires -Version 7.4
# repo/Sync-RunsOn.ps1, run in this process on scratch projects whose path holds a space and
# a letter outside ASCII. Each case writes the project's workflows, runs the script with or
# without -Check, and checks the lines it wrote, the exit code and the files after. The three
# lines it holds a project to are read from the READMEs that give them.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $root = Join-Path $PSScriptRoot '../..'
    $sync = Join-Path $root 'repo/Sync-RunsOn.ps1'
    $scratch = Get-ScratchFolder -Name 'runs-on-test'

    # The runs-on line a README gives in backticks, the first that ends with the image.
    function Get-DocumentedLine {
        param([string] $File, [string] $Image)
        $text = Get-Content -Raw -LiteralPath (Join-Path $root $File)
        [regex]::Match($text, "``(runs-on: [^``]*'$([regex]::Escape($Image))' \}\})``").Groups[1].Value
    }
    $line = @{
        linux   = Get-DocumentedLine -File 'README.md' -Image 'ubuntu-24.04'
        windows = Get-DocumentedLine -File 'runner/README.md' -Image 'windows-2025'
        docker  = [regex]::Match((Get-Content -Raw -LiteralPath (Join-Path $root 'runner/README.md')), "``(runs-on: [^``]*-docker[^``]*'ubuntu-24\.04' \}\})``").Groups[1].Value
    }
    $older = @{
        linux   = 'runs-on: ${{ github.event.pull_request.head.repo.fork && ''ubuntu-24.04'' || vars.CI_RUNNER || ''ubuntu-24.04'' }}'
        windows = 'runs-on: ${{ !github.event.pull_request.head.repo.fork && vars.CI_RUNNER && format(''{0}-windows'', vars.CI_RUNNER) || ''windows-2025'' }}'
    }
    # Each line as it was before scheduled runs went to GitHub's runners.
    $unscheduled = @{}
    foreach ($kind in 'linux', 'windows', 'docker') {
        $unscheduled[$kind] = $line[$kind].Replace("github.event_name == 'schedule' || ", '')
    }

    # A workflow of one job, its runs-on line or lines as given, at the job's indent.
    function Get-Workflow {
        param([string[]] $RunsOn)
        (@('jobs:', '  build:') + @($RunsOn | ForEach-Object { "    $_" }) + @('    steps:', '      - run: echo hello', '')) -join "`n"
    }

    # A new project holding the files given; returns its path.
    function Initialize-Project {
        param([System.Collections.IDictionary] $File = @{})
        $project = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Force -Path $project
        Add-ScratchFile -Repo $project -File $File
        $project
    }

    # Runs the script on the project; returns its exit code and the lines it wrote.
    function Invoke-Sync {
        param([string] $Project, [switch] $Check)
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        $lines = @(& $sync -Path $Project -Check:$Check | ForEach-Object { "$_" })
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines; Output = $lines -join "`n" }
    }

    function Get-Text {
        param([string] $Project, [string] $File = 'ci.yml')
        [IO.File]::ReadAllText((Join-Path $Project ".github/workflows/$File"))
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Sync-RunsOn.ps1' {
    It 'finds the three lines in the READMEs' {
        $line.linux | Should -BeLike "runs-on: *schedule*dependabot/*vars.CI_RUNNER*"
        $line.windows | Should -BeLike "runs-on: *schedule*dependabot/*-windows*"
        $line.docker | Should -BeLike 'runs-on: ${{ !(*schedule*dependabot/*-docker*'
        foreach ($kind in $unscheduled.Keys) {
            $unscheduled[$kind] | Should -Not -BeLike '*schedule*'
        }
    }

    It 'passes the <kind> line the README gives, and leaves it alone' -ForEach @(@{ kind = 'linux' }, @{ kind = 'windows' }, @{ kind = 'docker' }) {
        $text = Get-Workflow $line[$kind]
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = $text }
        foreach ($check in $true, $false) {
            $run = Invoke-Sync $project -Check:$check
            $run.Lines | Should -Be "Jobs that may run on a self-hosted runner: 1, each sending scheduled runs, other repos' code and Dependabot's branches to GitHub's runners."
            $run.Code | Should -Be 0
        }
        Get-Text $project | Should -BeExactly $text
    }

    It 'passes the line <name>' -ForEach @(
        @{ name = 'with another image'; change = { $args[0] -replace '24\.04', '26.04' } }
        @{ name = 'in quotes, with a comment after it'; change = { ($args[0] -replace '^runs-on: (.*)$', 'runs-on: "$1"') + ' # ours' } }
        @{ name = 'spaced another way'; change = { $args[0] -replace ' && ', '  &&  ' } }
        @{ name = 'folded over two lines'; change = { 'runs-on: >-', ('  ' + $args[0].Substring(9)) } }
    ) {
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = Get-Workflow (& $change $line.linux) }
        $run = Invoke-Sync $project -Check
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -BeLike 'Jobs that may run on a self-hosted runner: 1,*'
    }

    It 'reports the older <kind> line with -Check, writing nothing, and rewrites it without' -ForEach @(@{ kind = 'linux' }, @{ kind = 'windows' }) {
        $text = Get-Workflow $older[$kind]
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = $text }
        $run = Invoke-Sync $project -Check
        $run.Code | Should -Be 1
        $run.Lines | Should -HaveCount 2
        $run.Lines[0] | Should -Be ".github/workflows/ci.yml:3:5: this job can run a scheduled run, another repo's pull request or a Dependabot branch on a self-hosted runner."
        Get-Text $project | Should -BeExactly $text

        $run = Invoke-Sync $project
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines | Should -Be ".github/workflows/ci.yml: line 3 now sends scheduled runs, other repos' pull requests and Dependabot's branches to GitHub's runners."
        Get-Text $project | Should -BeExactly (Get-Workflow $line[$kind])
        (Invoke-Sync $project -Check).Code | Should -Be 0
    }

    It 'rewrites a line that leaves nobody out, keeping its image' {
        $project = Initialize-Project @{
            '.github/workflows/ci.yml'      = Get-Workflow 'runs-on: ${{ vars.CI_RUNNER || ''ubuntu-26.04'' }}'
            '.github/workflows/windows.yml' = Get-Workflow 'runs-on: ${{ vars.CI_RUNNER && format(''{0}-windows'', vars.CI_RUNNER) || ''windows-2022'' }}'
        }
        (Invoke-Sync $project).Code | Should -Be 0
        Get-Text $project | Should -BeExactly (Get-Workflow ($line.linux -replace '24\.04', '26.04'))
        Get-Text $project 'windows.yml' | Should -BeExactly (Get-Workflow ($line.windows -replace '2025', '2022'))
    }

    It 'rewrites the comment that names forks alone, and counts lines as the file had them' {
        $forks = '# A pull request from a fork runs on GitHub''s runners, never on a self-hosted one.'
        $own = '# Built where the tests run.'
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = (Get-Workflow $forks, $older.linux) + (Get-Workflow $own, $older.linux) }
        $run = Invoke-Sync $project
        $run.Lines | Should -HaveCount 2
        $run.Lines[0] | Should -BeLike '*: line 4 now *'
        $run.Lines[1] | Should -BeLike '*: line 10 now *'
        $now = '# A scheduled run, another repo''s pull request, and Dependabot''s branches run on', '# GitHub''s runners, never on a self-hosted one.'
        Get-Text $project | Should -BeExactly ((Get-Workflow ($now + $line.linux)) + (Get-Workflow $own, $line.linux))
    }

    It 'rewrites the <kind> line that leaves scheduled runs on a self-hosted runner, and the comment it had, keeping the line count' -ForEach @(@{ kind = 'linux' }, @{ kind = 'windows' }, @{ kind = 'docker' }) {
        $before = '# Another repo''s pull request, and Dependabot''s branches, run on GitHub''s runners, never', '# on a self-hosted one.'
        $now = '# A scheduled run, another repo''s pull request, and Dependabot''s branches run on', '# GitHub''s runners, never on a self-hosted one.'
        $own = '# Built where the tests run.'
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = (Get-Workflow ($before + $unscheduled[$kind])) + (Get-Workflow $own, $unscheduled[$kind]) }
        $run = Invoke-Sync $project -Check
        $run.Code | Should -Be 1
        $run.Lines[0] | Should -BeLike '*ci.yml:5:5: this job can run a scheduled run*'
        $run = Invoke-Sync $project
        $run.Code | Should -Be 0 -Because $run.Output
        $run.Lines[0] | Should -BeLike '*: line 5 now *'
        $run.Lines[1] | Should -BeLike '*: line 11 now *'
        Get-Text $project | Should -BeExactly ((Get-Workflow ($now + $line[$kind])) + (Get-Workflow $own, $line[$kind]))
    }

    It 'keeps a file''s CRLF line endings' {
        $project = Initialize-Project
        $file = Join-Path $project '.github/workflows/ci.yml'
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $file)
        [IO.File]::WriteAllText($file, ((Get-Workflow $older.linux) -replace "`n", "`r`n"))
        (Invoke-Sync $project).Code | Should -Be 0
        Get-Text $project | Should -BeExactly ((Get-Workflow $line.linux) -replace "`n", "`r`n")
    }

    It 'reports <name>, and leaves it for the owner' -ForEach @(
        @{ name = 'a condition turned round'; value = { $line.linux -replace '\$\{\{ \(', '${{ !(' } }
        @{ name = 'a condition without Dependabot'; value = { $line.linux -replace ' \|\| startsWith\([^)]*\)' } }
        @{ name = 'a list'; value = { 'runs-on:', '  - ${{ vars.CI_RUNNER }}' } }
        @{ name = 'a condition of the project''s own'; value = { 'runs-on: ${{ github.event_name == ''push'' && vars.CI_RUNNER || ''ubuntu-24.04'' }}' } }
    ) {
        $text = Get-Workflow (& $value)
        $project = Initialize-Project @{ '.github/workflows/ci.yml' = $text }
        foreach ($check in $true, $false) {
            $run = Invoke-Sync $project -Check:$check
            $run.Code | Should -Be 1
            $run.Lines | Should -HaveCount 2
            $run.Lines[0] | Should -BeLike '.github/workflows/ci.yml:3:5: *'
        }
        Get-Text $project | Should -BeExactly $text
    }

    It 'passes a project with <name>' -ForEach @(
        @{ name = 'no workflows'; file = @{ 'README.md' = '# App' } }
        @{ name = 'jobs on GitHub''s runners alone'; file = @{ '.github/workflows/ci.yml' = "jobs:`n  build:`n    # runs-on: `${{ vars.CI_RUNNER }}`n    runs-on: ubuntu-24.04`n    if: vars.CI_RUNNER`n" } }
        @{ name = 'a runner from its matrix'; file = @{ '.github/workflows/ci.yml' = "jobs:`n  build:`n    runs-on: `${{ matrix.os }}`n" } }
        @{ name = 'an empty workflow'; file = @{ '.github/workflows/ci.yml' = '' } }
    ) {
        $run = Invoke-Sync (Initialize-Project $file) -Check
        $run.Lines | Should -Be 'No job reads CI_RUNNER.'
        $run.Code | Should -Be 0
    }
}
