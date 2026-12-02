#Requires -Version 7.4
# ci/CiReport.psm1, imported into this process. Get-CiFinding reads lines each shared stack's
# tools print, as they print them, against a scratch repo of the files they name, in a folder
# whose path holds a letter outside ASCII but no space: a tool's location is read up to the
# first space, and a runner's workspace has none. The rest are checked on values made up
# here. GitHub's API is faked at Invoke-RestMethod, inside the module.

BeforeDiscovery {
    $esc = [char]27
    # Each tool's lines and the finding they should give: File, Line, Column, Severity,
    # Rule, Message and Annotated, an absent one $null (or $false for Annotated). {root} is
    # the scratch repo's root, filled in by the test.
    $findingCases = @(
        @{
            Name = 'a workflow command a tool wrote, its properties and message decoded'
            Line = @('::error file=src/app.ts,line=3,col=5,title=a%3Ab%2Cc::first%0Asecond 100%25')
            Want = @{ File = 'src/app.ts'; Line = 3; Column = 5; Severity = 'error'; Rule = 'a:b,c'; Message = "first`nsecond 100%"; Annotated = $true }
        }
        @{
            Name = 'a workflow command naming a file not there yet, trusted as the tool''s own repo path'
            Line = @('::warning file=./gen/missing.py,line=7::Generated file is stale')
            Want = @{ File = 'gen/missing.py'; Line = 7; Severity = 'warning'; Message = 'Generated file is stale'; Annotated = $true }
        }
        @{
            Name = 'a notice workflow command'
            Line = @('::notice file=src/app.ts::Consider this')
            Want = @{ File = 'src/app.ts'; Severity = 'notice'; Message = 'Consider this'; Annotated = $true }
        }
        @{
            Name = 'a Playwright test''s location between arrows'
            Line = @("  1) [chromium] $([char]0x203A) e2e/home.spec.ts:12:5 $([char]0x203A) home page shows the list $([string][char]0x2500 * 8)")
            Want = @{ File = 'e2e/home.spec.ts'; Line = 12; Column = 5; Severity = 'error'; Message = 'home page shows the list' }
        }
        @{
            Name = 'a PHP CS Fixer file and its rules'
            Line = @('   1) src/Foo.php (braces, no_unused_imports)')
            Want = @{ File = 'src/Foo.php'; Severity = 'error'; Rule = 'braces, no_unused_imports'; Message = 'The code style fixer would change this file.' }
        }
        @{
            Name = 'a PHPUnit failure, its message, then its location'
            Line = @('1) Tests\Unit\FooTest::testBar', 'Failed asserting that false is true.', '', '{root}/tests/Unit/FooTest.php:42')
            Want = @{ File = 'tests/Unit/FooTest.php'; Line = 42; Severity = 'error'; Message = 'Tests\Unit\FooTest::testBar: Failed asserting that false is true.' }
        }
        @{
            Name = 'a Vitest failure, its error, then its location'
            Line = @(' FAIL  src/__tests__/app.spec.ts > App > renders', 'AssertionError: expected 1 to be 2', " $([char]0x276F) src/__tests__/app.spec.ts:10:5")
            Want = @{ File = 'src/__tests__/app.spec.ts'; Line = 10; Column = 5; Severity = 'error'; Message = 'src/__tests__/app.spec.ts > App > renders: AssertionError: expected 1 to be 2' }
        }
        @{
            Name = 'a file Prettier would format'
            Line = @('[warn] src/app.ts')
            Want = @{ File = 'src/app.ts'; Severity = 'error'; Message = 'Prettier would format this file differently.' }
        }
        @{
            Name = 'a knip finding under its heading'
            Line = @('Unused exports (2)', 'formatDate  function  src/util.ts:3:17')
            Want = @{ File = 'src/util.ts'; Line = 3; Column = 17; Severity = 'error'; Message = 'Unused exports: formatDate' }
        }
        @{
            Name = 'go vet''s path:line:col: message'
            Line = @('./main.go:12:2: printf: fmt.Sprintf format %d has arg x of wrong type string')
            Want = @{ File = 'main.go'; Line = 12; Column = 2; Severity = 'error'; Message = 'printf: fmt.Sprintf format %d has arg x of wrong type string' }
        }
        @{
            Name = 'a go test failure naming its file alone, found among the tracked files'
            Line = @('    thing_test.go:15: expected 2, got 3')
            Want = @{ File = 'pkg/thing_test.go'; Line = 15; Severity = 'error'; Message = 'expected 2, got 3' }
        }
        @{
            Name = 'tsc''s path(line,col): error'
            Line = @("src/app.ts(4,10): error TS2322: Type 'string' is not assignable to type 'number'.")
            Want = @{ File = 'src/app.ts'; Line = 4; Column = 10; Severity = 'error'; Message = "TS2322: Type 'string' is not assignable to type 'number'." }
        }
        @{
            Name = 'mypy''s path:line: error, with no column'
            Line = @('src/app.py:3: error: Incompatible types in assignment  [assignment]')
            Want = @{ File = 'src/app.py'; Line = 3; Severity = 'error'; Message = 'Incompatible types in assignment  [assignment]' }
        }
        @{
            Name = 'a dotnet warning, its project in brackets dropped'
            Line = @('{root}/Plugin/Window.cs(10,5): warning CS8618: Non-nullable field must contain a value. [{root}/Plugin/Plugin.csproj]')
            Want = @{ File = 'Plugin/Window.cs'; Line = 10; Column = 5; Severity = 'warning'; Message = 'CS8618: Non-nullable field must contain a value.' }
        }
        @{
            Name = 'a markdownlint finding'
            Line = @('README.md:5:1 error MD022/blanks-around-headings Headings should be surrounded by blank lines')
            Want = @{ File = 'README.md'; Line = 5; Column = 1; Severity = 'error'; Message = 'MD022/blanks-around-headings Headings should be surrounded by blank lines' }
        }
        @{
            Name = 'a PSScriptAnalyzer finding as Invoke-ScriptLint.ps1 prints it'
            Line = @("scripts/Deploy.ps1:4:1: Warning PSAvoidUsingCmdletAliases: 'gci' is an alias of 'Get-ChildItem'.")
            Want = @{ File = 'scripts/Deploy.ps1'; Line = 4; Column = 1; Severity = 'warning'; Message = "PSAvoidUsingCmdletAliases: 'gci' is an alias of 'Get-ChildItem'." }
        }
        @{
            Name = 'a note, read as a notice'
            Line = @('src/app.py:9: note: See the docs')
            Want = @{ File = 'src/app.py'; Line = 9; Severity = 'notice'; Message = 'See the docs' }
        }
        @{
            Name = 'ESLint''s file on a line of its own, then a problem with its rule'
            Line = @('{root}/src/app.ts', "  3:7  error  'x' is assigned a value but never used  no-unused-vars")
            Want = @{ File = 'src/app.ts'; Line = 3; Column = 7; Severity = 'error'; Rule = 'no-unused-vars'; Message = "'x' is assigned a value but never used" }
        }
        @{
            Name = 'Stylelint''s warning mark, read as a warning'
            Line = @('src/a.css', "  2:3  $([char]0x26A0)  Expected a leading zero  number-leading-zero")
            Want = @{ File = 'src/a.css'; Line = 2; Column = 3; Severity = 'warning'; Rule = 'number-leading-zero'; Message = 'Expected a leading zero' }
        }
        @{
            Name = 'Stylelint''s cross, read as an error'
            Line = @('src/a.css', "  4:1  $([char]0x2716)  Unexpected unknown property `"colr`"  property-no-unknown")
            Want = @{ File = 'src/a.css'; Line = 4; Column = 1; Severity = 'error'; Rule = 'property-no-unknown'; Message = 'Unexpected unknown property "colr"' }
        }
        @{
            Name = 'a line in color, its codes taken off'
            Line = @("$esc[31msrc/app.ts:1:1: error: boom$esc[0m")
            Want = @{ File = 'src/app.ts'; Line = 1; Column = 1; Severity = 'error'; Message = 'boom' }
        }
        @{
            Name = 'a column of 0, read as no column'
            Line = @('src/app.ts:2:0: something')
            Want = @{ File = 'src/app.ts'; Line = 2; Severity = 'error'; Message = 'something' }
        }
        @{
            Name = 'a location with nothing before it to name the problem'
            Line = @('{root}/tests/Unit/FooTest.php:8')
            Want = @{ File = 'tests/Unit/FooTest.php'; Line = 8; Severity = 'error'; Message = 'Named in the output.' }
        }
        @{
            Name = 'a workflow command''s path given as a file:// URL'
            Line = @('::error file=file://{root}/src/app.ts,line=6,col=2::from a URL')
            Want = @{ File = 'src/app.ts'; Line = 6; Column = 2; Severity = 'error'; Message = 'from a URL'; Annotated = $true }
        }
    )
}

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../ci/CiReport.psm1') -Force
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('ci-report-r{0}sum{0}-{1}' -f [char]0xE9, [guid]::NewGuid().ToString('N'))
    $root = Join-Path $scratch 'repo'
    $tracked = @(
        'src/app.ts', 'src/app.py', 'src/util.ts', 'src/a.css', 'src/Foo.php', 'src/__tests__/app.spec.ts', 'e2e/home.spec.ts',
        'main.go', 'pkg/thing_test.go', 'tests/Unit/FooTest.php', 'Plugin/Window.cs', 'README.md', 'scripts/Deploy.ps1',
        'one/twin.go', 'two/twin.go', 'node_modules/dep/index.js', 'vendor/lib/Lib.php', 'shared/ci/CiReport.psm1', 'web/src/App.vue'
    )
    $files = [ordered]@{}
    foreach ($path in $tracked) {
        $files[$path] = "x`n"
    }
    Add-ScratchFile -Repo $root -File $files
    $root = (Resolve-Path -LiteralPath $root).ProviderPath
    $saved = Save-Environment -Name 'CI_REPORT_DIR', 'RUNNER_TEMP', 'GITHUB_API_URL', 'GITHUB_TOKEN'

    # Reads the lines from the repo's root, tracked files known.
    # Whether the text holds each piece, as it is.
    function Test-Holding {
        param([string] $Text, [string[]] $Piece)
        foreach ($item in $Piece) {
            $Text | Should -BeLikeExactly "*$([WildcardPattern]::Escape($item))*"
        }
    }

    # A check as Markdown, its lines ending LF on any system.
    function Get-Markdown {
        param([object] $Check, [hashtable] $Option = @{})
        (ConvertTo-CiCheckMarkdown -Check $Check @Option) -replace "`r`n", "`n"
    }

    function Read-Finding {
        param([string[]] $Line, [string] $Directory = $root)
        @(Get-CiFinding -Line ($Line -replace '\{root\}', ($root -replace '\\', '/')) -Directory $Directory -Root $root -TrackedFile $tracked)
    }
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Module CiReport -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-CiFinding' {
    It 'reads <Name>' -ForEach $findingCases {
        $found = Read-Finding -Line $Line
        $found | Should -HaveCount 1
        $found[0].file | Should -BeExactly $Want.File
        $found[0].line | Should -Be $Want.Line
        $found[0].column | Should -Be $Want.Column
        $found[0].severity | Should -BeExactly $Want.Severity
        $found[0].rule | Should -Be $Want.Rule
        $found[0].message | Should -BeExactly $Want.Message
        $found[0].annotated | Should -Be ([bool]$Want.Annotated)
    }

    It 'passes over a line naming a file under node_modules, vendor or shared' {
        Read-Finding -Line @(
            'node_modules/dep/index.js:10:5: boom'
            '{root}/vendor/lib/Lib.php:3'
            'shared/ci/CiReport.psm1:1:1: error from the submodule'
            '::error file=node_modules/dep/index.js,line=1::annotated in a dependency'
        ) | Should -BeNullOrEmpty
    }

    It 'passes over a path outside the repo, and a file the repo doesn''t have' {
        Read-Finding -Line @('/etc/hosts:1:1: outside', 'src/missing.ts:1:1: not there', '::error line=3::a workflow command with no file') |
            Should -BeNullOrEmpty
    }

    It 'passes over a bare file name that two tracked files share' {
        Read-Finding -Line @('    twin.go:4: which one') | Should -BeNullOrEmpty
    }

    It 'reads a path against the folder the check ran in before the repo''s root' {
        $found = Read-Finding -Line @('src/App.vue:2:1: error in the web folder') -Directory (Join-Path $root 'web')
        $found[0].file | Should -Be 'web/src/App.vue'
    }

    It 'gives one finding for a problem printed twice' {
        Read-Finding -Line @('src/app.ts:1:1: error twice', 'src/app.ts:1:1: error twice', 'src/app.ts:1:1: error once more') | Should -HaveCount 2
    }

    It 'cuts a message longer than 500 characters' {
        $found = Read-Finding -Line @("src/app.ts:1:1: $('a' * 600)")
        $found[0].message | Should -BeExactly (('a' * 500) + '...')
    }

    It 'reads nothing from no lines' {
        Get-CiFinding -Line @() -Root $root | Should -BeNullOrEmpty
    }
}

Describe 'Resolve-CiPath' {
    It 'gives the repo path of a file under the root' {
        Resolve-CiPath -Path 'src\app.ts' -Directory $root -Root $root | Should -BeExactly 'src/app.ts'
    }

    It 'gives the repo path of an absolute path under the root' {
        Resolve-CiPath -Path (Join-Path $root 'main.go') -Directory $root -Root $root | Should -BeExactly 'main.go'
    }

    It 'compares the root as the file system does' -Skip:(-not $IsWindows) {
        Resolve-CiPath -Path (Join-Path $root.ToUpperInvariant() 'main.go') -Directory $root -Root $root | Should -BeExactly 'main.go'
    }

    It 'gives nothing for an empty path' {
        Resolve-CiPath -Path '' -Directory $root -Root $root | Should -BeNullOrEmpty
    }

    It 'trusts a relative path to no file only with -Trust, and never an absolute one' {
        Resolve-CiPath -Path 'gen/new.py' -Directory $root -Root $root | Should -BeNullOrEmpty
        Resolve-CiPath -Path './gen/new.py' -Directory $root -Root $root -Trust | Should -BeExactly 'gen/new.py'
        Resolve-CiPath -Path (Join-Path $root 'gen/new.py') -Directory $root -Root $root -Trust | Should -BeNullOrEmpty
    }

    It 'finds a bare file name among the tracked files only when one has it' {
        Resolve-CiPath -Path 'thing_test.go' -Directory $root -Root $root -TrackedFile $tracked | Should -BeExactly 'pkg/thing_test.go'
        Resolve-CiPath -Path 'index.js' -Directory $root -Root $root -TrackedFile $tracked | Should -BeNullOrEmpty
    }
}

Describe 'ConvertTo-PlainText' {
    It 'takes off color and cursor codes and a terminal title' {
        $esc = [char]27
        ConvertTo-PlainText -Text "$esc[1;31mred$esc[0m $esc[?25lcursor$esc]0;title$([char]7)done" | Should -BeExactly 'red cursordone'
    }
}

Describe 'ConvertTo-CommandValue' {
    It 'escapes a message''s percent signs and line breaks' {
        ConvertTo-CommandValue -Value "50% done`r`nnext: a,b" | Should -BeExactly '50%25 done%0D%0Anext: a,b'
    }

    It 'also escapes a property''s colon and comma' {
        ConvertTo-CommandValue -Value 'go vet: a,b' -Property | Should -BeExactly 'go vet%3A a%2Cb'
    }
}

Describe 'Get-CiExcerpt' {
    It 'keeps the last lines, without colors, log groups or trailing blank lines' {
        $esc = [char]27
        $excerpt = Get-CiExcerpt -Line @('one', '::group::Setup', "$esc[32mtwo$esc[0m", '::endgroup::', 'three   ', '', '  ') -Count 2
        $excerpt | Should -Be @('two', 'three')
    }

    It 'returns a list even for one line' {
        $excerpt = Get-CiExcerpt -Line @('only')
        , $excerpt | Should -BeOfType [string[]]
        $excerpt | Should -HaveCount 1
    }

    It 'returns an empty list for no lines' {
        $excerpt = Get-CiExcerpt -Line @()
        $excerpt.Count | Should -Be 0
    }
}

Describe 'ConvertTo-MarkdownCell' {
    It 'puts the text on one line with its pipes escaped' {
        ConvertTo-MarkdownCell -Text " a | b`r`nc`n" | Should -BeExactly 'a \| b c'
    }

    It 'cuts text longer than the length' {
        ConvertTo-MarkdownCell -Text ('x' * 12) -Length 10 | Should -BeExactly ('x' * 10 + '...')
    }
}

Describe 'ConvertTo-CiCheckMarkdown' {
    BeforeAll {
        $check = [ordered]@{
            name      = 'go vet'
            command   = 'go vet ./... | tee out'
            directory = 'backend'
            exitCode  = 1
            seconds   = 4.2
            variables = [ordered]@{ VERSION = '1.2.3'; SCRIPT = "line one`nline two`n" }
            findings  = @(
                [pscustomobject]@{ file = 'main.go'; line = 12; column = 2; severity = 'error'; rule = 'printf'; message = 'wrong | type' }
                [pscustomobject]@{ file = 'README.md'; line = $null; column = $null; severity = 'warning'; rule = $null; message = 'Heading' }
            )
            excerpt   = @('last line')
        }
    }

    It 'heads the check with what ran, where, and how it ended' {
        $text = Get-Markdown -Check $check
        $text | Should -BeLikeExactly '### Failed: go vet*'
        Test-Holding -Text $text -Piece "`n``go vet ./... \| tee out`` in ``backend`` exited 1 after 4.2 s.`n"
    }

    It 'lists the short variables in a line and a long one in a block of its own' {
        Test-Holding -Text (Get-Markdown -Check $check) -Piece "With ``VERSION=1.2.3``.`n", (@('`SCRIPT` is:', '', '````sh', 'line one', 'line two', '````', '') -join "`n")
    }

    It 'reads the variables of a check read back from JSON' {
        $fromJson = [ordered]@{} + $check
        $fromJson.variables = [pscustomobject]@{ FLOOR = '40' }
        Test-Holding -Text (Get-Markdown -Check ([pscustomobject]$fromJson)) -Piece 'With `FLOOR=40`.'
    }

    It 'tables the findings, a rule before its message and a warning marked, then the last lines' {
        Test-Holding -Text (Get-Markdown -Check $check) -Piece @(
            "| Where | Problem |`n| --- | --- |`n"
            "| ``main.go:12:2`` | printf: wrong \| type |`n"
            "| ``README.md`` | (warning) Heading |`n"
            @('<details><summary>Last lines of its output</summary>', '', '````text', 'last line', '````', '', '</details>') -join "`n"
        )
    }

    It 'counts the findings past the most it lists' {
        $text = Get-Markdown -Check $check -Option @{ MaxFinding = 1; Heading = '##' }
        $text | Should -BeLikeExactly '## Failed: go vet*'
        Test-Holding -Text $text -Piece "And 1 more, in the report's JSON."
        $text | Should -Not -BeLikeExactly '*README.md*'
    }

    It 'says a check''s output names no file when it has no findings, and leaves out the root folder' {
        $bare = [pscustomobject]@{ name = 'build'; command = 'make'; directory = '.'; exitCode = 2; seconds = 1; variables = $null; findings = @(); excerpt = @('error: oops') }
        $text = Get-Markdown -Check $bare
        Test-Holding -Text $text -Piece "`n``make`` exited 2 after 1 s.`n", '<summary>Its last lines of output, which name no file</summary>'
        $text | Should -Not -BeLikeExactly '*| Where |*'
    }

    It 'leaves out the last lines when there are none' {
        $quiet = [pscustomobject]@{ name = 'build'; command = 'make'; directory = ''; exitCode = 2; seconds = 1; variables = $null; findings = @(); excerpt = @() }
        Get-Markdown -Check $quiet | Should -Not -BeLikeExactly '*<details>*'
    }
}
Describe 'Test-GlobMatch' {
    It 'matches <Path> against <Glob>: <Want>' -ForEach @(
        @{ Path = 'README.md'; Glob = @('**/*.md'); Want = $true }
        @{ Path = 'docs/deep/a.md'; Glob = @('**/*.md'); Want = $true }
        @{ Path = 'docs/a/b.txt'; Glob = @('docs/**'); Want = $true }
        @{ Path = 'a/b.ps1'; Glob = @('*.ps1'); Want = $false }
        @{ Path = 'b.ps1'; Glob = @('*.ps1'); Want = $true }
        @{ Path = 'a/b'; Glob = @('a/**/b'); Want = $true }
        @{ Path = 'a/x/y/b'; Glob = @('a/**/b'); Want = $true }
        @{ Path = 'v1.txt'; Glob = @('v?.txt'); Want = $true }
        @{ Path = 'v/.txt'; Glob = @('v?.txt'); Want = $false }
        @{ Path = 'a+b.txt'; Glob = @('a+b.txt'); Want = $true }
        @{ Path = 'aab.txt'; Glob = @('a+b.txt'); Want = $false }
        @{ Path = 'Taskfile.yml'; Glob = @("'./Taskfile.yml'"); Want = $true }
        @{ Path = 'web/src/a.ts'; Glob = @('web/**', '!web/dist/**'); Want = $true }
        @{ Path = 'web/dist/a.js'; Glob = @('web/**', '!web/dist/**'); Want = $false }
        @{ Path = 'web/dist/a.js'; Glob = @('!web/dist/**', 'web/**'); Want = $false }
        @{ Path = 'anything/at/all'; Glob = @('**'); Want = $true }
        @{ Path = 'a.txt'; Glob = @(); Want = $false }
    ) {
        Test-GlobMatch -Path $Path -Glob $Glob | Should -Be $Want
    }

    It 'builds a regular expression a whole path must match' {
        ConvertTo-GlobRegex -Glob 'src/**/*.ts' | Should -BeExactly '^src/(?:.*/)?[^/]*\.ts$'
    }
}

Describe 'Split-GlobList' {
    It 'splits on spaces and lines and takes the quotes off each glob' {
        $list = Split-GlobList -Text "a 'b'`n  `"c`"`td  "
        $list | Should -Be @('a', 'b', 'c', 'd')
    }

    It 'gives an empty list for no text' {
        (Split-GlobList -Text '').Count | Should -Be 0
    }
}

Describe 'Hide-CiCredential' {
    It 'hides <Name>' -ForEach @(
        @{ Name = 'a token in a clone URL'; Text = 'fatal: https://x-access-token:abc123@github.com/owner/app.git'; Want = 'fatal: https://***@github.com/owner/app.git' }
        @{ Name = 'a user alone'; Text = 'ssh://git@example.com/repo'; Want = 'ssh://***@example.com/repo' }
        @{ Name = 'every URL in the text'; Text = 'a http://u:p@one.example.com b https://v:q@two.example.com'; Want = 'a http://***@one.example.com b https://***@two.example.com' }
    ) {
        Hide-CiCredential -Text $Text | Should -BeExactly $Want
    }

    It 'leaves an email address, a URL with no user, and empty text as they are' {
        Hide-CiCredential -Text 'mail test@example.com at https://example.com/a@b' | Should -BeExactly 'mail test@example.com at https://example.com/a@b'
        Hide-CiCredential -Text '' | Should -BeExactly ''
    }
}

Describe 'ConvertTo-CiSlug' {
    It 'turns <Text> into <Want>' -ForEach @(
        @{ Text = 'Go vet (lint/go)'; Max = 0; Want = 'go-vet-lint-go' }
        @{ Text = "  R$([char]0xE9)sum$([char]0xE9) -- check  "; Max = 0; Want = 'r-sum-check' }
        @{ Text = 'a very long check name'; Max = 7; Want = 'a-very' }
        @{ Text = ''; Max = 0; Want = '' }
    ) {
        ConvertTo-CiSlug -Text $Text -MaxLength $Max | Should -BeExactly $Want
    }
}

Describe 'Get-CiReportDirectory' {
    BeforeEach {
        Write-EnvironmentVariable -Name CI_REPORT_DIR -Value $null
        Write-EnvironmentVariable -Name RUNNER_TEMP -Value $null
    }

    It 'takes CI_REPORT_DIR first' {
        $env:CI_REPORT_DIR = Join-Path $scratch 'report'
        $env:RUNNER_TEMP = Join-Path $scratch 'temp'
        Get-CiReportDirectory | Should -Be (Join-Path $scratch 'report')
    }

    It 'takes ci-report in the runner''s temp folder next' {
        $env:RUNNER_TEMP = Join-Path $scratch 'temp'
        Get-CiReportDirectory | Should -Be (Join-Path $scratch 'temp/ci-report')
    }

    It 'gives nothing outside a runner' {
        Get-CiReportDirectory | Should -BeExactly ''
    }
}

Describe 'Invoke-CiGitHubApi' {
    BeforeEach {
        Mock -ModuleName CiReport Invoke-RestMethod { [pscustomobject]@{ Uri = $Uri; Headers = $Headers } }
        $env:GITHUB_TOKEN = 'made-up-token'
    }

    It 'asks GitHub''s API with the job''s token and the API version' {
        Write-EnvironmentVariable -Name GITHUB_API_URL -Value $null
        $answer = Invoke-CiGitHubApi -Path '/repos/owner/app/actions/runs/1/jobs'
        $answer.Uri | Should -BeExactly 'https://api.github.com/repos/owner/app/actions/runs/1/jobs'
        $answer.Headers.Authorization | Should -BeExactly 'Bearer made-up-token'
        $answer.Headers.Accept | Should -BeExactly 'application/vnd.github+json'
        $answer.Headers['X-GitHub-Api-Version'] | Should -BeExactly '2022-11-28'
    }

    It 'asks the API the runner names, as a GitHub Enterprise server has it' {
        $env:GITHUB_API_URL = 'https://github.example.com/api/v3'
        (Invoke-CiGitHubApi -Path 'repos/owner/app').Uri | Should -BeExactly 'https://github.example.com/api/v3/repos/owner/app'
    }
}
