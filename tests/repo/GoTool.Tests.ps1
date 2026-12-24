#Requires -Version 7.6
# repo/GoTool.psm1, imported into this process: Install-GoTool, with a scratch folder for the
# user's cache folder and a made-up tool. go install, which builds from the network, is a
# stand-in function that writes a file where GOBIN points, a global one since the module
# calls it. A self-hosted runner image's build is a file under a scratch CI_GO_TOOLS.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    Import-Module (Join-Path $PSScriptRoot '../../repo/GoTool.psm1') -Force
    $scratch = Get-ScratchFolder -Name 'go-tool-test'
    $saved = Save-Environment -Name 'LOCALAPPDATA', 'XDG_CACHE_HOME', 'GOBIN', 'CI_GO_TOOLS'
    $leaf = $IsWindows ? 'linter.exe' : 'linter'

    # Builds the tool, or fails with the code $fake.Code names; records each call and the
    # GOBIN it saw, and first runs $fake.Meanwhile, when set.
    $fake = @{ Calls = [System.Collections.Generic.List[string]]::new() }
    Set-Item -Path Function:Global:go -Value {
        $fake.Calls.Add($args -join ' ')
        $fake.GoBin = $env:GOBIN
        if ($fake.Meanwhile) {
            & $fake.Meanwhile
        }
        if (-not $fake.Code) {
            Set-Content -LiteralPath (Join-Path $env:GOBIN $leaf) -Value 'built'
        }
        $global:LASTEXITCODE = $fake.Code
    }

    function Install-Linter {
        Install-GoTool -Name 'Example Linter' -Program linter -Package example.com/cmd/linter/v2 -Version v2.3.4 6>$null
    }

    # Puts a file holding the text at the path, with its folder.
    function Add-Build {
        param([string] $Path, [string] $Text)
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $Path)
        Set-Content -LiteralPath $Path -Value $Text
    }
}

AfterAll {
    Remove-Item -Path Function:Global:go -ErrorAction SilentlyContinue
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Install-GoTool' {
    BeforeEach {
        # A cache folder of its own, so each case starts with nothing built.
        $cache = Join-Path $scratch "cache $([guid]::NewGuid().ToString('N').Substring(0, 8))"
        if ($IsWindows) {
            $env:LOCALAPPDATA = $cache
        } else {
            $env:XDG_CACHE_HOME = $cache
        }
        $tool = Join-Path $cache 'shared-tooling/linter'
        $built = Join-Path $tool "v2.3.4/$leaf"
        $env:GOBIN = Join-Path $scratch 'a GOBIN of its own'
        $env:CI_GO_TOOLS = $null
        $fake.Calls.Clear()
        $fake.Code = 0
        $fake.GoBin = $null
        $fake.Meanwhile = $null
    }

    It 'builds the version once, in a folder of its own, and returns that build after' {
        $gobin = $env:GOBIN
        $path = Install-Linter
        [IO.Path]::GetFullPath($path) | Should -BeExactly ([IO.Path]::GetFullPath($built))
        Get-Content -LiteralPath $path | Should -BeExactly 'built'
        $fake.Calls | Should -Be 'install example.com/cmd/linter/v2@v2.3.4'
        # Built beside the version's folder, then moved in.
        Split-Path -Leaf $fake.GoBin | Should -BeLikeExactly 'build-*'
        $env:GOBIN | Should -Be $gobin
        @(Get-ChildItem -LiteralPath $tool -Filter 'build-*') | Should -HaveCount 0

        Install-Linter | Should -BeExactly $path
        $fake.Calls | Should -HaveCount 1
    }

    It 'needs Go only to build' {
        Mock Get-Command { $null } -ModuleName GoTool -ParameterFilter { $Name -eq 'go' }
        { Install-Linter } | Should -Throw -ExpectedMessage 'Go is not on PATH: Example Linter is built with go install. Install Go (https://go.dev/dl/) and try again.'
        $fake.Calls | Should -HaveCount 0

        Add-Build -Path $built -Text 'built before'
        Get-Content -LiteralPath (Install-Linter) | Should -BeExactly 'built before'
    }

    It 'stops when the build fails, leaving nothing a later run would take for the tool' {
        $fake.Code = 1
        { Install-Linter } | Should -Throw -ExpectedMessage 'go install couldn''t build Example Linter v2.3.4 (exit 1).'
        Test-Path -LiteralPath $built | Should -BeFalse
        @(Get-ChildItem -LiteralPath $tool -Filter 'build-*') | Should -HaveCount 0
    }

    It 'keeps the build another run finished meanwhile' {
        $fake.Meanwhile = { Add-Build -Path $built -Text 'the other run''s' }
        Get-Content -LiteralPath (Install-Linter) | Should -BeExactly 'the other run''s'
        @(Get-ChildItem -LiteralPath $tool -Filter 'build-*') | Should -HaveCount 0
    }

    It 'returns the build a runner''s image holds of the version, and builds its own where the image holds another' {
        $env:CI_GO_TOOLS = Join-Path $scratch "go tools $([guid]::NewGuid().ToString('N').Substring(0, 8))"
        Add-Build -Path (Join-Path $env:CI_GO_TOOLS "example.com/cmd/linter/v2@v2.3.3/$leaf") -Text 'the image''s v2.3.3'
        Get-Content -LiteralPath (Install-Linter) | Should -BeExactly 'built'
        $fake.Calls | Should -HaveCount 1

        Add-Build -Path (Join-Path $env:CI_GO_TOOLS "example.com/cmd/linter/v2@v2.3.4/$leaf") -Text 'the image''s v2.3.4'
        Get-Content -LiteralPath (Install-Linter) | Should -BeExactly 'the image''s v2.3.4'
        $fake.Calls | Should -HaveCount 1
    }
}
