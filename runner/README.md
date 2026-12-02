# Self-hosted runners

Runs the repos' CI on a Windows machine instead of GitHub's runners, so it costs no Actions minutes. Each job runs in a fresh container, like a GitHub-hosted job, inside a WSL distro kept for the runners alone. A container starts when GitHub assigns a job and is removed when the job ends, so the jobs of a run go side by side and nothing waits between runs but one small process.

## How it fits together

- **The distro** (`ci-runner`, Ubuntu 24.04) runs Docker Engine and nothing else. `setup-host.sh` turns off its Windows drives and Windows programs, so a job's packages can't reach either; a job with Docker access (below) is root in the distro through Docker, though, and can mount a Windows drive itself.
- **The job image** (`Dockerfile`) is Ubuntu 24.04 like GitHub's `ubuntu-24.04`, with what the shared workflows expect to find (PowerShell, Chrome, the GitHub CLI, Docker's command line, PHP, zstd, passwordless sudo), the toolchains their setup steps install (below, Toolchains), and the Actions runner.
- **The scaler** (`scaler/`, a Go program on GitHub's [runner scale set client](https://github.com/actions/scaleset)) gives each repo a runner scale set named by the config's `Name`, which is the label a job's `runs-on` names. It holds a long poll open on each set; when GitHub assigns a set jobs, it starts a single-use runner per job in a container of the job image, and removes the container once the runner has taken its job and exited. It runs in a container of its own, talking to Docker through its socket.
- **Each job's container** joins the `ci-jobs` network, on which containers can't reach each other, only the internet, so a job can't reach a server another job runs. It goes without raw sockets (`NET_RAW`) and device nodes (`MKNOD`), and may run at most 8192 processes and threads, so a runaway job can't use up the distro's.
- **The limits.** At most `MaxJobs` jobs run at once across all the repos, and the rest wait in GitHub's queue. Every job's container runs in one systemd slice, `ci.slice`, which holds the running jobs to `Cpus` of the distro's processors and caps the memory they share, however many there are. Each poll tells GitHub how many more jobs the machine takes, but GitHub treats that as a hint and can assign a repo more. So the scaler counts the runners itself and starts none past `MaxJobs`: a job assigned beyond that waits until a running job ends.
- **Each job's share of the CPUs.** A job is told how many CPUs it may count on, `JobCpus`, in its environment: `CI_CPUS`, which the shared Vitest preset sizes its workers from, and `GOMAXPROCS` and `DOTNET_PROCESSOR_COUNT`, which Go and .NET read themselves. Its tools would otherwise start a worker for every processor they see, and the jobs together put many times more busy threads on the slice's CPUs than it has: a test's thread then got as little as 1% of a CPU over a whole second, and a wait that takes milliseconds at a desk timed out. The slice's processors are a cpuset (`AllowedCPUs`), which the jobs' tools see, not a CPU quota, which they can't and which froze every job at once for the rest of each 100 ms once the jobs together had spent it.
- **The loop** (`Start-CiRunner`, run hidden by the "CI runners" task) sets the limits, builds both images, runs the scaler with `gh`'s token, and starts it again if it stops. Every six hours it rebuilds the job image when the runner has a new release, since GitHub stops sending jobs to a runner that falls too far behind, and once a week when a toolchain has a newer release (below, Toolchains). The scaler names the image `ci-runner:current`, so new jobs take a new build at once; a change to `scaler/` restarts the scaler. The Windows scaler, whose stop ends its jobs, restarts on a new runner or build once no Windows job is running.
- **No broken image reaches a job.** A new job image is built under a scratch tag (`ci-runner:scratch-<digest>`), and a container of it, as the job's user and with no network, runs `toolchains.sh check`: every baked tool from where its setup action looks, and the runner, must report its version. Only then does it take its tag and `current`; one that fails is removed, `current` stays on the image it named, and `supervisor.log` says why, with the end of the build's log when the build itself failed (a checksum that doesn't match, say).
- **On demand.** Nothing starts the runners on its own. `task shared:runner:start`, in any repo, starts them, and `task shared:runner:stop` stops them and shuts the distro down, so WSL's VM gives its memory back while you aren't working. Both go through the module the task was installed from (`Invoke-CiRunner.ps1`), so every repo drives the same runners whatever release it is on. Runners left started stop themselves once no job has run for an hour (the config's `IdleMinutes`; 0 turns that off), as the stop task would.
- **A distro that stops answering.** WSL can list the distro as running when it never ran its init, and then no command sent into it returns. So every call into the distro has a time limit, past which it is killed and fails. A start shuts down a distro that doesn't run `true` within a minute and starts it again, saying so in `supervisor.log`; `task shared:runner:start` stops waiting after ten minutes, so `task push` fails rather than hangs; `task shared:runner:status` says the distro doesn't answer; and `task shared:runner:stop` shuts it down without asking its Docker first, which ends the scaler and the jobs with it.
- **A personal account's runners serve one repo,** so each repo has a scale set of its own.
- **Docker for a job, by repo.** A job container has no Docker, unless its repo is one of the config's `DockerRepos`: then it gets the distro's Docker socket, and a work folder under `/var/lib/ci-work` at the same path in the distro, so a path the job hands `docker run -v` means the same to Docker. Its container stays on Docker's default bridge, beside the containers it starts. That lets the job control every container in the distro, mount the Windows drives (a privileged container is root in the distro), and through WSL's VM reach your other distros, so it is for repos whose code you would build on this machine anyway.
- **Windows jobs.** A repo in the config's `WindowsRepos` also gets a scale set named `<Name>-windows`, served by a second copy of the scaler built for Windows (with this machine's Go). For each job it makes a folder of its own from the runner's Windows release (kept in `%USERPROFILE%\.ci-runner\windows`), the release's few top-level files copied and its `bin` and `externals` folders linked as junctions, so the job's registration, logs and work land in that folder without a copy of the whole release, and runs it as a process, as you, with Go's caches and the tool cache of its own; up to `WindowsMaxJobs` (1) at once. The job uses what is installed on this machine (Go's C compiler, Inno Setup), and can reach whatever you can, so it too is for your own repos. A Windows job runs as you, so it can do whatever you can, `gh auth token` among it: list only repos you would trust with your GitHub account. A workflow sends a job there with `runs-on: ${{ !(github.event.pull_request && github.event.pull_request.head.repo.full_name != github.repository || startsWith(github.head_ref || github.ref_name, 'dependabot/')) && vars.CI_RUNNER && format('{0}-windows', vars.CI_RUNNER) || 'windows-2025' }}`, which sends another repo's pull request and Dependabot's branches to GitHub's `windows-2025`.

The token reaches the scalers on standard input, never a command line or a container's environment, and a Linux job never sees it; a Windows job, running as you, can ask `gh` for it. A runner's single-use configuration is in its environment, which the runner clears from its own before any step runs; the steps, running as the same user, can still read the runner process's first environment (`/proc/<pid>/environ`), where it registers that one runner and nothing more.

## Setting it up

You need WSL 2, PowerShell 7.4 or later, and `gh` signed in with the `repo` scope, as an admin of the repos.

1. `task runner:install`, in shared-tooling's own checkout, which the runners then run from. It installs the distro and Docker, copies `runners.example.psd1` to `%USERPROFILE%\.ci-runner\runners.psd1`, and registers the "CI runners" task. Running it again redoes only what's missing.
2. List the repos in `%USERPROFILE%\.ci-runner\runners.psd1`. The limits are optional, and the example says what each defaults to.
3. `task shared:runner:start`. The first start builds the images, which takes a few minutes, and creates each repo's scale set; it returns once the scaler is up.
4. In each repo, send the jobs to the runners, naming the config's `Name`:

   ```bash
   gh variable set CI_RUNNER --body wsl --repo owner/app
   ```

   The shared workflows read the variable. A job of the project's own takes the same line, `runs-on: ${{ (github.event.pull_request && github.event.pull_request.head.repo.full_name != github.repository || startsWith(github.head_ref || github.ref_name, 'dependabot/')) && 'ubuntu-24.04' || vars.CI_RUNNER || 'ubuntu-24.04' }}`, and a Windows one the line under Windows jobs above. Both send a pull request from another repo, and a Dependabot branch's pushes and pull requests, to GitHub's runners: their code isn't yours, and a job here shares the machine and its caches.

5. In a public repo, first require approval for every outside contributor's workflow runs, under Settings → Actions → General, or:

   ```bash
   gh api -X PUT repos/owner/app/actions/permissions/fork-pr-contributor-approval -f approval_policy=all_external_contributors
   ```

   A pull request from a fork runs its own copy of the workflows, which could name the runners' label and run anything on this machine. The shared workflows send a fork's pull request to GitHub's runners, and the approval stops a changed workflow until you have read it. A start checks each public repo in the config for this setting, and serves none of them while one lacks it, saying which.

The state lives in `%USERPROFILE%\.ci-runner`, not AppData: a packaged app's processes (a terminal inside one, say) read and write their own copy of AppData, so the task wouldn't see a config written from one.

## Day to day

In any repo on a release that has them:

| To | Do |
| --- | --- |
| Start them, before pushing | `task shared:runner:start`. Jobs queued while they were stopped start then, and the runners stop themselves after an hour with no job. |
| Stop them, and give WSL's memory back | `task shared:runner:stop`. A job running then fails, and new jobs queue until the next start. |
| See what's running | `task shared:runner:status`: the scaler, the limits and what the jobs use now, the toolchains baked and when the refresh last ran, its last lines, and a row per running job |
| Run a repo's tests with a job's share of the CPUs | `task shared:ci:share`, which runs `task test` (or the command after `--`) with `JobCpus` CPUs and the three variables a job gets; `CPUS=4` gives another share |
| Read a job's output | GitHub's run page, as with any job; `%USERPROFILE%\.ci-runner\logs` has `supervisor.log` for the loop, and `scaler.log` and `scaler-windows.log` for each job's start and end |
| Add a repo, or change a limit | Edit the config, then stop and start them; a public repo first needs step 5 of Setting it up, or the start refuses |
| Send a repo back to GitHub's runners | `gh variable delete CI_RUNNER --repo owner/app` |
| Take a change to `Dockerfile`, `toolchains.txt` or `scaler/` | Stop and start them, which builds the new image |

While the runners are stopped, or the machine is off or asleep, a repo's jobs wait in the queue, and GitHub cancels a job that has waited 24 hours: start the runners within the day, re-run the canceled ones from GitHub, or delete the variable first to run them on GitHub's runners. Dependabot's pull requests never wait for them, since they run on GitHub's runners.

After a short stop, the jobs that queued meanwhile reach the runners within seconds of the start. After a long one, GitHub can hold them for a while first, then hand every repo its jobs at once: after a 15-hour stop it took 14 minutes (2026-11-30). Nothing is wrong while `scaler.log` shows only "listening for jobs"; wait, or start the runners a few minutes before you push.

## Toolchains

The job image holds the toolchains the shared workflows set up, each where its setup action looks before it downloads, so a job on these runners finds them in place and fetches none of them:

| Tool | Baked | Where its setup step finds it |
| --- | --- | --- |
| Go | 1.27.4 | `setup-go`: `/opt/hostedtoolcache/go/1.27.4/x64`, beside `x64.complete` |
| Node | 26.14.0 | `setup-node`: `/opt/hostedtoolcache/node/26.14.0/x64`, beside `x64.complete` |
| uv | 0.13.5 | `setup-uv`: `/opt/hostedtoolcache/uv/0.13.5/x86_64`, beside `x86_64.complete` |
| Python | 3.14.9 | `uv venv --managed-python`: `~/.local/share/uv/python`, where `setup-uv` points `UV_PYTHON_INSTALL_DIR` on a self-hosted runner |
| .NET SDK | 10.0.404 | `setup-dotnet`: `/usr/share/dotnet`, taken without asking online for a newer one (`DOTNET_CHECK_LATEST=false`) |
| Pester, PSScriptAnalyzer | 5.9.1, 1.25.0 | `pwsh.yml` and `ci.yml` look first: PowerShell's modules for all users |

The tools the workflows run through `go run` or `go install` (golangci-lint, actionlint, govulncheck, OSV-Scanner) aren't baked: their modules and builds are in Go's caches on the jobs' `ci-cache` volume (below, When a job differs from GitHub's), so a job after the first fetches nothing for them either.

- **`toolchains.txt` records them**, one a line: the tool, the line it follows, the version, the SHA-256 of its archive and its URL. The build passes each kind's lines to `toolchains.sh`, which fetches each archive, checks its SHA-256, puts the tool where its setup action looks, checks that it runs and reports that version, and only then writes its `.complete` marker. A version the image lacks, such as a project's older Go, downloads in its setup step as it does on GitHub's runners, and lands beside the baked ones.
- **The weekly refresh.** Once a week, with the loop's first upkeep after a start that finds the last refresh a week old, the loop finds the newest release of each line: Go's from go.dev, Node's from nodejs.org, Python's from the list the recorded uv installs from, the .NET channel's newest SDK from Microsoft's release notes (its SHA-512 checked on a download, its SHA-256 then taken). Each newer one is baked beside the recorded version, which stays, so a project still pinning it finds it. The new image goes through the same check as any build, and only once it passes is what was found written to `%USERPROFILE%\.ci-runner\toolchains.txt`, with `supervisor.log` saying what moved (`The toolchain refresh moved node 26.13.1 to 26.14.0`). A refresh that fails leaves the image and that file as they were, and tries again six hours later.
- **A line of three parts is that version alone,** as uv's and the modules' are: the workflows pin them (`uv-version`, `analyzer-version`, `pester-version`), so a newer release would never be asked for.
- **To move a version,** change its line in `toolchains.txt` with the new version, its SHA-256 and its URL, and restart the runners. Go's, Node's and uv's publishers give the SHA-256 (go.dev's list, `SHASUMS256.txt`, the release's `.sha256`); .NET's release notes and the PowerShell Gallery give only a SHA-512, so check that on the download and record the download's SHA-256. Moving uv or a module goes with the workflows' default for it; moving the recorded Go or Python goes with the projects' `go.mod` and `.python-version`, since a project pinning a version the image lacks downloads it in every job.
- **Moving uv moves the Python too,** to a build that uv's own list names, since uv installs only the build it lists for a version. The refresh's `%USERPROFILE%\.ci-runner\toolchains.txt` names the old uv's builds, so remove it with the move; the next refresh writes it again. A build that fails on it otherwise fails every start.
- **To add a line,** such as Node 24 beside 26, add its line the same way. A new kind of tool needs a step in `Dockerfile`, a case in `toolchains.sh` (where it goes, and how it reports its version) and in `Find-CiNewestToolchain` (where its newest release is), and its kind in `Get-CiToolchainArgument`.

## What it costs the machine

- **Started, between jobs:** the scaler, about 15 MB and no CPU to speak of, and Docker's daemons, about 150 MB, inside WSL's VM, which with its kernel and file cache holds 1.5 to 2 GB of Windows' memory.
- **Stopped:** nothing. With no other distro running, WSL stops its VM a minute after `task shared:runner:stop`.
- **Running jobs** use at most `Cpus` CPUs and `Memory` together (by default half the distro's processors, the last of them, and three quarters of its memory). `MaxJobs` defaults to as many jobs as `Memory` holds at 1.5 GB each, about what a front end's build and tests peak at, and no more than gives each two of the CPUs; `JobCpus` to the CPUs shared evenly between them. A burst of jobs, such as pushes to several repos at once, then waits its turn rather than taking the whole machine. Lower `Cpus` for a quieter machine while jobs run, or raise it for faster runs; raise `JobCpus` for faster jobs when few run at once, at the cost of their crowding each other when many do.
- **The jobs' file cache goes back to Windows.** Linux keeps the files a job reads in memory, charged to the slice, until the slice is full, and WSL returns only memory Linux frees, so after a few jobs the VM would hold all of `Memory` while the jobs use a fraction of it. Every 30 seconds the loop reclaims the slice's cache the running jobs haven't read again lately, and all of it once none is running; the VM then shrinks toward what the jobs use, as WSL returns the freed memory.
- **The desktop keeps the other processors.** Windows' own programs run outside WSL's VM, where nothing inside it, a CPU weight on the slice included, can make the jobs give way to them; leaving the rest of the distro's processors idle is what does.
- WSL hands memory back to Windows slowly once the jobs end, so the VM can stay larger than the jobs need for a while afterwards.

## When a job differs from GitHub's

- **Only the caches carry over between jobs.** Each job starts from the image, but every Linux job mounts the `ci-cache` volume at `/ci-cache`, where the image points Go's module and build caches, golangci-lint's, npm's, Composer's, NuGet's and uv's; the Windows jobs keep theirs in `%USERPROFILE%\.ci-runner\windows`. Each tool locks or writes its cache atomically, so jobs side by side share it, and a job after the first starts warm. They are on disk, the volume on the distro's virtual disk, so they outlive `task shared:runner:stop`, a shut-down VM and a reboot. Once one grows past the config's `CacheSize` (30 GB), the next start or six-hourly check empties it.
- **GitHub's cache is for what a run's jobs hand each other.** On these runners the shared workflows skip it for Go, npm's downloads and Composer, which upload slowly from a home connection; `node_modules` still goes through it, since a run's later jobs restore the web job's. A project's own job does the same with `cache: ${{ runner.environment == 'github-hosted' }}` on `setup-go`, and `skip-cache: ${{ runner.environment != 'github-hosted' }}` on golangci-lint's action. zstd is in the image, so the runners and GitHub's share what does go there.
- **The jobs share their caches,** a repo's with every other's, as they share the machine: a job could leave something there that another reads, which is why only your own repos' pushes and pull requests run here, never another repo's pull request or a Dependabot branch's.
- **The tools baked into the image** are PowerShell at the `Dockerfile`'s pinned version, Chrome's and the GitHub CLI's current releases when the image was built, PHP 8.5 with its common extensions, and the toolchains above. Raise a version there and restart the runners. The image is about 5.5 GB, the toolchains about 2 GB of it (PSScriptAnalyzer alone 0.3 GB, mostly the compatibility profiles it ships).
- **A newer release reaches the runners within a week,** with the refresh, where a GitHub-hosted job's setup step may fetch it the day it ships: `setup-dotnet` takes the baked SDK that satisfies `dotnet-version` without asking online, and `setup-node` and `setup-go` take the newest of a line the tool cache holds, as they do on GitHub's own images.
- **`uvx` without a Python asked for runs on the baked Python 3.14,** which uv prefers to Ubuntu's own 3.12, where a GitHub-hosted job's `uvx` runs on 3.12. A tool that targets the interpreter it runs on, such as mypy, then checks against 3.14 unless its config names a version.
- **A job may use up to the config's `JobMemory`** (8 GB by default), and `/dev/shm` is 2 GB, which Chrome needs.
- **A job has its share of the CPUs, not a machine of its own:** `JobCpus` of them (two by default on a 32-thread machine), where a GitHub-hosted job has four. Its tools see the slice's `Cpus` processors; a project's own tool that sizes itself from what it sees takes `CI_CPUS` instead, as the shared settings do.
- **A job with Docker access** leaves its images, build cache and named volumes in the distro's Docker, so its next run starts warm; `task shared:runner:stop` doesn't clear them.
- **A Windows job** keeps its Go caches and tool cache between jobs, unlike a container, and doesn't share yours.
