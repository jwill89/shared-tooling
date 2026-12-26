#Requires -Version 7.6
# ci/Get-ChangedArea.ps1, run in this process on a scratch repo whose path holds a space and a
# letter outside ASCII, git reading none of this machine's settings. The repo's history is
# one commit for each kind of change, and each case checks one out and compares it with the
# commit before it, as a push, a pull request, another event or a local run would. GitHub's
# API (Invoke-CiGitHubApi) is mocked and gh is a stand-in; the runner's variables are made up
# and put back after, and its outputs and step summary are scratch files.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../ci/CiReport.psm1') -Force
    $changes = Join-Path $PSScriptRoot '../../ci/Get-ChangedArea.ps1'
    $scratch = Get-ScratchFolder -Name 'changed-area-test'
    $git = Enter-ScratchGit -Folder $scratch
    $names = 'GITHUB_ACTIONS', 'GITHUB_REPOSITORY', 'GITHUB_WORKFLOW_REF', 'GITHUB_EVENT_NAME', 'GITHUB_REF_NAME', 'PR_BASE_SHA',
    'GITHUB_OUTPUT', 'GITHUB_STEP_SUMMARY', 'GITHUB_TOKEN', 'GITHUB_API_URL'
    $saved = Save-Environment -Name $names
    $resume = "docs/R$([char]0xE9)sum$([char]0xE9) notes.txt"
    $areas = "# The repo's own areas.`nweb: web/** !web/dist/**`n`ngo: 'backend/**' go.work`ndocs_site: site/**`n"

    # What the gh stand-in answers, and each call it was given.
    $fake = @{ Gh = { $global:LASTEXITCODE = 1 }; Calls = [System.Collections.Generic.List[string]]::new() }
    function gh {
        $fake.Calls.Add("$args")
        & $fake.Gh @args
    }

    $workflow = @'
jobs:
  changes:
    uses: jwill89/shared-tooling/.github/workflows/changes.yml@v1.0.0
  web:
    needs: changes
    # if: fromJSON(needs.changes.outputs.areas).commented
    if: fromJSON(needs.changes.outputs.areas).web
  go:
    if: ${{ fromJSON(needs.changes.outputs.areas)['go'] && !failure() }}
'@
    $repo = Initialize-ScratchRepo -Path (Join-Path $scratch 'repo') -File ([ordered]@{
            'web/src/a.ts'              = "a`n"
            'web/dist/out.js'           = "out`n"
            'web/package-lock.json'     = "{}`n"
            'backend/main.go'           = "package main`n"
            'site/index.html'           = "<p>`n"
            'README.md'                 = "# App`n"
            'scripts/x.ps1'             = "'x'`n"
            'notes/plan.txt'            = "plan`n"
            'Taskfile.yml'              = "version: '3'`n"
            '.github/workflows/ci.yml'  = $workflow
            '.github/workflows/bad.yml' = "jobs:`n  e2e:`n    if: fromJSON(needs.changes.outputs.areas).e2e && fromJSON(needs.changes.outputs.areas).mobile`n"
            '.github/workflows/one.yml' = "jobs:`n  e2e:`n    if: fromJSON(needs.changes.outputs.areas).e2e`n"
        })

    # One commit for each kind of change, its sha kept by name.
    function Add-Commit {
        param([string] $Name, [System.Collections.IDictionary] $File)
        Add-ScratchFile -Repo $repo -File $File
        Invoke-Checked { git -C $repo add -A }
        $null = git -C $repo commit --quiet -m $Name
        if ($LASTEXITCODE) {
            throw "Committing $Name failed (exit $LASTEXITCODE)."
        }
        "$(Invoke-Checked { git -C $repo rev-parse HEAD })"
    }
    $commit = [ordered]@{ base = "$(Invoke-Checked { git -C $repo rev-parse HEAD })" }
    $commit.web = Add-Commit -Name 'web' -File @{ 'web/src/a.ts' = "a2`n"; 'README.md' = "# App 2`n" }
    $commit.always = Add-Commit -Name 'always' -File @{ 'Taskfile.yml' = "version: '3' # 2`n" }
    $commit.unclaimed = Add-Commit -Name 'unclaimed' -File @{ 'notes/plan.txt' = "plan 2`n" }
    $commit.many = Add-Commit -Name 'many' -File ([ordered]@{
            'scripts/x.ps1' = "'x2'`n"; 'web/package-lock.json' = "{ }`n"; 'backend/main.go' = "package main // 2`n"
            'backend/a.go' = "package main`n"; 'backend/b.go' = "package main`n"; 'backend/c.go' = "package main`n"
        })
    $docs = [ordered]@{}
    foreach ($i in 1..11) {
        $docs["docs/page$('{0:00}' -f $i).md"] = "page $i`n"
    }
    $commit.docs = Add-Commit -Name 'docs' -File $docs
    $commit.resume = Add-Commit -Name 'resume' -File @{ $resume = "notes`n" }

    # Runs the script in the repo, at the commit named, in this process; returns every line it
    # wrote, the error it stopped with, and its outputs and summary.
    function Invoke-ChangedArea {
        param([string] $At, [hashtable] $Parameters = @{}, [string] $In = $repo)
        if ($At) {
            Invoke-Checked { git -C $In checkout --quiet --detach $commit[$At] }
        }
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        $code = $null
        Push-Location -LiteralPath $In
        try {
            & $changes @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
            $code = $LASTEXITCODE
        } catch {
            $thrown = "$_"
        } finally {
            Pop-Location
        }
        $outputs = @{}
        if ($env:GITHUB_OUTPUT -and (Test-Path -LiteralPath $env:GITHUB_OUTPUT)) {
            foreach ($line in Get-Content -LiteralPath $env:GITHUB_OUTPUT) {
                $key, $value = $line -split '=', 2
                $outputs[$key] = $value
            }
        }
        [pscustomobject]@{
            Output  = ($lines -join "`n") -replace "`r`n", "`n"
            Thrown  = $thrown
            Code    = $code
            Areas   = if ($outputs.areas) { $outputs.areas | ConvertFrom-Json -AsHashtable } else { $null }
            All     = $outputs.all
            Base    = $outputs.base
            Summary = if ($env:GITHUB_STEP_SUMMARY -and (Test-Path -LiteralPath $env:GITHUB_STEP_SUMMARY)) { (Get-Content -Raw -LiteralPath $env:GITHUB_STEP_SUMMARY) -replace "`r`n", "`n" }
        }
    }

    # Whether the text holds each piece, as it is.
    function Test-Holding {
        param([string] $Text, [string[]] $Piece)
        foreach ($item in $Piece) {
            $Text | Should -BeLikeExactly "*$([WildcardPattern]::Escape($item))*"
        }
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Exit-ScratchGit -Saved $git
    Remove-Module CiReport -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-ChangedArea.ps1 in a runner' {
    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $env:GITHUB_ACTIONS = 'true'
        $env:GITHUB_REPOSITORY = 'owner/app'
        $env:GITHUB_WORKFLOW_REF = 'owner/app/.github/workflows/ci.yml@refs/heads/main'
        $env:GITHUB_REF_NAME = 'main'
        $env:GITHUB_EVENT_NAME = 'push'
        $env:GITHUB_OUTPUT = Join-Path $scratch "output-$([guid]::NewGuid().ToString('N'))"
        $env:GITHUB_STEP_SUMMARY = Join-Path $scratch "summary-$([guid]::NewGuid().ToString('N'))"
    }

    It 'compares a push with the newest of the branch''s passing commits that is an ancestor, and runs the areas it changed' {
        $missing = '0' * 40
        Mock Invoke-CiGitHubApi { [pscustomobject]@{ workflow_runs = @(@{ head_sha = $missing }, @{ head_sha = $commit.base }) } }
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        Should -Invoke Invoke-CiGitHubApi -Times 1 -Exactly -ParameterFilter { $Path -eq 'repos/owner/app/actions/workflows/ci.yml/runs?branch=main&event=push&status=success&per_page=20' }
        $run.Areas.Keys | Should -Be @('web', 'go', 'docs_site', 'scripts', 'lockfiles')
        $run.Areas.web | Should -BeTrue
        $run.Areas.go, $run.Areas.docs_site, $run.Areas.scripts, $run.Areas.lockfiles | Should -Be @($false, $false, $false, $false)
        $run.All | Should -Be 'false'
        $run.Base | Should -Be $commit.base
        Test-Holding -Text $run.Summary -Piece @(
            "### What changed`n`nCompared with the last commit whose CI passed ($($commit.base.Substring(0, 12))): 2 changed files.`n"
            "| Area | Runs | Because of |`n| --- | --- | --- |`n| web | yes | web/src/a.ts |`n| go | no |  |`n"
            'Changed, and needing no job but docs: README.md.'
        )
        $run.Output.TrimEnd("`n") | Should -BeExactly $run.Summary.TrimEnd("`n")
    }

    It 'escapes the branch''s name in the query' {
        $env:GITHUB_REF_NAME = 'feature/a b'
        Mock Invoke-CiGitHubApi { [pscustomobject]@{ workflow_runs = @(@{ head_sha = $commit.base }) } }
        $null = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        Should -Invoke Invoke-CiGitHubApi -Times 1 -Exactly -ParameterFilter { $Path -like '*runs?branch=feature%2Fa%20b&event=push*' }
    }

    It 'runs every area, warning, when GitHub''s API doesn''t answer' {
        Mock Invoke-CiGitHubApi { throw 'rate limited' }
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        Test-Holding -Text $run.Output -Piece "GitHub's API didn't say which commits last passed (rate limited)."
        $run.All | Should -Be 'true'
        $run.Base | Should -Be ''
        $run.Areas.Values | Should -Not -Contain $false
        Test-Holding -Text $run.Summary -Piece 'Every job runs: no earlier commit of the branch passed CI.'
    }

    It 'runs every area when none of the passing commits is an ancestor, as after a force-push' {
        Mock Invoke-CiGitHubApi { [pscustomobject]@{ workflow_runs = @(@{ head_sha = 'f' * 40 }, @{ head_sha = $commit.resume }) } }
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        $run.All | Should -Be 'true'
        Test-Holding -Text $run.Summary -Piece "Every job runs: none of the branch's last 2 commits whose CI passed is an ancestor of this one."
        $run.Code | Should -Be 0 -Because 'a runner''s step ends with the code git left, which is 1 for "not an ancestor"'
    }

    It 'compares a pull request with its base' {
        $env:GITHUB_EVENT_NAME = 'pull_request'
        $env:PR_BASE_SHA = $commit.base
        Mock Invoke-CiGitHubApi { throw 'not asked' }
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        Should -Invoke Invoke-CiGitHubApi -Times 0
        $run.Base | Should -Be $commit.base
        Test-Holding -Text $run.Summary -Piece "Compared with the pull request's base ("
    }

    It 'runs every area for another event' {
        $env:GITHUB_EVENT_NAME = 'workflow_dispatch'
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas }
        $run.All | Should -Be 'true'
        Test-Holding -Text $run.Summary -Piece 'Every job runs: a workflow_dispatch run checks everything.'
    }

    It 'compares with the base given' {
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.base }
        $run.Base | Should -Be $commit.base
        Test-Holding -Text $run.Summary -Piece 'Compared with the base given ('
    }

    It 'runs every area when the base is the commit itself, a run done again' {
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.web }
        Test-Holding -Text $run.Summary -Piece 'Every job runs: this commit already passed, so this run is a deliberate re-run.'
    }

    It 'runs every area when the base isn''t an ancestor of the commit' {
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.resume }
        Test-Holding -Text $run.Summary -Piece "Every job runs: the base, $($commit.resume), isn't an ancestor of this commit here."
    }

    It 'runs every area when a file every job depends on changed' {
        $run = Invoke-ChangedArea -At always -Parameters @{ Areas = $areas; Base = $commit.web }
        $run.All | Should -Be 'true'
        Test-Holding -Text $run.Summary -Piece 'Every job runs: Taskfile.yml changed, which every job depends on.'
    }

    It 'runs every area when a changed file is in no area and not passed over' {
        $run = Invoke-ChangedArea -At unclaimed -Parameters @{ Areas = $areas; Base = $commit.always }
        Test-Holding -Text $run.Summary -Piece 'Every job runs: notes/plan.txt changed, and no area claims it.'
    }

    It 'names a changed file with a space and a letter outside ASCII as it is' {
        $run = Invoke-ChangedArea -At resume -Parameters @{ Areas = $areas; Base = $commit.docs }
        Test-Holding -Text $run.Summary -Piece "Every job runs: $resume changed, and no area claims it."
    }

    It 'runs the built-in scripts and lockfiles areas, and counts the files past three' {
        $run = Invoke-ChangedArea -At many -Parameters @{ Areas = $areas; Base = $commit.unclaimed }
        $run.Areas.go, $run.Areas.scripts, $run.Areas.lockfiles, $run.Areas.web, $run.Areas.docs_site | Should -Be @($true, $true, $true, $true, $false)
        Test-Holding -Text $run.Summary -Piece @(
            ': 6 changed files.'
            '| go | yes | backend/a.go, backend/b.go, backend/c.go, and 1 more |'
            '| scripts | yes | scripts/x.ps1 |'
            '| lockfiles | yes | web/package-lock.json |'
        )
    }

    It 'runs no area for files only docs need, listing ten and counting the rest' {
        $run = Invoke-ChangedArea -At docs -Parameters @{ Areas = $areas; Base = $commit.many }
        $run.Areas.Values | Should -Not -Contain $true
        $run.All | Should -Be 'false'
        Test-Holding -Text $run.Summary -Piece @(': 11 changed files.', 'docs/page10.md, and 1 more.')
        $run.Summary | Should -Not -BeLikeExactly '*page11*'
    }

    It 'takes a repo''s own area in place of the built-in one of its name' {
        Write-EnvironmentVariable -Name GITHUB_WORKFLOW_REF -Value $null
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = "scripts: web/**`n"; Base = $commit.base }
        $run.Areas.Keys | Should -Be @('scripts', 'lockfiles')
        $run.Areas.scripts | Should -BeTrue
    }

    It 'stops on an area it can''t read' {
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = "web-app: web/**`n"; Base = $commit.base }
        $run.Thrown | Should -BeExactly "An area is a name of letters, digits and underscores, a colon, then its globs: 'web-app: web/**'"
    }

    It 'stops when the calling workflow asks for areas the list doesn''t have' {
        $env:GITHUB_WORKFLOW_REF = 'OWNER/App/.github/workflows/bad.yml@refs/pull/1/merge'
        $env:GITHUB_REPOSITORY = 'owner/app'
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.base }
        $run.Thrown | Should -BeExactly '.github/workflows/bad.yml asks for the areas e2e, mobile, which the changes job''s areas don''t have, so those jobs would never run. The areas: web, go, docs_site, scripts, lockfiles.'
    }

    It 'names the one job that would never run' {
        $env:GITHUB_WORKFLOW_REF = 'owner/app/.github/workflows/one.yml@refs/heads/main'
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.base }
        $run.Thrown | Should -BeLikeExactly '*asks for the area e2e, which the changes job''s areas don''t have, so that job would never run.*'
    }

    It 'passes over the areas a workflow asks for in a comment' {
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.base }
        $run.Thrown | Should -BeNullOrEmpty
    }

    It 'writes no outputs or summary where the runner gives no file for them' {
        Write-EnvironmentVariable -Name GITHUB_OUTPUT -Value $null
        Write-EnvironmentVariable -Name GITHUB_STEP_SUMMARY -Value $null
        $run = Invoke-ChangedArea -At web -Parameters @{ Areas = $areas; Base = $commit.base }
        $run.Thrown | Should -BeNullOrEmpty
        $run.Output | Should -BeLikeExactly '### What changed*'
        $run.Areas | Should -BeNullOrEmpty
    }
}
Describe 'Get-ChangedArea.ps1 run locally' {
    BeforeAll {
        $local = Initialize-ScratchRepo -Path (Join-Path $scratch 'local') -File ([ordered]@{
                'web/src/a.ts'               = "a`n"
                'backend/main.go'            = "package main`n"
                '.github/workflows/ci.yml'   = @'
name: CI
jobs:
  changes:
    uses: jwill89/shared-tooling/.github/workflows/changes.yml@v1.0.0
    with:
      areas: |
        web: web/**

        go: backend/**
      always: '.github/** Taskfile.yml'
      ignore: "**/*.md"
  web:
    needs: changes
    if: fromJSON(needs.changes.outputs.areas).web
'@
                '.github/workflows/none.yml' = "jobs:`n  build:`n    runs-on: ubuntu-24.04`n"
            })
        $first = "$(Invoke-Checked { git -C $local rev-parse HEAD })"
        Add-ScratchFile -Repo $local -File @{ 'backend/main.go' = "package main // 2`n" }
        Invoke-Checked { git -C $local commit --quiet -am 'go' }
        Invoke-Checked { git -C $local update-ref refs/remotes/origin/main $first }
        # Not yet committed: a change to a tracked file and a new one.
        Add-ScratchFile -Repo $local -File @{ 'web/src/a.ts' = "a2`n"; 'web/src/new.ts' = "new`n"; 'notes.md' = "notes`n" }
        $workflowFile = '.github/workflows/ci.yml'
    }

    BeforeEach {
        foreach ($name in $names) {
            Write-EnvironmentVariable -Name $name -Value $null
        }
        $fake.Calls.Clear()
    }

    It 'reads the areas from the workflow and compares the working tree with the last commit whose CI passed' {
        $second = "$(Invoke-Checked { git -C $local rev-parse HEAD })"
        $fake.Gh = { $second, 'null', '', $first; $global:LASTEXITCODE = 0 }.GetNewClosure()
        $run = Invoke-ChangedArea -In $local -Parameters @{ WorkflowFile = $workflowFile }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $fake.Calls | Should -Be 'api repos/{owner}/{repo}/actions/workflows/ci.yml/runs?branch=main&event=push&status=success&per_page=20 --jq .workflow_runs[].head_sha'
        Test-Holding -Text $run.Output -Piece @(
            "Compared with the last commit whose CI passed ($($second.Substring(0, 12))): 3 changed files."
            '| web | yes | web/src/a.ts, web/src/new.ts |'
            '| go | no |  |'
            'Changed, and needing no job but docs: notes.md.'
        )
    }

    It 'compares with the remote branch when gh can''t say which commits passed' {
        $fake.Gh = { $global:LASTEXITCODE = 1 }
        $run = Invoke-ChangedArea -In $local -Parameters @{ WorkflowFile = $workflowFile }
        Test-Holding -Text $run.Output -Piece @(
            'Compared with origin/main (origin/main): 4 changed files.'
            '| go | yes | backend/main.go |'
        )
    }

    It 'compares with the remote branch where gh isn''t there' {
        Mock Get-Command { $null } -ParameterFilter { $Name -eq 'gh' }
        $run = Invoke-ChangedArea -In $local -Parameters @{ WorkflowFile = $workflowFile }
        $fake.Calls | Should -HaveCount 0
        Test-Holding -Text $run.Output -Piece 'Compared with origin/main (origin/main): 4 changed files.'
    }

    It 'stops when the workflow calls no changes.yml' {
        $run = Invoke-ChangedArea -In $local -Parameters @{ WorkflowFile = '.github/workflows/none.yml' }
        $run.Thrown | Should -BeExactly '.github/workflows/none.yml calls no changes.yml.'
    }
}
