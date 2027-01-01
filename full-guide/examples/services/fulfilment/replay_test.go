package main

import (
	"os"
	"path/filepath"
	"testing"

	"go.temporal.io/sdk/worker"
	"go.temporal.io/sdk/workflow"
)

// TestReplay runs the workflow code against histories saved from real runs. A
// change that would stop a run that is open today fails here, before it is
// deployed. RELEASE picks the code to try; in a real service there is only the
// code being merged.
func TestReplay(t *testing.T) {
	release := env("REPLAY_RELEASE", V2Patched)
	files, err := filepath.Glob(env("REPLAY_DIR", "testdata") + "/*.json")
	if err != nil || len(files) == 0 {
		t.Fatalf("no saved history to replay: %v", err)
	}
	r := worker.NewWorkflowReplayer()
	r.RegisterWorkflowWithOptions(Flow{release}.Order, workflow.RegisterOptions{Name: workflowType})
	for _, f := range files {
		t.Run(filepath.Base(f), func(t *testing.T) {
			if err := r.ReplayWorkflowHistoryFromJSONFile(nil, f); err != nil {
				t.Errorf("release %s cannot continue this run: %v", release, err)
			}
		})
	}
	if os.Getenv("REPLAY_RELEASE") != "" {
		return
	}
	// And the proof that the test can fail: the unpatched change must not
	// replay the same histories.
	bad := worker.NewWorkflowReplayer()
	bad.RegisterWorkflowWithOptions(Flow{V2Unpatched}.Order, workflow.RegisterOptions{Name: workflowType})
	for _, f := range files {
		if bad.ReplayWorkflowHistoryFromJSONFile(nil, f) == nil {
			t.Errorf("%s: the unpatched change replayed; this history cannot catch it", f)
		}
	}
}
