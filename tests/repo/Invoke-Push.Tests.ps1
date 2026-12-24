#Requires -Version 7.6
# repo/Invoke-Push.ps1, run in this process, as `task push` runs it, with the scripts it runs
# (Invoke-DependencyCheck.ps1, Sync-DependabotAlerts.ps1, runner/Invoke-CiRunner.ps1) run for
# real beside it. Each case has a scratch repo whose path holds a space and a letter outside
# ASCII, cloned from a bare repo of its own that stands in for origin, so git fetches and
# pushes for real, reading none of this machine's settings. What would reach GitHub or the
# registry is a stand-in: gh (the repo, its alerts, its CI_RUNNER variable, and the runs a
# push starts), npm and node for a case with updates to take, and the "CI runners" task
# (Get-ScheduledTask and Start-ScheduledTask, naming tests/fixtures/runner's stand-in module).
# Waiting is mocked on a made-up clock, and Read-Host answers as the case says.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $push = Join-Path $PSScriptRoot '../../repo/Invoke-Push.ps1'
    $scratch = Get-ScratchFolder -Name 'push-test'
    $git = Enter-ScratchGit -Folder $scratch
    $saved = Save-Environment -Name 'CI_RUNNER_STANDIN_LOG'
    $module = Join-Path $scratch 'CiRunner.StandIn.psm1'
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot '../fixtures/runner/CiRunner.StandIn.psm1') -Destination $module
    $runnerLog = Join-Path $scratch 'runner-calls.log'
    $env:CI_RUNNER_STANDIN_LOG = $runnerLog

    $fake = @{}
    # gh: the repo's name, its alerts (none), its CI_RUNNER variable, and its runs.
    function gh {
        $call = "$args"
        $fake.Calls.Add("gh $call")
        $global:LASTEXITCODE = 0
        switch -Wildcard ($call) {
            'repo view*' { if ($fake.RepoFails) { $global:LASTEXITCODE = 1; 'gh: not a GitHub repo' } else { 'owner/app' } }
            'api repos/owner/app/dependabot/alerts*' { }
            'variable get CI_RUNNER' { if ($fake.Runner) { $fake.Runner } else { $global:LASTEXITCODE = 1 } }
            'run list --commit *' { $answer = Get-Next -Key 'RunList'; $global:LASTEXITCODE = $answer.Code; $answer.Text }
            # An answer that is a script block does something first: a push from elsewhere, say.
            'run view * --json*' { $answer = Get-Next -Key 'RunView'; if ($answer -is [scriptblock]) { & $answer } else { $answer } }
            'run view * --log-failed' { $fake.FailedLog }
            default { throw "gh $call wasn't expected" }
        }
    }
    # npm and node, for a case with an update to take: npm outdated offers vue until node,
    # standing in for npm-take-updates.mjs, has raised its range.
    function npm {
        $fake.Calls.Add("npm $args")
        $global:LASTEXITCODE = 0
        if ($args[0] -eq 'outdated') {
            $global:LASTEXITCODE = 1
            if (-not $fake.Taken) { $fake.Outdated }
        }
    }
    # Set as an item, since PSScriptAnalyzer takes a function named node for DSC's keyword.
    Set-Item -LiteralPath function:node -Value {
        $fake.Calls.Add("node $args")
        $fake.Taken = $true
        & $fake.TakeUpdate $args[1]
        $global:LASTEXITCODE = 0
    }
    # The "CI runners" task, never this machine's own.
    function Get-ScheduledTask {
        [CmdletBinding()]
        param([string] $TaskName)
        if ($fake.HasRunners -and $TaskName -eq 'CI runners') {
            [pscustomobject]@{ State = 'Ready'; Actions = @([pscustomobject]@{ Arguments = "-Command `"Import-Module '$module'; Start-CiRunner`"" }) }
        }
    }
    function Start-ScheduledTask {
        [CmdletBinding(SupportsShouldProcess)]
        param([string] $TaskName)
        if ($PSCmdlet.ShouldProcess($TaskName, 'Start')) {
            $fake.Calls.Add("Start-ScheduledTask $TaskName")
        }
    }

    # Answers from a list, one a call, the last answer kept for every call after.
    function Get-Next {
        param([string] $Key)
        $list = @($fake[$Key])
        $at = [int]$fake["$Key-at"]
        $fake["$Key-at"] = $at + 1
        $list[[Math]::Min($at, $list.Count - 1)]
    }

    # A bare origin and a clone of it on main, tracking origin/main, holding the files given,
    # with one commit not yet pushed.
    function Initialize-Pushable {
        param([System.Collections.IDictionary] $File = @{})
        $root = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $origin = Join-Path $root 'origin.git'
        Invoke-Checked { git init --quiet --bare -b main $origin }
        $all = [ordered]@{ 'README.md' = "# App`n"; '.gitignore' = "node_modules/`n" }
        foreach ($item in $File.GetEnumerator()) {
            $all[$item.Key] = $item.Value
        }
        $repo = Initialize-ScratchRepo -Path (Join-Path $root "work $([char]0xE9)") -Origin $origin -File $all
        Invoke-Checked { git -C $repo push --quiet -u origin main 2>&1 }
        Add-ScratchFile -Repo $repo -File @{ 'notes.md' = "A change.`n" }
        Invoke-Checked { git -C $repo add -A }
        Invoke-Checked { git -C $repo commit --quiet -m 'A change' }
        [pscustomobject]@{ Repo = $repo; Origin = $origin; Root = $root }
    }

    # A repo with an npm folder whose vue update is in range and whose eslint update is a major.
    function Initialize-WithUpdate {
        $made = Initialize-Pushable -File ([ordered]@{
                'web/package.json'      = '{ "dependencies": { "vue": "^3.4.0", "eslint": "^9.0.0" } }'
                'web/package-lock.json' = "{}`n"
            })
        $null = New-Item -ItemType Directory -Path (Join-Path $made.Repo 'web/node_modules')
        $made
    }

    # Runs the script in this process; returns its exit code, every line it wrote, what it
    # sent to the host, and the error it stopped with.
    function Invoke-Push {
        param([string] $Repo, [hashtable] $Parameters = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $push -Path $Repo @Parameters *>&1 | ForEach-Object { "$_" -split "`r?`n" | Where-Object { $_ } | ForEach-Object { $lines.Add($_) } }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines.ToArray(); Output = ($lines + $fake.Hosted) -join "`n"; Thrown = $thrown }
    }

    # Pushes one more commit to a repo's origin from another clone of it.
    function Push-FromElsewhere {
        param([pscustomobject] $Made)
        $other = Join-Path $Made.Root 'other'
        Invoke-Checked { git clone --quiet $Made.Origin $other 2>&1 }
        Invoke-Checked { git -C $other commit --quiet --allow-empty -m 'Pushed from elsewhere' }
        Invoke-Checked { git -C $other push --quiet 2>&1 }
    }

    # A run as gh run list gives it, and as gh run view gives it.
    $runs = @{ Code = 0; Text = '[{ "databaseId": 11, "workflowName": "CI", "url": "https://github.com/owner/app/actions/runs/11" }]' }
    function Get-View {
        param([string] $Status = 'completed', [string] $Conclusion = 'success', [string] $Job = $Conclusion)
        @{
            status     = $Status
            conclusion = $Conclusion
            jobs       = @(@{ databaseId = 1; name = 'lint'; status = 'completed'; conclusion = $Job; startedAt = '2026-12-01T10:00:00Z'; completedAt = '2026-12-01T10:00:12Z' })
        } | ConvertTo-Json -Depth 4
    }
}

AfterAll {
    Remove-Module CiRunner.StandIn -ErrorAction SilentlyContinue
    Restore-Environment -Saved $saved
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-Push.ps1' {
    BeforeEach {
        $fake.Calls = [System.Collections.Generic.List[string]]::new()
        $fake.Hosted = [System.Collections.Generic.List[string]]::new()
        foreach ($key in @($fake.Keys | Where-Object { $_ -like '*-at' })) {
            $fake.Remove($key)
        }
        $fake.RepoFails = $false
        $fake.Runner = $null
        $fake.HasRunners = $false
        $fake.RunList = @($runs)
        $fake.RunView = @(Get-View)
        $fake.FailedLog = @()
        $fake.Taken = $false
        $fake.Outdated = '{ "vue": { "current": "3.4.0", "wanted": "3.5.13", "latest": "3.5.13" }, "eslint": { "current": "9.0.0", "wanted": "9.0.0", "latest": "10.0.0" } }'
        $fake.TakeUpdate = { param($Dir) Add-ScratchFile -Repo (Get-Location).Path -File @{ "$Dir/package.json" = '{ "dependencies": { "vue": "^3.5.13", "eslint": "^9.0.0" } }'; "$Dir/package-lock.json" = "{ `"lockfileVersion`": 3 }`n" } }
        Remove-Item -LiteralPath $runnerLog -ErrorAction SilentlyContinue
        $fake.Now = [datetime]::new(2026, 12, 1, 10, 0, 0)
        Mock Get-Date { $fake.Now }
        Mock Start-Sleep { $fake.Now = $fake.Now.AddSeconds($Seconds) }
        Mock Out-Host { foreach ($item in @($input) + @($InputObject)) { if ($null -ne $item) { $fake.Hosted.Add("$item") } } }
        Mock Read-Host { throw 'Read-Host was not expected' }
    }

    It 'pushes the branch, holding the alerts first, and follows CI to its pass' {
        $made = Initialize-Pushable
        $run = Invoke-Push -Repo $made.Repo
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Code | Should -Be 0 -Because $run.Output
        "$(git -C $made.Origin rev-parse main)" | Should -Be "$(git -C $made.Repo rev-parse HEAD)"
        $run.Lines | Should -Contain '==> 1 commit(s) to push to origin/main'
        $run.Lines | Should -Contain 'Nothing in range for Dependabot to open.'
        $run.Lines | Should -Contain "owner/app's Dependabot alerts already match its osv-scanner.toml files."
        $run.Lines | Should -Contain '==> Pushing to origin/main...'
        $run.Lines | Should -Contain '  CI: https://github.com/owner/app/actions/runs/11'
        $run.Lines | Should -Contain '  success   lint (12 s)'
        $run.Lines[-1] | Should -Be '==> CI passed.'
        $sha = "$(git -C $made.Repo rev-parse HEAD)"
        $fake.Calls | Should -Contain "gh run list --commit $sha --json databaseId,workflowName,url"
    }

    It 'pushes and returns without following CI with -NoWait' {
        $made = Initialize-Pushable
        $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
        $run.Code | Should -Be 0
        "$(git -C $made.Origin rev-parse main)" | Should -Be "$(git -C $made.Repo rev-parse HEAD)"
        $fake.Calls -join "`n" | Should -Not -BeLikeExactly '*run list*'
    }

    It 'stops on a tree with uncommitted changes' {
        $made = Initialize-Pushable
        Add-ScratchFile -Repo $made.Repo -File @{ 'README.md' = "# Changed`n" }
        $run = Invoke-Push -Repo $made.Repo
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain 'The tree has uncommitted changes. task push pushes commits: commit or stash them first.'
        "$(git -C $made.Origin rev-parse main)" | Should -Not -Be "$(git -C $made.Repo rev-parse HEAD)"
    }

    It 'stops on a branch that tracks no remote branch, naming it whatever the console''s code page' {
        $made = Initialize-Pushable
        Invoke-Checked { git -C $made.Repo switch --quiet -c "feature/r$([char]0xE9)sum$([char]0xE9)" }
        $console = [Console]::OutputEncoding
        if ($IsWindows) {
            [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        }
        try {
            $run = Invoke-Push -Repo $made.Repo
        } finally {
            [Console]::OutputEncoding = $console
        }
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain "feature/r$([char]0xE9)sum$([char]0xE9) tracks no remote branch. Push it once with git push -u."
    }

    It 'names a remote branch with a letter outside ASCII as it is, whatever the console''s code page' {
        $made = Initialize-Pushable
        $branch = "feature/r$([char]0xE9)sum$([char]0xE9)"
        Invoke-Checked { git -C $made.Repo switch --quiet -c $branch }
        Invoke-Checked { git -C $made.Repo push --quiet -u origin $branch 2>&1 }
        Invoke-Checked { git -C $made.Repo commit --quiet --allow-empty -m 'Ahead' }
        $console = [Console]::OutputEncoding
        if ($IsWindows) {
            [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
        }
        try {
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
        } finally {
            [Console]::OutputEncoding = $console
        }
        $run.Lines | Should -Contain "==> 1 commit(s) to push to origin/$branch"
        $run.Lines | Should -Contain "==> Pushing to origin/$branch..."
    }

    It 'stops when git fetch fails' {
        $made = Initialize-Pushable
        Invoke-Checked { git -C $made.Repo remote set-url origin (Join-Path $made.Root 'gone.git') }
        $run = Invoke-Push -Repo $made.Repo
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain 'git fetch failed, so whether origin/main has moved is unknown.'
    }

    It 'stops on a branch behind its remote' {
        $made = Initialize-Pushable
        Push-FromElsewhere -Made $made
        $run = Invoke-Push -Repo $made.Repo
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain 'The branch is 1 commit(s) behind origin/main. Pull first.'
    }

    It 'says there is nothing to push when the remote has every commit' {
        $made = Initialize-Pushable
        Invoke-Checked { git -C $made.Repo push --quiet 2>&1 }
        $run = Invoke-Push -Repo $made.Repo
        $run.Code | Should -Be 0
        $run.Lines | Should -Be 'Nothing to push: origin/main already has every commit.'
        $fake.Calls | Should -HaveCount 0
    }

    It 'stops when git push fails' {
        $made = Initialize-Pushable
        $hook = Join-Path $made.Origin 'hooks/pre-receive'
        [IO.File]::WriteAllText($hook, "#!/bin/sh`necho refused >&2`nexit 1`n")
        if (-not $IsWindows) {
            Invoke-Checked { chmod +x $hook }
        }
        $run = Invoke-Push -Repo $made.Repo
        $run.Code | Should -Be 1
        $run.Lines | Should -Contain 'git push failed.'
    }

    Context 'with updates to take' {
        It 'takes the in-range updates with -Yes, commits them as one chore(deps) commit, and lists the majors after pushing' {
            $made = Initialize-WithUpdate
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ Yes = $true }
            $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Lines | Should -Contain '  npm (web) vue 3.4.0 -> 3.5.13'
            $run.Lines | Should -Contain '==> Committed 1 update(s) as one chore(deps) commit.'
            ((git -C $made.Repo log -1 --format=%B) -join "`n").Trim() | Should -Be "chore(deps): take the in-range updates before pushing`n`n- npm: vue 3.4.0 -> 3.5.13"
            @(git -C $made.Repo show --name-only --format= HEAD | Where-Object { $_ }) | Should -Be @('web/package-lock.json', 'web/package.json')
            "$(git -C $made.Origin rev-parse main)" | Should -Be "$(git -C $made.Repo rev-parse HEAD)"
            $after = @($run.Lines | Select-Object -Skip ([array]::IndexOf($run.Lines, '==> Pushing to origin/main...')))
            $after | Should -Contain 'Majors Dependabot will open one by one (read their breaking changes before taking one):'
            $after | Should -Contain '  npm (web) eslint 9.0.0 -> 10.0.0'
        }

        It 'asks first, and takes them on an empty answer' {
            Mock Read-Host { '' }
            $made = Initialize-WithUpdate
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
            Should -Invoke Read-Host -Times 1 -Exactly -ParameterFilter { $Prompt -eq 'Take these before pushing? [Y/n]' }
            $run.Lines | Should -Contain '==> Committed 1 update(s) as one chore(deps) commit.'
        }

        It 'leaves them on n' {
            Mock Read-Host { 'n' }
            $made = Initialize-WithUpdate
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
            $run.Lines | Should -Contain 'Left for now; Dependabot will open them on its next run.'
            "$(git -C $made.Repo log -1 --format=%s)" | Should -Be 'A change'
        }

        It 'leaves them with -SkipUpdates, without asking' {
            $made = Initialize-WithUpdate
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ SkipUpdates = $true; NoWait = $true }
            $run.Lines | Should -Contain 'Left for now; Dependabot will open them on its next run.'
            $fake.Calls -join "`n" | Should -Not -BeLikeExactly '*node*'
        }

        It 'stops with nothing committed when the update changed more than the dependency files' {
            $made = Initialize-WithUpdate
            Add-ScratchFile -Repo $made.Repo -File @{ 'py/requirements.in' = "flask>=3`n"; 'py/requirements.txt' = "flask==3.0.0`n" }
            Invoke-Checked { git -C $made.Repo add -A }
            Invoke-Checked { git -C $made.Repo commit --quiet -m 'Python' }
            $fake.TakeUpdate = { param($Dir) Add-ScratchFile -Repo (Get-Location).Path -File @{ "$Dir/package.json" = '{}'; 'py/requirements.in' = "flask>=3.1`n"; 'notes.txt' = "a note`n"; 'web/src/app.ts' = "x`n" } }
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ Yes = $true }
            $run.Code | Should -Be 1
            $run.Lines | Should -Contain 'Besides the dependency files, these changed while updating; look at them before pushing: notes.txt, web/src/. Nothing was committed.'
            "$(git -C $made.Repo log -1 --format=%s)" | Should -Be 'Python'
        }

        It 'says when no update could be taken' {
            $made = Initialize-WithUpdate
            $fake.TakeUpdate = {}
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ Yes = $true; NoWait = $true }
            $run.Lines | Should -Contain 'Nothing changed: no update could be taken.'
            "$(git -C $made.Repo log -1 --format=%s)" | Should -Be 'A change'
        }

        It 'hints at reverting the chore(deps) commit when CI then fails' {
            $made = Initialize-WithUpdate
            $fake.RunView = @(Get-View -Conclusion 'failure')
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ Yes = $true }
            $run.Code | Should -Be 1
            $run.Lines | Should -Contain 'CI failed on the pushed commit. If the chore(deps) commit is the cause, git revert it and push.'
        }
    }

    It 'warns and pushes on when the alerts can''t be held' {
        $fake.RepoFails = $true
        $made = Initialize-Pushable
        $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
        $run.Code | Should -Be 0
        $run.Lines | Should -Contain "Dependabot's alerts weren't brought in line: gh can't find this folder's repo on GitHub: gh: not a GitHub repo"
        "$(git -C $made.Origin rev-parse main)" | Should -Be "$(git -C $made.Repo rev-parse HEAD)"
    }

    It 'warns when CI_RUNNER sends the jobs to runners this machine doesn''t have' {
        $fake.Runner = 'self-hosted'
        $made = Initialize-Pushable
        $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
        $run.Lines | Should -Contain "CI_RUNNER sends this repo's jobs to the 'self-hosted' runners, which this machine doesn't have; they queue until those runners are started."
        $fake.Calls | Should -Not -Contain 'Start-ScheduledTask CI runners'
    }

    It 'starts this machine''s runners when CI_RUNNER sends the jobs to them' {
        $fake.Runner = 'self-hosted'
        $fake.HasRunners = $true
        $made = Initialize-Pushable
        $run = Invoke-Push -Repo $made.Repo -Parameters @{ NoWait = $true }
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $run.Lines | Should -Contain "==> Making sure the 'self-hosted' runners are up..."
        $fake.Calls | Should -Contain 'Start-ScheduledTask CI runners'
        Get-Content -LiteralPath $runnerLog | Should -Be @('Wait-CiRunner', 'Get-CiRunnerStatus')
    }

    Context 'following CI' {
        It 'fails when a run fails, printing its failed steps'' log' {
            $fake.RunView = @(Get-View -Conclusion 'failure')
            $fake.FailedLog = @('lint  Run eslint  error  boom')
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo
            $run.Code | Should -Be 1
            $run.Lines | Should -Contain '  failure   lint (12 s)'
            $run.Lines | Should -Contain 'CI failed (failure): https://github.com/owner/app/actions/runs/11'
            $fake.Hosted | Should -Contain 'lint  Run eslint  error  boom'
            $run.Lines | Should -Contain 'CI failed on the pushed commit.'
        }

        It 'says a canceled run was replaced, not failed, once a newer push has moved the branch' {
            $made = Initialize-Pushable
            $fake.RunView = { Push-FromElsewhere -Made $made; Get-View -Conclusion 'cancelled' }
            $run = Invoke-Push -Repo $made.Repo
            $run.Thrown | Should -BeNullOrEmpty
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Lines[-1] | Should -Be 'CI was replaced: a newer push to origin/main canceled this run, and its own run checks these commits too.'
            $run.Output | Should -Not -BeLikeExactly '*CI failed*'
            $run.Output | Should -Not -BeLikeExactly '*CI passed*'
        }

        It 'fails on a canceled run when the branch has not moved' {
            $fake.RunView = @(Get-View -Conclusion 'cancelled')
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo
            $run.Code | Should -Be 1
            $run.Lines | Should -Contain 'CI failed (cancelled): https://github.com/owner/app/actions/runs/11'
        }

        It 'fails on a replaced run whose job had failed before it was canceled' {
            $made = Initialize-Pushable
            $fake.RunView = { Push-FromElsewhere -Made $made; Get-View -Conclusion 'cancelled' -Job 'failure' }
            $run = Invoke-Push -Repo $made.Repo
            $run.Code | Should -Be 1
            $run.Lines | Should -Contain '  failure   lint (12 s)'
            $run.Lines | Should -Contain 'CI failed on the pushed commit.'
        }

        It 'follows every run the push started, a second one listed a moment later included' {
            $both = '[{ "databaseId": 11, "workflowName": "CI", "url": "https://github.com/owner/app/actions/runs/11" }, { "databaseId": 12, "workflowName": "Docs", "url": "https://github.com/owner/app/actions/runs/12" }]'
            $fake.RunList = @($runs, @{ Code = 0; Text = $both })
            $fake.RunView = @((Get-View -Status 'in_progress' -Conclusion ''), (Get-View), (Get-View -Conclusion 'skipped'))
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo
            $run.Code | Should -Be 0 -Because $run.Output
            $run.Lines | Should -Contain '  Docs: https://github.com/owner/app/actions/runs/12'
            $run.Lines[-1] | Should -Be '==> CI passed.'
        }

        It 'says no run started when the push started none' {
            $fake.RunList = @(@{ Code = 0; Text = '[]' })
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo
            $run.Code | Should -Be 0
            $sha = "$(git -C $made.Repo rev-parse HEAD)".Substring(0, 7)
            $run.Lines | Should -Contain "No workflow run started for $sha; nothing to follow."
        }

        It 'says CI''s verdict is unknown when gh can''t list the runs' {
            $fake.RunList = @(@{ Code = 1; Text = 'HTTP 502: Bad Gateway' })
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo
            $run.Thrown | Should -BeNullOrEmpty
            $sha = "$(git -C $made.Repo rev-parse HEAD)".Substring(0, 7)
            $run.Lines[-1] | Should -Be "gh couldn't list the workflow runs for $sha (HTTP 502: Bad Gateway); CI's verdict is unknown."
            $run.Output | Should -Not -BeLikeExactly '*CI failed*'
        }

        It 'leaves CI to finish when it is still going after -WaitMinutes' {
            $fake.RunView = @(Get-View -Status 'in_progress' -Conclusion '')
            $made = Initialize-Pushable
            $run = Invoke-Push -Repo $made.Repo -Parameters @{ WaitMinutes = 1 }
            $run.Code | Should -Be 0
            $run.Lines[-1] | Should -Be 'CI is still going after 1 minutes; it finishes on its own.'
        }
    }
}
