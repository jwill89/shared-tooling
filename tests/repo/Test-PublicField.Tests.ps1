#Requires -Version 7.6
# repo/Test-PublicField.ps1, run in this process on scratch repos whose path holds a space and
# a letter outside ASCII, each tracking an OpenAPI document of its own. The cases check the
# list the script writes, and that it fails when the document and the list differ.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $check = Join-Path $PSScriptRoot '../../repo/Test-PublicField.ps1'
    $scratch = Get-ScratchFolder -Name 'public-field-test'
    $git = Enter-ScratchGit -Folder $scratch

    # An API's document: a board anyone reads, and an account only its owner does. -Change
    # gets the document to alter it.
    function Get-Document {
        param([scriptblock] $Change)
        $json = { param($Schema) @{ description = 'Done'; content = @{ 'application/json' = @{ schema = $Schema } } } }
        $document = @{
            openapi    = '3.1.0'
            paths      = @{
                '/boards'  = @{ get = @{ responses = @{ '200' = (& $json @{ type = 'array'; items = @{ '$ref' = '#/components/schemas/Board' } }) } } }
                '/account' = @{ get = @{ security = @(@{ session = @() }); responses = @{ '200' = (& $json @{ '$ref' = '#/components/schemas/Account' }) } } }
            }
            components = @{
                schemas = @{
                    Board   = @{ type = 'object'; properties = @{
                            '$schema' = @{ type = 'string' }
                            name      = @{ type = 'string' }
                            cards     = @{ type = 'array'; items = @{ '$ref' = '#/components/schemas/Card' } }
                        }
                    }
                    Card    = @{ type = 'object'; properties = @{ title = @{ type = 'string' }; board = @{ '$ref' = '#/components/schemas/Board' } } }
                    Account = @{ type = 'object'; properties = @{ email = @{ type = 'string' } } }
                }
            }
        }
        if ($Change) {
            & $Change $document
        }
        $document
    }

    # A repo tracking the document, and the list when -List gives its lines.
    function Initialize-Project {
        param([System.Collections.IDictionary] $Document, [string[]] $List, [string] $At = 'web/openapi.json')
        $file = @{ 'README.md' = "# App`n" }
        if ($Document) {
            $file[$At] = $Document | ConvertTo-Json -Depth 50
        }
        if ($List) {
            $file['openapi.public.txt'] = ($List -join "`n") + "`n"
        }
        Initialize-ScratchRepo -Path (Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))) -File $file
    }

    # Runs the script in this process; returns its exit code, what it printed, and the error
    # it stopped with.
    function Invoke-Check {
        param([string] $Path, [switch] $Update, [string] $Spec)
        $global:LASTEXITCODE = 0
        $failure = $null
        $output = @(try {
                & $check -Path $Path -Update:$Update -Spec $Spec
            } catch {
                $failure = "$_"
            })
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $output -join "`n"; Error = $failure }
    }

    # The list's fields, without its heading.
    function Get-Listed {
        param([string] $Path)
        @(Get-Content -LiteralPath (Join-Path $Path 'openapi.public.txt') | Where-Object { $_ -and -not $_.StartsWith('#') })
    }
}

AfterAll {
    Exit-ScratchGit -Saved $git
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Test-PublicField.ps1' {
    It 'lists each field an open operation can answer, those of the schemas it holds among them, and none of a signed-in one''s' {
        $project = Initialize-Project -Document (Get-Document)
        $run = Invoke-Check -Path $project -Update
        $run.Error | Should -BeNullOrEmpty
        $run.Code | Should -Be 0
        Get-Listed -Path $project | Should -Be @('Board.cards', 'Board.name', 'Card.board', 'Card.title')
        (Invoke-Check -Path $project).Code | Should -Be 0
    }

    It 'fails on a field a visitor could newly be sent' {
        $project = Initialize-Project -List 'Board.cards', 'Board.name', 'Card.board', 'Card.title' -Document (Get-Document -Change {
                param($Document)
                $Document.components.schemas.Card.properties.staffNote = @{ type = 'string' }
            })
        $run = Invoke-Check -Path $project
        $run.Code | Should -Be 1
        $run.Output | Should -Match '(?m)^  Card\.staffNote$'
    }

    It 'fails when an operation stops asking for a sign-in: <Name>' -ForEach @(
        @{ Name = 'no security'; Security = $null }
        @{ Name = 'an empty one'; Security = @() }
        @{ Name = 'one that lets a visitor through too'; Security = @(@{ session = @() }, @{}) }
    ) {
        $document = Get-Document
        $document.paths.'/account'.get.Remove('security')
        if ($null -ne $Security) {
            $document.paths.'/account'.get.security = $Security
        }
        $project = Initialize-Project -List 'Board.cards', 'Board.name', 'Card.board', 'Card.title' -Document $document
        $run = Invoke-Check -Path $project
        $run.Code | Should -Be 1
        $run.Output | Should -Match '(?m)^  Account\.email$'
    }

    It 'goes by the document''s own security where an operation has none' {
        $project = Initialize-Project -Document (Get-Document -Change { param($Document) $Document.security = @(@{ session = @() }) })
        (Invoke-Check -Path $project -Update).Output | Should -Match '^Wrote openapi\.public\.txt: 0 fields'
    }

    It 'fails on a listed field no visitor is sent any more' {
        $project = Initialize-Project -List 'Board.cards', 'Board.name', 'Board.old', 'Card.board', 'Card.title' -Document (Get-Document)
        $run = Invoke-Check -Path $project
        $run.Code | Should -Be 1
        $run.Output | Should -Match '(?m)^  Board\.old$'
    }

    It 'keeps a field''s note when it writes the list again' {
        $project = Initialize-Project -List 'Board.name # blank for a visitor' -Document (Get-Document)
        (Invoke-Check -Path $project -Update).Code | Should -Be 0
        Get-Listed -Path $project | Should -Contain 'Board.name # blank for a visitor'
        (Invoke-Check -Path $project).Code | Should -Be 0
    }

    It 'names a schema written in place by its operation, a map''s values by *, and marks what could be anything' {
        $project = Initialize-Project -Document (Get-Document -Change {
                param($Document)
                $Document.paths = @{ '/stats' = @{ post = @{ responses = @{ '200' = @{ '$ref' = '#/components/responses/Stats' } } } } }
                $Document.components.responses = @{ Stats = @{ content = @{ 'application/json' = @{ schema = @{
                                    allOf = @(
                                        @{ type = 'object'; properties = @{ counts = @{ type = 'object'; additionalProperties = @{ type = 'integer' } } } }
                                        @{ type = 'object'; properties = @{ extra = @{}; rows = @{ type = 'array'; items = @{ type = 'object'; properties = @{ id = @{ type = 'integer' } } } } } }
                                    )
                                }
                            }
                        }
                    }
                }
            })
        (Invoke-Check -Path $project -Update).Error | Should -BeNullOrEmpty
        Get-Listed -Path $project | Should -Be @(
            'POST /stats (200).counts', 'POST /stats (200).counts.*', 'POST /stats (200).extra (any)',
            'POST /stats (200).rows', 'POST /stats (200).rows[].id'
        )
    }

    It 'fails when there is an API and no list' {
        $run = Invoke-Check -Path (Initialize-Project -Document (Get-Document))
        $run.Code | Should -Be 1
        $run.Output | Should -Match 'has no openapi\.public\.txt'
    }

    It 'has nothing to check in a project with no API, but a list left behind fails' {
        (Invoke-Check -Path (Initialize-Project)).Code | Should -Be 0
        (Invoke-Check -Path (Initialize-Project -List 'Board.name')).Code | Should -Be 1
    }

    It 'passes over a document the tests keep, and asks which of several is the API''s' {
        (Invoke-Check -Path (Initialize-Project -At 'web/tests/openapi.json' -Document (Get-Document))).Output | Should -Match 'tracks no openapi\.json'
        $project = Initialize-Project -Document (Get-Document)
        Add-ScratchFile -Repo $project -File @{ 'other/openapi.json' = (Get-Document | ConvertTo-Json -Depth 50) }
        Invoke-Checked { git -C $project add -A }
        (Invoke-Check -Path $project).Error | Should -Match 'several OpenAPI documents'
        (Invoke-Check -Path $project -Spec 'web/openapi.json' -Update).Code | Should -Be 0
    }

    It 'stops on a schema the document refers to and doesn''t hold' {
        $project = Initialize-Project -Document (Get-Document -Change { param($Document) $Document.components.schemas.Remove('Card') })
        (Invoke-Check -Path $project).Error | Should -Match "refers to a schema it doesn't hold: Card"
    }
}
