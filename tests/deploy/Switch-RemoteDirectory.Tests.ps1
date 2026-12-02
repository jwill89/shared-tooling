#Requires -Version 7.4
# Switch-RemoteDirectory's and Restore-RemoteDirectory's shell, replayed as root on a Linux
# host: a swap by renames with its files, every failure it rolls back, a run cut off at each
# point its record marks (staged, between the renames, after the swap, in a rollback) and
# retried, a first deploy, a live folder that is a link, and the vhost that goes in with the
# folder, against the host's real Apache, whose /etc/apache2 is copied first and put back.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'directory'
    $www = "$root/www"
    $live = "$www/dist"
    $log = "$root/log"

    # The live site (dist/ and .htaccess old, no conf.txt) and the upload (dist/, .htaccess
    # and conf.txt new) in the SSH user's home as site.tgz; prints the upload's SHA-256.
    $reset = @"
set -e
rm -rf '$www' '$root/releases' "`$HOME/.shared-deploy" '$log' "`$HOME/site.tgz" '$root/up'
rm -f '$root'/killed-*
mkdir -p '$live' '$root/up/dist'
echo old > '$live/index.html'
echo old-h > '$www/.htaccess'
echo new > '$root/up/dist/index.html'
echo added > '$root/up/dist/added.txt'
echo new-h > '$root/up/.htaccess'
echo conf > '$root/up/conf.txt'
(cd '$root/up' && tar -czf "`$HOME/site.tgz" dist .htaccess conf.txt)
sha256sum "`$HOME/site.tgz" | cut -d' ' -f1
"@
    $state = @"
cd '$www' 2>/dev/null || { echo no-root; exit 0; }
show() { if [ -e "`$1" ]; then cat "`$1"; else echo -; fi; }
st="`$HOME/.shared-deploy/swap-`$(ls "`$HOME/.shared-deploy" 2>/dev/null | sed -n 's/^swap-//p' | head -n 1)"
s="dist=`$(show dist/index.html) old=`$(show dist.old/index.html) new=`$(if [ -d dist.new ]; then echo yes; else echo -; fi)"
s="`$s link=`$(if [ -L dist ]; then echo yes; else echo -; fi) h=`$(show .htaccess) conf=`$(show conf.txt)"
s="`$s progress=`$(if [ -f "`$st/progress" ]; then cut -d' ' -f2 "`$st/progress"; else echo -; fi)"
s="`$s log=`$(if [ -f '$log' ]; then tr '\n' ',' < '$log'; else echo -; fi)"
echo "`$s"
"@
    function Initialize-Site {
        $r = Invoke-LinuxHost $reset
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
        $r.Lines[-1]
    }
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }
    $files = @{ '.htaccess' = "$www/.htaccess"; 'conf.txt' = "$www/conf.txt" }
    $after = "echo afterswap >> '$log'"
    $onRestore = "echo onrestore >> '$log'"
    function Get-Swap {
        param([string]$Sha256, [hashtable]$Extra = @{})
        $swap = @{ Archive = 'site.tgz'; Sha256 = $Sha256; ExpectedFileCount = 4; Live = $live; File = $files; AfterSwap = $after; OnRestore = $onRestore }
        foreach ($name in $Extra.Keys) { $swap[$name] = $Extra[$name] }
        Switch-RemoteDirectory @swap -AsScript
    }
    $swapped = 'dist=new old=old new=- link=- h=new-h conf=conf progress=done log=afterswap,'
    $restored = 'dist=old old=- new=- link=- h=old-h conf=- progress=- log=afterswap,onrestore,'
}

AfterAll {
    Close-LinuxHost
}

Describe 'Switch-RemoteDirectory' -Tag RemoteShell {
    It 'swaps the folder in, keeping the previous one, and moves each file into place' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site))
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match ([regex]::Escape("Swapped the new folder into $live."))
        Get-State | Should -Be $swapped
        (Invoke-LinuxHost "stat -c '%a' '$www/.htaccess' '$www/conf.txt'").Lines | Should -Be '644', '644'
    }

    It 'leaves no previous folder on a first deploy' {
        $sha = Initialize-Site
        $null = Invoke-LinuxHost "rm -rf '$live'"
        $r = Invoke-LinuxHost (Get-Swap $sha)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'dist=new old=- new=- link=- h=new-h conf=conf progress=done log=afterswap,'
    }

    It 'leaves the live folder untouched when -BeforeSwap fails' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ BeforeSwap = 'test -f "$new/missing.txt"' })
        $r.ExitCode | Should -Be 1
        Get-State | Should -Be 'dist=old old=- new=yes link=- h=old-h conf=- progress=staged log=-'
    }

    It 'puts the folder and files back, removes a file it added, and runs -OnRestore when -AfterSwap fails' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ AfterSwap = "$after; exit 7" })
        $r.ExitCode | Should -Be 7
        $r.Output | Should -Match 'putting the previous folder back'
        Get-State | Should -Be $restored
    }

    It 'puts the folder back and fails when -AfterSwap ends the step with exit 0' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ AfterSwap = "$after; exit 0" })
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'putting the previous folder back'
        Get-State | Should -Be $restored
    }

    It 'carries on from the staged folder when cut off after staging it' {
        $s = Get-Swap (Initialize-Site)
        $cut = 'if [ -n "$owner" ]; then chown -R'
        (Invoke-LinuxHost $s -KillBefore $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'dist=old old=- new=yes link=- h=old-h conf=- progress=staged log=-'
        $r = Invoke-LinuxHost $s -KillBefore $cut
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Carrying on from .*dist\.new, which this deploy''s cut-off attempt staged'
        Get-State | Should -Be $swapped
    }

    It 'puts the live folder back first when cut off between the two renames, then swaps' {
        $s = Get-Swap (Initialize-Site)
        $cut = 'mv "$new" "$live" ||'
        (Invoke-LinuxHost $s -KillBefore $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'dist=- old=old new=yes link=- h=old-h conf=- progress=swapped log=-'
        $r = Invoke-LinuxHost $s -KillBefore $cut
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $swapped
    }

    It 'runs the files and -AfterSwap again when cut off after the swap' {
        $s = Get-Swap (Initialize-Site) @{ AfterSwap = "$after; " + (Get-KillOnceLine -Name 'afterswap') }
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Carrying on after the swap'
        Get-State | Should -Be ($swapped -replace 'log=afterswap,', 'log=afterswap,afterswap,')
    }

    It 'swaps nothing on a retry cut off after the step finished, keeping the previous folder' {
        $s = Get-Swap (Initialize-Site)
        $at = 'printf ''%s'' "$token" > "$base/$key.step0"'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'already swapped'
        Get-State | Should -Be $swapped
    }

    It 'finishes a rollback cut off part way, and fails as that attempt did' {
        $s = Get-Swap (Initialize-Site) @{ AfterSwap = "$after; exit 7" }
        $cut = '    mv "$old" "$live"'
        (Invoke-LinuxHost $s -KillBefore $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'dist=- old=old new=- link=- h=new-h conf=conf progress=undoing log=afterswap,'
        $r = Invoke-LinuxHost $s -KillBefore $cut
        $r.ExitCode | Should -Be 4
        $r.Output | Should -Match 'finishing that'
        Get-State | Should -Be $restored
    }

    It 'passes over another deploy''s progress that never reached its swap' {
        $sha = Initialize-Site
        $key = & (Get-Module SharedDeploy) { param($Path) Get-PathKey -Value $Path } $live
        $null = Invoke-LinuxHost "mkdir -p `"`$HOME/.shared-deploy/swap-$key`" && echo 'other-token staged' > `"`$HOME/.shared-deploy/swap-$key/progress`""
        $r = Invoke-LinuxHost (Get-Swap $sha)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $swapped
    }

    It 'puts back what a deploy cut off after its swap changed before a new deploy swaps, so Restore-RemoteDirectory goes back to the folder before both' {
        $s = Get-Swap (Initialize-Site) @{ AfterSwap = "$after; " + (Get-KillOnceLine -Name 'cut-afterswap') }
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        # A new deploy, of a newer folder.
        $sha = (Invoke-LinuxHost "echo newer > '$root/up/dist/index.html' && cd '$root/up' && tar -czf `"`$HOME/site.tgz`" dist .htaccess conf.txt && sha256sum `"`$HOME/site.tgz`" | cut -d' ' -f1").Lines[-1]
        $r = Invoke-LinuxHost (Get-Swap $sha)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'dist=newer old=old new=- link=- h=new-h conf=conf progress=done log=afterswap,onrestore,afterswap,'
        $r.Output | Should -Match 'was cut off after its swap and never finished'
        $r = Invoke-LinuxHost (Restore-RemoteDirectory -Live $live -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'dist=old old=- new=- link=- h=old-h conf=- progress=done log=afterswap,onrestore,afterswap,'
    }

    It 'stops before anything changes when the upload lacks the folder' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ Item = 'missing' })
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'The upload has no folder missing'
        Get-State | Should -Be 'dist=old old=- new=- link=- h=old-h conf=- progress=- log=-'
    }

    It 'drops the previous folder and the record with -NoBackup' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ NoBackup = $true })
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'dist=new old=- new=- link=- h=new-h conf=conf progress=done log=afterswap,'
    }

    It 'gives the new folder and files to -Owner before the swap' {
        $r = Invoke-LinuxHost (Get-Swap (Initialize-Site) @{ Owner = 'www-data' })
        $r.ExitCode | Should -Be 0 -Because $r.Output
        (Invoke-LinuxHost "stat -c '%U' '$live' '$live/index.html' '$www/conf.txt'").Lines | Should -Be 'www-data', 'www-data', 'www-data'
    }

    It 'swaps a live folder that is a link as the link, and a rollback renames it back' {
        $sha = Initialize-Site
        $null = Invoke-LinuxHost "mkdir -p '$root/releases' && mv '$live' '$root/releases/r1' && ln -s '$root/releases/r1' '$live'"
        $r = Invoke-LinuxHost (Get-Swap $sha @{ AfterSwap = "$after; exit 7" })
        $r.ExitCode | Should -Be 7
        Get-State | Should -Be ($restored -replace 'link=-', 'link=yes')
        # The failed run used the upload up; a new deploy brings it again.
        $sha = (Invoke-LinuxHost "cd '$root/up' && tar -czf `"`$HOME/site.tgz`" dist .htaccess conf.txt && sha256sum `"`$HOME/site.tgz`" | cut -d' ' -f1").Lines[-1]
        $r = Invoke-LinuxHost (Get-Swap $sha)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        (Invoke-LinuxHost "test -L '$live.old' && readlink '$live.old'").Lines | Should -Be "$root/releases/r1"
    }
}

Describe 'Restore-RemoteDirectory' -Tag RemoteShell {
    It 'puts the previous folder and the files back after a deploy, and runs -OnRestore' {
        $null = Invoke-LinuxHost (Get-Swap (Initialize-Site))
        $r = Invoke-LinuxHost (Restore-RemoteDirectory -Live $live -OnRestore $onRestore -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be ($restored -replace 'progress=-', 'progress=done')
    }

    It 'fails, changing nothing, with no previous folder to put back' {
        $null = Initialize-Site
        $r = Invoke-LinuxHost (Restore-RemoteDirectory -Live $live -AsScript)
        $r.ExitCode | Should -Not -Be 0
        Get-State | Should -Be 'dist=old old=- new=- link=- h=old-h conf=- progress=- log=-'
    }
}

Describe 'Switch-RemoteDirectory with a vhost' -Tag RemoteShell {
    BeforeAll {
        $copy = Invoke-LinuxHost "rm -rf '$root/apache2' && cp -a /etc/apache2 '$root/apache2' && echo copied"
        if ($copy.Lines -notcontains 'copied') { throw "Could not copy /etc/apache2: $($copy.Output)" }
        $site = '/etc/apache2/sites-available/dir.example.com.conf'
        $vreset = @"
set -e
rm -f '$site'* /etc/apache2/sites-enabled/dir.example.com.conf
printf '<VirtualHost *:80>\n  ServerName dir.example.com\n  DocumentRoot $live\n</VirtualHost>\n' > '$root/up/site.conf'
(cd '$root/up' && tar -czf "`$HOME/site.tgz" dist .htaccess conf.txt site.conf)
sha256sum "`$HOME/site.tgz" | cut -d' ' -f1
"@
        function Initialize-Vhost {
            $null = Initialize-Site
            $r = Invoke-LinuxHost $vreset
            if ($r.ExitCode) { throw "vhost reset failed: $($r.Output)" }
            $r.Lines[-1]
        }
        $vstate = "echo `"dist=`$(cat '$live/index.html') file=`$(test -f '$site' && echo yes || echo -) link=`$(test -L /etc/apache2/sites-enabled/dir.example.com.conf && echo yes || echo -) rollback=`$(test -f '$site.rollback' && echo yes || echo -)`""
        function Get-Vhost { (Invoke-LinuxHost $vstate).Output.Trim() }
        $vhost = @{ Vhost = 'site.conf'; ServerName = 'dir.example.com' }
    }

    AfterAll {
        $back = Invoke-LinuxHost "rm -rf /etc/apache2 && cp -a '$root/apache2' /etc/apache2 && rm -rf '$root/apache2' && echo restored"
        if ($back.Lines -notcontains 'restored') { throw "/etc/apache2 was not put back: $($back.Output)" }
    }

    It 'installs and enables the vhost with the swap' {
        $s = Switch-RemoteDirectory -Archive 'site.tgz' -Sha256 (Initialize-Vhost) -ExpectedFileCount 5 -Live $live @vhost -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Vhost | Should -Be 'dist=new file=yes link=yes rollback=yes'
    }

    It 'refuses a vhost whose ServerName is not -ServerName, changing nothing' {
        $sha = Initialize-Vhost
        $s = Switch-RemoteDirectory -Archive 'site.tgz' -Sha256 $sha -ExpectedFileCount 5 -Live $live -Vhost 'site.conf' -ServerName 'other.example.com' -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Not -Be 0
        Get-Vhost | Should -Be 'dist=old file=- link=- rollback=-'
    }

    It 'puts the vhost back with the folder when -AfterSwap fails' {
        $s = Switch-RemoteDirectory -Archive 'site.tgz' -Sha256 (Initialize-Vhost) -ExpectedFileCount 5 -Live $live @vhost -AfterSwap 'exit 7' -AsScript
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 7
        Get-Vhost | Should -Be 'dist=old file=- link=- rollback=-'
    }

    It 'puts the vhost back with the folder on Restore-RemoteDirectory -ServerName' {
        $s = Switch-RemoteDirectory -Archive 'site.tgz' -Sha256 (Initialize-Vhost) -ExpectedFileCount 5 -Live $live @vhost -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 0
        $r = Invoke-LinuxHost (Restore-RemoteDirectory -Live $live -ServerName 'dir.example.com' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Vhost | Should -Be 'dist=old file=- link=- rollback=-'
    }
}
