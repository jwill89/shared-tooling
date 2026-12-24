#Requires -Version 7.6
# repo/Invoke-NpmAudit.ps1 on recorded npm audit reports, run in this process. Each case
# writes an osv-scanner.toml, or none, into a scratch folder, its dates set from today, and
# runs the script there on one of the reports in tests/fixtures/npm-audit, each the
# `npm audit --omit=dev --json` output npm wrote:
#
#   picomatch.json          picomatch's ReDoS advisory, high, and the packages flagged only
#                           through it (vue-router through @vue-macros/common and
#                           unplugin-utils, vite through tinyglobby and fdir)
#   picomatch-lodash.json   the same, beside lodash's own high and moderate advisories
#   postcss.json            one package's high and moderate advisories
#   clean.json              nothing found
#   no-lockfile.json        npm's error for a folder with no package-lock.json
#
# Each case checks the script's exit code, or the error it stops with, and the lines it
# printed.

BeforeDiscovery {
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $today = (Get-Date).Date
    $ahead = $today.AddDays(90).ToString('yyyy-MM-dd', $culture)
    $yesterday = $today.AddDays(-1).ToString('yyyy-MM-dd', $culture)
    $todayText = $today.ToString('yyyy-MM-dd', $culture)

    $picomatch = 'GHSA-fc5q-39xc-vjpf'
    $picomatchReason = 'Build tooling only; no picomatch release fixes it yet.'
    $picomatchDependents = '@vue-macros/common, fdir, tinyglobby, unplugin, unplugin-utils, vite, vue-router'

    # One [[IgnoredVulns]] entry as an osv-scanner.toml writes it; no Until leaves out its
    # effectiveUntil.
    function ConvertTo-IgnoredVuln {
        param([string] $Id, [string] $Until, [string] $Reason = 'Build tooling only.')

        $lines = @('[[IgnoredVulns]]', "id = `"$Id`"")
        if ($Until) {
            $lines += "effectiveUntil = $Until"
        }
        $lines += "reason = `"$Reason`""
        ($lines + '') -join "`n"
    }

    # Each case's report, its osv-scanner.toml (none without Toml), the exit code it ends
    # with or, with Stops, that it stops with an error, and what it prints (Has) and
    # doesn't (Lacks).
    $cases = @(
        @{
            Name   = 'an advisory the file lists, with its effectiveUntil ahead, is passed over with its reason'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until $ahead -Reason $picomatchReason
            Exit   = 0
            Has    = @(
                "$picomatch (picomatch, high, until $ahead) has been passed over because: $picomatchReason"
                'No advisory of high severity or above fails the audit.'
            )
            Lacks  = @('Failing the audit')
        }
        @{
            Name   = 'a package flagged only through a passed-over advisory, however far down, is passed over with it'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until $ahead -Reason $picomatchReason
            Exit   = 0
            Has    = @("Flagged only through what is passed over, so passed over too: $picomatchDependents")
        }
        @{
            Name   = 'an entry whose effectiveUntil has passed passes nothing over'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until $yesterday -Reason $picomatchReason
            Exit   = 1
            Has    = @(
                "  $picomatch (picomatch, high): picomatch vulnerable to ReDoS through single-branch repeated extglobs"
                "    Its osv-scanner.toml entry ran out on $yesterday."
                "    Reaching it: $picomatchDependents"
            )
            Lacks  = @('has been passed over')
        }
        @{
            Name   = 'an entry runs out at the start of its effectiveUntil day, as OSV-Scanner''s does'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until $todayText -Reason $picomatchReason
            Exit   = 1
            Has    = @("    Its osv-scanner.toml entry ran out on $todayText.")
        }
        @{
            Name   = 'an entry with no effectiveUntil never runs out'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until '' -Reason $picomatchReason
            Exit   = 0
            Has    = @("$picomatch (picomatch, high) has been passed over because: $picomatchReason")
        }
        @{
            Name   = 'an advisory the file doesn''t list fails, while the one it lists is passed over'
            Report = 'picomatch-lodash.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch -Until $ahead -Reason $picomatchReason
            Exit   = 1
            Has    = @(
                "$picomatch (picomatch, high, until $ahead) has been passed over because: $picomatchReason"
                '  GHSA-35jh-r3h4-6jhm (lodash, high): Command Injection in lodash'
                '  GHSA-r5fr-rjxr-66jc (lodash, high): lodash vulnerable to Code Injection via `_.template` imports key names'
                '2 advisories of high severity or above, in lodash.'
            )
            Lacks  = @("  $picomatch (picomatch, high):")
        }
        @{
            Name   = 'the first entry of an id is the one that counts, as OSV-Scanner keeps it'
            Report = 'picomatch.json'
            Toml   = (ConvertTo-IgnoredVuln -Id $picomatch -Until $yesterday -Reason $picomatchReason) + "`n" + (ConvertTo-IgnoredVuln -Id $picomatch -Until $ahead -Reason 'A later entry.')
            Exit   = 1
            Has    = @("    Its osv-scanner.toml entry ran out on $yesterday.")
            Lacks  = @('A later entry.')
        }
        @{
            Name   = 'an effectiveUntil written in quotes stops the audit, since it would never run out'
            Report = 'picomatch.json'
            Toml   = "[[IgnoredVulns]]`nid = `"$picomatch`"`neffectiveUntil = `"$ahead`"`nreason = `"$picomatchReason`"`n"
            Stops  = $true
            Has    = @("the effectiveUntil of $picomatch isn't a TOML date ($ahead); write it as 2027-02-17, unquoted.")
            Lacks  = @('has been passed over')
        }
        @{
            Name   = 'an id is matched exactly, as OSV-Scanner matches it'
            Report = 'picomatch.json'
            Toml   = ConvertTo-IgnoredVuln -Id $picomatch.ToLowerInvariant() -Until $ahead -Reason $picomatchReason
            Exit   = 1
            Has    = @("  $picomatch (picomatch, high):")
        }
        @{
            Name   = 'an advisory below high fails nothing'
            Report = 'postcss.json'
            Toml   = (ConvertTo-IgnoredVuln -Id 'GHSA-6g55-p6wh-862q' -Until $ahead) + "`n" + (ConvertTo-IgnoredVuln -Id 'GHSA-r28c-9q8g-f849' -Until $ahead)
            Exit   = 0
            Has    = @(
                'Below high severity, so failing nothing:'
                '  GHSA-7fh5-64p2-3v2j (postcss, moderate): PostCSS line return parsing error'
                'No advisory of high severity or above fails the audit.'
            )
        }
        @{
            Name   = 'only [[IgnoredVulns]] entries pass anything over, and another table''s keys stay out of them'
            Report = 'picomatch-lodash.json'
            Toml   = "# A comment, then the entry.`n" + (ConvertTo-IgnoredVuln -Id $picomatch -Until $ahead -Reason $picomatchReason) + "`n[[PackageOverrides]]`nname = `"lodash`"`necosystem = `"npm`"`nignore = true`nreason = `"Another table's reason.`"`n"
            Exit   = 1
            Has    = @(
                "$picomatch (picomatch, high, until $ahead) has been passed over because: $picomatchReason"
                '  GHSA-35jh-r3h4-6jhm (lodash, high): Command Injection in lodash'
            )
            Lacks  = @("Another table's reason.")
        }
        @{
            Name   = 'with no osv-scanner.toml, a high advisory fails, as npm audit --audit-level=high does'
            Report = 'picomatch.json'
            Exit   = 1
            Has    = @(
                "  $picomatch (picomatch, high): picomatch vulnerable to ReDoS through single-branch repeated extglobs"
                '1 advisory of high severity or above, in @vue-macros/common, fdir, picomatch, tinyglobby, unplugin, unplugin-utils, vite, vue-router.'
            )
            Lacks  = @('has been passed over', 'ran out')
        }
        @{
            Name   = 'with no osv-scanner.toml, a report with no advisory passes'
            Report = 'clean.json'
            Exit   = 0
            Has    = @('npm audit found no advisory in the packages that ship.')
        }
        @{
            Name   = 'a report npm couldn''t make stops the script with npm''s message'
            Report = 'no-lockfile.json'
            Stops  = $true
            Has    = @('npm audit made no report: This command requires an existing lockfile. Try creating one first with: npm i --package-lock-only')
        }
    )
}

BeforeAll {
    $audit = Join-Path $PSScriptRoot '../../repo/Invoke-NpmAudit.ps1'
    $fixtures = Join-Path $PSScriptRoot '../fixtures/npm-audit'
    $scratch = Join-Path ([IO.Path]::GetTempPath()) "npm-audit-test-$([guid]::NewGuid().ToString('N'))"
    $null = New-Item -ItemType Directory -Path $scratch
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Invoke-NpmAudit.ps1' {
    It '<Name>' -ForEach $cases {
        $folder = New-Item -ItemType Directory -Path (Join-Path $scratch ([guid]::NewGuid().ToString('N')))
        if ($Toml) {
            Set-Content -LiteralPath (Join-Path $folder 'osv-scanner.toml') -Value $Toml -Encoding utf8NoBOM -NoNewline
        }

        # Every stream as lines, kept as they come so a run that stops still shows what it
        # printed first; the exit code is 0 unless the script exits with another.
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $audit -Path $folder.FullName -ReportFile (Join-Path $fixtures $Report) *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
            $lines.Add($thrown)
        }
        $code = $LASTEXITCODE
        $output = $lines -join "`n"

        if ($Stops) {
            $thrown | Should -Not -BeNullOrEmpty -Because "the script should stop with an error, but it printed:`n$output"
        } else {
            $thrown | Should -BeNullOrEmpty -Because 'the script should finish without an error'
            $code | Should -Be $Exit -Because "it printed:`n$output"
        }
        foreach ($text in @($Has)) {
            $output | Should -BeLikeExactly "*$([WildcardPattern]::Escape($text))*"
        }
        foreach ($text in @($Lacks | Where-Object { $_ })) {
            $output | Should -Not -BeLikeExactly "*$([WildcardPattern]::Escape($text))*"
        }
    }
}
