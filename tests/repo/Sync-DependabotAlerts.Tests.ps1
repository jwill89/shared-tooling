#Requires -Version 7.6
# repo/Sync-DependabotAlerts.ps1, run in this process on a scratch repo whose path holds a
# space and a letter outside ASCII, git reading none of this machine's settings. The repo
# tracks three osv-scanner.toml files: at its root, in web/, and in a folder whose name has a
# letter outside ASCII. gh is a stand-in that answers as GitHub would: the repo's name, its
# alerts as the script's --jq prints them, and each PATCH it is sent, which it records. The
# entries' dates are set from today, so each case reads the same any day.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $sync = Join-Path $PSScriptRoot '../../repo/Sync-DependabotAlerts.ps1'
    $scratch = Get-ScratchFolder -Name 'dependabot-alerts-test'
    $git = Enter-ScratchGit -Folder $scratch
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $ahead = (Get-Date).Date.AddDays(90).ToString('yyyy-MM-dd', $culture)
    $yesterday = (Get-Date).Date.AddDays(-1).ToString('yyyy-MM-dd', $culture)
    $unicode = "Web $([char]0xDC)n$([char]0xEF)"
    $long = 'A reason long enough to need cutting: ' + ('word ' * 70)

    $repo = Initialize-ScratchRepo -Path (Join-Path $scratch 'repo') -File ([ordered]@{
            'osv-scanner.toml'          = @"
[[IgnoredVulns]]
id = "GHSA-root-1"
effectiveUntil = $ahead
reason = "Build tooling only."

[[IgnoredVulns]]
id = "GHSA-root-1"
reason = "A later entry of the same id."

[[IgnoredVulns]]
id = "GHSA-expired"
effectiveUntil = $yesterday
reason = "Ran out."

[[IgnoredVulns]]
id = "GHSA-long"
effectiveUntil = $ahead
reason = "$long"
"@
            'web/osv-scanner.toml'      = "[[IgnoredVulns]]`nid = `"CVE-2026-0002`"`n"
            "$unicode/osv-scanner.toml" = "[[IgnoredVulns]]`nid = `"GHSA-unicode`"`nreason = `"Test tooling.`"`n"
            'package-lock.json'         = "{}`n"
        })

    # An alert as the script's --jq prints it.
    function Get-Alert {
        param([int] $Number, [string] $State = 'open', [string] $Ghsa, [string] $Cve, [string] $Manifest = 'package-lock.json', [string] $Comment)
        [ordered]@{ number = $Number; state = $State; comment = $(if ($Comment) { $Comment } else { $null }); manifest = $Manifest; ghsa = $Ghsa; cve = $(if ($Cve) { $Cve } else { $null }); package = 'pkg' } |
            ConvertTo-Json -Compress
    }

    # What the gh stand-in answers, and each PATCH it was sent.
    $fake = @{}
    function gh {
        $global:LASTEXITCODE = 0
        if ($args[0] -eq 'repo') {
            $global:LASTEXITCODE = $fake.RepoCode
            return $fake.Repo
        }
        if ($args[1] -eq '-X') {
            $fake.Patches.Add(($args[3..($args.Count - 1)] | ForEach-Object { "$_" }) -join ' | ')
            $global:LASTEXITCODE = $fake.PatchCode
            return 'HTTP 422: the patch failed'
        }
        $fake.Listed = $args -join ' '
        $global:LASTEXITCODE = $fake.ListCode
        $fake.Alerts
    }

    # Runs the script in this process on the repo; returns every line it wrote and the error
    # it stopped with.
    function Invoke-Sync {
        param([hashtable] $Parameters = @{})
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        try {
            & $sync -Path $repo @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
        }
        [pscustomobject]@{ Lines = $lines.ToArray(); Output = $lines -join "`n"; Thrown = $thrown }
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Sync-DependabotAlerts.ps1' {
    BeforeEach {
        $fake.Repo = 'owner/app'
        $fake.RepoCode = 0
        $fake.Alerts = @()
        $fake.ListCode = 0
        $fake.PatchCode = 0
        $fake.Listed = $null
        $fake.Patches = [System.Collections.Generic.List[string]]::new()
    }

    It 'lists the repo''s alerts, every page of them' {
        $null = Invoke-Sync
        $fake.Listed | Should -BeLikeExactly 'api repos/owner/app/dependabot/alerts?per_page=100 --paginate --jq *'
    }

    It 'dismisses an open alert an active entry beside its lockfile passes over, with its reason and its date' {
        $fake.Alerts = @(Get-Alert -Number 1 -Ghsa 'GHSA-root-1')
        $run = Invoke-Sync
        $run.Thrown | Should -BeNullOrEmpty -Because $run.Output
        $fake.Patches | Should -Be "repos/owner/app/dependabot/alerts/1 | -f | state=dismissed | -f | dismissed_reason=tolerable_risk | -f | dismissed_comment=osv-scanner.toml: Build tooling only. Looked at again by $ahead."
        $run.Lines | Should -Be 'Dismissed alert #1 (pkg, GHSA-root-1, package-lock.json), which osv-scanner.toml passes over.'
    }

    It 'matches an alert by its CVE when the file names that, and says the entry gave no reason' {
        $fake.Alerts = @(Get-Alert -Number 2 -Ghsa 'GHSA-other' -Cve 'CVE-2026-0002' -Manifest 'web/package-lock.json')
        $null = Invoke-Sync
        $fake.Patches | Should -Be 'repos/owner/app/dependabot/alerts/2 | -f | state=dismissed | -f | dismissed_reason=tolerable_risk | -f | dismissed_comment=osv-scanner.toml: Passed over in osv-scanner.toml.'
    }

    It 'holds an alert in a folder with a letter outside ASCII to the file beside its lockfile' {
        $fake.Alerts = @(Get-Alert -Number 8 -Ghsa 'GHSA-unicode' -Manifest "$unicode/package-lock.json")
        $null = Invoke-Sync
        $fake.Patches | Should -BeLikeExactly 'repos/owner/app/dependabot/alerts/8 | *dismissed_comment=osv-scanner.toml: Test tooling.'
    }

    It 'cuts a long reason so the comment fits GitHub''s 280 characters' {
        $fake.Alerts = @(Get-Alert -Number 9 -Ghsa 'GHSA-long')
        $null = Invoke-Sync
        $comment = ($fake.Patches[0] -split ' \| ')[-1] -replace '^dismissed_comment=', ''
        $comment.Length | Should -Be 280
        $comment | Should -BeLikeExactly "osv-scanner.toml: A reason long enough to need cutting: word*... Looked at again by $ahead."
    }

    It 'leaves an alert alone when only another folder''s file names it, or its entry has run out' {
        $fake.Alerts = @(
            (Get-Alert -Number 3 -Ghsa 'GHSA-root-1' -Manifest 'web/package-lock.json')
            (Get-Alert -Number 7 -Ghsa 'GHSA-expired')
        )
        $run = Invoke-Sync
        $fake.Patches | Should -HaveCount 0
        $run.Lines | Should -Be "owner/app's Dependabot alerts already match its osv-scanner.toml files."
    }

    It 'opens again an alert it dismissed whose entry has gone or run out' {
        $fake.Alerts = @(
            (Get-Alert -Number 4 -State 'dismissed' -Ghsa 'GHSA-gone' -Comment 'osv-scanner.toml: An old reason.')
            (Get-Alert -Number 5 -State 'dismissed' -Ghsa 'GHSA-expired' -Comment 'osv-scanner.toml: Ran out.')
        )
        $run = Invoke-Sync
        $fake.Patches | Should -Be @('repos/owner/app/dependabot/alerts/4 | -f | state=open', 'repos/owner/app/dependabot/alerts/5 | -f | state=open')
        $run.Lines | Should -Be @(
            'Opened alert #4 (pkg, GHSA-gone, package-lock.json) again: its osv-scanner.toml entry has gone or run out.'
            'Opened alert #5 (pkg, GHSA-expired, package-lock.json) again: its osv-scanner.toml entry has gone or run out.'
        )
    }

    It 'leaves an alert dismissed by hand, or one its entry still passes over, as it is' {
        $fake.Alerts = @(
            (Get-Alert -Number 6 -State 'dismissed' -Ghsa 'GHSA-gone' -Comment 'Not used in production.')
            (Get-Alert -Number 10 -State 'dismissed' -Ghsa 'GHSA-root-1' -Comment 'osv-scanner.toml: Build tooling only.')
            (Get-Alert -Number 11 -State 'fixed' -Ghsa 'GHSA-root-1')
        )
        $null = Invoke-Sync
        $fake.Patches | Should -HaveCount 0
    }

    It 'changes nothing with -WhatIf' {
        $fake.Alerts = @((Get-Alert -Number 1 -Ghsa 'GHSA-root-1'), (Get-Alert -Number 4 -State 'dismissed' -Ghsa 'GHSA-gone' -Comment 'osv-scanner.toml: x'))
        $run = Invoke-Sync -Parameters @{ WhatIf = $true }
        $fake.Patches | Should -HaveCount 0
        $run.Output | Should -Not -BeLikeExactly '*Dismissed*'
        $run.Output | Should -Not -BeLikeExactly '*already match*'
    }

    It 'says so when the repo has Dependabot alerts turned off' {
        $fake.ListCode = 1
        $fake.Alerts = 'gh: Dependabot alerts are disabled for this repository. (HTTP 403)'
        $run = Invoke-Sync
        $run.Thrown | Should -BeNullOrEmpty
        $run.Lines | Should -Be 'Dependabot alerts are off for owner/app; there are none to hold to osv-scanner.toml.'
    }

    It 'stops when the alerts can''t be listed' {
        $fake.ListCode = 1
        $fake.Alerts = 'gh: Not Found (HTTP 404)'
        (Invoke-Sync).Thrown | Should -BeExactly "Couldn't list owner/app's Dependabot alerts: gh: Not Found (HTTP 404)"
    }

    It 'stops when gh can''t find the repo' {
        $fake.RepoCode = 1
        $fake.Repo = 'none of the git remotes configured for this repository point to a known GitHub host'
        (Invoke-Sync).Thrown | Should -BeExactly "gh can't find this folder's repo on GitHub: none of the git remotes configured for this repository point to a known GitHub host"
    }

    It 'stops when a dismissal fails, naming the alert' {
        $fake.PatchCode = 1
        $fake.Alerts = @(Get-Alert -Number 1 -Ghsa 'GHSA-root-1')
        (Invoke-Sync).Thrown | Should -BeExactly "Couldn't dismiss alert #1 (pkg, GHSA-root-1, package-lock.json): HTTP 422: the patch failed"
    }

    It 'stops when opening an alert again fails, naming the alert' {
        $fake.PatchCode = 1
        $fake.Alerts = @(Get-Alert -Number 4 -State 'dismissed' -Ghsa 'GHSA-gone' -Comment 'osv-scanner.toml: x')
        (Invoke-Sync).Thrown | Should -BeExactly "Couldn't open alert #4 (pkg, GHSA-gone, package-lock.json) again: HTTP 422: the patch failed"
    }
}
