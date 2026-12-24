#Requires -Version 7.6
# repo/OsvScannerConfig.psm1, imported into this process: Read-IgnoredVuln on osv-scanner.toml
# files written into a scratch folder whose path holds a space and a letter outside ASCII,
# each entry held against a fixed moment so the dates read the same any day.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../repo/OsvScannerConfig.psm1') -Force
    $scratch = Get-ScratchFolder -Name 'osv-config-test'
    $null = New-Item -ItemType Directory -Path $scratch
    $culture = [Globalization.CultureInfo]::InvariantCulture
    # Noon local time on a fixed day, and that day's midnight.
    $now = [datetimeoffset]::new([datetime]::new(2026, 6, 15, 12, 0, 0, [DateTimeKind]::Unspecified), [TimeZoneInfo]::Local.GetUtcOffset([datetime]::new(2026, 6, 15, 12, 0, 0)))

    # Reads the text as an osv-scanner.toml.
    function Read-Toml {
        param([string] $Text, [string] $Name = 'osv-scanner.toml')
        $file = Join-Path $scratch ('{0} {1}' -f [guid]::NewGuid().ToString('N'), $Name)
        [IO.File]::WriteAllText($file, $Text, [Text.UTF8Encoding]::new($false))
        @(Read-IgnoredVuln -File $file -Now $now)
    }
}

AfterAll {
    Remove-Module OsvScannerConfig -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Read-IgnoredVuln' {
    It 'reads each entry''s id, effectiveUntil and reason, in the file''s order' {
        $entries = Read-Toml @'
[[IgnoredVulns]]
id = "GHSA-aaaa-bbbb-cccc"
effectiveUntil = 2026-09-01
reason = "Build tooling only."

[[IgnoredVulns]]
id = "CVE-2026-1234"
reason = 'A literal string, with "quotes" kept.'
'@
        $entries | Should -HaveCount 2
        $entries[0].Id | Should -Be 'GHSA-aaaa-bbbb-cccc'
        $entries[0].Until.ToString('yyyy-MM-dd HH:mm', $culture) | Should -Be '2026-09-01 00:00'
        $entries[0].Reason | Should -Be 'Build tooling only.'
        $entries[1].Id | Should -Be 'CVE-2026-1234'
        $entries[1].Reason | Should -Be 'A literal string, with "quotes" kept.'
    }

    It 'takes a date with no time at midnight, local time' {
        $entry = Read-Toml "[[IgnoredVulns]]`nid = `"GHSA-1`"`neffectiveUntil = 2026-09-01`n"
        $entry[0].Until.Offset | Should -Be ([TimeZoneInfo]::Local.GetUtcOffset([datetime]::new(2026, 9, 1)))
    }

    It 'holds an entry active until its <_>, and runs it out at the start of that day' -ForEach 'effectiveUntil', 'ignoreUntil' {
        $entries = Read-Toml (@(
                "[[IgnoredVulns]]`nid = `"GHSA-tomorrow`"`n$_ = 2026-06-16"
                "[[IgnoredVulns]]`nid = `"GHSA-today`"`n$_ = 2026-06-15"
                "[[IgnoredVulns]]`nid = `"GHSA-yesterday`"`n$_ = 2026-06-14"
            ) -join "`n")
        $entries | ForEach-Object { "$($_.Id) $($_.Active)" } | Should -Be @('GHSA-tomorrow True', 'GHSA-today False', 'GHSA-yesterday False')
    }

    It 'takes effectiveUntil over ignoreUntil where an entry has both, whichever comes first' {
        $entries = Read-Toml (@(
                "[[IgnoredVulns]]`nid = `"GHSA-last`"`nignoreUntil = 2026-09-01`neffectiveUntil = 2026-06-01"
                "[[IgnoredVulns]]`nid = `"GHSA-first`"`neffectiveUntil = 2026-06-01`nignoreUntil = 2026-09-01"
                "[[IgnoredVulns]]`nid = `"GHSA-ahead`"`neffectiveUntil = 2026-09-01`nignoreUntil = 2026-06-01"
                "[[IgnoredVulns]]`nid = `"GHSA-older`"`nignoreUntil = 2026-06-01"
            ) -join "`n")
        $entries | ForEach-Object { "$($_.Id) $($_.Active)" } | Should -Be @('GHSA-last False', 'GHSA-first False', 'GHSA-ahead True', 'GHSA-older False')
    }

    It 'never runs out an entry with no effectiveUntil' {
        $entry = Read-Toml "[[IgnoredVulns]]`nid = `"GHSA-forever`"`n"
        $entry[0].Active | Should -BeTrue
        $entry[0].Until | Should -BeNullOrEmpty
        $entry[0].Reason | Should -Be ''
    }

    It 'reads a date and time with its offset, and a date followed by a comment' {
        $entries = Read-Toml (@(
                "[[IgnoredVulns]]`nid = `"GHSA-offset`"`neffectiveUntil = 2026-06-15T13:00:00+02:00"
                "[[IgnoredVulns]]`nid = `"GHSA-comment`"`neffectiveUntil = 2026-07-01 # look again then"
            ) -join "`n")
        $entries[0].Until.Offset | Should -Be ([timespan]'02:00')
        $entries[0].Active | Should -Be ($entries[0].Until -gt $now)
        $entries[1].Until.ToString('yyyy-MM-dd', $culture) | Should -Be '2026-07-01'
        $entries[1].Active | Should -BeTrue
    }

    It 'unescapes a basic string, and drops a comment after it' {
        $entry = Read-Toml "[[IgnoredVulns]]`nid = `"GHSA-1`"`nreason = `"Caf\u00e9 \`"quoted\`" here`" # not part of it`n"
        $entry[0].Reason | Should -Be "Caf$([char]0xE9) `"quoted`" here"
    }

    It 'reads only [[IgnoredVulns]] tables, so another table''s keys stay out of them' {
        $entries = Read-Toml @'
# Comments and blank lines come first.

[[PackageOverrides]]
name = "lodash"
reason = "Another table's reason."

[[ IgnoredVulns ]]
id = "GHSA-kept"

[[PackageOverrides]]
id = "GHSA-not-an-entry"
reason = "Not this one either."
'@
        $entries | Should -HaveCount 1
        $entries[0].Id | Should -Be 'GHSA-kept'
        $entries[0].Reason | Should -Be ''
    }

    It 'reads keys as case-sensitive, as TOML does' {
        $entry = Read-Toml "[[IgnoredVulns]]`nid = `"GHSA-1`"`nEffectiveUntil = 2020-01-01`nIgnoreUntil = 2020-01-01`nReason = `"Not read.`"`n"
        $entry[0].Active | Should -BeTrue
        $entry[0].Reason | Should -Be ''
    }

    It 'returns nothing for a file with no entries' {
        Read-Toml "# Nothing passed over.`n" | Should -BeNullOrEmpty
    }

    It 'stops on an <_> in quotes, which would never run out, naming the file and the entry' -ForEach 'effectiveUntil', 'ignoreUntil' {
        $file = Join-Path $scratch 'quoted osv-scanner.toml'
        [IO.File]::WriteAllText($file, "[[IgnoredVulns]]`nid = `"GHSA-quoted`"`n$_ = `"2026-09-01`"`n")
        { Read-IgnoredVuln -File $file } | Should -Throw "$file`: the $_ of GHSA-quoted isn't a TOML date (2026-09-01); write it as 2027-02-17, unquoted."
    }

    It 'holds entries against now when no moment is given' {
        $file = Join-Path $scratch 'now osv-scanner.toml'
        [IO.File]::WriteAllText($file, "[[IgnoredVulns]]`nid = `"GHSA-past`"`neffectiveUntil = 2000-01-01`n[[IgnoredVulns]]`nid = `"GHSA-future`"`neffectiveUntil = 2999-01-01`n")
        Read-IgnoredVuln -File $file | ForEach-Object Active | Should -Be @($false, $true)
    }
}
