#Requires -Version 7.4
# Install-HostConfig's and Restore-HostConfig's shell, replayed as root on a Linux host with a
# real cron file and systemd units: a first install, files installed only where they differ,
# the checks that refuse before anything changes, every failure putting everything back, a
# run cut off at each point that matters, then retried, and the step as a swap's -AfterSwap.
# The worker sleeps, or serves its folder with python3 for -HealthUrl, or exits at once.

BeforeAll {
    Import-Module (Join-Path $PSScriptRoot '../../deploy/pwsh/SharedDeploy.psd1') -Force
    Import-Module (Join-Path $PSScriptRoot 'LinuxHost.psm1') -Force
    $root = Initialize-LinuxHost -Name 'host-config'
    $port = 18432

    # The paths every host script below names, and the files a deploy ships: unit <name> <rev>
    # writes a unit, cron <rev> the cron file.
    $prelude = @"
root='$root'
port='$port'
record=/var/lib/shared-deploy/sdt-hc/rollback
units=/etc/systemd/system
cronfile=/etc/cron.d/sdt-hc
"@ + "`n" + @'
unit() {
  case "$1:$2" in
    *.timer:*) printf '[Unit]\nDescription=%s %s\n\n[Timer]\nOnCalendar=yearly\n\n[Install]\nWantedBy=timers.target\n' "$1" "$2" ;;
    sdt-hc-tick.service:*) printf '[Unit]\nDescription=%s %s\n\n[Service]\nType=oneshot\nExecStart=/bin/true\n' "$1" "$2" ;;
    *:bad) printf '[Unit]\nDescription=%s %s\n\n[Service]\nExecStart=/bin/sh -c "exit 3"\n\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2" ;;
    *:web) printf '[Unit]\nDescription=%s %s\n\n[Service]\nExecStart=/usr/bin/python3 -m http.server --bind 127.0.0.1 %s --directory %s\n\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2" "$port" "$root" ;;
    *) printf '[Unit]\nDescription=%s %s\n\n[Service]\nExecStart=/bin/sleep infinity\n\n[Install]\nWantedBy=multi-user.target\n' "$1" "$2" ;;
  esac
}
cron() {
  case "$1" in
    bad) printf '# bad\nSHELL=/bin/sh\n0 4 * * * true\n' ;;
    nouser) printf '# nouser\n0 4 * * * sdt-no-user true\n' ;;
    *) printf '# %s\nSHELL=/bin/sh\nMAILTO=""\n0 4 * * * root true\n@daily daemon true\n' "$1" ;;
  esac
}
'@
    # Every unit, cron file and record of this suite gone, whatever a cut-off run left.
    $clear = @'
for u in sdt-hc-worker.service sdt-hc-tick.timer sdt-hc-tick.service; do
  systemctl stop "$u" 2>/dev/null || true
  systemctl disable --quiet "$u" 2>/dev/null || true
done
rm -f "$units"/sdt-hc-* "$units"/*.wants/sdt-hc-* "$cronfile"
systemctl daemon-reload
systemctl reset-failed 'sdt-hc-*' 2>/dev/null || true
rm -rf /var/lib/shared-deploy/sdt-hc
'@
    # The previous deploy, live: each of $live at rev1 (cron the cron file), the worker
    # enabled and running unless $stopped, the timer enabled and started.
    $setup = @'
set -e
rm -rf "$root/up" "$root/site" "$HOME/.shared-deploy" "$HOME/hc.tgz"
rm -f "$root"/killed-*
for u in $live; do
  case "$u" in
    cron) cron rev1 > "$cronfile" ;;
    *) unit "$u" rev1 > "$units/$u" ;;
  esac
done
systemctl daemon-reload
for u in $live; do
  case "$u" in
    cron|sdt-hc-tick.service) ;;
    sdt-hc-worker.service) systemctl enable --quiet "$u"; if [ -z "$stopped" ]; then systemctl start "$u"; fi ;;
    *) systemctl enable --quiet --now "$u" ;;
  esac
done
'@
    # One line: the cron file's revision, the worker's and the timer's unit revision, whether
    # each is enabled and active, and the step's record, its paths shortened.
    $state = $prelude + "`n" + @'
c=-
if [ -f "$cronfile" ]; then c=$(head -n 1 "$cronfile" | sed 's/^# //'); fi
u() {
  r=-
  if [ -f "$units/$1" ]; then r=$(sed -n 's/^Description=[^ ]* //p' "$units/$1"); fi
  e=$(systemctl is-enabled "$1" 2>/dev/null) || true
  case "$e" in ''|not-found) e=- ;; esac
  a=$(systemctl is-active "$1" 2>/dev/null) || true
  if [ "$r" = - ] && [ "$a" != active ]; then a=-; fi
  echo "$r/$e/$a"
}
rec=-
if [ -f "$record" ]; then rec=$(tail -n +2 "$record" | sed -e 's#/etc/cron.d/##' -e "s#$units/##" | tr '\n' ','); fi
echo "cron=$c worker=$(u sdt-hc-worker.service) tick=$(u sdt-hc-tick.timer) record=$rec"
'@

    function Initialize-Host {
        param([string[]]$Live = @('cron', 'sdt-hc-worker.service'), [switch]$Stopped)
        $text = @($prelude, $clear, "live='$($Live -join ' ')'", "stopped='$(if ($Stopped) { '1' })'", $setup) -join "`n"
        $r = Invoke-LinuxHost $text
        if ($r.ExitCode) { throw "reset failed: $($r.Output)" }
    }
    function Initialize-Upload {
        # The deploy's archive in the SSH user's home: the cron file at -Cron's revision (with
        # -Crlf, with Windows line endings and no newline at its end), the units given as
        # name = revision, and with -Site the site's app/a.txt.
        param([string]$Cron = 'rev2', [System.Collections.IDictionary]$Unit = [ordered]@{}, [switch]$Crlf, [switch]$Site)
        $lines = [System.Collections.Generic.List[string]]@($prelude, 'set -e', 'rm -rf "$root/up"', 'mkdir -p "$root/up/deploy"')
        if ($Crlf) {
            $lines.Add("cron $Cron | sed 's/`$/\r/' | head -c -1 > `"`$root/up/deploy/sdt-hc.cron`"")
        } elseif ($Cron) {
            $lines.Add("cron $Cron > `"`$root/up/deploy/sdt-hc.cron`"")
        }
        foreach ($name in $Unit.Keys) { $lines.Add("unit $name $($Unit[$name]) > `"`$root/up/deploy/$name`"") }
        if ($Site) { $lines.Add('mkdir -p "$root/up/app" && echo new > "$root/up/app/a.txt"') }
        $lines.Add('cd "$root/up" && tar -czf "$HOME/hc.tgz" * && sha256sum "$HOME/hc.tgz" | cut -d" " -f1 && find . -type f | wc -l')
        $r = Invoke-LinuxHost ($lines -join "`n")
        if ($r.ExitCode) { throw "upload failed: $($r.Output)" }
        @{ Archive = 'hc.tgz'; Sha256 = $r.Lines[-2]; ExpectedFileCount = [int]$r.Lines[-1] }
    }
    function Get-State { (Invoke-LinuxHost $state).Output.Trim() }
    function Get-HostValue { param([string]$Command) (Invoke-LinuxHost ($prelude + "`n" + $Command)).Output.Trim() }

    $null = Invoke-LinuxHost ($prelude + "`n" + $clear)
    $config = @{
        Name          = 'sdt-hc'
        CronFile      = 'deploy/sdt-hc.cron'
        Unit          = 'deploy/sdt-hc-worker.service', 'deploy/sdt-hc-tick.timer', 'deploy/sdt-hc-tick.service'
        Service       = 'sdt-hc-worker'
        SettleSeconds = 1
    }
    $workerOnly = $config.Clone()
    $workerOnly.Unit = 'deploy/sdt-hc-worker.service'
    $allRev2 = [ordered]@{ 'sdt-hc-worker.service' = 'rev2'; 'sdt-hc-tick.timer' = 'rev2'; 'sdt-hc-tick.service' = 'rev2' }
    $installed = 'cron=rev2 worker=rev2/enabled/active tick=rev2/enabled/active record=file changed sdt-hc,file changed sdt-hc-worker.service,file new sdt-hc-tick.timer,file new sdt-hc-tick.service,done,'
    $previous = 'cron=rev1 worker=rev1/enabled/active tick=-/-/- record=-'
    $workerPid = 'systemctl show -p MainPID --value sdt-hc-worker.service'
    $look = 'echo "$(stat -c %y "$cronfile") $(stat -c %y "$units/sdt-hc-worker.service") $(systemctl show -p ActiveEnterTimestampMonotonic --value sdt-hc-tick.timer)"'
}

AfterAll {
    $null = Invoke-LinuxHost ($prelude + "`n" + $clear)
    Close-LinuxHost
}

Describe 'Install-HostConfig' -Tag RemoteShell {
    It 'installs the cron file LF-only with a newline at its end, enables the new worker, enables and starts the new timer, and checks the worker' {
        Initialize-Host -Live @()
        $up = Initialize-Upload -Unit $allRev2 -Crlf
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Active: sdt-hc-worker'
        Get-State | Should -Be 'cron=rev2 worker=rev2/enabled/active tick=rev2/enabled/active record=file new sdt-hc,file new sdt-hc-worker.service,file new sdt-hc-tick.timer,file new sdt-hc-tick.service,done,'
        Get-HostValue 'cron rev2 | cmp - "$cronfile" && stat -c "%U:%G %a" "$cronfile" "$units/sdt-hc-worker.service"' | Should -Be "root:root 644`nroot:root 644"
    }

    It 'installs the units with -UnitMode' {
        Initialize-Host -Live @()
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -UnitMode '600' -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-HostValue 'stat -c "%U:%G %a" "$units/sdt-hc-worker.service"' | Should -Be 'root:root 600'
    }

    It 'leaves every file alone when nothing differs, restarting the worker and not the timer' {
        Initialize-Host -Live 'cron', 'sdt-hc-worker.service', 'sdt-hc-tick.timer', 'sdt-hc-tick.service'
        $before = Get-HostValue $look
        $pid0 = Get-HostValue $workerPid
        $up = Initialize-Upload -Cron 'rev1' -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev1'; 'sdt-hc-tick.timer' = 'rev1'; 'sdt-hc-tick.service' = 'rev1' }) -Crlf
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        @($r.Lines -match '^Installed ') | Should -BeNullOrEmpty
        Get-State | Should -Be 'cron=rev1 worker=rev1/enabled/active tick=rev1/enabled/active record=done,'
        Get-HostValue $look | Should -Be $before
        Get-HostValue $workerPid | Should -Not -Be $pid0 -Because 'the worker restarts on the code now in place'
    }

    It 'restarts a changed timer that runs, and the worker on its changed unit' {
        Initialize-Host -Live 'cron', 'sdt-hc-worker.service', 'sdt-hc-tick.timer', 'sdt-hc-tick.service'
        $before = Get-HostValue $look
        $up = Initialize-Upload -Cron 'rev1' -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev2'; 'sdt-hc-tick.timer' = 'rev2'; 'sdt-hc-tick.service' = 'rev1' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be 'cron=rev1 worker=rev2/enabled/active tick=rev2/enabled/active record=file changed sdt-hc-worker.service,file changed sdt-hc-tick.timer,done,'
        (Get-HostValue $look -split ' ')[-1] | Should -Not -Be ($before -split ' ')[-1]
    }

    It 'refuses before anything changes when <Why>' -ForEach @(
        @{ Why = 'a cron line is not a schedule, a user and a command'; Cron = 'bad'; Units = 'all'; Message = 'deploy/sdt-hc.cron has a line that is not a schedule, a user and a command \(line 3 \); nothing was changed' }
        @{ Why = 'a cron job runs as a user the host does not have'; Cron = 'nouser'; Units = 'all'; Message = 'deploy/sdt-hc.cron runs a job as sdt-no-user, who does not exist on the host; nothing was changed' }
        @{ Why = 'a unit is missing from the upload'; Cron = 'rev2'; Units = 'worker'; Message = 'The upload has no deploy/sdt-hc-tick.timer; nothing was changed' }
    ) {
        Initialize-Host
        $pid0 = Get-HostValue $workerPid
        $files = if ($Units -eq 'all') { $allRev2 } else { [ordered]@{ 'sdt-hc-worker.service' = 'rev2' } }
        $up = Initialize-Upload -Cron $Cron -Unit $files
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 3
        $r.Output | Should -Match $Message
        Get-State | Should -Be $previous
        Get-HostValue $workerPid | Should -Be $pid0
    }

    It 'puts every file back, removes the new timer, and restarts the worker that ran, when the worker does not stay active' {
        Initialize-Host
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'bad'; 'sdt-hc-tick.timer' = 'rev2'; 'sdt-hc-tick.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'sdt-hc-worker did not stay active'
        $r.Output | Should -Match 'Putting the cron file and units back \(exit 1\)'
        $r.Output | Should -Match 'Removed /etc/systemd/system/sdt-hc-tick.timer \(new in the deploy\)'
        Get-State | Should -Be $previous
    }

    It 'stops a worker that was not running before when the deploy fails' {
        Initialize-Host -Stopped
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'bad' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -AsScript)
        $r.ExitCode | Should -Be 1
        Get-State | Should -Match '^cron=rev1 worker=rev1/enabled/(inactive|failed) tick=-/-/- record=-$'
    }

    It 'waits for -HealthUrl, built from the env file, and succeeds once it answers' {
        Initialize-Host
        $null = Get-HostValue "printf 'SDT_ADDR=127.0.0.1:%s\n' `"`$port`" > `"`$root/app.env`""
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'web' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -HealthUrl 'http://{SDT_ADDR}/' -EnvFile "$root/app.env" -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match "sdt-hc-worker answered http://127.0.0.1:$port/"
        Get-State | Should -Be 'cron=rev2 worker=web/enabled/active tick=-/-/- record=file changed sdt-hc,file changed sdt-hc-worker.service,done,'
    }

    It 'puts everything back when -HealthUrl does not answer in time' {
        Initialize-Host
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -HealthUrl "http://127.0.0.1:$port/" -HealthTimeoutSeconds 3 -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match "sdt-hc-worker did not answer http://127.0.0.1:$port/ within 3s"
        Get-State | Should -Be $previous
    }

    It 'puts the cron file back on the retry when cut off between it and the units, then installs again' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $s = Install-HostConfig @up @config -AsScript
        $at = '  cfg_put "$cfg_work/$name" "$live" "$cfg_unit_mode" root root'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Be 'cron=rev2 worker=rev1/enabled/active tick=-/-/- record=file changed sdt-hc,'
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier attempt was cut off part way'
        $r.Output | Should -Match 'Put back /etc/cron.d/sdt-hc'
        Get-State | Should -Be $installed
    }

    It 'puts the units back and removes the started timer on the retry when cut off before the restart, then installs again' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $s = Install-HostConfig @up @config -AsScript
        (Invoke-LinuxHost $s -KillBefore 'svc_restart $cfg_services').ExitCode | Should -Be 137
        Get-State | Should -Be ($installed -replace 'done,$', '')
        $r = Invoke-LinuxHost $s -KillBefore 'svc_restart $cfg_services'
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Removed /etc/systemd/system/sdt-hc-tick.timer \(new in the deploy\)'
        Get-State | Should -Be $installed
    }

    # The retry finds the worker as the cut-off attempt left it, failed on the new unit; the
    # note its first attempt wrote says it ran before the deploy.
    It 'finishes a rollback cut off part way on the retry, fails as that attempt did, and leaves the worker that ran before running' {
        Initialize-Host
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'bad'; 'sdt-hc-tick.timer' = 'rev2'; 'sdt-hc-tick.service' = 'rev2' })
        $s = Install-HostConfig @up @config -AsScript
        $line = "      *:new)`n"
        $s | Should -Match ([regex]::Escape($line))
        $cut = $s.Replace($line, $line + '        ' + (Get-KillOnceLine -Name 'undo') + "`n")
        (Invoke-LinuxHost $cut).ExitCode | Should -Be 137
        Get-State | Should -Be 'cron=rev2 worker=bad/enabled/failed tick=rev2/enabled/active record=file changed sdt-hc,file changed sdt-hc-worker.service,file new sdt-hc-tick.timer,file new sdt-hc-tick.service,'
        $r = Invoke-LinuxHost $cut
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'An earlier attempt was cut off part way'
        Get-State | Should -Be $previous
    }

    It 'puts back what a deploy cut off part way changed before a new deploy installs, keeping the previous copies Restore-HostConfig needs' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        (Invoke-LinuxHost (Install-HostConfig @up @config -AsScript) -KillBefore 'svc_restart $cfg_services').ExitCode | Should -Be 137
        $up = Initialize-Upload -Unit $allRev2
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'An earlier deploy was cut off part way and never finished'
        Get-State | Should -Be $installed
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $previous
    }

    It 'stops a worker that was not running before the deploy when a retry after the step finished fails' {
        Initialize-Host -Stopped
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev2' })
        $s = Install-HostConfig @up @workerOnly -AsScript
        $at = 'printf ''%s'' "$token" > "$base/$key.step0"'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -BeLike 'cron=rev2 worker=rev2/enabled/active tick=-/-/- record=file changed sdt-hc,file changed sdt-hc-worker.service,*'
        # The retry meets a worker that no longer starts.
        $null = Get-HostValue 'unit sdt-hc-worker.service bad > "$(ls -d "$HOME"/.shared-deploy/*.bundle)/deploy/sdt-hc-worker.service"'
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 1
        Get-State | Should -Match '^cron=rev1 worker=rev1/enabled/(inactive|failed) tick=-/-/- record=-$'
    }

    It 'installs again on a retry cut off after the step finished, ending where the first attempt did' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $s = Install-HostConfig @up @config -AsScript
        $at = 'printf ''%s'' "$token" > "$base/$key.step0"'
        (Invoke-LinuxHost $s -KillBefore $at).ExitCode | Should -Be 137
        Get-State | Should -Be $installed
        $r = Invoke-LinuxHost $s -KillBefore $at
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be $installed
    }

    It 'drops the record and the previous copies with -NoBackup' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -NoBackup -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        Get-State | Should -Be ($installed -replace 'record=.*', 'record=-')
        Get-HostValue 'ls -A /var/lib/shared-deploy/sdt-hc | tr "\n" ,' | Should -Be 'active,lock,'
    }

    It 'runs as a swap''s -AfterSwap, whose failure puts the files back and then the code, and -OnRestore restarts the worker on it' {
        Initialize-Host
        $null = Get-HostValue 'mkdir -p "$root/site/app" && echo old > "$root/site/app/a.txt"'
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'bad' }) -Site
        $step = Install-HostConfig @workerOnly -AsStep
        $onRestore = "systemctl reset-failed sdt-hc-worker; systemctl restart sdt-hc-worker; echo onrestore >> '$root/log'"
        $r = Invoke-LinuxHost (Switch-RemoteItemSet @up -Root "$root/site" -Item 'app' -AfterSwap $step -OnRestore $onRestore -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'putting the previous items back'
        Get-HostValue 'cat "$root/site/app/a.txt" "$root/log"; rm -f "$root/log"' | Should -Be "old`nonrestore"
        Get-State | Should -Be $previous
    }
}

Describe 'Restore-HostConfig' -Tag RemoteShell {
    It 'puts back the cron file and the units the last deploy changed, removes the timer it added, and restarts the worker' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $pid0 = Get-HostValue $workerPid
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'Back up: sdt-hc-worker'
        Get-State | Should -Be $previous
        Get-HostValue $workerPid | Should -Not -Be $pid0
        Get-HostValue 'ls -A /var/lib/shared-deploy/sdt-hc | tr "\n" ,' | Should -Be 'active,lock,'
    }

    It 'only restarts the worker when the last deploy changed nothing' {
        Initialize-Host
        $up = Initialize-Upload -Cron 'rev1' -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev1' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $pid0 = Get-HostValue $workerPid
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'The last deploy changed no cron file or unit; nothing to put back'
        Get-State | Should -Be $previous
        Get-HostValue $workerPid | Should -Not -Be $pid0
    }

    It 'has nothing to put back after a deploy with -NoBackup, and leaves its files' {
        Initialize-Host
        $up = Initialize-Upload -Unit ([ordered]@{ 'sdt-hc-worker.service' = 'rev2' })
        $r = Invoke-LinuxHost (Install-HostConfig @up @workerOnly -NoBackup -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'nothing to put back'
        Get-State | Should -Be 'cron=rev2 worker=rev2/enabled/active tick=-/-/- record=-'
    }

    It 'waits for a run of the same step that holds the record''s lock' {
        Initialize-Host
        $up = Initialize-Upload -Unit $allRev2
        $r = Invoke-LinuxHost (Install-HostConfig @up @config -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $null = Get-HostValue 'exec 8> "${record%/*}/lock"; flock 8; sleep 3 >/dev/null 2>&1 &'
        $watch = [System.Diagnostics.Stopwatch]::StartNew()
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 0 -Because $r.Output
        $r.Output | Should -Match 'waiting for it to end'
        $watch.Elapsed.TotalSeconds | Should -BeGreaterThan 2
        Get-State | Should -Be $previous
    }

    It 'fails when a worker does not come back up' {
        Initialize-Host
        $r = Invoke-LinuxHost (Restore-HostConfig -Name 'sdt-hc' -Service 'sdt-hc-worker', 'sdt-hc-none' -SettleSeconds 1 -AsScript)
        $r.ExitCode | Should -Be 1
        $r.Output | Should -Match 'Did not come back up: sdt-hc-none'
    }
}
