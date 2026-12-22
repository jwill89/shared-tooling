#!/usr/bin/env pwsh
#Requires -Version 7.4

<#
.SYNOPSIS
    Fails when the project's API could send a visitor a field that openapi.public.txt doesn't list.

.DESCRIPTION
    openapi.public.txt, at the root of the project, lists every field a visitor who isn't
    signed in can be sent. It is worked out from the project's openapi.json: the schemas in
    the answers of every operation that asks for no sign-in (its security is missing or
    empty, or lets a caller through with none), and every schema those hold. A field added
    to one of them, or an answer that starts to use another schema, fails here until the
    list is written again (-Update), so a private field reaches visitors only by a change to
    the list that shows in the diff.

    Each line is a schema and a field, Board.name, with [] for an array's items and * for a
    map's values. A schema written in place, with no name, goes by its operation: GET /boards
    (200).name. "(any)" after a field marks one whose schema doesn't say what it holds, so
    the list can't either.

    A note after a field, starting with " # ", is kept when the list is written again: what
    limits who is sent it, say.

    The spec is the one openapi.json the project tracks outside its tests' folders, unless
    -Spec names it. A project with none has nothing to check.

    The shared docs.yml workflow runs this, as `task shared:docs:check` does.

.PARAMETER Path
    The project. Defaults to the current folder.

.PARAMETER Spec
    The OpenAPI document, relative to the project, when it tracks several.

.PARAMETER Update
    Write openapi.public.txt instead of checking it.

.EXAMPLE
    pwsh shared/repo/Test-PublicField.ps1

.EXAMPLE
    task shared:api:public -- -Update
#>
[CmdletBinding()]
param(
    [string] $Path = '.',
    [string] $Spec,
    [switch] $Update
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

Import-Module (Join-Path $PSScriptRoot 'Utf8Output.psm1') -Force

$listName = 'openapi.public.txt'
$header = @(
    '# Every field a visitor who isn''t signed in can be sent, from the API''s OpenAPI document.'
    '# `task shared:api:public` fails when the two differ, and with `-- -Update` writes this file.'
    '# Before adding a field here, make sure anyone at all may see it.'
)

# Adds to $script:fields each field the schema can hold, under the name given: a component's
# own for one it refers to, whose fields are read once.
function Add-Field {
    param([object] $Schema, [string] $Name, [string] $Prefix = '')
    if ($Schema -isnot [System.Collections.IDictionary]) {
        return
    }
    if ($Schema.Contains('$ref')) {
        $component = ($Schema['$ref'] -split '/')[-1]
        if ($script:seen.Add($component)) {
            $target = $document['components']?['schemas']?[$component]
            if ($null -eq $target) {
                throw "$specName refers to a schema it doesn't hold: $component."
            }
            Add-Field -Schema $target -Name $component
        }
        return
    }
    $parts = @(foreach ($key in 'allOf', 'anyOf', 'oneOf') { $Schema[$key] })
    foreach ($part in $parts) {
        Add-Field -Schema $part -Name $Name -Prefix $Prefix
    }
    foreach ($property in @($Schema['properties']?.GetEnumerator())) {
        # The address of the answer's own schema, which huma adds to each one.
        if ($null -eq $property -or $property.Key -eq '$schema') {
            continue
        }
        $field = "$Prefix.$($property.Key)"
        $any = if (Test-Untyped -Schema $property.Value) { ' (any)' }
        $null = $script:fields.Add("$Name$field$any")
        Add-Field -Schema $property.Value -Name $Name -Prefix $field
    }
    if ($Schema.Contains('items')) {
        Add-Field -Schema $Schema['items'] -Name $Name -Prefix "$Prefix[]"
    }
    $values = $Schema['additionalProperties']
    if ($values -is [System.Collections.IDictionary] -or $values -eq $true) {
        $any = if ($values -eq $true -or (Test-Untyped -Schema $values)) { ' (any)' }
        $null = $script:fields.Add("$Name$Prefix.*$any")
        Add-Field -Schema $values -Name $Name -Prefix "$Prefix.*"
    }
}

# Whether a schema leaves what it holds unsaid.
function Test-Untyped {
    param([object] $Schema)
    if ($Schema -isnot [System.Collections.IDictionary]) {
        return $true
    }
    $says = 'type', '$ref', 'allOf', 'anyOf', 'oneOf', 'enum', 'const', 'properties', 'items'
    if (-not ($says | Where-Object { $Schema.Contains($_) })) {
        return $true
    }
    $Schema['type'] -eq 'object' -and -not ($says + 'additionalProperties' | Where-Object { $_ -ne 'type' -and $Schema.Contains($_) })
}

# Whether an operation answers a caller who sends no credentials.
function Test-Open {
    param([System.Collections.IDictionary] $Operation)
    $security = if ($Operation.Contains('security')) { $Operation['security'] } else { $document['security'] }
    -not @($security).Where({ $null -ne $_ }) -or @($security).Where({ $_.Count -eq 0 })
}

$project = (Resolve-Path -LiteralPath $Path).ProviderPath
$listPath = Join-Path $project $listName
if ($Spec) {
    $specs = @($Spec)
} else {
    $tracked = @(Invoke-Utf8Output -ArgumentList $project -ScriptBlock { param($Folder) git -C $Folder -c core.quotePath=false ls-files })
    if ($LASTEXITCODE -ne 0) {
        throw "git couldn't list the files of $project."
    }
    $specs = @($tracked | Where-Object { $_ -match '(^|/)openapi\.json$' -and $_ -notmatch '(^|/)(tests?|fixtures|testdata)/' })
}
if (-not $specs) {
    if (Test-Path -LiteralPath $listPath) {
        Write-Output "$listName is here, but the project tracks no openapi.json for it to describe."
        exit 1
    }
    Write-Output 'The project tracks no openapi.json, so there is no API to check.'
    exit 0
}
if ($specs.Count -gt 1) {
    throw "The project tracks several OpenAPI documents, so name the API's with -Spec: $($specs -join ', ')."
}
$specName = $specs[0]
$document = Get-Content -LiteralPath (Join-Path $project $specName) -Raw | ConvertFrom-Json -AsHashtable -Depth 100

$script:fields = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$script:seen = [System.Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
$open = 0
foreach ($route in @($document['paths']?.GetEnumerator())) {
    foreach ($method in 'get', 'put', 'post', 'delete', 'options', 'head', 'patch', 'trace') {
        $operation = $route.Value[$method]
        if ($null -eq $operation -or -not (Test-Open -Operation $operation)) {
            continue
        }
        $open++
        foreach ($answer in @($operation['responses']?.GetEnumerator())) {
            $name = '{0} {1} ({2})' -f $method.ToUpperInvariant(), $route.Key, $answer.Key
            $response = $answer.Value
            if ($response.Contains('$ref')) {
                $response = $document['components']['responses'][($response['$ref'] -split '/')[-1]]
            }
            foreach ($body in @($response['content']?.Values).Where({ $null -ne $_ })) {
                Add-Field -Schema $body['schema'] -Name $name
            }
        }
    }
}
$found = [string[]] @($script:fields)
[Array]::Sort($found, [StringComparer]::Ordinal)

$notes = @{}
$listed = @(if (Test-Path -LiteralPath $listPath) {
        foreach ($line in Get-Content -LiteralPath $listPath) {
            if ($line -match '^(?!#)(?<field>\S.*?)(?<note>\s+# .*)?\s*$') {
                if ($Matches['note']) {
                    $notes[$Matches['field']] = $Matches['note'].Trim()
                }
                $Matches['field']
            }
        }
    })
$counts = "$($found.Count) fields in what $open open operations of $specName answer"

if ($Update) {
    $lines = $header + '' + @($found | ForEach-Object { if ($notes[$_]) { "$_ $($notes[$_])" } else { $_ } })
    [IO.File]::WriteAllText($listPath, ($lines -join "`n") + "`n")
    Write-Output "Wrote ${listName}: $counts."
    exit 0
}
if (-not (Test-Path -LiteralPath $listPath)) {
    Write-Output "The project has no ${listName}, the list of $counts. Write it with -Update (task shared:api:public -- -Update), and read it through."
    exit 1
}
$added = @($found | Where-Object { $_ -cnotin $listed })
$gone = @($listed | Where-Object { $_ -cnotin $found })
if ($added -or $gone) {
    if ($added) {
        Write-Output "A visitor who isn't signed in could now be sent, and $listName doesn't list:"
        $added | ForEach-Object { "  $_" }
    }
    if ($gone) {
        Write-Output "$listName lists, and no visitor is sent any more:"
        $gone | ForEach-Object { "  $_" }
    }
    Write-Output 'If anyone at all may see what is new, write the list again: task shared:api:public -- -Update'
    exit 1
}
Write-Output "Public fields: $counts, each in $listName."
exit 0
