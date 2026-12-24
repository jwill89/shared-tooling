#Requires -Version 7.6
# ci/Get-Dalamud.ps1, run in this process on archives made here and named by a file address,
# so nothing is fetched from the internet: the archive named with its own checksum is
# unpacked and its folder handed to the job; one with another checksum isn't unpacked, and
# what was there stays; and an address with no checksum, or the reverse, is refused.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../Scratch.psm1') -Force
    $get = Join-Path $PSScriptRoot '../../ci/Get-Dalamud.ps1'
    $scratch = Get-ScratchFolder -Name 'dalamud-test'
    $saved = Save-Environment -Name 'GITHUB_ENV'

    $files = New-Item -ItemType Directory -Path (Join-Path $scratch 'files')
    Set-Content -LiteralPath (Join-Path $files 'Dalamud.dll') -Value 'the library'
    # In a folder with a plain name: curl on Windows can't open a file address whose path
    # holds letters outside ASCII, which the scratch folder's does.
    $source = New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) "dalamud-$([guid]::NewGuid())")
    $archive = Join-Path $source 'latest.zip'
    [IO.Compression.ZipFile]::CreateFromDirectory($files, $archive)
    # Named as absolute: a cast alone takes a path on Linux for a relative address, and gives none.
    $address = [uri]::new($archive, [UriKind]::Absolute).AbsoluteUri
    $sum = (Get-FileHash -LiteralPath $archive -Algorithm SHA256).Hash.ToLowerInvariant()
    $folder = Join-Path $scratch 'dalamud'
    $jobEnv = Join-Path $scratch 'github-env'
}

AfterAll {
    Restore-Environment -Saved $saved
    Remove-Item -LiteralPath $scratch, $source -Recurse -Force -ErrorAction SilentlyContinue
}

Describe 'Get-Dalamud.ps1' {
    BeforeEach {
        $env:GITHUB_ENV = $jobEnv
        Set-Content -LiteralPath $jobEnv -Value 'BEFORE=1'
        Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        $null = New-Item -ItemType Directory -Path $folder
        Set-Content -LiteralPath (Join-Path $folder 'old.dll') -Value 'an earlier run''s'
    }

    It 'unpacks the archive that has the checksum, and hands its folder to the job' {
        & $get -Destination $folder -Url $address -Sha256 $sum 6>$null
        (Get-ChildItem -LiteralPath $folder).Name | Should -Be 'Dalamud.dll'
        Get-Content -LiteralPath $jobEnv | Should -Be 'BEFORE=1', "DALAMUD_HOME=$folder"
    }

    It 'unpacks nothing from an archive with another checksum' {
        { & $get -Destination $folder -Url $address -Sha256 ('0' * 64) 6>$null } | Should -Throw "*isn't the one expected*$sum*"
        (Get-ChildItem -LiteralPath $folder).Name | Should -Be 'old.dll'
        Get-Content -LiteralPath $jobEnv | Should -Be 'BEFORE=1'
    }

    It 'fails when the archive isn''t there' {
        { & $get -Destination $folder -Url "$address.gone" -Sha256 $sum 6>$null 2>$null } | Should -Throw "Couldn't fetch*"
    }

    It 'refuses an address without a checksum, and a checksum without an address' {
        { & $get -Destination $folder -Url $address } | Should -Throw '*needs both*'
        { & $get -Destination $folder -Sha256 $sum } | Should -Throw '*needs both*'
    }
}
