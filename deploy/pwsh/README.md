# deploy/pwsh: the SharedDeploy module

One PowerShell module for the pieces every deploy script needs: settings, the SSH connection, the one archive a deploy ships, the atomic swap of a folder, a code set, a binary or a plugin repository, a Python service's environment, the service restart and its check, a site's cron file and workers, rollback, the daily backups and the pulls to the dev machine, and a smoke check after the deploy. Each function's help (`Get-Help <name> -Full`) gives the detail.

The module holds no host names, users, keys, tokens or addresses. Those stay in each project's git-ignored `scripts/deploy.config.ps1`, read through `Resolve-DeploySetting`.

## Setting names

Every project names the same thing the same way, as `$Deploy<Name>` in `deploy.config.ps1` and `$env:DEPLOY_<NAME>` in the environment. A project reads only the settings it needs, and its `scripts/deploy.config.example.ps1` lists them.

| Name | What it holds |
| --- | --- |
| `VpsHost`, `VpsUser`, `KeyPath` | The SSH connection: the host (a name, an IPv4 address, or an IPv6 address, bare or in brackets, which OpenSSH is handed without them), the user, the private key (PuTTY's `.ppk` for plink, OpenSSH's form for OpenSSH). Always required. |
| `HostKey` | Optional: the pin of the host's key, its `SHA256:<fingerprint>` or the key itself ([The host key pin](#the-host-key-pin)). Unset, PuTTY's cache or `~/.ssh/known_hosts` is used. |
| `Transport` | Optional: `Plink` or `OpenSSH`, the SSH client. Unset, plink on Windows and OpenSSH elsewhere. `$env:DEPLOY_TRANSPORT` works without the script asking for it. |
| `SiteUrl` | The address the smoke check fetches, as visitors reach it. |
| `ServiceName` | The systemd service. |
| `ServiceUser` | The account the service or site runs as. |
| `RemoteOptDir` | The folder that holds a service's binary. |
| `AppPort` | The loopback port the service listens on, which its vhost proxies to. |
| `EnvFile` | The service's root-only env file; `/etc/<service>/<service>.env` if unset. |
| `WebRoot` | The folder a site or PHP app lives in on the host. |
| `ServerName`, `ServerAlias` | The vhost's names; `ServerAlias` may hold several, space-separated. |
| `ServerAdmin` | The vhost's admin address. |
| `CertName` | The certificate: its folder's name under `/etc/letsencrypt/live`, not a path. |
| `BackupDir` | Where a backup the deploy installs writes, outside the web root. |

A project may add a setting outside these names, for something only it has (the folder its uploads live in, say), once its `AGENTS.md` names the setting and what it holds. It follows the same pattern: `$Deploy<Name>`, `$env:DEPLOY_<NAME>`, and a placeholder in `deploy.config.example.ps1`.

Some things are deliberately not settings:

- **Fixed paths:** the Cloudflare ranges file `mod_remoteip` reads is `/etc/apache2/cloudflare-ips.txt` on every host.
- **The vhost's file:** it is named after the service or the site's `ServerName` (see [The vhost](#the-vhost)), and the sites it replaces are disabled by the deploy, not by hand.
- **One-time changes on the host,** such as moving an env file: these are written steps in the project's `docs/ops.md`, under `Upgrading to x.y.z`.

## The shape of every deploy

Everything a deploy needs goes into ONE archive: the binary, systemd units, env templates, `.htaccess`, plugin files, the static `dist`. Then:

1. `Open-DeployConnection` opens one SSH connection and holds it for the whole run.
2. `Compress-DeployArchive` packs the archive and returns its SHA-256 and file count.
3. `Invoke-Upload` streams it to the host.
4. One remote run unpacks it to a staging folder, checks the SHA-256 and file count, and only then runs the steps: `Install-ServiceBinary`, `Switch-RemoteDirectory`, `Switch-RemoteItemSet` or `Publish-PluginRepository` on their own, or several of them as `-AsStep` blocks of one `Invoke-DeployBundle`.
5. `Invoke-SmokeCheck` fetches the site and, if it fails, runs the rollback.
6. For a project with a database: `Install-BackupTimer` keeps its daily backup installed and checked. A deploy brings no live data to the dev machine; a separate run of the same script fetches a copy when a problem needs one (`Copy-LiveDatabase`).
7. `Close-DeployConnection` in a `finally` block.

A host that runs `ufw limit ssh` refuses an address after six connections in 30 seconds. This shape holds one: every remote command rides the held connection, so a deploy with several targets (a backend, its frontend and a plugin) is one connection and one remote run, with no pauses between targets. On plink, an upload or download of 1 MB or more opens a connection of its own; on OpenSSH nothing does. The module opens at most four in any 30 seconds ([The one connection](#the-one-connection)).

Single-file uploads (`Send-File`, `Send-FileVerified`) stay for the rare case that cannot ship one archive.

## Requirements

- PowerShell 7.6 or later (`CompatiblePSEditions = 'Core'`), on Windows, Linux (WSL included) or macOS.
- The SSH client ([Two SSH clients](#two-ssh-clients)): on Windows PuTTY's `plink` 0.85 or later (connection sharing), on PATH or in `C:\Program Files\PuTTY`, with the key loaded in Pageant if it has a passphrase; elsewhere OpenSSH's `ssh` on PATH, 8.5 or later for a `HostKey` given as a fingerprint, with the key loaded in ssh-agent if it has a passphrase. pscp and scp are not used.
- The local `tar` for `Compress-DeployArchive` and `Sync-LiveFolder`: Windows' own `tar.exe` there, GNU tar on Linux, bsdtar on macOS.
- On the host: bash as the SSH user's shell, systemd (247 or later for `Get-ServiceMemory`), GNU coreutils (`sha256sum`, `cat`, `tac`, `sort -V`, `stat`, `cp --remove-destination`) and `awk`, `flock` (util-linux) for `Invoke-DeployBundle` and `Install-BackupTimer`, `sqlite3` and `gzip` for database snapshots and backups, GNU `tar` for a folder's, GNU `find` and `xargs` for `Sync-LiveFolder`, `runuser` (util-linux) to make a database snapshot as the database's own user and for an `-Owner` on `Install-PythonEnvironment`, `Copy-LiveDatabase`, `Copy-LiveFolder` or `Sync-LiveFolder`, `getent` for `Install-ServiceBinary -Owner`, `curl` for `-HealthUrl`, cron reading `/etc/cron.d` for a site's cron file, uv at `<app dir>/bin/uv` for `Install-PythonEnvironment` (with outbound HTTPS, to fetch a Python and the packages), and for a vhost, Apache in Debian's layout (`/etc/apache2` with `sites-available` and `sites-enabled`, and an `apachectl` that reads `APACHE_CONFDIR`).

## The one connection

`Open-DeployConnection` logs in once and holds that connection for the whole deploy, through one of two SSH clients ([Two SSH clients](#two-ssh-clients)). Every remote command then rides it and opens no connection of its own.

A remote script goes to the host on the client's standard input, never as its command: plink's shared connection ends a command over about 16 KB (`FATAL ERROR: Error 109: The pipe has been ended`) before the host runs any of it, while the connection itself stays up. The client's command is a short, fixed one that reads the script, checks its SHA-256, prints a line saying it started, and runs it as sshd would have (`$SHELL -c`), with an empty standard input and its errors merged into its output in order. So a script runs whole or not at all, up to the 128 KB Linux takes in one argument; a longer one is refused before anything is sent. A step that never started (the client could not connect, or the script arrived incomplete) fails saying none of it ran, rather than as a failure on the host, and is not retried unless the connection dropped.

A dropped connection is what the client itself says on its own error output (`Network error`, `Connection reset`, `client_loop: send disconnect` and the like), or the held connection's holder or master having gone. What a script prints never counts, since its errors reach the client's standard output: a step whose `journalctl` dump says "connection refused" failed on the host, and is not retried. A host key the client refuses (not known, changed, or not the `HostKey` pin) fails at once with a message of its own, never taken for the rate limit, and so does a host name the client cannot resolve (`Could not resolve hostname`).

Uploads and downloads stream through the client too: the archive is the standard input of `cat > <file>` on the host, and a download is the standard output of `cat <file>`, checked against the host's `sha256sum`. The module copies the bytes between the file and the client's pipes itself, since `Start-Process`'s redirection off Windows copies them as lines of text.

The module counts the connections it opens, the holder's or master's among them, and waits before a fifth in any 30 seconds, so `ufw limit ssh` never refuses one and a connection from elsewhere still gets through.

Before each remote step the holder or master is checked; if it has gone, a new one starts (one new connection) and a line says it reconnected. A step that failed because the connection dropped is retried once after reconnecting. A reconnect is tried at once, and only if it is refused (the ufw window) does it wait 35 seconds and try once more. Marker files in the SSH user's `~/.shared-deploy` let a retried remote run resume: steps that already finished are skipped, and a run that already completed says so and succeeds. See [Retries and records](#retries-and-records) for what a retried step does.

### Two SSH clients

The client is `-Transport` on `Open-DeployConnection` or `Resolve-DeployConnection` (a `Transport` setting piped in from `Resolve-DeploySetting` binds to it), else `$env:DEPLOY_TRANSPORT`, else plink on Windows and OpenSSH everywhere else. Windows' own `ssh.exe` cannot hold a shared connection (`ControlMaster` stops with `getsockname failed: Not a socket`), so every step there would open a connection of its own; OpenSSH is refused on Windows, saying so.

- **plink**, Windows' default. A hidden `plink -batch -share -N` logs in and holds the connection, and the module waits until `plink -share -shareexists` reports it is up. Every remote command runs as `plink -batch -share`. A channel of PuTTY's shared connection keeps a small fixed window, so it moves one window a round trip: about 0.5 MB/s to a host 30 ms away, where a 9 GB folder takes six hours. So a transfer of 1 MB or more (an `Invoke-Upload` or `Send-File` upload, a `Get-File` download, a `Sync-LiveFolder` batch) runs on a plink of its own, `plink -batch -noshare -a -x`, which PuTTY runs in its simple mode with no window limit: about 8 MB/s over the same link. `Get-File` reads the file's size and SHA-256 on the held connection first, to choose. A large transfer whose connection fails is tried once more after 35 seconds, and the held connection is left as it is. The holder runs in a Windows job object that ends it with the PowerShell process, even one that was killed.
- **OpenSSH**, the default on Linux, WSL and macOS. An OpenSSH master (`ssh -M -N` with `ControlMaster`, `ControlPath` and `ControlPersist`) logs in, moves itself into the background holding the connection, and the module waits until `ssh -O check` reports it is up. Every remote command, and every transfer whatever its size, runs as a channel of that master: an OpenSSH channel opens a 2 MB window, which moved 32 MB at 45 to 54 MB/s with 30 ms added, faster than a connection of its own (29 MB/s). A command that finds the master gone fails at once, saying so, where ssh would otherwise open a connection of its own that the module has not counted. Every call runs with `BatchMode`, the key alone (`IdentitiesOnly`), strict host key checking that never takes a key on DNS's word (`VerifyHostKeyDNS=no`), one TCP connection a try (`ConnectionAttempts=1`), no forwarding, and keepalives that end a master within a minute of its link dying, whatever the user's own ssh config says. The master's socket and the pin's known_hosts live in a folder of the connection's own, readable by this user alone, under the first of `$XDG_RUNTIME_DIR`, the temp folder and `/tmp` that can hold it: one whose socket path, with the 17 bytes ssh adds while it binds, fits a socket (103 bytes on macOS, 107 on Linux), holds no space, quote, `%` or `$`, and where no other user can rename what is in it. macOS's own temp folder is too long, so a deploy there uses `/tmp`.

`Close-DeployConnection` ends the holder or master, and `Fail` and the script's `trap` call it. PowerShell raises no exit event for a script run with `-File` or `-Command`, so one that ends without them leaves it: a plink holder on Windows ends with the PowerShell process anyway, through its job object, and an OpenSSH master is ended, with its folder removed, the next time the module opens a connection, or ends itself after 10 minutes with nothing riding it.

### The host key pin

`HostKey` pins the host's key, and both clients check it strictly: a key that differs fails at once, and nothing is ever added to a cache or a known_hosts file on first use. It takes any of these, read on the host:

| Form | From | plink | OpenSSH |
| --- | --- | --- | --- |
| `SHA256:<fingerprint>` | `ssh-keygen -lf /etc/ssh/ssh_host_ed25519_key.pub`, or as PuTTY prints it (`ssh-ed25519 255 SHA256:...`) | `-hostkey`, as given | checked against the key the host offers (`KnownHostsCommand`, OpenSSH 8.5 or later), with `UserKnownHostsFile` and `GlobalKnownHostsFile` empty |
| the key itself, `ssh-ed25519 AAAA...` | `cat /etc/ssh/ssh_host_ed25519_key.pub` | `-hostkey` with its SHA256 fingerprint | written as `* ssh-ed25519 AAAA...` to a known_hosts file of the connection's own, with `StrictHostKeyChecking=yes`, and on OpenSSH 8.5 or later `KnownHostsCommand=none`, so no command in the user's own ssh config vouches for another key |
| unset | | PuTTY's cache, which needs the key once: `plink -i <key> <user>@<host>` | `~/.ssh/known_hosts` with `StrictHostKeyChecking=yes`, which needs the key once: `ssh -i <key> <user>@<host> true` |

So a project's existing `SHA256:` pin works unchanged on both clients. A host offers its ed25519 key first, and a fingerprint alone says nothing of its key's type, so OpenSSH checks a bare fingerprint against the ed25519 key: pin that one. A fingerprint with its type in front (`ssh-rsa SHA256:...`, as PuTTY prints it) or as `ssh-keygen -l` prints it (`3072 SHA256:... (RSA)`), or the key itself, makes ssh ask for that type. An MD5 fingerprint still goes to plink; OpenSSH refuses it before connecting.

### Deploying from Linux or WSL

1. Install PowerShell 7.6 or later from Microsoft's package repository ([Installing PowerShell on Ubuntu](https://learn.microsoft.com/powershell/scripting/install/install-ubuntu)). Ubuntu already has the OpenSSH client and GNU tar.
2. Keep the key in OpenSSH's form in the Linux home, readable by its owner alone; ssh refuses a key others can read, and every file under `/mnt/c` reads as 0777. From a PuTTY key: `sudo apt install putty-tools`, then `puttygen key.ppk -O private-openssh -o ~/.ssh/deploy-key` and `chmod 600 ~/.ssh/deploy-key`. A key with a passphrase goes into ssh-agent first (`ssh-add ~/.ssh/deploy-key`), since ssh runs in batch mode.
3. Point `KeyPath` at it. `deploy.config.ps1` is per machine; a checkout shared with Windows through `/mnt/c` keeps its `.ppk` path there, and `$env:DEPLOY_KEY_PATH = "$HOME/.ssh/deploy-key"` overrides it. `HostKey` stays as it is.
4. Run the deploy script with `pwsh`, as on Windows. A checkout in the Linux home builds faster than one under `/mnt/c`.

Connection sharing has run real deploys on plink, from the upload through the smoke check and a database pull. OpenSSH has run against a local OpenSSH server in WSL, as an unprivileged user deploying to root: every pin form and refusal, `Invoke-DeployBundle` end to end with a UTF-8 name, uploads and downloads below and above 1 MB, `Copy-LiveDatabase`, `Copy-LiveFolder` and `Sync-LiveFolder`, a master killed between steps, in the middle of a command, a deploy step and a download, and its count of connections in 30 seconds. plink has run against the same server from Windows. Neither has met a real host's latency, `ufw limit ssh` itself, or a master that dies with the network rather than being killed.

## Retries and records

A connection can drop while a step runs on the host. The host goes on running the cut-off script until it next writes to the closed connection, and the retry then finds whatever that left. A retry may never come, too: the reconnect fails, or the deploy ran with `-NoRetry`, and the next deploy, under a new token, is what finds it. So:

- `Invoke-DeployBundle` holds a lock for its whole run (`flock` on `~/.shared-deploy/<key>.lock`, named for the archive's path): a retry, or a second deploy of the same archive, waits up to 30 minutes for the earlier run to end before it reads what is done. Each step runs in a subshell of its own, without the lock, so nothing a step starts holds it, and a variable, a trap or an `exit` in one step stays in that step.
- `Install-ServiceBinary` and `Install-HostConfig` also hold their record's lock (`<record's folder>/lock`), and their `Restore-` functions take the same lock, waiting up to 30 minutes, so a restore never runs beside a deploy of the same service still running on the host. `Install-BackupTimer` holds its own for its run, and waits up to 35 minutes for another, past the 30 its first run of the job may take. A project's hook runs with the record's lock closed, so nothing it leaves running holds it.
- A step the drop cut off runs again from its start, and each flow function's step carries on from what its cut-off attempt left:

| Step | Its record | What a retry does |
| --- | --- | --- |
| `Install-ServiceBinary` | `/var/lib/shared-deploy/<first ServiceName>.service`, only root's: the binary, the units, the services it enabled, the snapshot | puts back what the attempt changed and keeps the snapshot it took, the database before the deploy; then installs again |
| `Install-HostConfig` | `/var/lib/shared-deploy/<Name>`, with a note of the workers that ran before the deploy | puts back what the attempt changed, then installs again, a failure starting again the workers that note names |
| `Install-BackupTimer` | `/var/lib/shared-deploy/<Name>-backup.timer` | puts back what any cut-off run installed, this deploy's or an earlier one's, then installs again and runs the job once |
| `Switch-RemoteDirectory`, `Publish-PluginRepository` | `~/.shared-deploy/swap-<key>` of the SSH user: how far the swap got, and the files it changed | carries on from `<live>.new` once the folder was staged, or after the swap once it happened; or finishes a rollback that was under way, and fails as that attempt did; a swap that had finished is not made again |
| `Switch-RemoteItemSet` | `~/.shared-deploy/items-<key>` of the SSH user: how far the swap got, and the items it added, which a rollback removes | before the swap, starts again from the upload, which keeps the items; once the renames began, finishes them and runs `-AfterSwap` again; or finishes a rollback that was under way, and fails as that attempt did |
| `Backup-RemoteDatabase` | the snapshot's name, fixed when the block is made | keeps the snapshot the attempt took, rather than taking one of a database the attempt may have migrated |
| a vhost | `<file>.rollback` | puts back what the attempt changed, reloading Apache if that attempt had it take the new file, then installs again |

Each change is written to its record before it is made. The same record is what a failure inside the step puts back, and what the step's `Restore-` function reads after a failed smoke check; `-NoBackup` removes it once the step succeeds. A previous copy kept for a rollback is in that record's folder, never beside the live file, where a link the folder's owner planted could turn root's copy into a write somewhere else. `<Binary>.old` stays beside the binary, and a link there is refused.

A record names the run that wrote it on its first line (`deploy <token>`), and ends with `done` once that run's step finished. A deploy that finds a record without `done`, whatever its token, puts back what that run changed before it changes anything, so `<Binary>.old`, the previous units, cron file and vhost, and the sites the vhost replaced stay what was there before the run that never finished: `Install-ServiceBinary` keeps that run's snapshot too, the database before it, and `Install-HostConfig` its note of the workers that ran before it. A swap's progress names its run the same way, and a finished swap marks it done: a deploy that finds another run's progress after its swap puts that run's previous folder or items back first, with the files and vhost it changed, and runs `-OnRestore`. A finished record stays for its `Restore-` function until the next deploy of the same step replaces it. A record an earlier release wrote, whose first line is `run <token>`, carries no `done`, and counts as finished.

## Importing it

A project holds shared-tooling as a submodule at `shared/`. Its deploy script imports the module and keeps these lines of its own, since preference variables and a `trap` cannot reach a script from a module:

```powershell
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Import-Module (Join-Path $PSScriptRoot '..\shared\deploy\pwsh\SharedDeploy.psd1') -Force
trap { Close-DeployConnection; Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }
```

The module's functions throw when something fails, so the caller can roll back first; the `trap` line closes the connection and prints the error as `ERROR: ...` in red, the same output `Fail` gives. `Fail` itself is still there, as an alias of `Exit-Deploy`, so existing `Fail "..."` lines keep working.

Remote paths are passed to the host in single quotes, so `$HOME` in a path is not expanded; relative paths are relative to the SSH user's home. Upload the archive there (a relative `-Destination`), which always exists.

## Functions

Output:

- `Write-Step`: a blank line, then `==> message` in cyan.
- `Write-Ok`: an indented line in green.
- `Exit-Deploy` (alias `Fail`): `ERROR: message` in red, closes the connection, then exits 1.

Settings, tools and the connection:

- `Resolve-DeploySetting`: each setting from its parameter, then `$env:DEPLOY_*`, then `$Deploy*` in the config file, then a default; lists every missing one in one error. The SSH user is always required and has no default.
- `Resolve-PuttyTool`: a PuTTY tool from PATH, else `C:\Program Files\PuTTY`.
- `Resolve-TarTool`: the local tar by its full path: Windows' own `tar.exe` there, else the `tar` on PATH.
- `Resolve-DeployConnection`: chooses the SSH client (`-Transport`, `$env:DEPLOY_TRANSPORT`, else plink on Windows and OpenSSH elsewhere), checks the key, finds the client, builds `user@host`, reads an optional pin ([The host key pin](#the-host-key-pin)), and stores it as the default connection, without opening it.
- `Open-DeployConnection`: all of that, then opens and holds the one shared connection: a plink holder, or an OpenSSH master.
- `Close-DeployConnection`: ends the held connection.

Remote commands:

- `Invoke-RemoteWithRetry`: runs a command, prints its output indented, returns `$true` or `$false`. Only a dropped connection is retried, never a command that ran and failed, so a command given to it should be safe to run twice.
- `Invoke-Remote`: runs a command and returns its output lines; throws on failure.
- `Invoke-RemoteStep`: runs several self-contained blocks (the `Restore-` functions' `-AsScript`) in one call; throws on failure.
- `Format-RemoteScript`: fills `__NAME__` and `{{NAME}}` placeholders literally.
- `Expand-DeployTemplate`: fills a template file the deploy ships (a cron file, a unit, a vhost) the same way, drops its CRs, refuses it while a placeholder is left unfilled, and returns the filled copy's path for `Compress-DeployArchive`: a path of its own for each filled text, in this PowerShell process's own folder under the temp folder, named so no one can guess it and, off Windows, open to this user alone, removed when PowerShell exits or by the next run.

Transfers:

- `Compress-DeployArchive`: packs everything a deploy needs into one ustar `.tar.gz` with the local tar, from wherever each piece lives, its names in UTF-8, and returns its path, file count (counted from what it packed) and SHA-256. By default the archive goes in the same folder of the process's own as `Expand-DeployTemplate`'s copies. Every name in the archive, `-Content`'s keys and `-Item`'s alike, is a plain relative name with no part starting with `-`.
- `Invoke-Upload`: streams the archive to the host under umask 077, with an elapsed-time bar and a 15-minute limit, on plink on a connection of its own from 1 MB; returns `Ok`, `Err` and `Elapsed`.
- `Send-File`: single files, for the rare case outside the archive, under umask 077 (a new file is 0600; one already there keeps its owner and mode); on plink, one of 1 MB or more on a connection of its own.
- `Get-File`: downloads a file and checks it against the host's SHA-256; on plink, one of 1 MB or more on a connection of its own.
- `Send-FileVerified`: one file beside its place, checked on the host, given the live file's mode and owner, then renamed in, so a 0600 env file stays 0600 and its owner's.

Builds and checks before a deploy:

- `Restore-Env`: puts an environment variable back as it was.
- `Invoke-GoBuild`: a static, stripped linux/amd64 Go build, with `GOOS`, `GOARCH` and `CGO_ENABLED` restored afterwards.
- `Invoke-NpmBuild`: `npm run build`, then checks its `index.html` exists.
- `Invoke-PluginBuild`: deletes a Dalamud plugin's `bin/` and `obj/`, then builds it in Release.
- `Get-DeployRelease`: fetches the tags and returns the newest release tagged on the branch the checkout tracks (`origin/main`), with its commit and how many commits follow it. What a deploy ships.
- `New-ReleaseTree`: checks a release out into a folder of its own under the temp folder (`git worktree`, detached), with its submodules and an `npm ci` in each folder named, to build from; `Remove-ReleaseTree` removes it, in a `finally`.
- `Get-DeployedRelease` and `Set-DeployedRelease`: read and write the record on the host of the release a deploy left running (`~/.shared-deploy/<name>` of the SSH user). A deploy reads it first and stops when the host already runs the release; it writes it once the site has passed its checks.
- `Assert-CleanWorkingTree`: throws if git has uncommitted changes, listing them.
- `Get-ReleaseTag`: the tag on HEAD, or a throw if there is none. For a deploy that has not moved to `Get-DeployRelease` yet.

The remote run:

- `Invoke-DeployBundle`: unpacks the uploaded archive, checks its SHA-256 and file count, then runs each step in a subshell of its own, all under one lock per deploy; resumes after a dropped connection ([Retries and records](#retries-and-records)).

Service binaries:

- `Install-ServiceBinary`: for one service or a set: checks first (the binary and units are in the upload, the binary and `<binary>.old` are not links, `-Owner` exists, the health URL can be built, the vhost goes in as [The vhost](#the-vhost) says), then stops them, snapshots the database with `sqlite3 .backup` as the database file's own user, 0600, named by the host's clock, checked and compressed with gzip before anything is installed (newest three kept), installs the units that differ (compared with `cmp`, made LF-only, their previous copies in `/var/lib/shared-deploy/<service>.service`, which only root can read), keeps `<binary>.old` and installs the binary, restarts, checks (every service active, or `-HealthUrl` answers within its time, with parts read from the env file), and on any failure after the stop puts the binary, units, enabled services and vhost back together and starts the services on them. `-Binary` and `-Database` are absolute paths to files, and `-SnapshotPrefix` an absolute path; anything else is refused before anything is sent.
- `Restore-ServiceBinary`: puts back what the last deploy's record lists (the binary, units and vhost, with the sites it replaced) and optionally the newest database snapshot, as the database's own user, after a failed smoke check. It waits for the lock the deploy's step holds on the record first.

Folder swaps:

- `Switch-RemoteDirectory`: swaps a folder from the upload into place by renames, keeping `<live>.old`, with hooks before and after the swap and `-OnRestore` once a failure after it has put the old folder back; each `-File` goes in where it differs, its previous copy kept in the SSH user's `~/.shared-deploy/swap-<key>`, never beside it; with `-Vhost`, the vhost goes in with it, named after `-ServerName` for a site served from the folder or `-ServiceName` for a service whose code is the folder.
- `Restore-RemoteDirectory`: puts `<live>.old` back and the files the last swap changed, with `-ServerName` or `-ServiceName` the vhost, then runs `-OnRestore`.
- `Switch-RemoteItemSet`: swaps several top-level entries of one folder (a PHP app's code) through a staging folder, and puts the old ones back if a later step fails; it takes `-Vhost` and `-ServerName` too.
- `Restore-RemoteItemSet`: puts that backup back, removes the items the deploy added, and with `-ServerName` puts the vhost back.

Python environments:

- `Install-PythonEnvironment`: returns the shell for `Switch-RemoteDirectory -BeforeSwap` that installs the exact Python the new folder's `.python-version` names (`uv python install` into `<app dir>/python`), builds the environment its hashed requirements pin in `<app dir>/venvs/<key>` from wheels alone (`--no-build`; keyed by the Python and the requirements, reused while neither changes, a completion marker written, then given to `-Owner`), closes whatever uv left writable by group or others under `<app dir>/python`, `cache` and `venvs` (uv makes its lock files writable by every account), links it as the folder's `.venv`, compiles the folder's bytecode as `-Owner` (`runuser`), so root never runs a Python the service's user holds, and removes environments no folder links to (the new one, the live one and `<live>.old` keep theirs).

PHP pools, cron files and worker units:

- `Install-HostConfig`: a PHP site's own PHP-FPM pool (`/etc/php/<version>/fpm/pool.d/<name>.conf`, with `-PhpPool` and `-PhpVersion`), its cron file (`/etc/cron.d/<name>`) and the units of a worker or service that runs the site's own code rather than a binary, such as a PHP queue worker or a Python web service. Each file is checked first (every cron job names a user that exists), made LF-only with a trailing newline, and installed only where it differs, its previous copy kept in `/var/lib/shared-deploy/<name>`; a new timer, path or socket unit is enabled and started; then the workers restart on the code in place and must stay active, and with `-HealthUrl` the first must answer it within `-HealthTimeoutSeconds` by the clock (60 by default; parts in braces read from `-EnvFile`, as `Install-ServiceBinary` reads them). A pool must run as an account of its own, on a socket no other pool uses, whichever PHP runs it, with the host's `opcache.validate_permission` on; a changed one is tested with `php-fpm -t` before PHP-FPM reloads, and the socket must then be listening. A `-PhpVersion` other than the live pool's [moves the site to that PHP](#moving-a-site-to-another-php). Any failure puts every file back and the workers up as they were. Run it as the code swap's `-AfterSwap`, so a failure also swaps the code back, and Apache takes the vhost that names the pool's socket only once it listens.
- `Restore-HostConfig`: puts back what the last `Install-HostConfig` changed and restarts the workers, after a failed smoke check, waiting first for the lock the deploy's step holds on the record; run it after the code's own `Restore-`.

Database snapshots:

- `Backup-RemoteDatabase`: returns a shell block for a step's hook that snapshots a site's SQLite database to `Install-ServiceBinary -Database`'s standard, with the same shell underneath, for a PHP site's migrations. The path is given (`-Database`) or read from a shell variable at run time (`-DatabaseVariable`, such as one set from the host's `.env`). Everything it writes beside the database is written through `runuser` as `-Owner`, or else as the database file's own user, always under umask 077; that user must be able to write the snapshot's folder. A retry of the same deploy keeps the snapshot it already took. Afterwards `$snapshot`, `$snapshot_db` and `$snapshot_restore` (the exact command that puts it back) are set for the step's failure message; the returned string carries the same as `.Snapshot`, `.Database` and `.Restore` for the deploy script's own messages when the path is given.

Plugins:

- `Export-PluginRepository`: lays out a Dalamud repository folder locally, refuses a built version that differs from the index's, and cache-busts the download links with `?v=<version>`.
- `Publish-PluginRepository`: on the host, refuses a version that is not higher than the published one, then swaps the repository folder in.

Scheduled backup:

- `Install-BackupTimer`: a daily systemd timer and its oneshot service, with the standard hardening. It checks the folder the job writes first (never a link; one already there must be the job's user's alone, 0700, or the deploy stops, since nothing chowns it), renders the units and the shared job, installs them only where they differ from the live copies (`cmp`), their previous copies in `/var/lib/shared-deploy/<name>-backup.timer`, runs the service once to check them, printing the job's own last line from that run alone, and puts the previous copies back if that run fails; a first run cut off is run again by the next deploy, which waits for another run's lock up to 35 minutes, past the 30 the job may take. The shared job writes a `VACUUM INTO` copy of the live database, checks it with `PRAGMA integrity_check`, compresses it with gzip and checks that (`gzip -t`), names it `<prefix>YYYY-MM-DD<suffix>.gz` (UTC) and keeps 28 days, leaving every other file in its folder alone. `-Folder` backs up a folder instead, as a `.tar.gz` checked with `gzip -t` and a full `tar` listing, into a `-Directory` outside it, with the same names and retention, the service reading the folder and writing only there; `-Exclude` leaves out what needn't be kept, such as a cache. `-Command` runs a project's own job instead (`myapp backup`, say). A project with a database and a folder installs two timers under two names. Call it after the smoke check.
- `Remove-BackupTimer`: takes away a timer `Install-BackupTimer` installed: the timer stopped and disabled, its units and job deleted, the copies it made left and their folder named. It refuses a service the module didn't write, and does nothing where there is no such timer, so a deploy can call it every time.

Copies of live data:

- `Copy-LiveDatabase`: an online `sqlite3 .backup` on the host, the secrets blanked there with `-Blank`'s SQL (overwritten, and the file rebuilt, so nothing of them is left in it; if that fails nothing is downloaded), gzipped for the download, decompressed and checked against the snapshot's SHA-256, the host's copies removed. `-Project` puts it in `live-copies/<project folder>` in this user's temp folder, replacing the one before it; `-Destination` puts it at a path and keeps the three before it. It warns and skips if the local copy is in use (another process holds it open: on Linux read from `/proc`, on macOS through `lsof`). `-Owner` makes it as the database's user (`runuser`), so it can sit beside a database whose folder holds only that user's files.
- `Remove-LiveCopy`: deletes the copy `Copy-LiveDatabase -Project` made, or says to stop the server that has it open.
- `Copy-LiveFolder`: the same for a folder: a fresh `.tar.gz` made on the host (as `-Owner`, through `runuser`) into the SSH user's `~/.shared-deploy` and checked with `gzip -t`, a checked download kept as `<folder>-<time>.tar.gz` in a local folder, the newest three kept, the host's copy removed. The archive is kept, not unpacked.
- `Sync-LiveFolder`: for a folder too large to archive on the host, a copy of it in a local folder, brought up to date: only the files that are new or changed (by size and modification time) are fetched, in batches streamed as tar straight from the host, with nothing written there but each batch's list of names, and each file checked against the host's SHA-256 before it takes its place. A local file the host no longer has stays unless `-Delete` is passed; `-Exclude` reads as `Install-BackupTimer`'s does. On Windows a name Windows can't hold is skipped and listed, and on Windows and macOS so is one that differs from another only in case.

Owners and modes:

- `Test-RemotePermission`: checks that each `-RootOwned` path, everything under it and every folder above it belongs to root with no write for anyone else (a folder above may be open to all only with the sticky bit), and that a `-Private` path, and anything below it another account could reach, grants others nothing; a `-Private` folder inside a `-RootOwned` one is the account's. It lists each problem with the path's owner and mode, ten at most for each path given, and throws, changing nothing. Run it at the end of every deploy, after the smoke check.

Service memory:

- `Get-ServiceMemory`: reads each service's memory on the host, now and at its peak since it last started (systemd's `MemoryPeak`), with its `MemoryMax=` and twice the peak rounded up to a multiple of 16M, to set the cap from. It changes nothing.

Smoke check:

- `Invoke-SmokeCheck`: fetches each URL from this machine, checks its status (200 unless given) and optional text or version, tries each up to `-Attempts` times; on a failure runs `-Rollback` and throws. A redirect is never followed: a URL that redirects answers its 3xx, so a check names the address that answers, or expects the redirect. It needs `-Rollback`, or `-NoRollback` for a deploy with nothing to undo. Every request carries a fresh `?deploy=<id>-<attempt>` token, so no cached copy can answer it; a check with `CacheBust = $false` goes out as written. `-SiteUrl` with `-Version` checks that `/healthz` reports that version (its JSON's `version` field, or the version as a whole word), and with `-EntryScript` that `/` names this build's entry script.

## Backups on the host

Every backup the module keeps on the host is compressed with gzip. A database's copy is written to a `.partial` file, checked with `PRAGMA integrity_check`, compressed to another `.partial`, checked with `gzip -t`, and only then renamed into place, with no uncompressed copy left behind. A folder's archive is written compressed to a `.partial`, checked with `gzip -t` and a full `tar` listing, then renamed into place.

| What | Name | Kept |
| --- | --- | --- |
| `Install-ServiceBinary -Database`'s snapshot, taken after the stop and named by the host's clock | `<SnapshotPrefix><yyyyMMdd-HHmmss><SnapshotSuffix>.gz` (UTC) | the newest three |
| `Backup-RemoteDatabase`'s snapshot, taken where the step puts it (before the migrations) | `<SnapshotPrefix><yyyyMMdd-HHmmss><SnapshotSuffix>.gz` (UTC), such as `.backups/example-<yyyyMMdd-HHmmss>.db.gz` | the newest `-Keep` (three) |
| `Install-BackupTimer`'s shared job, daily | `<Prefix>YYYY-MM-DD<Suffix>.gz` | 28 days |
| `Install-BackupTimer -Folder`'s job, daily, checked with `gzip -t` and a full `tar` listing in place of the integrity check | `<Prefix>YYYY-MM-DD<Suffix>.gz`, such as `example-media-2026-01-31.tar.gz` (`<Suffix>` is `.tar` unless given) | 28 days, or `-Keep` |

The prefix defaults are `<Database>.pre-` and `<Name>-`; `Backup-RemoteDatabase` takes a relative `-SnapshotPrefix` from the database's folder. Only names of exactly these forms are pruned, compressed or restored; nothing else in the folders is touched, apart from a run's own `.partial` files.

An uncompressed copy under one of these names, without the `.gz`, counts among the kept, so a site whose own snapshots already took that form passes the same prefix and suffix and its old copies age out. The daily job compresses each uncompressed dated copy it finds, keeping its time, and a restore takes the newest snapshot of either form.

The snapshots go by number, not age, so one can outlast every daily copy where deploys are rare. `Install-BackupTimer -SnapshotDays 14` has the daily job remove those named `<Database>.pre-<yyyyMMdd-HHmmss>` once they are older than that.

To put one back by hand, stop the service, remove the database's `-wal` and `-shm`, and decompress into the database file in place, which keeps its owner and mode:

```sh
systemctl stop example
rm -f /opt/example/data/example.sqlite-wal /opt/example/data/example.sqlite-shm
gunzip -c /opt/example/data/backups/example-2026-01-31.sqlite.gz > /opt/example/data/example.sqlite
systemctl start example
```

A folder comes back by moving the live one aside and unpacking the archive beside it as root, which keeps every file's owner, with whatever writes to it stopped:

```sh
mv /var/www/example.com/media /var/www/example.com/media.before-restore
tar -xzf /var/backups/example/media/example-media-2026-01-31.tar.gz -C /var/www/example.com
```

`Install-ServiceBinary` prints these commands, with its snapshot's paths, after a rollback in a project that has not opted into `-RestoreDatabaseOnRollback`, `Backup-RemoteDatabase` sets them as `$snapshot_restore` (with `systemctl stop` and `start` of its `-Service`) for the step's own message, and the shared job's script on the host carries them, with its paths, in its header (a folder job's header carries its two lines). A project's own backup command (`-Command`) keeps its own copies, so compressing them is up to that command.

## Folders only the host holds

A folder is host-only when its files are in no git repo, no deploy rebuilds them and no database holds them ([deploy-and-ops.md](../../standards/deploy-and-ops.md#backups)): a site's uploads, say. Files a database holds go with the database's backup, so they need nothing more. Such a folder needs a copy off the host. These make one, or keep one on the host:

| Function | What it keeps |
| --- | --- |
| `Install-BackupTimer -Folder` | On the host: a daily `.tar.gz`, 28 kept unless `-Keep` says fewer. Each one is the whole folder, so it suits a small one |
| `Copy-LiveFolder` | On the dev machine: a fresh archive, the newest three |
| `Sync-LiveFolder` | On the dev machine: a copy of the folder, with only new and changed files fetched |

All three take `-Exclude` for what needn't be kept, such as a cache the site rebuilds. A name (`cache`, `*.tmp`) leaves out every file or folder of that name inside the folder, at any depth; a path (`cache/thumbs`) leaves out that one from the folder's top, with everything in it. `*` and `?` match within one name, never across a `/`. The backup job's header on the host lists them.

`Sync-LiveFolder` lists the folder on the host and compares each regular file with the copy by size and modification time, to the second. What differs is fetched in batches of up to `-BatchSize` (256 MB): the batch's names go to the host as a list, the host's tar streams those files straight into `.shared-deploy-sync` inside the local folder, as pax so names keep their UTF-8, and each file takes its place only when it matches the host's SHA-256, keeping the host's time. A file that changed or went while it was read waits for the next pull, a pull cut short keeps every batch it finished, and the host keeps nothing but the list, removed at the end. On Windows a name Windows can't hold is skipped and listed, and on Windows and macOS so is one that differs from another only in case; links and empty folders aren't copied. On Windows, Windows' own tar also can't unpack a name with a letter outside the system's ANSI code page (`日本.txt` on an English Windows): it says the name is unreadable, and the file is listed as failed on every pull. A local file the host no longer has is counted and kept unless the call passes `-Delete`. The copy is the folder's only backup off the host, so it stays out of git, and `docs/ops.md` says where it is.

It goes back the way an archive does: packed on the dev machine as pax, sent on the deploy's connection, and unpacked beside the live folder as root, then given to the folder's owner:

```powershell
& (Resolve-TarTool) --format=pax --exclude=.shared-deploy-sync -czf media-restore.tar.gz -C (Join-Path $repoRoot 'devdata') media
$null = Invoke-Upload -Path media-restore.tar.gz -Destination 'media-restore.tar.gz'
```

```sh
mv /var/www/example.com/media /var/www/example.com/media.before-restore
tar -xzf ~/media-restore.tar.gz -C /var/www/example.com
chown -R www-data:www-data /var/www/example.com/media
```

## The vhost

A site has one vhost file, holding its port-80 redirect to HTTPS and its port-443 site: `/etc/apache2/sites-available/<name>.conf`. `<name>` is the service's name (the first `-ServiceName`, on `Install-ServiceBinary` for a binary or `Switch-RemoteDirectory` for a service shipped as a folder) for an app that runs a service, and the site's `ServerName` (`-ServerName`) for a site Apache serves from a folder, in lower case. The file is a template in the project's repo, filled from the deploy config when the deploy packs the archive (`Format-RemoteScript`); `-Vhost` names it inside the upload. `Install-ServiceBinary`, `Switch-RemoteDirectory` and `Switch-RemoteItemSet` all take it.

Each site's file carries, in its port-443 block, HSTS and the two lines that take the visitor's address from Cloudflare, so nothing about them depends on a server-wide config ([security.md](../../standards/security.md#behind-cloudflare-and-apache)). A service's template, with `Format-RemoteScript` filling `SERVER_NAME`, `SERVER_ADMIN`, `CERT` and `APP_PORT` from the settings of those names:

```apache
<VirtualHost *:80>
    ServerName {{SERVER_NAME}}
    Redirect permanent / https://{{SERVER_NAME}}/
</VirtualHost>

<VirtualHost *:443>
    ServerName {{SERVER_NAME}}
    ServerAdmin {{SERVER_ADMIN}}

    SSLEngine on
    SSLCertificateFile /etc/letsencrypt/live/{{CERT}}/fullchain.pem
    SSLCertificateKeyFile /etc/letsencrypt/live/{{CERT}}/privkey.pem

    Header always set Strict-Transport-Security "max-age=31536000"

    RemoteIPHeader CF-Connecting-IP
    RemoteIPTrustedProxyList /etc/apache2/cloudflare-ips.txt

    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "https"
    ProxyPass / http://127.0.0.1:{{APP_PORT}}/
    ProxyPassReverse / http://127.0.0.1:{{APP_PORT}}/
</VirtualHost>
```

A site served from a folder has its `DocumentRoot` and `<Directory>` block where the proxy lines are. A PHP site also sends its `.php` files to its own pool, which wins over the server-wide PHP-FPM config:

```apache
    <FilesMatch "\.php$">
        SetHandler "proxy:unix:/run/php/example.sock|fcgi://example"
    </FilesMatch>
```

A folder under the document root that the site's account writes in gets a block of its own, since an `.htaccess` there could send a request to another site's socket:

```apache
    <Directory "/var/www/example/public/media">
        Options -Indexes -FollowSymLinks +SymLinksIfOwnerMatch
        AllowOverride None
        <FilesMatch "\.ph(ar|p|tml)$">
            Require all denied
        </FilesMatch>
    </Directory>
```

The path is the one Apache walks: a link in `public/` is named by the link, not by what it points at. The names are the ones Debian's own handler (`/etc/apache2/conf-available/php<version>-fpm.conf`) sends to PHP, which the site's `SetHandler` above doesn't replace for `.phar` and `.phtml`.

A limit on a request's size belongs in the app. `LimitRequestBody` holds only the files Apache serves itself: it passes a request of any size on to a service behind `ProxyPass` and to PHP-FPM. In front of PHP, a rewrite rule in the site's `.htaccess` can refuse one by its size:

```apache
    RewriteCond expr "%{HTTP:Content-Length} -gt 1048576 || -n %{HTTP:Transfer-Encoding}"
    RewriteRule ^ - [R=413,L]
```

The name after `fcgi://` is the site's, since Apache keeps one worker per name. Apache needs `mod_ssl`, `mod_headers`, `mod_remoteip` and, for a service, `mod_proxy_http`, or `mod_proxy_fcgi` for PHP.

Every deploy that ships the file does this before anything else on the host changes:

1. It finds every other enabled site serving one of the file's `ServerName` and `ServerAlias` names, from `apachectl -S` with aliases included: certbot's `<name>-le-ssl.conf`, say, or an old pair under other names.
2. It refuses, changing nothing, when one of those sites is not a link in `sites-enabled` or serves a name the new file doesn't, or when the new file drops a port those names are served on now, by those sites or by the file it replaces (a template without its port-80 block would drop the redirect). A site file's names are read with its CRs dropped, since a file saved with Windows line endings would otherwise end each name with one. For a site served from a folder, the file must also declare `ServerName <name>`.
3. It tries Apache with the new file enabled and those sites gone, on a copy of `/etc/apache2` (`APACHE_CONFDIR`, `apachectl -t`), and refuses, changing nothing, if Apache would.
4. It installs the file where it differs (the previous kept as `<name>.conf.old`), enables it where it isn't, disables those sites, and runs `apachectl configtest`.

Apache reloads once the rest of the deploy has succeeded. Each change is written to `<name>.conf.rollback` before it is made, so a failure later in the run, a retry after a dropped connection, the next deploy after one that never finished, or the `Restore-` function after a failed smoke check puts the file and every site back as they were, and reloads Apache when the run that changed them had it take the new file; the disabled sites stay in `sites-available` for that. `-NoBackup` removes both copies once the deploy succeeds.

When the file is already in place, enabled and alone on its names, the deploy runs `apachectl -S` and leaves Apache as it is. So a project that already ships one file sees nothing new, and a stray site (a `-le-ssl` file certbot wrote, a site enabled by hand) is retired by the next deploy.

`Install-ServiceBinary -VhostPath` is still taken from deploys written before the file was named after the service, for a `.conf` file in `sites-available`. Certbot never edits these files; [deploy-and-ops.md](../../standards/deploy-and-ops.md#apache-and-cloudflare) says what to do if it does.

### A name that isn't a site's

Apache gives a request for a name none of its vhosts holds, or for the bare address, to the first vhost it read for that port, so one of the sites answers for every name pointed at the host. A vhost read before the others refuses them instead. The host has it once, whatever sites it holds, in `/etc/apache2/sites-available/000-default.conf`, whose name puts it first:

```apache
# Answers for every name that isn't a site's own, and refuses it.
<VirtualHost *:80>
    ServerName default.invalid
    <Location "/">
        Require all denied
    </Location>
</VirtualHost>

<VirtualHost *:443>
    ServerName default.invalid
    SSLEngine on
    # The host's own certificate, which names no site (Ubuntu's ssl-cert package).
    SSLCertificateFile /etc/ssl/certs/ssl-cert-snakeoil.pem
    SSLCertificateKeyFile /etc/ssl/private/ssl-cert-snakeoil.key
    <Location "/">
        Require all denied
    </Location>
</VirtualHost>
```

`apachectl -S` lists each port's default server, which should be `default.invalid` from this file on both, and every name each vhost holds: check that each site's names, `www` among them, are in its own vhost before turning this one on. Then, on the host, as root: `a2ensite 000-default && apachectl configtest && systemctl reload apache2`.

## Moving a site to another PHP

`Install-HostConfig` moves a site's pool when `-PhpVersion` names another PHP than the one that runs it. PHP-FPM won't start on a socket another process listens on, and every site's pool ends with it, so the old PHP's copy goes and that PHP-FPM reloads first, and the new one reloads once the socket is free. The site answers 503 in between, for less than a second. A failure, a retry and `Restore-HostConfig` take the pool back the same way. A PHP-FPM left with no pool is stopped, since it can't run without one.

Before the first site moves, on the host:

1. Install the new PHP's packages, the same extensions as the old one's: `dpkg -l 'php8.5-*'` lists them.
2. Carry over the host's own settings, since the new PHP starts with its package's: the files added to the old one's `fpm/conf.d` and `cli/conf.d`, `opcache.validate_permission` among them, what was changed in its `www` pool (not the socket, which names the version), and any log rotation of its own.
3. Turn the new PHP-FPM on: `systemctl enable --now php8.6-fpm`. With its `www` pool alone it runs beside the old one.

The deploy refuses, naming the command, while `opcache.validate_permission` or the service is off.

In the project, in one commit, change the version everywhere it is named: `-PhpVersion` and any other line of the deploy script (search it for the old one, as in `php-fpm8.5` or `/etc/php/8.5`), `composer.json` (`require.php` and `config.platform.php`), the CI job's `php-version`, and the service and log names in its docs. The pool's socket path has no version in it and stays as it is, so the vhost doesn't change.

Cron jobs, workers and deploy hooks run the host's plain `php`, which the pool doesn't change. Name the version in a site's own as it moves (`/usr/bin/php8.6`), or switch plain `php` once every site has moved.

Apache runs a `.php` file no vhost sends to a pool with the handler Debian's package turned on, which names one PHP. Once every site has moved, point it at the new one: `a2disconf php8.5-fpm`, `a2enconf php8.6-fpm`, then `apachectl configtest` and a reload. After that nothing uses the old PHP-FPM, and `systemctl disable --now php8.5-fpm` turns it off. Turn it on again before rolling a site back to a version from before its move.

## A deploy script on the module

A front end swapped whole, with its `.htaccess`, then a smoke check that rolls back on failure (the site's address goes in `deploy.config.ps1` as `$DeploySiteUrl`):

```powershell
[CmdletBinding()]
param(
    [string]$VpsHost,
    [string]$VpsUser,
    [string]$KeyPath,
    [string]$WebRoot,
    [string]$SiteUrl,
    [switch]$SkipBuild,
    [switch]$NoBackup
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
Import-Module (Join-Path $PSScriptRoot '..\shared\deploy\pwsh\SharedDeploy.psd1') -Force
trap { Close-DeployConnection; Write-Host "`nERROR: $($_.Exception.Message)" -ForegroundColor Red; exit 1 }

$settings = Resolve-DeploySetting -ConfigPath (Join-Path $PSScriptRoot 'deploy.config.ps1') `
    -Value @{ VpsHost = $VpsHost; VpsUser = $VpsUser; KeyPath = $KeyPath; WebRoot = $WebRoot; SiteUrl = $SiteUrl } `
    -Required VpsHost, VpsUser, KeyPath, WebRoot, SiteUrl
$webRoot = $settings.WebRoot
$live = "$webRoot/dist"

$repoRoot = Split-Path $PSScriptRoot -Parent
$frontend = Join-Path $repoRoot 'frontend'
$dist = Join-Path $frontend 'dist'
if ($SkipBuild) {
    Write-Step 'Skipping build (-SkipBuild); using existing dist/'
} else {
    Invoke-NpmBuild -Path $frontend -Output (Join-Path $dist 'index.html')
}

Write-Step 'Packing the deploy...'
$archive = Compress-DeployArchive -Content ([ordered]@{
        'dist'      = $dist
        '.htaccess' = Join-Path $repoRoot 'deploy\.htaccess'
    })
Write-Ok "$($archive.FileCount) files, one archive"

$connection = $settings | Open-DeployConnection
try {
    Write-Step 'Uploading...'
    $upload = Invoke-Upload -Path $archive.Path -Destination 'example-deploy.tgz' -Activity 'Uploading example' -FileCount $archive.FileCount
    if (-not $upload.Ok) { Fail "Upload failed. Live site untouched.`n$($upload.Err)" }

    Write-Step 'Checking the upload and swapping it in...'
    Switch-RemoteDirectory -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
        -Live $live -File @{ '.htaccess' = "$webRoot/.htaccess" } -NoBackup:$NoBackup

    Write-Step "Checking $($settings.SiteUrl)..."
    Invoke-SmokeCheck -Url $settings.SiteUrl -Attempts 3 -Rollback {
        Restore-RemoteDirectory -Live $live
    }
} finally {
    Close-DeployConnection
    Remove-Item -LiteralPath $archive.Path -ErrorAction SilentlyContinue
}
Write-Host "`n[OK] Deployed to $($connection.Target):$live" -ForegroundColor Green
```

One connection, one upload, one remote run, plus one more remote call only if the smoke check rolls back. A rollback needs the `.old` copies, so it cannot work after `-NoBackup`.

## More shapes

Each of these sits inside the same `Open-DeployConnection` / `try` / `finally { Close-DeployConnection }` and follows a `Compress-DeployArchive` and `Invoke-Upload` like the one above. The names and paths are examples, not any project's.

A service binary and its unit, such as a bot's. Everything uploads first; nothing stops until the archive on the host has been checked:

```powershell
$archive = Compress-DeployArchive -Content ([ordered]@{
        'example'         = Invoke-GoBuild -Path $repoRoot -Output 'example'
        'example.service' = Join-Path $repoRoot 'deploy\example.service'
    })
# ...Invoke-Upload to 'example-deploy.tgz'...
Install-ServiceBinary -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -ServiceName $settings.ServiceName -Binary "$($settings.RemoteOptDir)/example" -Unit 'example.service' -UnitMode '600'
```

Several targets in one archive and one remote run (a backend, its frontend and a plugin), API first:

```powershell
Invoke-DeployBundle -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount -Step @(
    Install-ServiceBinary -AsStep -ServiceName $settings.ServiceName -Binary "$($settings.RemoteOptDir)/example" -Database $settings.RemoteDbPath
    Switch-RemoteDirectory -AsStep -Live "$($settings.WebRoot)/dist" -File @{ '.htaccess' = "$($settings.WebRoot)/.htaccess" }
    Publish-PluginRepository -AsStep -Live "$($settings.WebRoot)/plugin" -Version $repo.Version -IndexPath 'pluginmaster.json'
)
```

A Grav plugin or theme folder swapped whole, then the cache cleared:

```powershell
$archive = Compress-DeployArchive -Content @{ 'unlisted' = Join-Path $repoRoot 'user\plugins\unlisted' }
# ...Invoke-Upload to 'grav-deploy.tgz'...
Switch-RemoteDirectory -Archive 'grav-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Live "$webRoot/user/plugins/unlisted" -Owner 'www-data' `
    -AfterSwap "sudo -u www-data php '$webRoot/bin/grav' clearcache --all >/dev/null"
```

A PHP site in a folder of its own, with Apache's DocumentRoot pointed at it, its PHP checked on the host's PHP before the swap:

```powershell
Switch-RemoteDirectory -Archive 'site-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Live "$webRoot/site" -BeforeSwap 'for f in $(find "$new" -name "*.php" -type f); do php -l "$f" >/dev/null || exit 4; done'
```

A Dalamud plugin repository:

```powershell
Invoke-PluginBuild -Project (Join-Path $repoRoot 'Example.csproj')
$built = Join-Path $repoRoot 'bin\Release\Example'
$repo = Export-PluginRepository -Manifest (Join-Path $built 'Example.json') `
    -IndexPath 'pluginmaster.json' -IndexSource (Join-Path $repoRoot 'pluginmaster.json') -File ([ordered]@{
        'Example/latest.zip' = Join-Path $built 'latest.zip'
        'Example/icon.png'   = Join-Path $repoRoot 'images\icon.png'
        '.htaccess'          = Join-Path $repoRoot 'deploy\plugin.htaccess'
    })
$archive = Compress-DeployArchive -Content @{ 'plugins' = $repo.Path }
# ...Invoke-Upload to 'plugin-deploy.tgz'...
Publish-PluginRepository -Archive 'plugin-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Live "$webRoot/plugins" -Version $repo.Version -IndexPath 'pluginmaster.json'
```

Swapping the whole folder replaces everything in it, so check before the first run that the live folder holds only this plugin's files.

A static site whose vhost ships with it, rendered from the template in the release's checkout, and its rollback. The vhost becomes `example.com.conf`:

```powershell
$vhost = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\apache-vhost.conf') -Value @{ SERVER_NAME = $settings.ServerName; CERT = $settings.CertName }
$archive = Compress-DeployArchive -Content ([ordered]@{ 'site' = Join-Path $tree 'dist'; 'apache-vhost.conf' = $vhost })
# ...Invoke-Upload to 'example-deploy.tgz'...
Switch-RemoteDirectory -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Live "$($settings.WebRoot)/site" -Vhost 'apache-vhost.conf' -ServerName $settings.ServerName
Invoke-SmokeCheck -Url $settings.SiteUrl -Rollback {
    Restore-RemoteDirectory -Live "$($settings.WebRoot)/site" -ServerName $settings.ServerName
}
```

A set of services with their units, a vhost and a health URL read from the env file. The vhost becomes `example.conf`:

```powershell
Install-ServiceBinary -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -ServiceName 'example', 'example-worker' -Binary '/opt/example/example' -Owner 'root' -Umask '077' `
    -Unit 'deploy/example.service', 'deploy/example-worker.service', 'deploy/example-backup.service', 'deploy/example-backup.timer' `
    -Vhost 'deploy/apache-vhost.conf' `
    -EnvFile '/etc/example/example.env' -HealthUrl 'http://{EXAMPLE_ADDR}/healthz' -HealthDefault @{ EXAMPLE_ADDR = 'localhost:8080' } `
    -Database '/opt/example/data/example.sqlite' -SnapshotPrefix '/opt/example/backups/example-pre-' -SnapshotSuffix '.sqlite' -RestoreDatabaseOnRollback
```

A PHP site's snapshot before its migrations, the path read from the host's `.env` (a Laravel site), five kept in a `.backups` folder beside the database. A failed migration prints the command that puts the snapshot back, and `Switch-RemoteItemSet`'s trap puts the previous code back:

```powershell
$afterSwap = Format-RemoteScript -Value @{
    SNAPSHOT = Backup-RemoteDatabase -DatabaseVariable 'DB' -SnapshotPrefix '.backups/example-' -SnapshotSuffix '.db' -Keep 5
} -Template @'
DB=$(grep -E '^DB_DATABASE=' .env | head -n 1 | cut -d= -f2- | sed -e 's/^"//' -e 's/"$//')
__SNAPSHOT__
if ! php artisan migrate --force --no-interaction; then
  echo 'The migrations failed.' >&2
  if [ -n "$snapshot" ]; then echo "To put the database back, with the site's writes stopped: $snapshot_restore" >&2; fi
  exit 5
fi
'@
Switch-RemoteItemSet -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Root '/var/www/example.com' -Item 'app', 'config', 'public' -AfterSwap $afterSwap
```

A site whose database belongs to `www-data`: the snapshot made as `www-data` under umask 077 before the swap, `<Database>.pre-<time>.gz` with three kept, and the same restore command in the deploy script's own message:

```powershell
$snapshot = Backup-RemoteDatabase -Database '/var/lib/example/db/example.db' -Owner 'www-data'
$afterSwap = @'
if ! runuser -u www-data -- php vendor/bin/phinx migrate; then
  echo "The migrations failed. To put the database back, with the site's writes stopped: $snapshot_restore" >&2
  exit 6
fi
'@
Switch-RemoteItemSet -AsStep -Root '/var/www/example.com' -Item 'api', 'vendor' -Prepare $snapshot -AfterSwap $afterSwap
# ...after a failed smoke check:
throw "The database stays as the migrations left it. To put back $($snapshot.Snapshot), run on the host: $($snapshot.Restore)"
```

The block is plain shell, not a subshell, so its variables reach the lines after it in the same step (`-Prepare` and `-AfterSwap` are one step), but not a later step of `Invoke-DeployBundle`. A failure exits 3 (an empty path, a missing `sqlite3`, `gzip` or `runuser`) or 4 (a failed integrity check), so the step stops and its trap puts its changes back; the earlier snapshots stay as they are. A database that is not there yet is skipped, with `$snapshot` empty.

The daily backup, after the smoke check passes. The timer changes only when its settings do, so most deploys print "unchanged" and run nothing:

```powershell
Install-BackupTimer -Name 'example' -Database '/var/www/example.com/db/example.db' -Owner 'www-data'
# A project with a backup command of its own:
Install-BackupTimer -Name 'example' -Command '/opt/example/example backup' -Owner 'example' `
    -EnvironmentFile '/etc/example/example.env' -WorkingDirectory '/opt/example' -ReadWritePath '/opt/example'
```

A copy of the live database, for a problem only the live data shows. `-PullDb` is a switch of the deploy script, which then fetches the copy and deploys nothing; `task db:pull` runs it and `task db:clean` deletes the copy:

```powershell
if ($PullDb) {
    $null = $settings | Open-DeployConnection
    try {
        $null = Copy-LiveDatabase -Database '/opt/example/data/example.sqlite' -Project $repoRoot -Owner 'example' `
            -Blank (Get-Content -Raw (Join-Path $PSScriptRoot 'blank-live-copy.sql'))
    } finally {
        Close-DeployConnection
    }
    return
}
```

A folder only the host holds, here a site's uploads, backed up daily under a second timer, its thumbnail cache left out, and later no longer wanted:

```powershell
Install-BackupTimer -Name 'example-media' -Folder '/var/www/example.com/media' -Directory '/var/backups/example/media' -Owner 'www-data' -Keep 14 -Exclude 'cache'
Remove-BackupTimer -Name 'example-media'
```

A host-only folder too large to archive on the host, here a site's full-size photos, kept as a copy on the dev machine instead, with only what changed fetched:

```powershell
$null = Sync-LiveFolder -Folder '/var/www/example.com/originals' -Destination (Join-Path $repoRoot 'devdata\originals') -Owner 'www-data'
```

A PHP site whose code ships with its PHP-FPM pool, its cron file and a queue worker's unit, templates in the repo with placeholders where the host's values go, filled as the deploy packs them. All three run as the site's one account, which the host setup makes. A placeholder left unfilled stops the deploy before anything is packed:

```ini
; deploy/php-fpm.conf
[example]
user = {{SITE_USER}}
group = {{SITE_USER}}
listen = /run/php/example.sock
listen.owner = www-data
listen.group = www-data
listen.mode = 0600
pm = ondemand
pm.max_children = 4
pm.process_idle_timeout = 20s
pm.max_requests = 500
; An error goes to the log and never onto the page, whatever the host's own settings say.
php_admin_flag[display_errors] = off
php_admin_flag[log_errors] = on
```

```text
# deploy/example.cron
*/5 * * * * {{SITE_USER}} cd {{WEB_ROOT}} && php artisan schedule:run >/dev/null 2>&1
```

```ini
# deploy/example-queue.service
[Service]
User={{SITE_USER}}
Group={{SITE_USER}}
WorkingDirectory={{WEB_ROOT}}
ExecStart=/usr/bin/php {{WEB_ROOT}}/artisan queue:work --sleep=3
```

```powershell
$values = @{ WEB_ROOT = $settings.WebRoot; SITE_USER = $settings.ServiceUser }
$archive = Compress-DeployArchive -Content ([ordered]@{
        'app'                          = Join-Path $tree 'app'
        'public'                       = Join-Path $tree 'public'
        'vendor'                       = Join-Path $tree 'vendor'
        'deploy/php-fpm.conf'          = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\php-fpm.conf') -Value $values
        'deploy/example.cron'          = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\example.cron') -Value $values
        'deploy/example-queue.service' = Expand-DeployTemplate -Path (Join-Path $tree 'deploy\example-queue.service') -Value $values
    })
```

The worker restarts on the new code once it is in; if it doesn't stay up, the files and the code go back together, and `-OnRestore` restarts it on the old code, clearing systemd's start limit first, since the failed restarts may have used it up. After a failed smoke check the code goes back first, then the files:

```powershell
$config = Install-HostConfig -AsStep -Name 'example' -PhpPool 'deploy/php-fpm.conf' -PhpVersion '8.5' -CronFile 'deploy/example.cron' `
    -Unit 'deploy/example-queue.service' -Service 'example-queue'
Switch-RemoteItemSet -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Root '/var/www/example.com' -Item 'app', 'public', 'vendor' -AfterSwap $config `
    -OnRestore 'systemctl reset-failed example-queue; systemctl restart example-queue'
Invoke-SmokeCheck -SiteUrl $settings.SiteUrl -EntryScript $entry -Attempts 5 -Rollback {
    Invoke-RemoteStep -Script @(
        Restore-RemoteItemSet -AsScript -Root '/var/www/example.com' -Item 'app', 'public', 'vendor'
        Restore-HostConfig -AsScript -Name 'example' -Service 'example-queue'
    )
}
```

A Python web service, run by gunicorn from a folder of code, in one remote run and a smoke check. The archive holds the folder as `current` (the code, `pyproject.toml`, `.python-version` and the compiled `requirements.txt`), the unit and the vhost, both rendered from their templates:

```powershell
Switch-RemoteDirectory -Archive 'example-deploy.tgz' -Sha256 $archive.Sha256 -ExpectedFileCount $archive.FileCount `
    -Live '/opt/example/current' -Owner 'example' `
    -BeforeSwap (Install-PythonEnvironment -AppDir '/opt/example' -Owner 'example') `
    -AfterSwap (Install-HostConfig -AsStep -Name 'example' -Unit 'example.service' -Service 'example' `
        -HealthUrl 'http://127.0.0.1:8000/healthz') `
    -OnRestore 'systemctl reset-failed example; systemctl restart example' `
    -Vhost 'apache-vhost.conf' -ServiceName 'example'
Invoke-SmokeCheck -SiteUrl $settings.SiteUrl -Version $release.Tag -Attempts 5 -Rollback {
    Invoke-RemoteStep -Script @(
        Restore-RemoteDirectory -AsScript -Live '/opt/example/current' -ServiceName 'example'
        Restore-HostConfig -AsScript -Name 'example' -Service 'example'
    )
}
```

In order, on the host: the folder is staged beside the live one and given to `example`; its Python is installed and its environment built or reused, so a bad hash or a file that doesn't parse stops the deploy with nothing live changed; the vhost goes in (`example.conf`); the folder swaps in; the unit is installed where it differs, the service restarts, and `/healthz` must answer on the host within 60 seconds. A failure at any point puts the unit, the folder and the vhost back, then `-OnRestore` clears the start limit and restarts the service on the old code. After a failed smoke check, the folder and vhost go back first, then the unit, and `Restore-HostConfig` restarts the service.

The unit runs `/opt/example/current/.venv/bin/gunicorn` with `WorkingDirectory=/opt/example/current`, bound to `127.0.0.1`, and passes `--no-control-socket`, since `ProtectSystem=strict` refuses the socket gunicorn would make under the user's home. The host setup creates the user and `/opt/example` with `bin/`, `python/`, `venvs/` and `cache/`, and puts uv at `bin/uv`, at the version CI pins, checked against its published `.sha256`.

A service's smoke check: `/healthz` must report the release just deployed, and `/` must name the entry script the build's `index.html` loads:

```powershell
$entry = [regex]::Match((Get-Content -Raw (Join-Path $tree 'web\dist\index.html')), '<script[^>]+src="([^"]+)"').Groups[1].Value
Invoke-SmokeCheck -SiteUrl $settings.SiteUrl -Version $release.Tag -EntryScript $entry -Attempts 5 -Rollback {
    Restore-ServiceBinary -ServiceName $settings.ServiceName -Binary "$($settings.RemoteOptDir)/example"
}
```

The check of owners and modes that ends a deploy, after the smoke check: a service's program, its plugin package and the folders above them are root's alone, and its data folder, logs and env file are closed to other accounts. A PHP site lists its code and `vendor/` as root's, and its `.env`, data, caches and logs as private:

```powershell
Test-RemotePermission -RootOwned '/opt/example' -Private '/opt/example/data', '/var/log/example', '/etc/example/env'
```

A service's memory, read for its `MemoryMax=` after a stretch of normal use, before the next deploy restarts it, from a short script of its own or a switch of the deploy script. The peak, the cap and the date go in `docs/ops.md`:

```powershell
$null = $settings | Open-DeployConnection
try {
    Get-ServiceMemory -ServiceName $settings.ServiceName, 'example-worker' | Format-Table Service, Days, Peak, Max, Suggested
} finally {
    Close-DeployConnection
}
```

## Checking the module

Its suites live in `tests/deploy`. The untagged ones run the PowerShell side with the two transport functions mocked, and need no host. Those tagged `RemoteShell` run each flow function's shell as root on a real Linux host through `tests/deploy/LinuxHost.psm1`: a plain run, each failure it rolls back, and each point its record marks cut off with `kill -9` and run again; the transfers and the dev-machine copies run end to end, their transport routed to the host. On Windows the host is WSL Ubuntu (`wsl.exe -u root`), with systemd, sqlite3 and Apache, whose `/etc/apache2` a vhost suite copies first and puts back; on Linux it is the machine itself, as root or through `sudo -n`. `ci.yml` runs them on GitHub's `ubuntu-24.04`, since the self-hosted runners' containers have neither systemd nor root.

```powershell
task test
task shared:test:pwsh TAG=RemoteShell
Test-ModuleManifest .\deploy\pwsh\SharedDeploy.psd1
```

PSScriptAnalyzer 1.25.0 sometimes stops with a NullReferenceException inside its own `UseCorrectCasing` rule when run cold on this file. That is a race in the analyzer, not a finding; the next run passes, and every rule passes run on its own.
