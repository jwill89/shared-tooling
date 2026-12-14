#Requires -Version 7.4
<#
.SYNOPSIS
Reads the [[IgnoredVulns]] entries of an osv-scanner.toml as OSV-Scanner reads them, for the
scripts that hold npm's audit and Dependabot's alerts to the same file.
#>

$ErrorActionPreference = 'Stop'

# The value of a one-line TOML key: a basic or literal string, or a date or date-time as a
# DateTimeOffset, a date alone taken at midnight local time. Anything else comes back as its
# text, any trailing comment dropped.
function ConvertFrom-TomlValue {
    param([string]$Text)

    if ($Text -match '^"(?<value>(?:[^"\\]|\\.)*)"') {
        return [regex]::Unescape($Matches.value)
    }
    if ($Text -match "^'(?<value>[^']*)'") {
        return $Matches.value
    }
    if ($Text -match '^(?<value>\d{4}-\d{2}-\d{2}(?:[Tt ]\d{2}:\d{2}(?::\d{2}(?:\.\d+)?)?(?:[Zz]|[+-]\d{2}:\d{2})?)?)\s*(?:#.*)?$') {
        return [datetimeoffset]::Parse($Matches.value, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeLocal)
    }
    return ($Text -replace '\s*#.*$', '')
}

function Read-IgnoredVuln {
    <#
    .SYNOPSIS
    The [[IgnoredVulns]] entries of an osv-scanner.toml, in the file's order: each one's Id,
    Until, Reason, and whether it is Active at -Now.

    .DESCRIPTION
    As in OSV-Scanner, an effectiveUntil date with no time runs out at the start of that day,
    local time, and an entry with no effectiveUntil never runs out. ignoreUntil, its older
    name, which OSV-Scanner warns is deprecated, is read the same way, and where an entry has
    both, effectiveUntil decides. Only [[IgnoredVulns]] tables are read: another table's keys
    stay out of them. A date of either name that isn't a TOML date throws, since a quoted
    date would otherwise never run out.

    .PARAMETER File
    The osv-scanner.toml.

    .PARAMETER Now
    The moment each entry is held against; now, by default.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)] [string]$File,
        [datetimeoffset]$Now = [datetimeoffset]::Now
    )

    $entry = $null
    # Whether the entry's effectiveUntil has been read, which an ignoreUntil can't then change.
    $dated = $false
    foreach ($line in Get-Content -LiteralPath $File) {
        $text = $line.Trim()
        # Each table header ends the entry before it; only [[IgnoredVulns]] starts one.
        if ($text.StartsWith('[')) {
            if ($entry) {
                $entry
            }
            $entry = $null
            $dated = $false
            if ($text -match '^\[\[\s*IgnoredVulns\s*\]\]') {
                $entry = [pscustomobject]@{ Id = $null; Until = $null; Reason = ''; Active = $true }
            }
            continue
        }
        if (-not $entry -or $text -notmatch '^(?<key>[A-Za-z]+)\s*=\s*(?<value>.+)$') {
            continue
        }
        $key = $Matches.key
        $value = ConvertFrom-TomlValue $Matches.value
        switch -CaseSensitive ($key) {
            'id' { $entry.Id = [string]$value }
            'reason' { $entry.Reason = [string]$value }
            { $_ -cin 'effectiveUntil', 'ignoreUntil' } {
                if ($value -isnot [datetimeoffset]) {
                    throw "$File`: the $key of $($entry.Id) isn't a TOML date ($value); write it as 2027-02-17, unquoted."
                }
                if ($key -ceq 'effectiveUntil' -or -not $dated) {
                    $entry.Until = $value
                    $entry.Active = $value -gt $Now
                }
                $dated = $dated -or $key -ceq 'effectiveUntil'
            }
        }
    }
    if ($entry) {
        $entry
    }
}

Export-ModuleMember -Function Read-IgnoredVuln
