#Requires -Version 7.4
# Invoke-DeployBundle's shell, replayed as root on a Linux host: the upload checked before
# anything runs, each step in a subshell of its own, a failed or cut-off run resumed from the
# checked upload with its finished steps skipped, the lock a retry waits on, and a run that
# already finished answering so.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'bundle'
    $log = "$root/log"

    # An upload of three files, one of them private and in a private folder owned by another
    # user, in the SSH user's home as bundle.tgz; prints its SHA-256.
    $reset = @"
set -e
rm -rf "`$HOME/.shared-deploy" "`$HOME/bundle.tgz" '$log' '$root/up' '$root/flag'
rm -f '$root'/killed-*
mkdir -p '$root/up/site/private'
echo one > '$root/up/site/one.txt'
echo two > '$root/up/site/private/two.txt'
echo three > '$root/up/three.txt'
chmod 600 '$root/up/site/private/two.txt'
chmod 700 '$root/up/site/private'
chown -R 1234:1234 '$root/up'
(cd '$root/up' && tar -czf "`$HOME/bundle.tgz" site three.txt)
sha256sum "`$HOME/bundle.tgz" | cut -d' ' -f1
"@
    function Initialize-Upload {
        $r = Invoke-LinuxHost $reset
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
        $r.Lines[-1]
    }
    function Get-Log { (Invoke-LinuxHost "if [ -f '$log' ]; then tr '\n' , < '$log'; fi").Output.Trim() }
    function Get-Bundle {
        param([string]$Sha256, [string[]]$Step, [int]$Count = 3)
        Invoke-DeployBundle -Archive 'bundle.tgz' -Sha256 $Sha256 -ExpectedFileCount $Count -Step $Step -AsScript
    }
    $done = "echo done >> '$log'"
}

AfterAll {
    Close-LinuxHost
}

Describe 'Invoke-DeployBundle' -Tag RemoteShell {
    It 'checks the upload, runs each step in order, and removes the upload and its staging' {
        $sha = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle $sha "echo s0 >> '$log'", "echo s1 >> '$log'")
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Upload checked: 3 files, SHA-256 matches'
        $r.Output | Should -Match 'Deploy finished on the host'
        Get-Log | Should -Be 's0,s1,'
        (Invoke-LinuxHost 'ls -A "$HOME"; ls -A "$HOME/.shared-deploy" | sed "s/^[0-9a-f]*//"').Output -replace "`n", ' ' | Should -Be '.shared-deploy .deployed .lock'
    }

    It 'gives the steps the files with the server''s owner and modes, not the archive''s' {
        $sha = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle $sha 'cd "$bundle"; stat -c "%n %a %u" site site/private site/private/two.txt three.txt')
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Lines | Should -Contain 'site 755 0'
        $r.Lines | Should -Contain 'site/private 755 0'
        $r.Lines | Should -Contain 'site/private/two.txt 644 0'
        $r.Lines | Should -Contain 'three.txt 644 0'
    }

    It 'changes nothing when the upload''s SHA-256 differs' {
        $null = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle ('0' * 64) $done)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'does not match its SHA-256; nothing was changed'
        Get-Log | Should -BeNullOrEmpty
    }

    It 'changes nothing when the upload holds fewer files than expected' {
        $sha = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle $sha $done -Count 4)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'Incomplete upload: 3 of 4 files; nothing was changed'
        Get-Log | Should -BeNullOrEmpty
    }

    It 'fails, changing nothing, when the upload is missing' {
        $sha = Initialize-Upload
        $null = Invoke-LinuxHost 'rm -f "$HOME/bundle.tgz"'
        $r = Invoke-LinuxHost (Get-Bundle $sha $done)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match 'The upload is missing on the host'
    }

    It 'keeps an exit or a variable of one step in that step' {
        $sha = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle $sha 'x=1; exit 0', "echo `"x=`${x:-unset}`" >> '$log'")
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Log | Should -Be 'x=unset,'
    }

    It 'stops at a failed step, and a retry resumes from the checked upload, skipping the steps that finished' {
        $sha = Initialize-Upload
        $s = Get-Bundle $sha "echo s0 >> '$log'", "if [ ! -e '$root/flag' ]; then touch '$root/flag'; exit 5; fi; echo s1 >> '$log'", "echo s2 >> '$log'"
        (Invoke-LinuxHost $s).ExitCode | Should -Be 5
        Get-Log | Should -Be 's0,'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Resuming from the checked upload'
        Get-Log | Should -Be 's0,s1,s2,'
    }

    It 'resumes a run cut off in a step, running that step again from its start' {
        $sha = Initialize-Upload
        $s = Get-Bundle $sha "echo s0 >> '$log'", ("echo s1-start >> '$log'; " + (Get-KillOnceLine -Name 'step') + "; echo s1 >> '$log'"), "echo s2 >> '$log'"
        (Invoke-LinuxHost $s).ExitCode | Should -Be 137
        Get-Log | Should -Be 's0,s1-start,'
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-Log | Should -Be 's0,s1-start,s1-start,s1,s2,'
    }

    It 'answers a retry of a run that finished that it is already deployed' {
        $sha = Initialize-Upload
        $s = Get-Bundle $sha $done
        (Invoke-LinuxHost $s).ExitCode | Should -Be 0
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Already deployed'
        Get-Log | Should -Be 'done,'
    }

    It 'finishes a retry cut off after the last step, before or after the run was recorded, running no step again' -ForEach @(
        @{ Cut = 'printf ''%s'' "$token" > "$base/$key.deployed"'; Says = 'Deploy finished on the host' }
        @{ Cut = 'rm -f "$base/$key".step* "$base/$key.verified"'; Says = 'Already deployed'; Last = $true }
        @{ Cut = 'echo ''Deploy finished on the host.'''; Says = 'Already deployed' }
    ) {
        $sha = Initialize-Upload
        $s = Get-Bundle $sha $done
        # The final block's line, where the text also appears earlier in the script.
        $at = if ($Last) { $s.LastIndexOf($Cut) } else { $s.IndexOf($Cut) }
        $marked = $s.Substring(0, $at) + "# cut here`n" + $s.Substring($at)
        (Invoke-LinuxHost $marked -KillBefore '# cut here').ExitCode | Should -Be 137
        $r = Invoke-LinuxHost $marked -KillBefore '# cut here'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match $Says
        Get-Log | Should -Be 'done,'
    }

    It 'waits while an earlier attempt still holds the lock, then runs' {
        $sha = Initialize-Upload
        $s = Get-Bundle $sha $done
        $key = & (Get-Module SharedDeploy) { Get-PathKey -Value 'bundle.tgz' }
        # The holder's streams go nowhere, so this call returns while it still holds the lock.
        $null = Invoke-LinuxHost "mkdir -p `"`$HOME/.shared-deploy`"; (flock `"`$HOME/.shared-deploy/$key.lock`" sleep 3 </dev/null >/dev/null 2>&1 &); sleep 0.5"
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LinuxHost $s
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier attempt of this deploy is still running on the host; waiting for it to end'
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 1.5
        Get-Log | Should -Be 'done,'
    }

    It 'replaces a failed run''s staging when a new deploy of the same archive path arrives' {
        $sha = Initialize-Upload
        (Invoke-LinuxHost (Get-Bundle $sha 'exit 6')).ExitCode | Should -Be 6
        $sha = Initialize-Upload
        $r = Invoke-LinuxHost (Get-Bundle $sha 'test -f "$bundle/three.txt"', $done)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Upload checked'
        Get-Log | Should -Be 'done,'
    }
}
