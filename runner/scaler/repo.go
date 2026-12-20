package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"log/slog"
	"sync"
	"time"

	"github.com/actions/scaleset"
)

const (
	// runnerGroupID is the Default group, the only one a personal account's repo has.
	runnerGroupID = 1
	// idleGrace is how long a new runner may wait for a job before it can be retired.
	idleGrace = 2 * time.Minute
	// completionGrace is how long a runner that exited after its job is left out of a
	// plan while its JobCompleted message hasn't come: that message's statistics are the
	// first to stop counting the job.
	completionGrace = time.Minute
)

// gitHub is what a repoScaler asks of GitHub's scale set service, beside the session it
// polls: scaleset.Client, or a test's stand-in.
type gitHub interface {
	GenerateJitRunnerConfig(ctx context.Context, setting *scaleset.RunnerScaleSetJitRunnerSetting, scaleSetID int) (*scaleset.RunnerScaleSetJitRunnerConfig, error)
	RemoveRunner(ctx context.Context, runnerID int64) error
}

// jobAcquirer acquires the jobs a message offers: scaleset.MessageSessionClient, or a
// test's stand-in.
type jobAcquirer interface {
	AcquireJobs(ctx context.Context, requestIDs []int64) ([]int64, error)
}

// runner is one runner the backend runs, and the registration GitHub knows it by.
type runner struct {
	id       int64
	handle   string
	started  time.Time
	busy     bool
	retiring bool
	// completed is set once its job's JobCompleted message has come.
	completed bool
}

// repoScaler keeps one scale set of a repo supplied with a runner for each job GitHub
// assigns it.
type repoScaler struct {
	target  target
	config  *Config
	pool    *pool
	backend backend
	log     *slog.Logger

	mu        sync.Mutex
	github    gitHub
	scaleSet  int
	runners   map[string]*runner
	assigned  int
	waiting   int
	failures  int
	holdUntil time.Time
	// ended holds the runners that exited after a job before its JobCompleted message
	// came, by when they exited: the last statistics still count their jobs.
	ended map[string]time.Time
}

func newRepoScaler(t target, config *Config, p *pool, b backend, log *slog.Logger) *repoScaler {
	return &repoScaler{target: t, config: config, pool: p, backend: b, log: log, runners: map[string]*runner{}, ended: map[string]time.Time{}}
}

// run serves the scale set until ctx ends, starting over after a failure: a lost connection,
// a machine that slept, or a session an earlier run left open, which GitHub closes a few
// minutes later.
func (s *repoScaler) run(ctx context.Context) {
	delay := 5 * time.Second
	for {
		began := time.Now()
		err := s.serve(ctx)
		if ctx.Err() != nil {
			return
		}
		if time.Since(began) > 10*time.Minute {
			delay = 5 * time.Second
		}
		s.log.Warn("lost the connection to GitHub; starting over", "in", delay, "error", err)
		select {
		case <-ctx.Done():
			return
		case <-time.After(delay):
		}
		delay = min(delay*2, 5*time.Minute)
	}
}

// serve finds or creates the repo's scale set, opens a message session on it, and
// handles its messages until ctx ends or a call fails.
func (s *repoScaler) serve(ctx context.Context) error {
	github, err := scaleset.NewClientWithPersonalAccessToken(scaleset.NewClientWithPersonalAccessTokenConfig{
		GitHubConfigURL:     fmt.Sprintf("https://github.com/%s/%s", s.config.Owner, s.target.repo),
		PersonalAccessToken: s.config.Token,
		SystemInfo:          systemInfo(0),
	})
	if err != nil {
		return fmt.Errorf("make the client: %w", err)
	}
	set, err := s.ensureScaleSet(ctx, github)
	if err != nil {
		return err
	}
	github.SetSystemInfo(systemInfo(set.ID))
	s.mu.Lock()
	s.github, s.scaleSet = github, set.ID
	s.mu.Unlock()

	session, err := github.MessageSessionClient(ctx, set.ID, s.target.set)
	if err != nil {
		return fmt.Errorf("open a message session: %w", err)
	}
	defer func() {
		if err := session.Close(context.WithoutCancel(ctx)); err != nil {
			s.log.Warn("couldn't close the message session", "error", err)
		}
	}()
	s.log.Info("listening for jobs", "scaleSet", set.ID)
	s.converge(ctx, session.Session().Statistics)

	lastID := 0
	for {
		pollCtx, cancel := context.WithCancel(ctx)
		offered, poll := s.pool.beginPoll(s.target.key(), cancel)
		if !poll {
			// Woken between two polls, when the room changed or a runner exited: plan
			// again before asking GitHub for more.
			cancel()
			s.converge(ctx, nil)
			continue
		}
		msg, err := session.GetMessage(pollCtx, lastID, offered)
		cut := pollCtx.Err() != nil
		s.pool.endPoll(s.target.key())
		cancel()
		switch {
		case ctx.Err() != nil:
			return fmt.Errorf("poll: %w", ctx.Err())
		case err != nil && !cut:
			return fmt.Errorf("poll: %w", err)
		case msg == nil:
			// The poll ended empty, or was cut short because the room changed or a runner
			// exited: plan again on the last statistics.
			s.converge(ctx, nil)
			continue
		}
		if err := s.handle(ctx, session, msg); err != nil {
			return err
		}
		if err := session.DeleteMessage(context.WithoutCancel(ctx), msg.MessageID); err != nil {
			return fmt.Errorf("acknowledge message %d: %w", msg.MessageID, err)
		}
		lastID = msg.MessageID
	}
}

// ensureScaleSet returns the repo's scale set of the target's name, creating it the
// first time. It outlives the scaler, so a job queued while the machine is off waits for
// it rather than finding no runner.
func (s *repoScaler) ensureScaleSet(ctx context.Context, github *scaleset.Client) (*scaleset.RunnerScaleSet, error) {
	set, err := github.GetRunnerScaleSet(ctx, runnerGroupID, s.target.set)
	if err != nil {
		return nil, fmt.Errorf("look up the scale set: %w", err)
	}
	if set != nil {
		return set, nil
	}
	set, err = github.CreateRunnerScaleSet(ctx, &scaleset.RunnerScaleSet{
		Name:          s.target.set,
		RunnerGroupID: runnerGroupID,
		Labels:        []scaleset.Label{{Name: s.target.set}},
		// The runners are the runner's newest release, taken as each one comes out.
		RunnerSetting: scaleset.RunnerSetting{DisableUpdate: true},
	})
	if err != nil {
		return nil, fmt.Errorf("create the scale set: %w", err)
	}
	s.log.Info("created the scale set", "scaleSet", set.ID)
	return set, nil
}

// handle acquires the jobs on offer, notes which runners have started or finished one,
// and scales to the message's statistics.
func (s *repoScaler) handle(ctx context.Context, session jobAcquirer, msg *scaleset.RunnerScaleSetMessage) error {
	if len(msg.JobAvailableMessages) > 0 {
		ids := make([]int64, 0, len(msg.JobAvailableMessages))
		for _, job := range msg.JobAvailableMessages {
			ids = append(ids, job.RunnerRequestID)
		}
		if _, err := session.AcquireJobs(ctx, ids); err != nil {
			return fmt.Errorf("acquire jobs: %w", err)
		}
	}
	for _, job := range msg.JobStartedMessages {
		s.mu.Lock()
		if r, ok := s.runners[job.RunnerName]; ok {
			r.busy = true
		}
		s.mu.Unlock()
		s.log.Info("job started", "job", job.JobDisplayName, "run", job.WorkflowRunID, "runner", job.RunnerName)
	}
	for _, job := range msg.JobCompletedMessages {
		// This message's statistics no longer count the job, so its runner, gone or not,
		// needs no allowance.
		s.mu.Lock()
		if r, ok := s.runners[job.RunnerName]; ok {
			r.completed = true
		}
		delete(s.ended, job.RunnerName)
		s.mu.Unlock()
		s.log.Info("job finished", "job", job.JobDisplayName, "run", job.WorkflowRunID, "result", job.Result, "runner", job.RunnerName)
	}
	s.converge(ctx, msg.Statistics)
	return nil
}

// converge starts or retires runners so the repo has one for each job GitHub has
// assigned it, as far as the machine has room: a job without a place waits until a
// runner exits, whose exit wakes the waiting repos so they plan again. stats is nil when
// no new statistics came, and the last ones stand. A runner that exited after its job
// before the statistics stopped counting it is left out of them meanwhile, so its job
// gets no second runner.
func (s *repoScaler) converge(ctx context.Context, stats *scaleset.RunnerScaleSetStatistic) {
	now := time.Now()
	s.mu.Lock()
	if stats != nil {
		s.assigned = stats.TotalAssignedJobs
	}
	for name, at := range s.ended {
		if now.Sub(at) > completionGrace {
			delete(s.ended, name)
		}
	}
	assigned := max(0, s.assigned-len(s.ended))
	views := make([]runnerView, 0, len(s.runners))
	for name, r := range s.runners {
		if !r.retiring {
			views = append(views, runnerView{name: name, started: r.started, busy: r.busy})
		}
	}
	start, retire := plan(assigned, views, now, idleGrace)
	held := start > 0 && now.Before(s.holdUntil)
	s.mu.Unlock()

	if held {
		start = 0
	}
	// Called for none too, which tells the pool the repo no longer waits for room.
	want := start
	start = s.pool.reserve(s.target.key(), want)
	waiting := want - start
	s.mu.Lock()
	changed := waiting != s.waiting
	s.waiting = waiting
	s.mu.Unlock()
	if changed && waiting > 0 {
		s.log.Info("jobs waiting for room on the machine", "waiting", waiting, "maxJobs", s.config.MaxJobs)
	}
	for i := range start {
		if err := s.startRunner(ctx); err != nil {
			s.log.Error("couldn't start a runner", "error", err)
			s.mu.Lock()
			s.failures++
			s.holdUntil = time.Now().Add(backoff(s.failures))
			s.mu.Unlock()
			// The places this runner and the ones after it reserved go back.
			for range start - i {
				s.pool.done(s.target.key())
			}
			break
		}
	}
	for _, name := range retire {
		s.retire(ctx, name)
	}
}

// startRunner asks GitHub for a single-use runner in the scale set and has the backend
// start it, in a place converge has reserved; it takes one job and exits.
func (s *repoScaler) startRunner(ctx context.Context) error {
	s.mu.Lock()
	github, setID := s.github, s.scaleSet
	s.mu.Unlock()
	if github == nil {
		return errors.New("no connection to GitHub yet")
	}
	suffix, err := randomSuffix()
	if err != nil {
		return err
	}
	name := s.target.set + "-" + suffix
	work := s.backend.workFolder(s.target.docker, name)
	jit, err := github.GenerateJitRunnerConfig(ctx, &scaleset.RunnerScaleSetJitRunnerSetting{Name: name, WorkFolder: work}, setID)
	if err != nil {
		return fmt.Errorf("get a runner from GitHub: %w", err)
	}
	if jit.Runner == nil {
		return errors.New("GitHub's runner configuration names no runner")
	}
	id := int64(jit.Runner.ID)
	handle, err := s.backend.start(ctx, spec{name: name, repo: s.target.repo, docker: s.target.docker, runnerID: id, jitConfig: jit.EncodedJITConfig, workFolder: work})
	if err != nil {
		s.unregister(ctx, github, id)
		return err
	}
	s.track(ctx, name, &runner{id: id, handle: handle, started: time.Now()})
	s.log.Info("runner started", "runner", name)
	return nil
}

// adopt takes on a runner an earlier run of the scaler left running, and counts its place.
// Whether it has a job is unknown, so it counts as idle since it started: a plan with a
// runner to spare may retire it, which GitHub refuses while it runs a job, and that
// refusal marks it busy.
func (s *repoScaler) adopt(ctx context.Context, f found) {
	s.pool.add(s.target.key())
	s.track(ctx, f.name, &runner{id: f.runnerID, handle: f.handle, started: f.started})
	s.log.Info("took on a running runner", "runner", f.name)
}

// track watches a runner whose place on the machine is already counted.
func (s *repoScaler) track(ctx context.Context, name string, r *runner) {
	s.mu.Lock()
	s.runners[name] = r
	s.mu.Unlock()
	go s.watch(ctx, name, r)
}

// watch waits for a runner to exit, which it does after its one job, then removes what
// it left and its registration and frees its place. When ctx ends it stops waiting, and
// the backend's shutdown decides what becomes of the runner.
//
// A runner took a job if GitHub said it started one, or if it exited cleanly, as a
// single-use runner does after its job: a quick job can end before its JobStarted message
// is handled. One that took none and failed within idleGrace counts toward the repo's
// backoff.
func (s *repoScaler) watch(ctx context.Context, name string, r *runner) {
	code, err := s.backend.wait(ctx, r.handle)
	if err != nil {
		return
	}

	s.mu.Lock()
	busy, retiring, completed := r.busy, r.retiring, r.completed
	s.mu.Unlock()
	ran := time.Since(r.started)
	tookJob := busy || code == 0
	if code != 0 && !retiring {
		s.log.Warn("runner exited with an error", "runner", name, "exit", code, "output", s.backend.tail(ctx, r.handle))
	}
	s.backend.remove(ctx, r.handle)

	s.mu.Lock()
	github := s.github
	delete(s.runners, name)
	switch {
	case retiring:
	case tookJob:
		s.failures = 0
		if !completed {
			s.ended[name] = time.Now()
		}
	case ran < idleGrace:
		s.failures++
		s.holdUntil = time.Now().Add(backoff(s.failures))
	}
	s.mu.Unlock()

	// An ephemeral runner removes its own registration after its job; one that never
	// took a job would otherwise stay listed, offline.
	s.unregister(ctx, github, r.id)
	s.pool.done(s.target.key())
	// A job assigned while this runner was finishing counted it as taken, so the repo
	// plans again now rather than when its poll ends.
	s.pool.interrupt(s.target.key())
	s.log.Info("runner finished", "runner", name, "exit", code, "ran", ran.Round(time.Second))
}

// retire removes an idle runner. GitHub refuses to remove one that has taken a job: that
// one stays, marked busy when GitHub says it runs a job, so no plan tries it again.
func (s *repoScaler) retire(ctx context.Context, name string) {
	s.mu.Lock()
	r, ok := s.runners[name]
	github := s.github
	if ok {
		r.retiring = true
	}
	s.mu.Unlock()
	if !ok || github == nil {
		return
	}
	if err := github.RemoveRunner(ctx, r.id); err != nil && !isNotFound(err) {
		running := errors.Is(err, scaleset.JobStillRunningError)
		s.mu.Lock()
		r.retiring = false
		if running {
			r.busy = true
		}
		s.mu.Unlock()
		s.log.Info("kept an idle runner GitHub wouldn't remove", "runner", name, "runningJob", running, "error", err)
		return
	}
	// watch then sees the runner exit and frees its place.
	s.backend.remove(ctx, r.handle)
	s.log.Info("retired an idle runner", "runner", name)
}

func (s *repoScaler) unregister(ctx context.Context, github gitHub, id int64) {
	if github == nil {
		return
	}
	if err := github.RemoveRunner(context.WithoutCancel(ctx), id); err != nil && !isNotFound(err) {
		s.log.Warn("couldn't remove a runner's registration", "runnerId", id, "error", err)
	}
}

func isNotFound(err error) bool {
	return errors.Is(err, scaleset.NotFoundError) || errors.Is(err, scaleset.RunnerNotFoundError)
}

func randomSuffix() (string, error) {
	b := make([]byte, 4)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("make a runner name: %w", err)
	}
	return hex.EncodeToString(b), nil
}

func systemInfo(scaleSetID int) scaleset.SystemInfo {
	return scaleset.SystemInfo{System: "ci-runner-scaler", Subsystem: "scaler", Version: "1", ScaleSetID: scaleSetID}
}
