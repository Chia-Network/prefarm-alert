package cmd

import (
	"bytes"
	"log"
	"os/exec"
	"strings"
	"testing"
)

func runWithCapturedLog(t *testing.T, syncCmd *exec.Cmd) (bool, string) {
	t.Helper()

	var buf bytes.Buffer
	original := log.Writer()
	log.SetOutput(&buf)
	t.Cleanup(func() {
		log.SetOutput(original)
	})

	ok := runSyncCommand(syncCmd)
	return ok, buf.String()
}

func TestRunSyncCommandFailure(t *testing.T) {
	tests := []struct {
		name      string
		script    string
		wantParts []string
	}{
		{
			name:      "stdout and stderr on non-zero exit",
			script:    "printf 'stdout failure'; printf 'stderr failure' >&2; exit 1",
			wantParts: []string{"Error running sync command", "stdout failure", "stderr failure"},
		},
		{
			name:      "stdout only on non-zero exit",
			script:    "printf 'stdout only failure'; exit 1",
			wantParts: []string{"Error running sync command", "stdout only failure", "exit status 1"},
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ok, output := runWithCapturedLog(t, exec.Command("/bin/sh", "-c", tt.script))
			if ok {
				t.Fatalf("runSyncCommand returned true for failing command, output: %q", output)
			}
			for _, part := range tt.wantParts {
				if !strings.Contains(output, part) {
					t.Fatalf("log output %q does not contain %q", output, part)
				}
			}
		})
	}
}

func TestRunSyncCommandSuccess(t *testing.T) {
	tests := []struct {
		name       string
		script     string
		wantOutput string
	}{
		{
			name:   "success with empty output",
			script: "true",
		},
		{
			name:       "success with output",
			script:     "printf 'sync finished'",
			wantOutput: "sync finished",
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			ok, output := runWithCapturedLog(t, exec.Command("/bin/sh", "-c", tt.script))
			if !ok {
				t.Fatalf("runSyncCommand returned false for successful command, output: %q", output)
			}
			if strings.Contains(output, "Error running sync command") {
				t.Fatalf("successful command logged an error: %q", output)
			}
			if tt.wantOutput == "" {
				if strings.TrimSpace(output) != "" {
					t.Fatalf("expected no log output, got %q", output)
				}
			} else if !strings.Contains(output, tt.wantOutput) {
				t.Fatalf("log output %q does not contain %q", output, tt.wantOutput)
			}
		})
	}
}

func TestRunSyncCommandStartFailure(t *testing.T) {
	ok, output := runWithCapturedLog(t, exec.Command("/nonexistent/prefarm-alert-test-missing-command"))
	if ok {
		t.Fatalf("runSyncCommand returned true for command that failed to start, output: %q", output)
	}
	if !strings.Contains(output, "Error running sync command") {
		t.Fatalf("log output %q does not contain command error", output)
	}
}
