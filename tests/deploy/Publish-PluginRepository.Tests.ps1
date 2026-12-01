#Requires -Version 7.4
# Publish-PluginRepository's shell, replayed as root on a Linux host: the version checks made
# before anything changes, the repository folder swapped in, and a retry cut off after the
# swap, which must not check the version again once the live index already holds it.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'plugin'
    $live = "$root/www/plugin"
    $log = "$root/log"

    # A live repository at $Published (none for a first publish), and an upload whose index
    # says $Uploaded, in the SSH user's home as plugin.tgz; prints the upload's SHA-256.
    function Initialize-Repository {
        param([string]$Published, [string]$Uploaded)
        $index = '{{ "Name": "Example", "AssemblyVersion": "{0}" }}'
        $liveIndex = if ($Published) { "mkdir -p '$live'; printf '%s\n' '$($index -f $Published)' > '$live/repo.json'; echo old > '$live/plugin.zip'" } else { '' }
        $r = Invoke-LinuxHost @"
set -e
rm -rf '$root/www' '$root/up' "`$HOME/.shared-deploy" "`$HOME/plugin.tgz" '$log'
rm -f '$root'/killed-*
$liveIndex
mkdir -p '$root/up/plugin'
printf '%s\n' '$($index -f $Uploaded)' > '$root/up/plugin/repo.json'
echo new > '$root/up/plugin/plugin.zip'
(cd '$root/up' && tar -czf "`$HOME/plugin.tgz" plugin)
sha256sum "`$HOME/plugin.tgz" | cut -d' ' -f1
"@
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
        $r.Lines[-1]
    }
    function Get-Publish {
        param([string]$Sha256, [string]$Version, [string]$AfterSwap = "echo afterswap >> '$log'")
        Publish-PluginRepository -Archive 'plugin.tgz' -Sha256 $Sha256 -ExpectedFileCount 2 -Live $live -Version $Version -IndexPath 'repo.json' -AfterSwap $AfterSwap -AsScript
    }
    function Get-Published { (Invoke-LinuxHost "sed -n 's/.*`"AssemblyVersion`": `"\([^`"]*\)`".*/\1/p' '$live/repo.json' 2>/dev/null; cat '$live/plugin.zip' 2>/dev/null").Lines -join ' ' }
}

AfterAll {
    Close-LinuxHost
}

Describe 'Publish-PluginRepository' -Tag RemoteShell {
    It 'publishes the first version, with nothing live yet' {
        $r = Invoke-LinuxHost (Get-Publish (Initialize-Repository -Uploaded '1.0.0.0') '1.0.0.0')
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Publishing 1\.0\.0\.0 \(published now: none\)'
        Get-Published | Should -Be '1.0.0.0 new'
    }

    It 'publishes a higher version, keeping the previous repository' {
        $r = Invoke-LinuxHost (Get-Publish (Initialize-Repository -Published '1.0.0.9' -Uploaded '1.0.0.10') '1.0.0.10')
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Published | Should -Be '1.0.0.10 new'
        (Invoke-LinuxHost "cat '$live.old/plugin.zip'").Lines | Should -Be 'old'
    }

    It 'refuses a version that is not higher than the published one, changing nothing' -ForEach @(
        @{ Published = '1.2.0.0'; Uploaded = '1.2.0.0' }
        @{ Published = '1.2.0.0'; Uploaded = '1.1.9.9' }
    ) {
        $r = Invoke-LinuxHost (Get-Publish (Initialize-Repository -Published $Published -Uploaded $Uploaded) $Uploaded)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match "Version $([regex]::Escape($Uploaded)) is not higher than the published $([regex]::Escape($Published))"
        Get-Published | Should -Be "$Published old"
    }

    It 'refuses an upload whose index holds another version, changing nothing' {
        $r = Invoke-LinuxHost (Get-Publish (Initialize-Repository -Published '1.0.0.0' -Uploaded '1.0.0.2') '1.0.0.1')
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match "The uploaded repo\.json says '1\.0\.0\.2', not 1\.0\.0\.1"
        Get-Published | Should -Be '1.0.0.0 old'
    }

    It 'finishes a retry cut off after the swap without checking the version again' {
        $s = Get-Publish -Sha256 (Initialize-Repository -Published '1.0.0.0' -Uploaded '1.0.0.1') -Version '1.0.0.1' -AfterSwap ("echo afterswap >> '$log'; " + (Get-KillOnceLine -Name 'afterswap'))
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-Published | Should -Be '1.0.0.1 new'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Carrying on after the swap'
        Get-Published | Should -Be '1.0.0.1 new'
    }

    It 'puts the previous repository back when -AfterSwap fails' {
        $r = Invoke-LinuxHost (Get-Publish -Sha256 (Initialize-Repository -Published '1.0.0.0' -Uploaded '1.0.0.1') -Version '1.0.0.1' -AfterSwap 'exit 7')
        $r.ExitCode | Should -Be 7
        Get-Published | Should -Be '1.0.0.0 old'
    }
}
