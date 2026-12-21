package agent_test

import (
	"context"
	"encoding/json"
	"os"
	"sync/atomic"
	"testing"
	"time"

	agent "github.com/saanuregh/agent-cli-connector/bindings/go"
)

// startFakeAcp starts a session with the host tool echo on the fake ACP
// agent of acp_fake_agent_test.go: this test binary, which TestMain also
// made the default relay. It returns how many times echo ran and a channel
// with each permission request's HostTool.
func startFakeAcp(t *testing.T, opts agent.AcpOptions) (context.Context, *agent.Session, *atomic.Int32, chan string) {
	t.Helper()
	self, err := os.Executable()
	if err != nil {
		t.Fatal(err)
	}
	opts.Command = []string{self}
	opts.Env = map[string]string{fakeAgentVariable: "1"}
	ctx, cancel := context.WithTimeout(context.Background(), 60*time.Second)
	t.Cleanup(cancel)
	client, err := agent.Open(ctx, agent.WithProviders(map[string]any{"acp:fake": opts}))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })

	type echoArgs struct {
		Text string `json:"text"`
	}
	var ran atomic.Int32
	echo := agent.NewTool("echo", "Echoes text.", json.RawMessage(echoSchema),
		func(_ context.Context, args echoArgs) (agent.ToolResult, error) {
			ran.Add(1)
			return agent.TextResult("echo: " + args.Text), nil
		})
	hostTools := make(chan string, 4)
	sess, err := client.Start(ctx, "acp:fake", agent.Config{}, agent.WithTools(echo), agent.WithHandlers(agent.Handlers{
		Permission: func(_ context.Context, req *agent.PermissionRequest) agent.PermissionResponse {
			hostTools <- req.HostTool
			return agent.PermissionResponse{Decision: agent.PermissionDecisionAllow}
		},
	}))
	if err != nil {
		t.Fatal(err)
	}
	return ctx, sess, &ran, hostTools
}

// runHostTool has the fake agent call echo through the session's host
// server and checks the call, the permission request, and the answer.
func runHostTool(t *testing.T, ctx context.Context, sess *agent.Session, ran *atomic.Int32, hostTools chan string) {
	t.Helper()
	if !sess.Capabilities().HostTools {
		t.Fatal("Capabilities().HostTools is false")
	}
	res, err := sess.Run(ctx, agent.Text("tool"))
	if err != nil {
		t.Fatal(err)
	}
	if res.Text != "echo: hi" {
		t.Fatalf("result %q", res.Text)
	}
	if n := ran.Load(); n != 1 {
		t.Fatalf("echo ran %d times", n)
	}
	select {
	case name := <-hostTools:
		if name != "echo" {
			t.Fatalf("permission request HostTool %q", name)
		}
	default:
		t.Fatal("no permission request")
	}
}

// endRelay has the fake agent close the stdio relay's standard input and
// checks that the relay exits with code 0.
func endRelay(t *testing.T, ctx context.Context, sess *agent.Session) {
	t.Helper()
	if res, err := sess.Run(ctx, agent.Text("endrelay")); err != nil || res.Text != "relay exited with code 0" {
		t.Fatalf("result %+v, error %v", res, err)
	}
}

func TestAcpHostToolsStdio(t *testing.T) {
	ctx, sess, ran, hostTools := startFakeAcp(t, agent.AcpOptions{})
	runHostTool(t, ctx, sess, ran, hostTools)
	endRelay(t, ctx, sess)
}

func TestAcpHostToolsHTTP(t *testing.T) {
	ctx, sess, ran, hostTools := startFakeAcp(t, agent.AcpOptions{ToolTransport: agent.AcpToolTransportHTTP})
	runHostTool(t, ctx, sess, ran, hostTools)
}
