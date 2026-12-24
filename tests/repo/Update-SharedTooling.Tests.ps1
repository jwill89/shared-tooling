#Requires -Version 7.6
# repo/Update-SharedTooling.ps1, and repo/Test-SharedVersion.ps1 after it, in a project
# whose path holds a space and a letter outside ASCII.
#
# A scratch shared-tooling repo of the files the update uses is tagged v1.0.0 and v1.0.1
# (annotated, as a release is), and a scratch project holds it as a submodule at shared/ on
# v1.0.0, calls a shared workflow at v1.0.0 beside a commented-out call, has a job of its own
# on an older runs-on line and one on a line the update can't rewrite, and keeps its
# .editorconfig and .gitattributes with the project marker. The update to v1.0.1 runs in
# this process from the submodule's copy, with -SkipInstall, as `task shared:update` runs
# it, and on Windows with the console on code page 437, as a console that isn't UTF-8 has
# it; a pwsh of its own reads the code page afterwards. The version check then runs in this
# process from this repo's copy, given the submodule's full path as the shared task gives
# it: on the release's commit, then on a commit past it. Git in the scratch repos reads
# none of this machine's settings.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $source = Join-Path $PSScriptRoot '../..'
    $pwsh = (Get-Process -Id $PID).Path
    $versionCheck = Join-Path $source 'repo/Test-SharedVersion.ps1'
    $marker = '# ---- project: lines below this one are this repo''s own ----'
    $scratch = Join-Path ([IO.Path]::GetTempPath()) ('shared-update-test-{0}' -f [guid]::NewGuid())
    $shared = Join-Path $scratch 'shared-tooling'
    $project = Join-Path $scratch "Example R$([char]0xE9)sum$([char]0xE9) Site"
    $submodule = Join-Path $project 'shared'
    $workflow = Join-Path $project '.github/workflows/ci.yml'
    $ownLine = 'runs-on: ${{ github.actor == ''example'' && vars.CI_RUNNER || ''ubuntu-24.04'' }}'
    $example = '    # uses: jwill89/shared-tooling/.github/workflows/docs.yml@v0.9.0'

    # Runs a script in this process; returns its exit code, every line it wrote, and the
    # error it stopped with, if any. A script that doesn't call exit ends with 0.
    function Invoke-InProcess {
        param([string] $Script, [hashtable] $Parameters)
        $lines = [System.Collections.Generic.List[string]]::new()
        $thrown = $null
        Set-Variable -Name LASTEXITCODE -Value 0 -Scope Global
        try {
            & $Script @Parameters *>&1 | ForEach-Object { $lines.Add("$_") }
        } catch {
            $thrown = "$_"
            $lines.Add($thrown)
        }
        [pscustomobject]@{ Code = $LASTEXITCODE; Output = $lines -join "`n"; Thrown = $thrown }
    }

    $saved = Save-Environment -Name 'GIT_CONFIG_GLOBAL', 'GIT_CONFIG_NOSYSTEM', 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GIT_COMMITTER_NAME', 'GIT_COMMITTER_EMAIL'
    $console = [Console]::OutputEncoding

    $null = New-Item -ItemType Directory -Path $shared, (Split-Path -Parent $workflow)
    $env:GIT_CONFIG_GLOBAL = Join-Path $scratch 'gitconfig'
    $null = New-Item -ItemType File -Path $env:GIT_CONFIG_GLOBAL
    $env:GIT_CONFIG_NOSYSTEM = '1'
    $env:GIT_AUTHOR_NAME = $env:GIT_COMMITTER_NAME = 'Test'
    $env:GIT_AUTHOR_EMAIL = $env:GIT_COMMITTER_EMAIL = 'test@example.com'

    # shared-tooling, as much of it as the update uses, at two releases.
    foreach ($file in 'repo/Update-SharedTooling.ps1', 'repo/Sync-RepoFiles.ps1', 'repo/Sync-RunsOn.ps1', 'repo/Test-SharedVersion.ps1', 'repo/Utf8Output.psm1', 'repo/Version.psm1', 'repo/editorconfig', 'repo/gitattributes') {
        $to = Join-Path $shared $file
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $to)
        Copy-Item -LiteralPath (Join-Path $source $file) -Destination $to
    }
    Invoke-Checked { git -C $shared init --quiet -b main }
    Invoke-Checked { git -C $shared add -A }
    Invoke-Checked { git -C $shared commit --quiet -m 'Release v1.0.0' }
    Invoke-Checked { git -C $shared tag v1.0.0 }
    Set-Content -LiteralPath (Join-Path $shared 'VERSION') -Value '1.0.1'
    Invoke-Checked { git -C $shared add -A }
    Invoke-Checked { git -C $shared commit --quiet -m 'Release v1.0.1' }
    Invoke-Checked { git -C $shared tag --annotate v1.0.1 -m 'shared-tooling v1.0.1' }

    # The project, on v1.0.0.
    Set-Content -LiteralPath $workflow -Value 'jobs:', '  docs:', $example, '    uses: jwill89/shared-tooling/.github/workflows/docs.yml@v1.0.0', '  build:', '    runs-on: ${{ github.event.pull_request.head.repo.fork && ''ubuntu-24.04'' || vars.CI_RUNNER || ''ubuntu-24.04'' }}', '  other:', "    $ownLine"
    foreach ($name in '.editorconfig', '.gitattributes') {
        Set-Content -LiteralPath (Join-Path $project $name) -Value '# an older copy', '', $marker, '# the project''s own'
    }
    Set-Content -LiteralPath (Join-Path $project 'AGENTS.md') -Value '# AGENTS.md'
    Invoke-Checked { git -C $project init --quiet -b main }
    Invoke-Checked { git -C $project -c protocol.file.allow=always submodule --quiet add $shared shared }
    Invoke-Checked { git -C $submodule checkout --quiet v1.0.0 }
    Invoke-Checked { git -C $project add -A }
    Invoke-Checked { git -C $project commit --quiet -m 'Take shared-tooling v1.0.0' }

    if ($IsWindows) {
        [Console]::OutputEncoding = [Text.Encoding]::GetEncoding(437)
    }
    Push-Location -LiteralPath $project
    try {
        $update = Invoke-InProcess -Script (Join-Path $submodule 'repo/Update-SharedTooling.ps1') -Parameters @{ Version = 'v1.0.1'; SkipInstall = $true }
    } finally {
        Pop-Location
    }
    # A process of its own reads the console's code page afresh.
    $after = if ($IsWindows) { & $pwsh -NoProfile -Command '[Console]::OutputEncoding.CodePage' }
}

AfterAll {
    if ($IsWindows) {
        [Console]::OutputEncoding = $console
    }
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Update-SharedTooling.ps1' {
    It 'the update exits 0' {
        $update.Thrown | Should -BeNullOrEmpty -Because "it printed:`n$($update.Output)"
        $update.Code | Should -Be 0 -Because "it printed:`n$($update.Output)"
    }

    It 'the submodule is on v1.0.1' {
        "$(git -C $submodule describe --tags --exact-match)" | Should -Be 'v1.0.1'
    }

    It 'the workflow ref names v1.0.1' {
        Get-Content -Raw -LiteralPath $workflow | Should -BeLikeExactly '*docs.yml@v1.0.1*'
    }

    It 'the commented-out call is left as it was' {
        Get-Content -Raw -LiteralPath $workflow | Should -BeLikeExactly "*$([WildcardPattern]::Escape($example))*"
    }

    It 'an older runs-on line sends Dependabot''s branches to GitHub''s runners' {
        $text = Get-Content -Raw -LiteralPath $workflow
        $text | Should -Not -BeLikeExactly '*head.repo.fork*'
        $text | Should -BeLikeExactly "*build:*runs-on: *'dependabot/')) && 'ubuntu-24.04' || vars.CI_RUNNER || 'ubuntu-24.04' }}*other:*"
    }

    It 'a runs-on line it can''t rewrite is left and named, and the update goes on' {
        Get-Content -Raw -LiteralPath $workflow | Should -BeLikeExactly "*$([WildcardPattern]::Escape($ownLine))*"
        $update.Output | Should -BeLikeExactly '*.github/workflows/ci.yml:8:5: this job can run *Put the runs-on lines above right by hand*Done. Review the changes*'
    }

    It 'the repo files are synced, the project''s own lines kept' {
        foreach ($name in 'editorconfig', 'gitattributes') {
            $want = ((Get-Content -Raw -LiteralPath (Join-Path $source "repo/$name")) -replace "`r`n", "`n").TrimEnd("`n") + "`n`n$marker`n# the project's own`n"
            ((Get-Content -Raw -LiteralPath (Join-Path $project ".$name")) -replace "`r`n", "`n") | Should -BeExactly $want -Because ".$name should be synced"
        }
    }

    It 'the console''s code page is as it was' -Skip:(-not $IsWindows) {
        "$after" | Should -Be '437'
    }
}

Describe 'Test-SharedVersion.ps1 after the update' {
    It 'the version check passes the submodule on the tag' {
        $check = Invoke-InProcess -Script $versionCheck -Parameters @{ Path = $project; Shared = $submodule }
        $check.Thrown | Should -BeNullOrEmpty -Because "it printed:`n$($check.Output)"
        $check.Code | Should -Be 0 -Because "it printed:`n$($check.Output)"
        $check.Output | Should -BeLikeExactly '*1 shared workflow refs match shared*'
    }

    It 'the version check fails a submodule past the tag' {
        Invoke-Checked { git -C $submodule commit --quiet --allow-empty -m 'Past the release' }
        try {
            $check = Invoke-InProcess -Script $versionCheck -Parameters @{ Path = $project; Shared = $submodule }
        } finally {
            Invoke-Checked { git -C $submodule checkout --quiet v1.0.1 }
        }
        $check.Thrown | Should -BeNullOrEmpty -Because "it printed:`n$($check.Output)"
        $check.Code | Should -Be 1 -Because "it printed:`n$($check.Output)"
        $check.Output | Should -BeLikeExactly "*not at v1.0.1's*"
    }
}
