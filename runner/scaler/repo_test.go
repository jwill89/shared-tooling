package main

import (
	"context"
	"fmt"
	"io"
	"log/slog"
	"slices"
	"sync"
	"testing"
	"time"

	"github.com/actions/scaleset"
)

// fakeBackend runs no runner: each one started waits until the test exits it, or until
// remove stops it, as a container's would.
type fakeBackend struct {
	mu      sync.Mutex
	started []string
	exits   map[string]chan int64
	removed []string
}

func newFakeBackend() *fakeBackend { return &fakeBackend{exits: map[string]chan int64{}} }

func (f *fakeBackend) workFolder(bool, string) string { return "_work" }

func (f *fakeBackend) start(_ context.Context, s spec) (string, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.started = append(f.started, s.name)
	f.exits[s.name] = make(chan int64, 1)
	return s.name, nil
}

func (f *fakeBackend) exitCh(handle string) chan int64 {
	f.mu.Lock()
	defer f.mu.Unlock()
	ch, ok := f.exits[handle]
	if !ok {
		ch = make(chan int64, 1)
		f.exits[handle] = ch
	}
	return ch
}

// exit has the runner exit with code, unless it has exited already.
func (f *fakeBackend) exit(handle string, code int64) {
	select {
	case f.exitCh(handle) <- code:
	default:
	}
}

func (f *fakeBackend) wait(ctx context.Context, handle string) (int64, error) {
	select {
	case code := <-f.exitCh(handle):
		return code, nil
	case <-ctx.Done():
		return -1, fmt.Errorf("wait: %w", ctx.Err())
	}
}

func (f *fakeBackend) remove(_ context.Context, handle string) {
	f.mu.Lock()
	f.removed = append(f.removed, handle)
	f.mu.Unlock()
	f.exit(handle, 137)
}

func (f *fakeBackend) tail(context.Context, string) string      { return "" }
func (f *fakeBackend) running(context.Context) ([]found, error) { return nil, nil }
func (f *fakeBackend) shutdown(context.Context)                 {}

func (f *fakeBackend) startedRunners() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return slices.Clone(f.started)
}

// fakeGitHub hands out runners with ids from 1, and removes them, refusing the ones
// refuse names with its error.
type fakeGitHub struct {
	mu      sync.Mutex
	next    int
	removes []int64
	refuse  map[int64]error
}

func (g *fakeGitHub) GenerateJitRunnerConfig(_ context.Context, setting *scaleset.RunnerScaleSetJitRunnerSetting, _ int) (*scaleset.RunnerScaleSetJitRunnerConfig, error) {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.next++
	return &scaleset.RunnerScaleSetJitRunnerConfig{Runner: &scaleset.RunnerReference{ID: g.next, Name: setting.Name}, EncodedJITConfig: "jit"}, nil
}

func (g *fakeGitHub) RemoveRunner(_ context.Context, id int64) error {
	g.mu.Lock()
	defer g.mu.Unlock()
	g.removes = append(g.removes, id)
	return g.refuse[id]
}

func (g *fakeGitHub) removeCalls() int {
	g.mu.Lock()
	defer g.mu.Unlock()
	return len(g.removes)
}

// noAcquire acquires whatever it is offered.
type noAcquire struct{}

func (noAcquire) AcquireJobs(_ context.Context, ids []int64) ([]int64, error) { return ids, nil }

// newTestScaler is a scaler of repo on p, with a fake backend and GitHub.
func newTestScaler(repo string, p *pool) (*repoScaler, *fakeBackend, *fakeGitHub) {
	b := newFakeBackend()
	g := &fakeGitHub{refuse: map[int64]error{}}
	s := newRepoScaler(target{repo: repo, set: "wsl"}, &Config{Name: "wsl", MaxJobs: p.max}, p, b, slog.New(slog.NewTextHandler(io.Discard, nil)))
	s.github, s.scaleSet = g, 1
	return s, b, g
}

func stats(assigned int) *scaleset.RunnerScaleSetStatistic {
	return &scaleset.RunnerScaleSetStatistic{TotalAssignedJobs: assigned}
}

// eventually fails the test unless done turns true within five seconds.
func eventually(t *testing.T, what string, done func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !done() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting until %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

// placesTaken is how many places a repo holds in the pool.
func placesTaken(p *pool, repo string) int {
	p.mu.Lock()
	defer p.mu.Unlock()
	return p.running[repo]
}

func (s *repoScaler) state() (failures int, held bool, runners int, ended int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.failures, time.Now().Before(s.holdUntil), len(s.runners), len(s.ended)
}

func TestRepoScalerStartsARunnerPerAssignedJob(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(3)
	s, b, _ := newTestScaler("app", p)

	s.converge(ctx, stats(2))
	if got := len(b.startedRunners()); got != 2 {
		t.Fatalf("2 jobs assigned started %d runners, want 2", got)
	}
	s.converge(ctx, stats(5))
	if got := len(b.startedRunners()); got != 3 {
		t.Fatalf("5 jobs assigned on a machine of 3 started %d runners in all, want 3", got)
	}
	if got := placesTaken(p, "app"); got != 3 {
		t.Fatalf("the pool counts %d of the repo's runners, want 3", got)
	}
}

func TestRepoScalerTakesAQuickJobForNoFailure(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(2)
	s, b, _ := newTestScaler("app", p)

	s.converge(ctx, stats(1))
	first := b.startedRunners()[0]
	// The job ran and ended before its JobStarted message was handled.
	b.exit(first, 0)
	eventually(t, "the runner's place is free", func() bool { return placesTaken(p, "app") == 0 })
	failures, held, _, ended := s.state()
	if failures != 0 || held {
		t.Fatalf("a runner that exited cleanly after a quick job counted as a failure (%d, held %v)", failures, held)
	}
	// The statistics still count its job until its JobCompleted message comes, which
	// mustn't start a runner for it.
	s.converge(ctx, nil)
	if got := len(b.startedRunners()); got != 1 || ended != 1 {
		t.Fatalf("a job whose runner exited before its JobCompleted message got a second runner (%d started, %d ended)", got, ended)
	}
	if err := s.handle(ctx, noAcquire{}, &scaleset.RunnerScaleSetMessage{
		Statistics:           stats(1),
		JobCompletedMessages: []*scaleset.JobCompleted{{RunnerName: first, Result: "succeeded"}},
	}); err != nil {
		t.Fatal(err)
	}
	if got := len(b.startedRunners()); got != 2 {
		t.Fatalf("a new job assigned once the JobCompleted message came started %d runners in all, want 2", got)
	}
}

func TestRepoScalerCountsACompletedJobOnce(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(2)
	s, b, _ := newTestScaler("app", p)

	s.converge(ctx, stats(1))
	first := b.startedRunners()[0]
	// The usual order: started, completed, and then the runner exits.
	if err := s.handle(ctx, noAcquire{}, &scaleset.RunnerScaleSetMessage{
		Statistics:         stats(1),
		JobStartedMessages: []*scaleset.JobStarted{{RunnerName: first}},
	}); err != nil {
		t.Fatal(err)
	}
	if err := s.handle(ctx, noAcquire{}, &scaleset.RunnerScaleSetMessage{
		Statistics:           stats(0),
		JobCompletedMessages: []*scaleset.JobCompleted{{RunnerName: first}},
	}); err != nil {
		t.Fatal(err)
	}
	b.exit(first, 0)
	eventually(t, "the runner's place is free", func() bool { return placesTaken(p, "app") == 0 })
	if _, _, _, ended := s.state(); ended != 0 {
		t.Fatalf("a runner whose JobCompleted message came first is left out of %d plans", ended)
	}
	s.converge(ctx, stats(1))
	if got := len(b.startedRunners()); got != 2 {
		t.Fatalf("the next job started %d runners in all, want 2", got)
	}
}

func TestRepoScalerBacksOffARunnerThatFailsAtOnce(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(2)
	s, b, _ := newTestScaler("app", p)

	s.converge(ctx, stats(1))
	b.exit(b.startedRunners()[0], 1)
	eventually(t, "the runner's place is free", func() bool { return placesTaken(p, "app") == 0 })
	failures, held, _, ended := s.state()
	if failures != 1 || !held || ended != 0 {
		t.Fatalf("a runner that failed without a job: %d failures, held %v, %d ended; want 1, true, 0", failures, held, ended)
	}
	s.converge(ctx, stats(1))
	if got := len(b.startedRunners()); got != 1 {
		t.Fatalf("a repo held back after a failure started %d runners in all, want 1", got)
	}
}

func TestRepoScalerMarksAnAdoptedRunnerBusyWhenGitHubKeepsIt(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(3)
	s, b, g := newTestScaler("app", p)
	g.refuse[7] = fmt.Errorf("remove the runner: %w", scaleset.JobStillRunningError)
	s.adopt(ctx, found{handle: "busy", repo: "app", name: "wsl-busy", runnerID: 7, started: time.Now().Add(-2 * time.Hour)})
	s.adopt(ctx, found{handle: "idle", repo: "app", name: "wsl-idle", runnerID: 8, started: time.Now().Add(-time.Hour)})

	// One job is assigned, so one of the two is to spare: the older is tried first, and
	// GitHub keeps it for its job; the next plan retires the other.
	s.converge(ctx, stats(1))
	s.converge(ctx, stats(1))
	eventually(t, "the idle runner is retired", func() bool { return placesTaken(p, "app") == 1 })
	s.mu.Lock()
	kept, ok := s.runners["wsl-busy"]
	busy := ok && kept.busy && !kept.retiring
	s.mu.Unlock()
	if !busy {
		t.Fatal("the adopted runner GitHub keeps for its job isn't marked busy")
	}
	calls := g.removeCalls()
	s.converge(ctx, stats(1))
	if g.removeCalls() != calls {
		t.Fatal("a plan tried again to retire a runner GitHub said runs a job")
	}
	if len(b.startedRunners()) != 0 {
		t.Fatal("a runner was started while the adopted ones covered the jobs")
	}
}

func TestRepoScalerWakesARepoWaitingForRoom(t *testing.T) {
	t.Parallel()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	p := newPool(1)
	a, ab, _ := newTestScaler("a", p)
	bScaler, bb, _ := newTestScaler("b", p)

	a.converge(ctx, stats(1))
	bScaler.converge(ctx, stats(1))
	if len(bb.startedRunners()) != 0 {
		t.Fatal("a full machine started b's runner")
	}
	// a's runner ends while b is between polls; b's next poll plans again instead.
	ab.exit(ab.startedRunners()[0], 0)
	eventually(t, "a's place is free", func() bool { return placesTaken(p, "a") == 0 })
	if _, ok := p.beginPoll("b", func() {}); ok {
		t.Fatal("b, waiting for room, wasn't woken when a's runner exited between its polls")
	}
	bScaler.converge(ctx, nil)
	if len(bb.startedRunners()) != 1 {
		t.Fatal("b's job didn't get the place a's runner freed")
	}
}
