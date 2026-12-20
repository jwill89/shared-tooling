# The self-hosted runners' settings, read by runner/CiRunner.psm1. Copy this file to
# %USERPROFILE%\.ci-runner\runners.psd1 (Install-CiRunner does on its first run) and list
# your repos there; it stays on this machine, outside every repo.
@{
    # The account that owns the repos.
    Owner = 'owner'

    # Each repo the runners serve. Each gets a scale set of its own, since a personal
    # account's runners serve one repo, and runs as many jobs at once as MaxJobs allows.
    Repos = @(
        'app'
        'other-app'
    )

    # The rest are optional; these are the defaults.

    # The scale sets' name: the label a repo's CI_RUNNER variable names, and the start of
    # each runner's name.
    # Name      = 'wsl'

    # How many jobs may run at once across every repo; the rest wait in GitHub's queue.
    # Defaults to as many as Memory holds at 1.5 GB each, and no more than gives each two
    # of the Cpus.
    # MaxJobs   = 7

    # The CPUs and memory the running jobs share, however many there are: Cpus is a whole
    # number of the distro's processors, its last ones. Default to half the distro's
    # processors, and three quarters of its memory.
    # Cpus      = 16
    # Memory    = '12g'

    # How many CPUs each job is told it has (CI_CPUS, GOMAXPROCS, DOTNET_PROCESSOR_COUNT),
    # which its tools size their workers to. Defaults to Cpus shared evenly between
    # MaxJobs; more lets the jobs crowd each other when many run at once.
    # JobCpus   = 2

    # The memory one job's container may use.
    # JobMemory = '8g'

    # How large the jobs' download and build caches may grow before the runners empty
    # them: the Linux jobs' volumes, one a repo and npm's store they share, together, the
    # largest first; and the Windows jobs' caches.
    # CacheSize = '30g'

    # How many minutes the runners wait with no job running before they stop themselves,
    # as task shared:runner:stop does; 0 keeps them running until a stop.
    # IdleMinutes = 60

    # The WSL distro the containers run in (Install-CiRunner -Distro).
    # Distro    = 'ci-runner'

    # Repos (of Repos) with a job that needs the distro's Docker, such as one that builds
    # its packages in a container of its own: each also gets the scale set '<Name>-docker',
    # whose runners alone get Docker, and the job names it in its runs-on. Such a job
    # controls every container in the distro, so list only repos you would build on this
    # machine anyway.
    # DockerRepos = @('other-app')

    # Repos (of Repos) whose Windows jobs run here, as processes, as you, on the scale set
    # '<Name>-windows'; and how many may run at once. Building their scaler needs Go.
    # WindowsRepos   = @('other-app')
    # WindowsMaxJobs = 1
}
