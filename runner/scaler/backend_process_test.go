package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestPrepareRunner(t *testing.T) {
	t.Parallel()
	from := t.TempDir()
	files := map[string]string{
		"run.sh":                       "#!/bin/sh\n",
		"bin/Runner.Listener.dll":      "listener",
		"externals/node24/bin/node.js": "node",
	}
	for name, content := range files {
		path := filepath.Join(from, filepath.FromSlash(name))
		if err := os.MkdirAll(filepath.Dir(path), 0o750); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	to := filepath.Join(t.TempDir(), "job")
	if err := prepareRunner(from, to); err != nil {
		t.Fatalf("prepareRunner() error = %v", err)
	}
	for name, content := range files {
		got, err := os.ReadFile(filepath.Join(to, filepath.FromSlash(name)))
		if err != nil || string(got) != content {
			t.Errorf("%s = %q, %v; want %q", name, got, err, content)
		}
	}
	// The folders are links, not copies; the top-level files are copies of their own.
	for _, name := range []string{"bin", "externals"} {
		if info, err := os.Lstat(filepath.Join(to, name)); err != nil || info.IsDir() {
			t.Errorf("%s is a folder of its own, want a link to the release's (%v)", name, err)
		}
	}
	if err := os.WriteFile(filepath.Join(to, "run.sh"), []byte("changed"), 0o600); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(filepath.Join(from, "run.sh")); string(got) != files["run.sh"] {
		t.Errorf("a write to the job's run.sh reached the release's: %q", got)
	}
	// What the runner writes beside itself stays in the job's folder.
	if err := os.WriteFile(filepath.Join(to, ".runner"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(from, ".runner")); err == nil {
		t.Error("the job's .runner landed in the release")
	}
	// A folder is never made over one already there: each job's starts empty.
	if err := prepareRunner(from, to); err == nil {
		t.Error("prepareRunner() over an earlier folder succeeded, want an error")
	}
	// Removing the job's folder, as removeDir does, takes the links and leaves the release.
	if err := os.RemoveAll(to); err != nil {
		t.Fatalf("RemoveAll() error = %v", err)
	}
	for name, content := range files {
		if got, err := os.ReadFile(filepath.Join(from, filepath.FromSlash(name))); err != nil || string(got) != content {
			t.Errorf("after the job's folder went, the release's %s = %q, %v; want %q", name, got, err, content)
		}
	}
}

func TestTailBuffer(t *testing.T) {
	t.Parallel()
	b := newTailBuffer(3)
	for _, chunk := range []string{"one\r\ntwo\n", "thr", "ee\nfour\nfive"} {
		if _, err := b.Write([]byte(chunk)); err != nil {
			t.Fatal(err)
		}
	}
	if got, want := b.String(), "three\nfour\nfive"; got != want {
		t.Errorf("String() = %q, want %q", got, want)
	}
	if got := b.String(); !strings.HasSuffix(got, "five") {
		t.Errorf("String() again = %q, want the same lines", got)
	}
}
