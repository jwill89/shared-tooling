#Requires -Version 7.4
# repo/Version.psm1, imported into this process: reading a version's numbers, the kind of an
# update, which of two versions is newer, whether a version is in an npm range, and the shared
# workflow refs of a scratch workflows folder whose path holds a space and a letter outside
# ASCII, read and pointed at a new tag.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../repo/Version.psm1') -Force
    $scratch = Get-ScratchFolder -Name 'version-test'
    $null = New-Item -ItemType Directory -Path $scratch

    # A workflows folder: two calls and a commented-out one in ci.yml, one in a nested
    # .yaml file, and a file with no shared call.
    function Initialize-Workflow {
        param([string] $Name)
        $folder = Join-Path $scratch $Name
        Add-ScratchFile -Repo $folder -File ([ordered]@{
                'ci.yml'           = @(
                    'jobs:'
                    '  docs:'
                    '    # uses: jwill89/shared-tooling/.github/workflows/docs.yml@v0.9.0'
                    '    uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0'
                    '  go:'
                    '    uses: jwill89/shared-tooling/.github/workflows/go.yml@v1.0.0'
                    '    with:'
                    '      floor: 40'
                ) -join "`n"
                'nested/e2e.yaml'  = "jobs:`n  e2e:`n`tuses: jwill89/shared-tooling/.github/workflows/e2e.yml@main`n"
                'other.yml'        = "jobs:`n  build:`n    uses: actions/checkout@v7`n"
                'notes/readme.txt' = 'uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0'
            })
        $folder
    }
}

AfterAll {
    Remove-Module Version -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-VersionPart' {
    It 'reads <Value> as <Want>' -ForEach @(
        @{ Value = 'v0.58.1-0.2026'; Want = '0 58 1' }
        @{ Value = '1.2'; Want = '1 2 0' }
        @{ Value = '7'; Want = '7 0 0' }
        @{ Value = 'go1.22.3'; Want = '1 22 3' }
    ) {
        $parts = Get-VersionPart $Value
        $parts | Should -HaveCount 3
        "$parts" | Should -Be $Want
    }

    It 'returns nothing for a value with no number' {
        Get-VersionPart 'latest' | Should -BeNullOrEmpty
    }
}

Describe 'Get-UpdateKind' {
    It 'calls <From> to <To> a <Want> update' -ForEach @(
        @{ From = '1.2.3'; To = '1.2.4'; Want = 'patch' }
        @{ From = '1.2.3'; To = '1.3.0'; Want = 'minor' }
        @{ From = '1.2.3'; To = '2.0.0'; Want = 'major' }
        @{ From = 'v0.1.0'; To = 'v0.2.0'; Want = 'minor' }
        @{ From = 'dev-main'; To = '1.0.0'; Want = 'dev' }
        @{ From = '1.0.0'; To = 'dev-latest'; Want = 'dev' }
        @{ From = 'latest'; To = 'next'; Want = 'major' }
    ) {
        Get-UpdateKind $From $To | Should -Be $Want
    }
}

Describe 'Test-NewerVersion' {
    It 'says <Candidate> is newer than <Than>: <Want>' -ForEach @(
        @{ Candidate = '1.10.0'; Than = '1.9.0'; Want = $true }
        @{ Candidate = '1.9.0'; Than = '1.10.0'; Want = $false }
        @{ Candidate = 'v2.0.0'; Than = '2.0.0'; Want = $false }
        @{ Candidate = '=1.2.4'; Than = 'v1.2.3'; Want = $true }
        @{ Candidate = '1.0.0-beta.2'; Than = '1.0.0-beta.1'; Want = $true }
        @{ Candidate = '1.0.0'; Than = '1.0.0-rc.1'; Want = $true }
        @{ Candidate = '1.0.0-rc.1'; Than = '1.0.0'; Want = $false }
        @{ Candidate = '1.2.3.5'; Than = '1.2.3.4'; Want = $false }
        @{ Candidate = '1.3'; Than = '1.2.9.9'; Want = $true }
        @{ Candidate = 'next'; Than = 'latest'; Want = $true }
        @{ Candidate = 'latest'; Than = 'latest'; Want = $false }
    ) {
        Test-NewerVersion $Candidate $Than | Should -Be $Want
    }
}

Describe 'Test-VersionRange' {
    It 'says <Version> is in <Range>: <Want>' -ForEach @(
        @{ Version = '17.16.0'; Range = '^18.0.0'; Want = $false }
        @{ Version = '18.2.0'; Range = '^18.0.0'; Want = $true }
        @{ Version = '19.0.0'; Range = '^18.0.0'; Want = $false }
        @{ Version = '0.2.5'; Range = '^0.2.3'; Want = $true }
        @{ Version = '0.3.0'; Range = '^0.2.3'; Want = $false }
        @{ Version = '0.0.3'; Range = '^0.0.3'; Want = $true }
        @{ Version = '0.0.4'; Range = '^0.0.3'; Want = $false }
        @{ Version = '0.9.0'; Range = '^0'; Want = $true }
        @{ Version = '0.1.5'; Range = '^0.1'; Want = $true }
        @{ Version = '6.0.9'; Range = '~6.0.3'; Want = $true }
        @{ Version = '6.1.0'; Range = '~6.0.3'; Want = $false }
        @{ Version = '1.9.0'; Range = '~1'; Want = $true }
        @{ Version = '2.0.0'; Range = '~>1.2'; Want = $false }
        @{ Version = '1.5.0'; Range = '>=1.2 <2'; Want = $true }
        @{ Version = '2.0.0'; Range = '>=1.2 <2'; Want = $false }
        @{ Version = '1.2.3'; Range = '>= 1.2.3'; Want = $true }
        @{ Version = '1.3.0'; Range = '>1.2'; Want = $true }
        @{ Version = '1.2.9'; Range = '>1.2'; Want = $false }
        @{ Version = '1.2.4'; Range = '>1.2.3'; Want = $true }
        @{ Version = '1.2.9'; Range = '<=1.2'; Want = $true }
        @{ Version = '1.3.0'; Range = '<=1.2'; Want = $false }
        @{ Version = '1.2.3'; Range = '<=1.2.3'; Want = $true }
        @{ Version = '0.9.0'; Range = '<1'; Want = $true }
        @{ Version = '1.0.0'; Range = '<1'; Want = $false }
        @{ Version = '1.9.9'; Range = '1.x'; Want = $true }
        @{ Version = '2.0.0'; Range = '1.x'; Want = $false }
        @{ Version = '1.2.7'; Range = '1.2.X'; Want = $true }
        @{ Version = '3.0.0'; Range = '1 || 3'; Want = $true }
        @{ Version = '2.0.0'; Range = '1 || 3'; Want = $false }
        @{ Version = '1.5.0'; Range = '1.2 - 2'; Want = $true }
        @{ Version = '2.9.0'; Range = '1.2 - 2'; Want = $true }
        @{ Version = '3.0.0'; Range = '1.2 - 2'; Want = $false }
        @{ Version = '1.2.3'; Range = '1.2.3'; Want = $true }
        @{ Version = 'v1.2.3'; Range = '=v1.2.3'; Want = $true }
        @{ Version = '1.2.4'; Range = '=1.2.3'; Want = $false }
        @{ Version = '1.0.0-beta'; Range = '^1.0.0-alpha'; Want = $true }
        @{ Version = '1.0.0-alpha'; Range = '>=1.0.0-beta'; Want = $false }
        @{ Version = '5.0.0'; Range = '*'; Want = $true }
        @{ Version = '5.0.0'; Range = 'x'; Want = $true }
        @{ Version = '5.0.0'; Range = ''; Want = $true }
        @{ Version = '5.0.0'; Range = '<*'; Want = $false }
    ) {
        Test-VersionRange -Version $Version -Range $Range | Should -Be $Want
    }

    It 'throws on a comparator it can''t read' {
        { Test-VersionRange -Version '1.0.0' -Range 'latest' } | Should -Throw "Can't read 'latest' as a version range."
    }
}

Describe 'Get-SharedWorkflowRef' {
    It 'finds each shared workflow call, with its file, line, workflow and ref, and passes over a comment' {
        $folder = Initialize-Workflow -Name 'read'
        $refs = @(Get-SharedWorkflowRef -Path $folder | Sort-Object File, Line)
        $refs | Should -HaveCount 3
        $refs[0].File | Should -Be 'ci.yml'
        $refs[0].FullName | Should -Be (Join-Path $folder 'ci.yml')
        $refs[0].Line | Should -Be 4
        $refs[0].Workflow | Should -Be 'docs.yml'
        $refs[0].Ref | Should -Be 'v1.0.0'
        "$($refs[1].Line) $($refs[1].Workflow) $($refs[1].Ref)" | Should -Be '6 go.yml v1.0.0'
        "$($refs[2].File) $($refs[2].Line) $($refs[2].Workflow) $($refs[2].Ref)" | Should -Be 'e2e.yaml 3 e2e.yml main'
    }

    It 'returns nothing for a folder that isn''t there' {
        Get-SharedWorkflowRef -Path (Join-Path $scratch 'missing') | Should -BeNullOrEmpty
    }
}

Describe 'Set-SharedWorkflowRef' {
    It 'points every call at the tag and returns each file it changed' {
        $folder = Initialize-Workflow -Name 'set'
        $changed = @(Set-SharedWorkflowRef -Path $folder -Tag 'v2.1.0')
        $changed | Sort-Object | Should -Be @('ci.yml', 'e2e.yaml')
        @(Get-SharedWorkflowRef -Path $folder | ForEach-Object Ref | Sort-Object -Unique) | Should -Be 'v2.1.0'
        $text = Get-Content -Raw -LiteralPath (Join-Path $folder 'ci.yml')
        $text | Should -BeLikeExactly '*# uses: jwill89/shared-tooling/.github/workflows/docs.yml@v0.9.0*'
        $text | Should -BeLikeExactly '*      floor: 40'
    }

    It 'leaves a file already on the tag alone, returning nothing for it' {
        $folder = Initialize-Workflow -Name 'current'
        $null = Set-SharedWorkflowRef -Path $folder -Tag 'v2.1.0'
        Set-SharedWorkflowRef -Path $folder -Tag 'v2.1.0' | Should -BeNullOrEmpty
    }

    It 'changes nothing with -WhatIf' {
        $folder = Initialize-Workflow -Name 'whatif'
        $before = Get-Content -Raw -LiteralPath (Join-Path $folder 'ci.yml')
        Set-SharedWorkflowRef -Path $folder -Tag 'v2.1.0' -WhatIf | Should -BeNullOrEmpty
        Get-Content -Raw -LiteralPath (Join-Path $folder 'ci.yml') | Should -BeExactly $before
    }

    It 'does nothing for a folder that isn''t there' {
        Set-SharedWorkflowRef -Path (Join-Path $scratch 'missing') -Tag 'v2.1.0' | Should -BeNullOrEmpty
    }

    It 'refuses a tag that isn''t a release''s' {
        { Set-SharedWorkflowRef -Path $scratch -Tag 'main' } | Should -Throw '*Tag*'
    }
}
