#Requires -Version 7.4
<#
.SYNOPSIS
What the scripts share about versions: comparing two, reading an npm range, and the shared
workflow refs (`uses: jwill89/shared-tooling/.github/workflows/<file>@<tag>`) that name a
release.
#>

$ErrorActionPreference = 'Stop'

# A shared workflow call, on a line of its own: a commented-out example doesn't match.
$script:workflowRefPattern = '(?m)^(?<call>[ \t]*uses:[ \t]*jwill89/shared-tooling/\.github/workflows/(?<workflow>[\w.-]+\.ya?ml))@(?<ref>[\w./-]+)'

function Get-VersionPart {
    <#
    .SYNOPSIS
    The major, minor and patch numbers of a version, 0 for one not given: 'v0.58.1-0.2026'
    and '1.2' alike; $null when it holds no number.
    #>
    [CmdletBinding()]
    [OutputType([System.Array])]
    param([string]$Value)
    $match = [regex]::Match($Value, '(\d+)(?:\.(\d+))?(?:\.(\d+))?')
    if (-not $match.Success) {
        return $null
    }
    , @(1..3 | ForEach-Object { if ($match.Groups[$_].Success) { [int]$match.Groups[$_].Value } else { 0 } })
}

function Get-UpdateKind {
    <#
    .SYNOPSIS
    What moving from one version to another is: major, minor or patch, or dev for a branch
    such as dev-latest. Two versions it can't read count as a major.
    #>
    [CmdletBinding()]
    [OutputType([string])]
    param([string]$From, [string]$To)
    if ($From -like 'dev-*' -or $To -like 'dev-*') {
        return 'dev'
    }
    $a = Get-VersionPart $From
    $b = Get-VersionPart $To
    if (-not $a -or -not $b -or $a[0] -ne $b[0]) {
        return 'major'
    }
    if ($a[1] -ne $b[1]) {
        return 'minor'
    }
    'patch'
}

function Test-NewerVersion {
    <#
    .SYNOPSIS
    Whether $Candidate is a later version than $Than, prereleases ordered as SemVer orders
    them; versions SemVer can't read are compared by their first three numbers.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Candidate, [string]$Than)
    $a = $null
    $b = $null
    if ([System.Management.Automation.SemanticVersion]::TryParse(($Candidate -replace '^[v=]'), [ref]$a) -and
        [System.Management.Automation.SemanticVersion]::TryParse(($Than -replace '^[v=]'), [ref]$b)) {
        return $a -gt $b
    }
    $x = Get-VersionPart $Candidate
    $y = Get-VersionPart $Than
    if (-not $x -or -not $y) {
        return $Candidate -ne $Than
    }
    foreach ($i in 0..2) {
        if ($x[$i] -ne $y[$i]) {
            return $x[$i] -gt $y[$i]
        }
    }
    $false
}

function Test-VersionRange {
    <#
    .SYNOPSIS
    Whether a version, such as 17.16.0, is in an npm range, such as ^18.0.0, ~6.0.3,
    >=1.2 <2, 1.x or `a || b`.

    .DESCRIPTION
    A prerelease is ordered as SemVer orders it, without npm's extra rule that keeps
    prereleases out of most ranges. Throws on a comparator it can't read.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param([string]$Version, [string]$Range)

    $have = [semver]($Version -replace '^[v=]')
    foreach ($set in $Range -split '\|\|') {
        # `1.2 - 2` is `>=1.2 <=2`, and `>= 1.2` is `>=1.2`.
        $set = $set.Trim() -replace '^(\S+)\s+-\s+(\S+)$', '>=$1 <=$2' -replace '(<=|>=|<|>|=|\^|~>?)\s+', '$1'
        $unmet = @($set -split '\s+' | Where-Object { $_ -and -not (Test-VersionComparator -Have $have -Comparator $_) })
        if ($unmet.Count -eq 0) {
            return $true
        }
    }
    $false
}

# One comparator of a range: ^1.2.3, ~1.2, >1, <=2.0, 1.x, 1.2.3 or *.
function Test-VersionComparator {
    param([semver]$Have, [string]$Comparator)

    if ($Comparator -notmatch '^(?<op><=|>=|<|>|=|\^|~>?)?v?(?<ver>(?:\d+|[xX*])(?:\.(?:\d+|[xX*])){0,2}(?<pre>[-+][\w.+-]+)?)?$') {
        throw "Can't read '$Comparator' as a version range."
    }
    $op = [string]$Matches.op
    $pre = [string]$Matches.pre
    # The numbers given, up to the first x or the end: 1.2.x gives 1 and 2.
    $parts = @()
    foreach ($part in ([string]$Matches.ver -replace '[-+].*') -split '\.') {
        if ($part -notmatch '^\d+$') {
            break
        }
        $parts += [int]$part
    }
    if ($parts.Count -eq 0) {
        # *, x or a bare operator.
        return $op -notin '<', '>'
    }
    $major = $parts[0]
    $minor = $parts.Count -gt 1 ? $parts[1] : 0
    $patch = $parts.Count -gt 2 ? $parts[2] : 0
    $low = [semver]("$major.$minor.$patch" + ($parts.Count -eq 3 ? $pre : ''))
    # Where a partial version ends: 1.2 before 1.3.0, 1 before 2.0.0.
    $past = switch ($parts.Count) {
        1 { [semver]"$($major + 1).0.0" }
        2 { [semver]"$major.$($minor + 1).0" }
    }
    switch -Regex ($op) {
        '^>$' { return $past ? $Have -ge $past : $Have -gt $low }
        '^>=$' { return $Have -ge $low }
        '^<$' { return $Have -lt $low }
        '^<=$' { return $past ? $Have -lt $past : $Have -le $low }
        '^\^$' {
            $past = if ($major -gt 0 -or $parts.Count -eq 1) {
                "$($major + 1).0.0"
            } elseif ($minor -gt 0 -or $parts.Count -eq 2) {
                "0.$($minor + 1).0"
            } else {
                "0.0.$($patch + 1)"
            }
        }
        '^~' { $past = $parts.Count -eq 1 ? "$($major + 1).0.0" : "$major.$($minor + 1).0" }
        '^=?$' {
            if (-not $past) {
                return $Have -eq $low
            }
        }
    }
    $Have -ge $low -and $Have -lt [semver]$past
}

function Get-SharedWorkflowRef {
    <#
    .SYNOPSIS
    Every shared workflow call in a folder's workflows: the file's name and full path, the
    line, the workflow called and the ref it names.

    .PARAMETER Path
    The workflows folder, such as .github/workflows; nothing when it doesn't exist.
    #>
    [CmdletBinding()]
    param([Parameter(Mandatory)] [string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    foreach ($file in Get-ChildItem -LiteralPath $Path -File -Include '*.yml', '*.yaml' -Recurse) {
        $text = Get-Content -Raw -LiteralPath $file.FullName
        foreach ($match in [regex]::Matches("$text", $script:workflowRefPattern)) {
            [pscustomobject]@{
                File     = $file.Name
                FullName = $file.FullName
                Line     = ([regex]::Matches($text.Substring(0, $match.Index), "`n")).Count + 1
                Workflow = $match.Groups['workflow'].Value
                Ref      = $match.Groups['ref'].Value
            }
        }
    }
}

function Set-SharedWorkflowRef {
    <#
    .SYNOPSIS
    Points every shared workflow call in a folder's workflows at a tag, and returns the name
    of each file it changed.

    .PARAMETER Path
    The workflows folder, such as .github/workflows; nothing changes when it doesn't exist.

    .PARAMETER Tag
    The release's tag, such as v1.1.0.
    #>
    [CmdletBinding(SupportsShouldProcess)]
    param(
        [Parameter(Mandatory)] [string]$Path,
        [Parameter(Mandatory)] [ValidatePattern('^v\d+\.\d+\.\d+$')] [string]$Tag
    )
    if (-not (Test-Path -LiteralPath $Path)) {
        return
    }
    foreach ($file in Get-ChildItem -LiteralPath $Path -File -Include '*.yml', '*.yaml' -Recurse) {
        $text = Get-Content -Raw -LiteralPath $file.FullName
        $updated = [regex]::Replace("$text", $script:workflowRefPattern, "`${call}@$Tag")
        if ($updated -ne $text -and $PSCmdlet.ShouldProcess($file.FullName, "Point the shared workflow calls at $Tag")) {
            [IO.File]::WriteAllText($file.FullName, $updated)
            $file.Name
        }
    }
}

Export-ModuleMember -Function Get-VersionPart, Get-UpdateKind, Test-NewerVersion, Test-VersionRange, Get-SharedWorkflowRef, Set-SharedWorkflowRef
