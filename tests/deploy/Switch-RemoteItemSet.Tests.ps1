#Requires -Version 7.4
# Switch-RemoteItemSet's and Restore-RemoteItemSet's shell, replayed as root on a Linux host:
# a plain deploy, every failure it rolls back, and a run cut off at each point that matters,
# then retried. The vhost cases run against the host's real Apache, whose /etc/apache2 is
# copied first and put back after.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'item-set'
    $www = "$root/www"
    $log = "$root/log"

    # The live site (app/ and config.php old, storage.txt not an item, no routes/), and the
    # upload (app/, config.php and routes/ new) in the SSH user's home as its.tgz.
    $reset = @"
set -e
rm -rf '$www' "`$HOME/.shared-deploy" '$log' "`$HOME/its.tgz"
rm -f '$root'/killed-*
mkdir -p '$www/app'
echo old > '$www/app/a.txt'
echo old > '$www/config.php'
echo keep > '$www/storage.txt'
if [ ! -f '$root/archive.tgz' ]; then
  rm -rf '$root/up'
  mkdir -p '$root/up/app' '$root/up/routes'
  echo new > '$root/up/app/a.txt'
  echo new > '$root/up/config.php'
  echo new > '$root/up/routes/web.php'
  (cd '$root/up' && tar -czf '$root/archive.tgz' app config.php routes)
fi
cp '$root/archive.tgz' "`$HOME/its.tgz"
"@
    # One line naming what is live, in the backup and stage, and in the step's record.
    $state = @"
cd '$www' 2>/dev/null || { echo no-root; exit 0; }
show() { if [ -e "`$1" ]; then cat "`$1"; else echo -; fi; }
s="app=`$(show app/a.txt) config=`$(show config.php) routes=`$(show routes/web.php) storage=`$(show storage.txt)"
s="`$s backup=`$(if [ -d .deploy-backup ]; then ls -A .deploy-backup | tr '\n' ',' ; else echo -; fi)"
s="`$s stage=`$(if [ -d .deploy-next ]; then echo yes; else echo -; fi)"
st=`$(ls -d "`$HOME"/.shared-deploy/items-* 2>/dev/null | head -n 1)
s="`$s progress=`$(if [ -n "`$st" ] && [ -f "`$st/progress" ]; then cut -d' ' -f2 "`$st/progress"; else echo -; fi)"
s="`$s new=`$(if [ -n "`$st" ] && [ -f "`$st/new" ]; then tail -n +2 "`$st/new" | tr '\n' ','; else echo -; fi)"
s="`$s log=`$(if [ -f '$log' ]; then tr '\n' ',' < '$log'; else echo -; fi)"
echo "`$s"
"@
    function Initialize-Site { $r = Invoke-LinuxHost $reset; if ($r.ExitCode) { throw "reset failed: $($r.Output)" } }
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }

    Initialize-Site
    $sha = ((Invoke-LinuxHost "sha256sum '$root/archive.tgz'").Lines[0] -split ' ')[0]
    $common = @{
        Archive           = 'its.tgz'
        Sha256            = $sha
        ExpectedFileCount = 3
        Root              = $www
        Item              = 'app', 'config.php', 'routes'
        OnRestore         = "echo onrestore >> '$log'"
    }
    $after = "echo afterswap >> '$log'"
    $swapped = 'app=new config=new routes=new storage=keep backup=app,config.php, stage=- progress=done new=routes, log=afterswap,'
    $untouched = 'app=old config=old routes=- storage=keep backup=- stage=- progress=- new=- log=-'
}

AfterAll {
    Close-LinuxHost
}

Describe 'Switch-RemoteItemSet' -Tag RemoteShell {
    BeforeEach { Initialize-Site }

    It 'swaps the items in a plain deploy, records the one it added, and is done' {
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap $after -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $swapped
    }

    It 'leaves the live items alone when cut off in -Prepare, and the retry starts over on a fresh stage' {
        $prepare = 'if [ -e "$stage/prepared" ]; then echo "stale stage" >&2; exit 9; fi; touch "$stage/prepared"; ' + "echo prepare >> '$log'; " + (Get-KillOnceLine -Name 'prepare')
        $s = Switch-RemoteItemSet @common -Prepare $prepare -AfterSwap $after -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-State | Should -Be 'app=old config=old routes=- storage=keep backup=- stage=yes progress=- new=- log=prepare,'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be ($swapped -replace 'log=afterswap,', 'log=prepare,prepare,afterswap,')
    }

    It 'finishes the renames when cut off between them, and runs -AfterSwap' {
        $s = Switch-RemoteItemSet @common -AfterSwap $after -AsScript
        $line = '    mv "$stage/$p" "$p"'
        $s | Should -Match ([regex]::Escape($line))
        $cut = $s.Replace($line, "    if [ `"`$p`" = config.php ]; then $(Get-KillOnceLine -Name 'renames'); fi`n$line")
        (Invoke-LinuxHost $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'app=new config=- routes=- storage=keep backup=app,config.php, stage=yes progress=swapped new=routes, log=-'
        $r = Invoke-LinuxHost $cut
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Carrying on after the swap'
        Get-State | Should -Be $swapped
    }

    It 'runs -AfterSwap again when cut off in it, and finishes' {
        $s = Switch-RemoteItemSet @common -AfterSwap ($after + '; ' + (Get-KillOnceLine -Name 'afterswap')) -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be ($swapped -replace 'log=afterswap,', 'log=afterswap,afterswap,')
    }

    It 'puts the items back, removes the one it added and runs -OnRestore when -AfterSwap fails' {
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap ($after + '; exit 7') -AsScript)
        $r.ExitCode | Should -Be 7
        $r.Output | Should -Match 'Removed routes, which the deploy added'
        Get-State | Should -Be 'app=old config=old routes=- storage=keep backup= stage=- progress=- new=routes, log=afterswap,onrestore,'
    }

    It 'puts the items back and fails when -AfterSwap ends the step with exit 0' {
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap ($after + '; exit 0') -AsScript)
        $r.ExitCode | Should -Be 1
        Get-State | Should -Be 'app=old config=old routes=- storage=keep backup= stage=- progress=- new=routes, log=afterswap,onrestore,'
    }

    It 'finishes a rollback cut off part way, and fails as that attempt did' {
        $s = Switch-RemoteItemSet @common -AfterSwap ($after + '; exit 7') -AsScript
        $line = '      mv "$backup/$p" "$p"'
        $s | Should -Match ([regex]::Escape($line))
        $cut = $s.Replace($line, "      if [ `"`$p`" = config.php ]; then $(Get-KillOnceLine -Name 'undo'); fi`n$line")
        (Invoke-LinuxHost $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'app=old config=- routes=new storage=keep backup=config.php, stage=yes progress=undoing new=routes, log=afterswap,'
        $r = Invoke-LinuxHost $cut
        $r.ExitCode | Should -Be 4
        $r.Output | Should -Match 'finishing that'
        Get-State | Should -Be 'app=old config=old routes=- storage=keep backup= stage=- progress=- new=routes, log=afterswap,onrestore,'
    }

    It 'swaps nothing on a retry cut off after the step finished, keeping the backup' {
        $s = Switch-RemoteItemSet @common -AfterSwap $after -AsScript
        (Invoke-LinuxHost $s -KillBefore 'printf ''%s'' "$token" > "$base/$key.step0"').ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $s -KillBefore 'printf ''%s'' "$token" > "$base/$key.step0"'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'already swapped its items'
        Get-State | Should -Be $swapped
    }

    It 'stops before the swap when an item is missing from the upload' {
        $missing = $common.Clone()
        $missing.Item = 'app', 'config.php', 'routes', 'missing.txt'
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @missing -AfterSwap $after -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'before the swap; the live items were not touched'
        Get-State | Should -Be $untouched
    }

    It 'drops the backup and the list of added items with -NoBackup' {
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap $after -NoBackup -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'app=new config=new routes=new storage=keep backup=- stage=- progress=done new=- log=afterswap,'
    }

    It 'passes over another deploy''s progress that finished' {
        $key = & (Get-Module SharedDeploy) { param($Root) Get-ItemSetKey -Root $Root -Backup '.deploy-backup' } $www
        $null = Invoke-LinuxHost "mkdir -p `"`$HOME/.shared-deploy/items-$key`" && echo 'other-token done' > `"`$HOME/.shared-deploy/items-$key/progress`""
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap $after -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $swapped
    }

    It 'puts back what a deploy cut off after its swap changed before a new deploy swaps, so Restore-RemoteItemSet goes back to the items before both' {
        $s = Switch-RemoteItemSet @common -AfterSwap ($after + '; ' + (Get-KillOnceLine -Name 'cut-afterswap')) -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        # A new deploy, with its own upload.
        $null = Invoke-LinuxHost "cp '$root/archive.tgz' `"`$HOME/its.tgz`""
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap $after -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be ($swapped -replace 'log=afterswap,', 'log=afterswap,onrestore,afterswap,')
        $r.Output | Should -Match 'was cut off after its swap and never finished'
        $r = Invoke-LinuxHost (Restore-RemoteItemSet -Root $www -Item 'app', 'config.php', 'routes' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Match '^app=old config=old routes=- storage=keep '
    }
}

Describe 'Restore-RemoteItemSet' -Tag RemoteShell {
    BeforeEach { Initialize-Site }

    It 'puts the items back after a deploy and removes the one it added' {
        $null = Invoke-LinuxHost (Switch-RemoteItemSet @common -AfterSwap $after -AsScript)
        $r = Invoke-LinuxHost (Restore-RemoteItemSet -Root $www -Item 'app', 'config.php', 'routes' -OnRestore "echo onrestore >> '$log'" -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'app=old config=old routes=- storage=keep backup= stage=- progress=done new=- log=afterswap,onrestore,'
    }
}

Describe 'Switch-RemoteItemSet with a vhost' -Tag RemoteShell {
    BeforeAll {
        $copy = Invoke-LinuxHost "rm -rf '$root/apache2' && cp -a /etc/apache2 '$root/apache2' && echo copied"
        if ($copy.Lines -notcontains 'copied') { throw "Could not copy /etc/apache2: $($copy.Output)" }
        $vreset = @"
set -e
rm -rf '$www' "`$HOME/.shared-deploy" '$log' "`$HOME/its.tgz" '$root/vup'
rm -f '$root'/killed-*
mkdir -p '$www/app' '$root/vup/app'
echo old > '$www/app/a.txt'
echo new > '$root/vup/app/a.txt'
printf '<VirtualHost *:80>\n  ServerName its.example.com\n  DocumentRoot $www\n</VirtualHost>\n' > '$root/vup/site.conf'
(cd '$root/vup' && tar -czf "`$HOME/its.tgz" app site.conf)
rm -f /etc/apache2/sites-available/its.example.com.conf* /etc/apache2/sites-enabled/its.example.com.conf
sha256sum "`$HOME/its.tgz" | cut -d' ' -f1
"@
        $vstate = "cd '$www'; echo `"app=`$(cat app/a.txt) file=`$(test -f /etc/apache2/sites-available/its.example.com.conf && echo yes || echo -) link=`$(test -L /etc/apache2/sites-enabled/its.example.com.conf && echo yes || echo -) rollback=`$(test -f /etc/apache2/sites-available/its.example.com.conf.rollback && echo yes || echo -) log=`$(tr '\n' , < '$log' 2>/dev/null)`""
        function Initialize-Vhost { (Invoke-LinuxHost $vreset).Lines[-1] }
        function Get-Vhost { (Invoke-LinuxHost $vstate).Output.Trim() }
        $vcommon = @{ Archive = 'its.tgz'; ExpectedFileCount = 2; Root = $www; Item = 'app'; Vhost = 'site.conf'; ServerName = 'its.example.com'; OnRestore = "echo onrestore >> '$log'" }
    }

    AfterAll {
        $back = Invoke-LinuxHost "rm -rf /etc/apache2 && cp -a '$root/apache2' /etc/apache2 && rm -rf '$root/apache2' && echo restored"
        if ($back.Lines -notcontains 'restored') { throw "/etc/apache2 was not put back: $($back.Output)" }
    }

    It 'puts the vhost back with the items when -AfterSwap fails' {
        $sha = Initialize-Vhost
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @vcommon -Sha256 $sha -AfterSwap "echo afterswap >> '$log'; exit 7" -AsScript)
        $r.ExitCode | Should -Be 7
        Get-Vhost | Should -Be 'app=old file=- link=- rollback=- log=afterswap,onrestore,'
    }

    It 'installs the vhost again on a retry cut off in -AfterSwap, and a restore then undoes both' {
        $sha = Initialize-Vhost
        $s = Switch-RemoteItemSet @vcommon -Sha256 $sha -AfterSwap ("echo afterswap >> '$log'; " + (Get-KillOnceLine -Name 'vhost')) -AsScript
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-Vhost | Should -Be 'app=new file=yes link=yes rollback=yes log=afterswap,'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'cut off after changing Apache'
        Get-Vhost | Should -Be 'app=new file=yes link=yes rollback=yes log=afterswap,afterswap,'

        $r = Invoke-LinuxHost (Restore-RemoteItemSet -Root $www -Item 'app' -ServerName 'its.example.com' -OnRestore "echo onrestore >> '$log'" -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Vhost | Should -Be 'app=old file=- link=- rollback=- log=afterswap,afterswap,onrestore,'
    }
}
