#Requires -Version 7.4
# repo/Test-ArtifactRetention.ps1, run in this process on scratch projects whose path holds a
# space and a letter outside ASCII. Each case writes the project's workflows, runs the script,
# and checks the lines it wrote and the exit code.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $check = Join-Path $PSScriptRoot '../../repo/Test-ArtifactRetention.ps1'
    $scratch = Get-ScratchFolder -Name 'artifact-retention-test'

    # A workflow of one job, with the steps given.
    function Get-Workflow {
        param([string] $Step)
        "name: CI`non: push`njobs:`n  build:`n    runs-on: ubuntu-24.04`n    steps:`n$Step`n"
    }

    # Runs the script on a new project holding the files given; returns its exit code and the
    # lines it wrote.
    function Invoke-Check {
        param([System.Collections.IDictionary] $File = @{})
        $project = Join-Path $scratch ([guid]::NewGuid().ToString('N').Substring(0, 8))
        $null = New-Item -ItemType Directory -Force -Path $project
        Add-ScratchFile -Repo $project -File $File
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        $lines = @(& $check -Path $project | ForEach-Object { "$_" })
        [pscustomobject]@{ Code = $LASTEXITCODE; Lines = $lines; Output = $lines -join "`n" }
    }
}

AfterAll {
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Test-ArtifactRetention.ps1' {
    It 'passes <name>' -ForEach @(
        @{ name = 'a step that sets it'; step = @'
      - uses: actions/upload-artifact@v7
        with:
          name: build
          path: dist
          retention-days: 1
'@
        }
        @{ name = 'a named step, its path a block and a comment between'; step = @'
      - name: Upload
        if: always()
        uses: actions/upload-artifact@v7
        with:
          path: |
            dist/*.deb

            dist/*.rpm
  # A comment to the left of the step.
          retention-days: 7 # a week
'@
        }
        @{ name = 'a step whose with: comes before its uses:'; step = @'
      - with:
          path: dist
          retention-days: 1
        uses: actions/upload-artifact@v7
'@
        }
        @{ name = 'settings in braces'; step = '      - { name: Upload, if: always() }
      - uses: "actions/upload-artifact@v7"
        with: { path: dist, retention-days: 1 }'
        }
        @{ name = 'an expression'; step = @'
      - uses: actions/upload-artifact@v7
        with:
          retention-days: ${{ inputs.retention-days }}
          path: dist
'@
        }
        @{ name = 'the merge action'; step = @'
      - uses: actions/upload-artifact/merge@v7
        with:
          retention-days: "1"
'@
        }
    ) {
        $run = Invoke-Check -File @{ '.github/workflows/ci.yml' = Get-Workflow -Step $step }
        $run.Lines | Should -Be 'Artifact uploads: 1, each with its retention-days.'
        $run.Code | Should -Be 0
    }

    It 'fails <name>' -ForEach @(
        @{ name = 'a step without it'; at = '7:9'; why = 'sets no retention-days'; step = @'
      - uses: actions/upload-artifact@v7
        with:
          path: dist
'@
        }
        @{ name = 'a step with it commented out'; at = '8:9'; why = 'sets no retention-days'; step = @'
      - name: Upload
        uses: actions/upload-artifact@v7
        with:
          path: dist
          # retention-days: 1
'@
        }
        @{ name = 'a step with it left empty'; at = '7:9'; why = 'sets no retention-days'; step = @'
      - uses: actions/upload-artifact@v7
        with:
          retention-days:
          path: dist
'@
        }
        @{ name = 'a step that sets 0'; at = '7:9'; why = "sets retention-days: 0, the repo's default"; step = @'
      - uses: actions/upload-artifact@v7
        with:
          path: dist
          retention-days: 0
'@
        }
    ) {
        $run = Invoke-Check -File @{ '.github/workflows/ci.yml' = Get-Workflow -Step $step }
        $run.Code | Should -Be 1 -Because $run.Output
        $run.Lines | Should -HaveCount 2
        $run.Lines[0] | Should -Be ".github/workflows/ci.yml:${at}: this upload $why, so GitHub keeps it 90 days unless the repo's settings say otherwise."
    }

    It 'takes no step''s setting for its neighbor''s' {
        $run = Invoke-Check -File @{ '.github/workflows/ci.yml' = Get-Workflow -Step @'
      - uses: actions/upload-artifact@v7
        with:
          name: before
          retention-days: 1
      - name: The one without
        uses: actions/upload-artifact@v7
        with:
          name: between
      - uses: actions/upload-artifact@v7
        with:
          name: after
          retention-days: 1
'@
        }
        $run.Code | Should -Be 1
        $run.Lines | Should -HaveCount 2
        $run.Lines[0] | Should -BeLike '.github/workflows/ci.yml:12:9: *'
    }

    It 'reads every workflow and the repo''s own actions, naming each upload that fails' {
        $step = "      - uses: actions/upload-artifact@v7`n        with:`n          path: dist"
        $run = Invoke-Check -File @{
            '.github/workflows/a.yml'          = Get-Workflow -Step $step
            '.github/workflows/b.yaml'         = Get-Workflow -Step $step
            '.github/actions/share/action.yml' = "runs:`n  using: composite`n  steps:`n    - uses: actions/upload-artifact@v7`n      with:`n        path: dist`n"
            'shared/.github/workflows/c.yml'   = Get-Workflow -Step $step
        }
        $run.Code | Should -Be 1
        @($run.Lines | Select-Object -SkipLast 1 | ForEach-Object { ($_ -split ': ')[0] }) | Should -Be '.github/actions/share/action.yml:4:7', '.github/workflows/a.yml:7:9', '.github/workflows/b.yaml:7:9'
    }

    It 'passes a project with <name>' -ForEach @(
        @{ name = 'no .github folder'; file = @{ 'README.md' = '# App' } }
        @{ name = 'no upload'; file = @{ '.github/workflows/ci.yml' = "jobs:`n  build:`n    steps:`n      - uses: actions/checkout@v7`n      # - uses: actions/upload-artifact@v7`n" } }
        @{ name = 'an empty workflow'; file = @{ '.github/workflows/ci.yml' = '' } }
    ) {
        $run = Invoke-Check -File $file
        $run.Lines | Should -Be 'No artifact uploads.'
        $run.Code | Should -Be 0
    }
}
