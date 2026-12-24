# Deploy and operations

How a project ships to the droplet and runs there: the deploy, smoke checks and rollback, host setup, systemd services, Apache and PHP hosting, logs, caching, backups, restores, the database pull, and what each project's `docs/ops.md` holds.

The shared deploy module (SharedDeploy, in `deploy/pwsh`) does most of a deploy. A rule marked [module] is one the module already does; its [README](../deploy/pwsh/README.md) has the mechanics, and a project's deploy script calls it rather than doing that step its own way. SQLite settings, migrations and schema are in [database.md](database.md).

## Running a deploy

- A deploy runs from the owner's PC as `task deploy`, through the project's `scripts/deploy.ps1` on the module. [review]
- `task deploy` deploys everything the project has, in order: the backend, then the front end (a new front end may call API the old backend lacks), then the plugin. Where the parts ship separately, each also deploys alone as `task deploy:backend`, `task deploy:frontend` and `task deploy:plugin`; there is no `deploy:both` or `deploy:all`. A project whose parts ship in one archive, or whose front end is inside its binary, has no `deploy:frontend`. [review]
- The plugin step of `task deploy` publishes only a new version: one already published is skipped with a note (the script's `-IfNewer`), so a deploy that didn't raise the plugin's version still succeeds. `task deploy:plugin` refuses a version that isn't higher, since Dalamud updates to nothing else. [review]
- CI builds and checks, but never deploys. [review]
- The deploy machine has what the module's README lists under Requirements: PowerShell 7.6 or later, Windows' `tar.exe`, PuTTY's `plink` 0.85 or later, and a passphrase-protected key loaded in Pageant. [module]
- Every host-specific setting (host, SSH user, key, paths, service name) comes from a parameter, then `$env:DEPLOY_*`, then the git-ignored `scripts/deploy.config.ps1`, copied from a tracked `deploy.config.example.ps1` (`Resolve-DeploySetting`). [module]
- Every deploy config names its SSH user; nothing defaults to root. [module]
- Missing settings fail the deploy before it builds or connects, all listed in one error. [module]
- Nothing tracked reveals the server's layout: the example config holds placeholders only (see [security.md](security.md)). A name that only repeats the project's own (its unit, its database file, its log file) says nothing of the server and may be written out. [review]
- In a public repo, these are placeholders wherever they would appear: the certificate's name, paths on the server, the users the project creates, the app's port and admin email addresses. That covers the docs (`docs/ops.md` included), cron files, unit and vhost templates and `.env.example`, each filled from the deploy config or written as `<cert>`, `<web root>`, `<service user>` and the like. The site's public hostnames may be written out. [review]
- In a public repo, the app's port lives only in the deploy config, as `AppPort`: `docs/ops.md` names the setting rather than the number, and the vhost and unit templates are filled from it. A private repo writes the number in `docs/ops.md`. [review]
- `www-data`, the distro's own Apache user, may be written out in a public repo, as may any account the distro makes; an account the project creates (a service user) is a placeholder. [review]
- Local development ports, in a README, a Vite config or a test config, aren't host details and may be written out. [review]
- A deploy ships the newest release: the newest tag CI made on main, with the tags fetched first (`Get-DeployRelease`). HEAD need not carry it, and commits after it (a shared-tooling update, work not yet released) are not part of it. [module]
- The release is checked out into a folder of its own, with its submodules and an `npm ci` from its lockfiles, and built and packed from there (`New-ReleaseTree`, then `Remove-ReleaseTree` in a `finally`). Nothing uncommitted and no package installed for HEAD reaches it. npm takes the packages from its cache by the lockfile's integrity, so nothing already downloaded, a Font Awesome kit included, is fetched again. Untracked files a deploy needs (a bot's unit, a local `.env`) are read from the checkout. [module]
- The host records the release each deploy leaves running, in `~/.shared-deploy/<name>` of the SSH user, once the site has passed its checks (`Set-DeployedRelease`); a rolled-back deploy leaves the record as it was. A deploy reads it first (`Get-DeployedRelease`) and does nothing when the host already runs the release; `-Force` deploys it again. [review]
- An untagged tree never ships as a release. A deploy script may offer a `-Preview` switch, which builds the working tree and stamps the build `preview-<date-time>` in place of a tag; the host records the stamp, so the next release deploy goes out. A script without one ships releases only. `-SkipBuild`, where a script has it, goes with `-Preview` alone: a release is always built from its tag. [review]
- A deploy brings no live data to the dev machine. [review]
- A local copy never runs with production credentials (a bot's token) while production is running, since both would handle every event. [review]

## The shape of a deploy

- A deploy builds and packs everything into one archive before anything on the host changes, so a broken build changes nothing. It may connect first, to read which release the host runs. [module]
- It holds one SSH connection for the whole run, which every remote command rides, and one remote run checks the archive's SHA-256 and file count before anything live changes. An upload or download of 1 MB or more runs on a connection of its own, and no more than four connections open in any 30 seconds. [module]
- Only a dropped connection is retried, as the SSH client itself reports it, never a step that ran and failed, and a host key the client refuses fails at once. The retry waits on the host for the attempt it replaces to end (one lock per deploy), and each step carries on from what the cut-off attempt left: it puts back what that attempt changed, or keeps what it finished, the pre-deploy database snapshot among them. A deploy that finds a run that never finished, whose retry never came, puts back what that run changed before it changes anything, so the copies it keeps for a rollback are those from before that run. [module]
- A deploy ships code and config only, never `.env`, the data, the backups or user uploads. [review]
- Live files never change in place: the new tree is built whole beside the live one, swapped in by renames, and the previous copy is kept for rollback (`Switch-RemoteDirectory`, `Switch-RemoteItemSet`). A release folder behind a `current` link follows the same rule. [module]
- Upload folders sit beside the swapped folder (siblings of `dist/`), so a swap never wipes them. [review]
- When one run deploys several parts, the API goes first, then the SPA, then the plugin, since a new backend still serves the old SPA while a new SPA may call endpoints an old backend lacks. [review]
- A release that needs steps beyond the deploy (a new host setting, a manual backup, a backfill) lists them in order in the project's `docs/ops.md`, under an `Upgrading to x.y.z` heading ([What docs/ops.md holds](#what-docsopsmd-holds)), and they run in that order. Its CHANGELOG entry says only that it needs a step at deploy, and where the steps are ([docs-and-agents.md](docs-and-agents.md)). [review]

## Builds

- Production runs no Node server: a front end ships as built static files. [review]
- A Go service ships as one static `linux/amd64` binary (`CGO_ENABLED=0`, `-ldflags="-s -w"`), built the same way in CI (`Invoke-GoBuild`). [module]
- A Go app embeds its built front end in the binary with `embed.FS`, so Apache serves none of the app's content. The front end therefore builds before any Go build, test or lint, except in CI's Go job, which `go.yml`'s `embed-stand-in` gives a page in its place, so that it needn't wait for the web job; the end-to-end suite runs the server with the real build in it. [review]
- A Python service ships its code, its compiled `requirements.txt` and its `.python-version`, never an environment, as a folder swapped into `<app dir>/current`. Before the swap the host installs that exact Python with uv, builds the environment from the pinned, hashed requirements, from wheels alone (or reuses the one already built for the same Python and requirements), links it as the folder's `.venv`, and compiles the bytecode, which the running service can't write, as the service's user: root never runs a Python that user holds (`Install-PythonEnvironment`). [module]
- uv lives on the host at `<app dir>/bin/uv`, at the version CI pins, downloaded by the host setup and checked against its published checksum. uv, its cache and the Python installs belong to root; the environments and the code belong to the service's user. [review]
- A service reports its version and commit (through ldflags or `debug.ReadBuildInfo`) on its version or health endpoint and in its first log line, so the smoke check can tell the new build is the one answering. [module]
- A plugin release deletes `bin/` and `obj/`, builds in Release, refuses a built version that differs from its manifest or isn't above the published one, adds `?v=<version>` to its download links, swaps the repository folder whole, and puts it back if the published index lacks the new version (`Invoke-PluginBuild`, `Export-PluginRepository`, `Publish-PluginRepository`). [module]
- CI builds a plugin on Linux whenever its files change, against the Dalamud release `ci/Get-Dalamud.ps1` holds to, by its checksum, with `EnableWindowsTargeting`, and runs `dotnet format --verify-no-changes`. [CI]

## Smoke checks and rollback

- A service deploy uploads everything before it stops anything, and checks before it stops that the binary's owner exists. It then stops the service, snapshots the database, keeps `<binary>.old`, installs, starts, and waits up to 30 seconds by the clock for every service to be active or its health URL to answer. If not, or if any step after the stop fails, the old binary, units and vhost go back together and the services start on them (`Install-ServiceBinary`). [module]
- Every web app that runs as a systemd service has `GET /healthz`, which answers 200 with its version when it and its database work, and 503 when the database doesn't. A PHP or static site needs none: the deploy's smoke check of its pages stands in for it. [review]
- The deploy's start check waits for `/healthz`. [module]
- A service whose code ships as a folder (a Python service) restarts in the swap's `-AfterSwap` (`Install-HostConfig`, which installs its unit where it differs), and its `/healthz` must answer on the host within the timeout (`-HealthUrl`, 60 seconds by default) before the deploy's step succeeds. Otherwise the unit, the folder and the vhost go back, and the swap's `-OnRestore` restarts the service on the old code. [module]
- Every restart in a rollback first clears systemd's start limit (`systemctl reset-failed <unit>`): a failed release's restarts can use it up, and systemd would then refuse the restart and leave the service down. [module]
- `/healthz` answers publicly, through Cloudflare, so an uptime check can poll it and the smoke check can fetch it; it returns nothing private. [review]
- A service with no health URL (a bot) is `Type=notify` and reports ready only once it is (logged in), so a start that can't connect fails the deploy and rolls back. [module]
- After the swap the deploy smoke-checks the public site from the dev machine, through Cloudflare, trying each URL several times: the API answers with data or `/healthz` reports the new version (`-Version`), `/` names this build's entry script (`-EntryScript`), and a plugin index carries this release's `?v=` (`Invoke-SmokeCheck`). [module]
- Each smoke-check request carries a fresh `?deploy=` token, so no edge-cached answer can pass, and none follows a redirect: a check names the address that answers, or expects the redirect's status. [module]
- A failed smoke check rolls back on its own. [module]
- A rollback undoes the run in reverse order: the plugin and front end first, then the backend. [review]
- A failed start or smoke check puts the pre-deploy database snapshot back only where the project opts in with `-RestoreDatabaseOnRollback`. [module]
- A project that takes uploads during a deploy doesn't opt in: its database stays as the migrations left it, and the module prints the snapshot's restore command. [module]
- Each project lists what can only be checked on production in its `docs/ops.md`, and checks it right after each deploy in a fresh browser tab with the console open. [review]
- Every deploy ends by checking owners and modes on the host (`Test-RemotePermission`): what the app runs, hands out or loads as code belongs to root alone, folders above it too (`-RootOwned`), and its databases, env file, logs and cached settings are closed to other accounts (`-Private`). It fails the deploy, changing nothing, so a change that opens them shows at once. [module]

## Host setup and server config

- One-time host setup (the service user, folders, env file, certificate, DNS) is an idempotent script, run once as root and written in the project's `docs/ops.md`; a static or PHP site on the shared host writes its smaller setup as commands instead ([What docs/ops.md holds](#what-docsopsmd-holds)). [review]
- A later deploy appends a host-only env line only when the env file lacks it. [review]
- A service's systemd units and its Apache vhost live in the repo as templates, and every deploy ships them, so the host always runs what the repo says. Host-specific values (the certificate, ports, paths, the service user, the admin address) are placeholders in the template, filled from the git-ignored deploy config when the deploy script packs the archive (`Format-RemoteScript`); the site's public names may be written in it or filled the same way. [review]
- The deploy installs a unit or the vhost only where it differs from the live copy, made LF-only, checks the vhost with `apachectl configtest` before anything stops, and puts every previous copy back if the start or a check fails (`Install-ServiceBinary -Unit`, `-Vhost`). The backup timer's units are installed the same way, by `Install-BackupTimer`, and a site's vhost as [Apache and Cloudflare](#apache-and-cloudflare) says. [module]
- Each previous copy a deploy keeps for a rollback sits in a folder only the deploying user can read (`/var/lib/shared-deploy/<name>` for root, `~/.shared-deploy` for a swap's files), never beside the live file in a folder a service's or the web server's user can write; and each change is recorded there before it is made, so a rollback puts back exactly what that deploy changed. [module]
- Nobody edits a unit or a vhost on the host: a change goes into its template and ships with the next deploy. [review]
- A unit holds no secret, so it can be tracked: secrets go in the service's `EnvironmentFile` ([security.md](security.md)). [review]
- `.htaccess` files, cron files and every script a timer or cron runs live in the repo and ship with the deploy; nobody edits them on the host or copies them there by hand. [review]
- A config file the deploy ships is installed only where it differs, checked after (the expected paths, then status and header checks), and put back from its previous copy if a check fails. [review]
- Scheduled jobs other than the backup timer go in the site's own file in `/etc/cron.d` (`root:root`, mode 644, LF line endings, a trailing newline), and no other site's crontab is touched. [review]
- The deploy installs that cron file, a PHP site's pool, and the units of a worker or service that runs the site's own code rather than a binary (a PHP queue worker, a timer that runs one of its scripts, a Python web service), as it installs a service's units: only where they differ, checked first (each cron job names a user that exists), the workers restarted on the new code and checked, and every previous copy put back if anything fails or the smoke check rolls back (`Install-HostConfig`, `Restore-HostConfig`). [module]
- System libraries come from the distro, never self-built into `/usr/local/lib`, where they would shadow the distro's copy for every program and miss its security updates. [review]

## Services and systemd

- Each service runs as its own locked system account, named in `User=` and `Group=`, with no home and a `nologin` shell: never root, never `DynamicUser=`. [review]
- What a service runs belongs to root: its binary (`-Owner 'root'`), a plugin package it hands out, and `/opt/<app>` itself. Its account owns only the folders it writes, its data and its backups. An account that owns its program, or the folder the program sits in, can replace it for the next start. [review]
- `ReadWritePaths=` names those folders, never `/opt/<app>` whole, and nothing the service runs or hands out sits inside them. [review]
- A Python service's environments and code are the exception: they belong to its account, so that root never runs a Python that account holds. `/opt/<app>` around them is root's, and `ProtectSystem=strict` with neither in `ReadWritePaths=` keeps them read-only to the running service. [review]
- A worker that opens files people upload in a tool of another maker's (a PDF or image reader) runs as an account of its own: one that can't read the app's secrets, reaches only the folders that work needs, has no network, and stops each run at a time limit. A file that fails is tried a set number of times, then left. [review]
- Units carry the shared hardening block: `NoNewPrivileges`, `ProtectSystem=strict` with every folder the service writes in `ReadWritePaths`, `ProtectHome`, `PrivateTmp`, `PrivateDevices`, the kernel, control-group and namespace protections, `RestrictAddressFamilies=AF_INET AF_INET6 AF_UNIX`, `LockPersonality`, `SystemCallFilter=@system-service` and `SystemCallArchitectures=native`, with an empty `CapabilityBoundingSet=` and a `UMask=` that closes new files to other accounts (`0077`, or `0027` where Apache reads them through the group). The module's backup units use the same block. [review]
- A pure-Go binary also gets `MemoryDenyWriteExecute=yes`, dropped only if it ever adopts a run-time code generator. [review]
- A Python web service runs gunicorn from its folder's `.venv` (`ExecStart=<app dir>/current/.venv/bin/gunicorn`, `WorkingDirectory=<app dir>/current`), bound to the loopback address, with its workers and threads set in the unit. It passes `--no-control-socket`, since `ProtectSystem=strict` refuses the socket gunicorn would make under the user's home. [review]
- A service that writes log files gets `LogsDirectory=`, never a writable `/var/log`. [review]
- Units restart on failure: `Restart=on-failure` with a `RestartSec=` pause. [review]
- A service that can grow gets a memory cap (`MemoryMax=`), since the droplet's memory is tight. [review]
- The cap comes from the service's own measured peak, not a guess or another service's figure: after a stretch of normal use since it last started (a week, say, read before the next deploy restarts it), read systemd's `MemoryPeak` for the service (`Get-ServiceMemory`, or `systemctl show -p MemoryPeak <service>` on the host) and set `MemoryMax=` to about twice it, rounded up. `docs/ops.md` records the peak, the cap and the date measured, and the service is measured again when its work changes. [review]
- Heavy or long work (backfills, maintenance scripts, a worker's external tools) runs outside the request path, never in a web request, at the lowest CPU and I/O priority (`nice -n 19`, `chrt --idle`, `ionice -c3`). [review]
- A Go worker is the same binary run as a subcommand under its own unit, capped in CPU and memory, with no network. [review]

## Apache and Cloudflare

- A web app listens on the loopback address only, on a port of its own that no other site on the host uses; the project's `docs/ops.md` records it, as the `AppPort` setting in a public repo. [review]
- Cloudflare fronts every name. [review]
- Each site has one vhost file, `/etc/apache2/sites-available/<name>.conf`, holding its port-80 redirect to HTTPS and its port-443 site. `<name>` is the service's name (`ServiceName`) for an app that runs a service, whether it ships as a binary or as a folder of code (`Switch-RemoteDirectory -ServiceName`), and the site's `ServerName` for a site Apache serves from a folder, in lower case. The name follows this rule, so it is not a deploy setting. [module]
- The vhost is a template in the repo, and every deploy ships it: filled from the deploy config, checked with `apachectl configtest`, the previous file kept for rollback (`-Vhost` on `Install-ServiceBinary`, `Switch-RemoteDirectory` or `Switch-RemoteItemSet`). [module]
- The deploy retires what the file replaces: every other enabled site serving one of its names (certbot's `<name>-le-ssl.conf`, an old pair under other names) is disabled in the same configtest and reload, and enabled again on a rollback. It refuses, changing nothing, when one of those sites also serves a name the file doesn't, or when the file drops a port those names are served on. Nobody disables a site by hand for it. [module]
- A vhost of the host's own, `000-default.conf`, is read first on each port and refuses every name that isn't a site's, the bare address included, so no site answers for a name pointed at the host ([A name that isn't a site's](../deploy/pwsh/README.md#a-name-that-isnt-a-sites)). `apachectl -S` names it as the default server on both ports. [review]
- Certbot never edits a vhost. The droplet's shared certificate renews by DNS, so a renewal only replaces the certificate files and reloads Apache. If a `certbot --apache` run ever writes a `<name>-le-ssl.conf` beside a shipped file, delete it (`a2dissite`, then remove the file): the template already holds the 443 site, and the next deploy would disable it anyway. If it edits the shipped file, the next deploy puts the template back. [review]
- Apache terminates TLS with the droplet's shared certificate and proxies with `ProxyPreserveHost` and `X-Forwarded-Proto`. [review]
- Each site's own vhost, in its port-443 block, takes the visitor's address from `CF-Connecting-IP`, trusted only from Cloudflare's published ranges (`RemoteIPHeader CF-Connecting-IP` and `RemoteIPTrustedProxyList /etc/apache2/cloudflare-ips.txt`), and sends HSTS (`Header always set Strict-Transport-Security`), so the site carries both wherever it moves, with nothing server-wide to rely on. The module's [README](../deploy/pwsh/README.md#the-vhost) has a template, and [security.md](security.md) the detail. [review]
- The app itself refuses a request too large for it. `LimitRequestBody` holds only the files Apache serves itself and passes on anything it proxies, to a service or to PHP-FPM. [review]
- An event stream gets a long proxy timeout, and `text/event-stream` is never compressed, since compressing it holds events back in a buffer. [review]

## PHP sites

- A PHP site's document root is its `public/` folder, so code, `vendor/`, scripts, `.env`, the data and the backups are never under it. [review]
- Each PHP site runs as a locked system account of its own, in a PHP-FPM pool of its own, so a hole in one site doesn't open the others. The pool is a file in the repo, installed as `/etc/php/<version>/fpm/pool.d/<name>.conf`, listening on a socket only Apache's user can open, and the vhost sends the site's `.php` files to it (`Install-HostConfig -PhpPool`). [module]
- The site's cron jobs, queue worker, command-line runs and backups run as that same account. [review]
- Everything a deploy ships, `vendor/` with it, belongs to root. The site's account reads it, and owns only what it writes: the data, uploads, caches and logs. Its `.env` is `root:<account>`, mode 640. A folder Apache serves files from itself is `<account>:www-data`, mode 2750, so the files made in it reach Apache and no other site. [review]
- The host's PHP-FPM has `opcache.validate_permission=1`. Its pools share one OPcache, which without it gives any site's account a file another site has cached, its settings and keys among them, whatever the file's mode. The deploy refuses a pool while it is off. [module]
- Apache reads no `.htaccess` in a folder the site's account can write. One could name another site's PHP-FPM socket, and Apache, which opens them all, would run the request as that site. The vhost gives each such folder under the document root a `<Directory>` with `AllowOverride None`, links followed only to a file of the same owner (`-FollowSymLinks +SymLinksIfOwnerMatch`), and, where no PHP belongs, `.php`, `.phtml` and `.phar` refused. [review]
- A site that keeps files in PHP's temporary or session folder between requests (a rate limit's counts, a compiled container, sign-in sessions) has folders of its own for them, its account's and closed to the rest, named by `php_admin_value[sys_temp_dir]` and `php_admin_value[session.save_path]` in its pool. In the host's shared ones another account can make the file first, or read it, and a site that moves to a new account can't open the files its old one left. The host clears old sessions only from its own folder, so such a pool sets `session.gc_probability` too. [review]
- A pool turns `display_errors` off and `log_errors` on with `php_admin_flag`, so an error never shows on a page, whatever the host's settings say. [review]
- A pool is `pm = ondemand`, so a site nobody is visiting holds no memory, with a small `pm.max_children`. [review]
- A PHP deploy runs `composer install --no-dev` on the host every time, starting from a copy of the live `vendor/`. [review]
- Production's dependencies are checked with `composer audit --no-dev`. [review]
- Under PHP-FPM, PHP settings and env go in the pool, the vhost (`SetEnv`) or `public/.user.ini`, never in `.htaccess` `php_value` lines, which FPM ignores. [review]
- A `php_value` line that must stay sits inside `<IfModule php_module>`, since without mod_php a bare one makes Apache answer 500. [review]
- Production PHP runs with `display_errors = Off` and `log_errors = On`. [review]

## Logs

- A Go service logs structured JSON with `log/slog` to stdout, which journald keeps. [review]
- Its level sits in a `slog.LevelVar`, so Debug can be turned on at run time. [review]
- Each scheduled job logs to the journal under its own tag (`journalctl -t <name>`). [review]
- Each log line is weighed at its event's real frequency: a high-frequency event stays at Debug or goes. [review]
- A failure is logged once, by the caller that decides to retry or return. [review]
- A request dropped because its client left logs at Debug, so it never reads as an outage. [review]

## Caching

The cache headers a site sends; [performance.md](performance.md) has the rest of caching.

- Only content-hashed build output (`-[hash].js`, `-[hash].css`) is cached `immutable`. [review]
- `index.html`, the service worker (`sw.js`, `registerSW.js`) and `*.webmanifest` are `no-cache`, so Cloudflare revalidates them and a new version installs on the next visit. [review]
- Other unhashed files get a short lifetime, from a day to a month. [review]
- A file replaced under the same name is purged from Cloudflare after the deploy; a new name needs no purge. [review]
- A file a client must never get stale (a plugin package and its index) is sent `no-store`. [review]
- Its download link carries the version, `?v=<version>`, which the module adds. [module]

## Backups

- Every backup kept on the droplet is compressed with gzip and checked with `gzip -t` before it takes its place: a database's daily copy or deploy snapshot also passes `PRAGMA integrity_check` first, and a folder's archive a full `tar` listing. [module]
- Every project with a database has a daily backup timer, which the deploy installs and checks after the smoke check (`Install-BackupTimer`). [module]
- The daily job writes a dated `VACUUM INTO` copy beside the database, as the database's own user, and keeps 28 days, or 3 (`-Keep 3`) where each day's copy also leaves the host. [module]
- A folder is host-only when its files are in no git repo, no deploy rebuilds them, and no database holds them: a site's uploads, say. A file stored in a database is backed up with the database and needs no folder backup, and nor does a build's output, a cache the site rebuilds, or a copy of what the repo holds. [review]
- Each host-only folder has a copy off the host, brought up to date every day by fetching only what changed, so it needs no archive on the host too. `docs/ops.md` records the folder's size with the date it was measured. [review]
- A small host-only folder with no such copy has a daily backup timer of its own (`Install-BackupTimer -Folder`): a dated `.tar.gz` of the folder, made as its owner into a folder outside it and outside the web root, 28 days kept unless the project keeps fewer, with what needn't be kept left out (`-Exclude`, such as a cache). [module]
- A backup timer a project no longer wants is removed by its deploy (`Remove-BackupTimer`), which leaves the copies it made for the owner to delete. [module]
- A new or changed timer runs once before it is kept; if that run fails, the deploy fails, saying the site is live but its backup isn't. [module]
- A project whose app has its own backup command runs it from the same timer (`-Command`), and that command checks and compresses its copies the same way. [review]
- A deploy that touches a database snapshots it first with `sqlite3 .backup`, as the database's own user: after the service stops, or before a PHP site's migrations (`Install-ServiceBinary -Database`, `Backup-RemoteDatabase`). A snapshot it puts back is written as that user too, and a database that is a link is refused. [module]
- A deploy keeps the newest three snapshots; a site's own count goes in `Backup-RemoteDatabase -Keep`. [module]
- Where a privacy page says when deleted data is out of the backups, the snapshots go by then too: the daily job removes the older ones (`Install-BackupTimer -SnapshotDays`). [module]
- If the snapshot fails, the deploy stops before it migrates. [module]
- A live database is copied only with an online backup (`sqlite3 .backup` or `VACUUM INTO`), never `cp`, which misses what is still in the `-wal`. [module]
- Backups and snapshots sit outside the web root, in a folder closed to all but their owner (mode 0700), each file mode 0600. A deploy makes such a folder 0700 for its owner, and refuses one that is a link or is not its owner's alone, rather than changing its owner. [module]
- A deploy never chowns the data or the backups. [review]
- A destructive scheduled job (retention) runs only after that day's backup succeeded, chained with `&&` or ordered after the timer, and logs a skip when today's copy is missing. [review]
- Such a job has a `--dry-run` that runs the same DELETE in a rolled-back transaction, tried on production, also under cron's bare environment (`env -i`), before its schedule is installed. [review]

## Restores

- A restore stops the site's writes first (the service, or `php artisan down`), removes the `-wal` and `-shm` files, and decompresses the backup over the database in place as the database's user (`gunzip -c <backup> > <db>`), which keeps its owner and mode. The module prints the exact command. [review]
- A folder's restore stops what writes to it, moves the live folder aside and unpacks the archive beside it as root, which keeps every file's owner (`tar -xzf <archive> -C <parent>`); the backup job's header on the host gives the line with its paths. [review]
- A folder comes back from its copy off the host the same way: packed with Windows' tar as pax (`tar --format=pax -czf`, so names keep their UTF-8), uploaded on the deploy's connection (`Invoke-Upload`), unpacked beside the live folder as root, then given to the folder's owner (`chown -R`). [review]
- Each project restore-drills its backup for real before launch, from steps in its `docs/ops.md`: restore into a scratch file or folder, check `PRAGMA integrity_check`, and match row counts, file counts or known figures against live. A project already live owes one drill on the host, the same way. The date the drill last ran goes in `docs/ops.md`. [review]
- A change to a production database outside the app's migrations follows the rules in [database.md](database.md). [review]

## Live data on the dev machine

- Development runs on made-up data. `task db:seed` fills a new local database with it, enough to see every page working, through the app's own code where it can, and refuses a database that already holds anything. [review]
- Live data comes to the dev machine only to look into a problem nothing else shows: `task db:pull` (`deploy.ps1 -PullDb`) fetches a copy of the database, and `task db:clean` deletes it once the problem is solved. [review]
- The copy goes to this user's temp folder, outside every repo, replacing the one before it: an online backup, a checked download, and the host's copy removed (`Copy-LiveDatabase -Project`, `Remove-LiveCopy`). [module]
- Its secrets are blanked on the host, before the download: sign-in sessions, password hashes, tokens, keys, and every address the app would post to. The statements are in `scripts/blank-live-copy.sql`, and if they fail nothing is downloaded (`-Blank`). [module]
- A test runs those statements on a migrated database, so a renamed column fails there and not at the next pull. A migration that adds a secret adds it to them. [test]
- Development runs against a local database at an absolute path, never against one another app is using. [review]

## What docs/ops.md holds

Each project's `docs/ops.md` is the runbook for its live site, and holds each of these under a heading of its own. A section that doesn't apply says so in a line, with the reason.

- **Host setup.** The one-time setup as an idempotent script, run once as root and safe to run again: the service user, the folders with their owners and modes, the env file, the certificate's names and DNS. A static or PHP site on the shared host, which has no service user or env file of its own, writes the commands it needs instead, each safe to run again: its folders with their owner and mode, its `.env` from `.env.example` (PHP), the PHP extensions it needs, its DNS, and a check that the shared certificate covers its names. Either way it records the paths the deploy config names (placeholders in a public repo) and the site's port: the number in a private repo, the `AppPort` setting in a public one. For each service with a `MemoryMax=`, it records the peak the cap came from and the date it was measured. [review]
- **Backups.** What is backed up, by which timer, where the copies go and how many are kept. Each host-only folder with its size and the date measured. [review]
- **Restore steps.** For each backup, the commands that put it back, starting with stopping the site's writes. [review]
- **Restore drill.** The drill's steps, and the date it last ran on the host. [review]
- **Backups and restore,** in place of the three above, for a static, PHP or Grav site with nothing on the host to back up: one section saying none applies, and why. Once the site holds anything host-only, a database or a folder, the three sections come back. [review]

  ```markdown
  ## Backups and restore

  None, because nothing lives only on the host: the site is the release's files, which the repo and its tags hold, and it keeps no database, uploads or other files of its own there. A lost host is rebuilt from the host setup above and a deploy (`task deploy -- -Force`).
  ```

- **Production-only checks.** What can only be checked on production, run after every deploy. [review]
- **Upgrading to x.y.z.** One heading per release that needs steps beyond the deploy, with its steps in order; the release's CHANGELOG entry points here. [review]
- **Rolling back.** How to put the previous release back when the deploy's own rollback didn't: the `.old` copies and the `Restore-` steps the deploy uses, and the database snapshot's restore command. [review]
- **Logs.** Where each log is and how to read it: `journalctl -u <service>`, each scheduled job's tag (`journalctl -t <name>`), and the site's Apache and PHP error logs. [review]
