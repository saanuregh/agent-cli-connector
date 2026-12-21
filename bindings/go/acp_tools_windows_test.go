package agent_test

import (
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"testing"
	"time"

	agent "github.com/saanuregh/agent-cli-connector/bindings/go"
)

// A GUI-subsystem relay, which never gets a console, still relays through
// the standard input and output it inherits, and exits when they close.
func TestToolRelayGUISubsystem(t *testing.T) {
	helper := filepath.Join(t.TempDir(), "relayhelper.exe")
	build := exec.Command("go", "build", "-ldflags=-H=windowsgui", "-o", helper, "./internal/relayhelper")
	if out, err := build.CombinedOutput(); err != nil {
		t.Fatalf("go build: %v\n%s", err, out)
	}
	ctx, sess, ran, hostTools := startFakeAcp(t, agent.AcpOptions{ToolRelay: []string{helper}})
	runHostTool(t, ctx, sess, ran, hostTools)
	endRelay(t, ctx, sess)
}

// Closing a session ends the processes its agent started (the Job Object).
func TestAcpProcessTreeEnds(t *testing.T) {
	ctx, sess, _, _ := startFakeAcp(t, agent.AcpOptions{})
	res, err := sess.Run(ctx, agent.Text("grandchild"))
	if err != nil {
		t.Fatal(err)
	}
	pid, err := strconv.Atoi(res.Text)
	if err != nil {
		t.Fatalf("result %q", res.Text)
	}
	// On Windows FindProcess holds a handle, so Wait works on a process
	// that is not this one's child and the ID cannot be reused meanwhile.
	grandchild, err := os.FindProcess(pid)
	if err != nil {
		t.Fatal(err)
	}
	defer grandchild.Release()
	if err := sess.Close(); err != nil {
		t.Fatal(err)
	}
	exited := make(chan struct{})
	go func() {
		grandchild.Wait()
		close(exited)
	}()
	select {
	case <-exited:
	case <-time.After(10 * time.Second):
		grandchild.Kill()
		t.Fatal("the grandchild still runs 10 s after the session closed")
	}
}
