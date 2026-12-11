package agent_test

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	agent "github.com/saanuregh/agent-cli-connector/bindings/go"
)

func open(t *testing.T, fakeOptions map[string]any) (context.Context, *agent.Client) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	t.Cleanup(cancel)
	client, err := agent.Open(ctx, agent.WithProviders(map[string]any{"fake": fakeOptions}))
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { client.Close() })
	return ctx, client
}

func start(t *testing.T, opts ...agent.SessionOption) (context.Context, *agent.Session) {
	t.Helper()
	ctx, client := open(t, map[string]any{})
	sess, err := client.Start(ctx, "fake", agent.Config{}, opts...)
	if err != nil {
		t.Fatal(err)
	}
	return ctx, sess
}

func TestTurnStreamsDeltas(t *testing.T) {
	ctx, sess := start(t)
	events := sess.Events()
	turn, err := sess.Send(ctx, agent.Text("hello brave world"))
	if err != nil {
		t.Fatal(err)
	}
	var streamed strings.Builder
	for ev := range turn.Events() {
		if d, ok := ev.Payload.(agent.TextDelta); ok {
			streamed.WriteString(d.Delta)
		}
	}
	res, err := turn.Wait(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if res.Text != "hello brave world" || streamed.String() != res.Text {
		t.Fatalf("result %q, streamed %q", res.Text, streamed.String())
	}

	// The session stream has the same turn, from session_started on.
	var types []agent.EventType
	for ev := range events {
		types = append(types, ev.Type)
		if ev.Type == agent.EventTypeTurnCompleted {
			break
		}
	}
	if types[0] != agent.EventTypeSessionStarted {
		t.Fatalf("first event %s", types[0])
	}

	if err := sess.Call(ctx, "no_such_method", nil, nil); !errors.Is(err, agent.ErrUnsupported) {
		t.Fatalf("native call: %v", err)
	}
	if err := sess.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := sess.Send(ctx, agent.Text("again")); !errors.Is(err, agent.ErrSessionNotFound) && !errors.Is(err, agent.ErrClosed) {
		t.Fatalf("send after close: %v", err)
	}
}

func TestPermissionRequest(t *testing.T) {
	ctx, sess := start(t)
	turn, err := sess.Send(ctx, agent.Text("needs permission"))
	if err != nil {
		t.Fatal(err)
	}
	for ev := range turn.Events() {
		if req, ok := ev.Payload.(agent.PermissionRequest); ok {
			if err := req.Allow(ctx, sess); err != nil {
				t.Fatal(err)
			}
		}
	}
	res, err := turn.Wait(ctx)
	if err != nil || res.Text != "needs permission" {
		t.Fatalf("result %+v, error %v", res, err)
	}

	// A handler answers instead; the request is still an event, marked handled.
	ctx, sess = start(t, agent.WithHandlers(agent.Handlers{
		Permission: func(context.Context, *agent.PermissionRequest) agent.PermissionResponse {
			return agent.PermissionResponse{Decision: agent.PermissionDecisionDeny}
		},
	}))
	turn, err = sess.Send(ctx, agent.Text("needs permission"))
	if err != nil {
		t.Fatal(err)
	}
	handled := 0
	for ev := range turn.Events() {
		if _, ok := ev.Payload.(agent.PermissionRequest); ok && sess.Handled(ev) {
			handled++
		}
	}
	res, err = turn.Wait(ctx)
	if err != nil || res.Text != "permission denied" || handled != 1 {
		t.Fatalf("result %+v, error %v, handled %d", res, err, handled)
	}
}

func TestNativeHelpers(t *testing.T) {
	ctx, sess := start(t)
	cases := []struct {
		prompt string
		answer func(agent.NativeRequest) error
		want   string
	}{
		// Claude dialogs are native requests too.
		{"dialog", func(req agent.NativeRequest) error {
			if req.Method != "request_user_dialog" {
				t.Errorf("dialog method %q", req.Method)
			}
			return req.Reply(ctx, sess, "ok")
		}, `native result "ok"`},
		{"native", func(req agent.NativeRequest) error { return req.Reply(ctx, sess, "pong") }, `native result "pong"`},
		{"native", func(req agent.NativeRequest) error { return req.Fail(ctx, sess, 7, "nope") }, "native error 7 nope"},
	}
	for _, c := range cases {
		turn, err := sess.Send(ctx, agent.Text(c.prompt))
		if err != nil {
			t.Fatal(err)
		}
		for ev := range turn.Events() {
			if req, ok := ev.Payload.(agent.NativeRequest); ok {
				if sess.Handled(ev) {
					t.Fatal("unhandled request marked handled")
				}
				if err := c.answer(req); err != nil {
					t.Fatal(err)
				}
			}
		}
		if res, err := turn.Wait(ctx); err != nil || res.Text != c.want {
			t.Fatalf("result %+v, error %v, want %q", res, err, c.want)
		}
	}
}

func TestCancelOnEveryRequestKind(t *testing.T) {
	ctx, sess := start(t)
	turn, err := sess.Send(ctx, agent.Text("permission"))
	if err != nil {
		t.Fatal(err)
	}
	for ev := range turn.Events() {
		req, ok := ev.Payload.(agent.PermissionRequest)
		if !ok {
			continue
		}
		// The library reads each tagged answer and finds a permission
		// request under the ID.
		for kind, cancel := range map[string]func() error{
			"user input":  func() error { return (&agent.UserInputRequest{ID: req.ID}).Cancel(ctx, sess) },
			"elicitation": func() error { return (&agent.ElicitationRequest{ID: req.ID}).Cancel(ctx, sess) },
			"native":      func() error { return (&agent.NativeRequest{ID: req.ID}).Cancel(ctx, sess) },
		} {
			if err := cancel(); !errors.Is(err, agent.ErrInvalidAnswer) || !strings.Contains(err.Error(), "is a permission request") {
				t.Fatalf("%s cancel: %v", kind, err)
			}
		}
		if err := req.Cancel(ctx, sess); err != nil {
			t.Fatal(err)
		}
	}
	if res, err := turn.Wait(ctx); err != nil || res.Text != "permission denied" {
		t.Fatalf("result %+v, error %v", res, err)
	}
	for _, prompt := range []string{"native", "dialog"} {
		turn, err := sess.Send(ctx, agent.Text(prompt))
		if err != nil {
			t.Fatal(err)
		}
		for ev := range turn.Events() {
			if req, ok := ev.Payload.(agent.NativeRequest); ok {
				if err := req.Cancel(ctx, sess); err != nil {
					t.Fatal(err)
				}
			}
		}
		if res, err := turn.Wait(ctx); err != nil || res.Text != "native error -32603 cancelled" {
			t.Fatalf("%s: result %+v, error %v", prompt, res, err)
		}
	}
}

func TestHandlerPanicFailsClosed(t *testing.T) {
	ctx, sess := start(t, agent.WithHandlers(agent.Handlers{
		Native: func(context.Context, *agent.NativeRequest) agent.NativeResponse { panic("boom") },
	}))
	for _, prompt := range []string{"dialog", "native"} {
		if res, err := sess.Run(ctx, agent.Text(prompt)); err != nil || res.Text != "native error -32603 boom" {
			t.Fatalf("result %+v, error %v", res, err)
		}
	}
	ctx, sess = start(t, agent.WithHandlers(agent.Handlers{
		Native: func(_ context.Context, req *agent.NativeRequest) agent.NativeResponse {
			return agent.NativeResponse{Result: json.RawMessage(`"` + req.Method + `"`)}
		},
	}))
	if res, err := sess.Run(ctx, agent.Text("dialog")); err != nil || res.Text != `native result "request_user_dialog"` {
		t.Fatalf("result %+v, error %v", res, err)
	}
}

func TestWaitDoesNotInterruptRunDoes(t *testing.T) {
	ctx, client := open(t, map[string]any{"delay_ms": 40})
	sess, err := client.Start(ctx, "fake", agent.Config{})
	if err != nil {
		t.Fatal(err)
	}
	const words = "one two three four five six seven eight"
	turn, err := sess.Send(ctx, agent.Text(words))
	if err != nil {
		t.Fatal(err)
	}
	short, cancel := context.WithTimeout(ctx, 30*time.Millisecond)
	defer cancel()
	if _, err := turn.Wait(short); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("wait with a deadline: %v", err)
	}
	// An expired deadline does not wait.
	expired, cancelExpired := context.WithDeadline(ctx, time.Now())
	defer cancelExpired()
	if _, err := sess.Wait(expired, turn.ID()); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("session wait with an expired deadline: %v", err)
	}
	if res, err := turn.Wait(ctx); err != nil || res.Status != agent.TurnStatusCompleted || res.Text != words {
		t.Fatalf("result %+v, error %v", res, err)
	}
	for range 20 {
		if res, err := turn.Wait(expired); err != nil || res.Status != agent.TurnStatusCompleted {
			t.Fatalf("turn wait with an expired deadline after the end: %+v, %v", res, err)
		}
	}
	if res, err := sess.Wait(expired, turn.ID()); err != nil || res.Status != agent.TurnStatusCompleted {
		t.Fatalf("session wait with an expired deadline after the end: %+v, %v", res, err)
	}

	started := make(chan string, 1)
	unsubscribe := sess.Subscribe(func(ev agent.Event) {
		if ev.Type == agent.EventTypeTurnStarted {
			started <- ev.TurnID
		}
	})
	defer unsubscribe()
	short, cancel = context.WithTimeout(ctx, 30*time.Millisecond)
	defer cancel()
	if _, err := sess.Run(short, agent.Text(words)); !errors.Is(err, context.DeadlineExceeded) {
		t.Fatalf("run with a deadline: %v", err)
	}
	res, err := sess.Wait(ctx, <-started)
	if err != nil || res.Status != agent.TurnStatusInterrupted || !errors.Is(res.Err(), agent.ErrInterrupted) {
		t.Fatalf("result %+v, error %v", res, err)
	}
}

func TestFailedTurnReturnsResultWithoutError(t *testing.T) {
	ctx, sess := start(t)
	in := agent.Text("please fail")
	in.TurnID = "my-turn"
	turn, err := sess.Send(ctx, in)
	if err != nil {
		t.Fatal(err)
	}
	if turn.ID() != "my-turn" {
		t.Fatalf("turn ID %q", turn.ID())
	}
	var tr agent.Transcript
	for ev := range turn.Events() {
		tr.Apply(ev)
	}
	res, err := turn.Wait(ctx)
	if err != nil || res.Status != agent.TurnStatusFailed {
		t.Fatalf("result %+v, error %v", res, err)
	}
	var e *agent.Error
	if !errors.As(res.Err(), &e) || e.Code != "fake_failure" || !errors.Is(res.Err(), agent.ErrTurnFailed) {
		t.Fatalf("Err() = %v", res.Err())
	}
	if res, err := sess.Run(ctx, agent.Text("please fail")); err != nil || res.Status != agent.TurnStatusFailed {
		t.Fatalf("run: result %+v, error %v", res, err)
	}
	var errorItems []agent.Item
	for _, it := range tr.Items() {
		if it.Kind == agent.ItemKindError {
			errorItems = append(errorItems, it)
		}
	}
	if len(errorItems) != 1 || errorItems[0].TurnID != "my-turn" {
		t.Fatalf("error items %+v", errorItems)
	}
	if (&agent.TurnResult{Status: agent.TurnStatusCompleted}).Err() != nil {
		t.Fatal("a completed turn has an error")
	}
}

func TestProviderCall(t *testing.T) {
	ctx, client := open(t, map[string]any{})
	if got := client.Providers(); len(got) != 1 || got[0].Name != "fake" || got[0].Harness != "fake" {
		t.Fatalf("providers %+v", got)
	}
	fake := client.Provider("fake")
	if client.Provider("fake") != fake {
		t.Fatal("Provider returned another value for the same key")
	}
	if info, ok := fake.Info(); !ok || info.Harness != "fake" {
		t.Fatalf("info %+v %v", info, ok)
	}
	var echoed map[string]int
	if err := fake.Call(ctx, "echo", map[string]int{"a": 1}, "", &echoed); err != nil || echoed["a"] != 1 {
		t.Fatalf("echo %v, error %v", echoed, err)
	}
	var cwd string
	if err := fake.Call(ctx, "cwd", nil, "/tmp", &cwd); err != nil || cwd != "/tmp" {
		t.Fatalf("cwd %q, error %v", cwd, err)
	}
	if limits, err := fake.RateLimits(ctx, ""); err != nil || len(limits) != 1 {
		t.Fatalf("rate limits %+v, error %v", limits, err)
	}

	events := fake.Events()
	login, err := fake.Login(ctx, agent.LoginOptions{})
	if err != nil || !login.NeedsCode {
		t.Fatalf("login %+v, error %v", login, err)
	}
	if err := fake.FinishLogin(ctx, login.LoginID, "ok"); err != nil {
		t.Fatal(err)
	}
	ev := <-events
	if a, ok := ev.Payload.(agent.AuthUpdated); !ok || !a.Ok || a.LoginID != login.LoginID {
		t.Fatalf("provider event %+v", ev)
	}

	sess, err := fake.Start(ctx, agent.Config{Title: "stored"})
	if err != nil {
		t.Fatal(err)
	}
	if sess.Provider() != "fake" || sess.Info().Harness != "fake" {
		t.Fatalf("provider %q, harness %q", sess.Provider(), sess.Info().Harness)
	}
	if err := fake.ArchiveSession(ctx, sess.ID(), ""); err != nil {
		t.Fatal(err)
	}
	if stored, err := fake.ListSessions(ctx, agent.ListSessionsOptions{Archived: true}); err != nil || len(stored) != 1 || stored[0].ID != sess.ID() {
		t.Fatalf("archived %+v, error %v", stored, err)
	}
	if err := fake.DeleteSession(ctx, sess.ID(), ""); err != nil {
		t.Fatal(err)
	}
	if _, err := client.Provider("missing").Check(ctx); !errors.Is(err, agent.ErrNotFound) {
		t.Fatalf("missing provider: %v", err)
	}
}

func TestSubscribe(t *testing.T) {
	ctx, sess := start(t)
	var mu sync.Mutex
	var got []agent.Event
	firstDone := make(chan struct{})
	unsubscribe := sess.Subscribe(func(ev agent.Event) {
		mu.Lock()
		defer mu.Unlock()
		got = append(got, ev)
		if ev.Type == agent.EventTypeTurnCompleted {
			close(firstDone)
		}
	})
	sess.Subscribe(func(agent.Event) { panic("listener failure") })
	if _, err := sess.Run(ctx, agent.Text("one")); err != nil {
		t.Fatal(err)
	}
	<-firstDone
	unsubscribe()
	turn, err := sess.Send(ctx, agent.Text("two"))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := turn.Wait(ctx); err != nil {
		t.Fatal(err)
	}
	if err := sess.Close(); err != nil {
		t.Fatal(err)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, ev := range got {
		if ev.TurnID == turn.ID() {
			t.Fatalf("listener called after unsubscribe: %s", ev.Type)
		}
	}
}

func TestSubscribeListenerAnswersRequest(t *testing.T) {
	ctx, sess := start(t)
	sess.Subscribe(func(ev agent.Event) {
		if req, ok := ev.Payload.(agent.PermissionRequest); ok {
			if err := req.Allow(ctx, sess); err != nil {
				t.Error(err)
			}
		}
	})
	if res, err := sess.Run(ctx, agent.Text("needs permission")); err != nil || res.Text != "needs permission" {
		t.Fatalf("result %+v, error %v", res, err)
	}
}

func TestEventsBufferFromFirstCall(t *testing.T) {
	ctx, sess := start(t)
	if _, err := sess.Run(ctx, agent.Text("before")); err != nil {
		t.Fatal(err)
	}
	events := sess.Events()
	turn, err := sess.Send(ctx, agent.Text("after"))
	if err != nil {
		t.Fatal(err)
	}
	first := true
	for ev := range events {
		if first {
			first = false
			if ev.Type != agent.EventTypeSessionStarted {
				t.Fatalf("first event %s", ev.Type)
			}
			continue
		}
		if ev.Type == agent.EventTypeSessionStarted || (ev.TurnID != "" && ev.TurnID != turn.ID()) {
			t.Fatalf("event from before Events: %s turn %q", ev.Type, ev.TurnID)
		}
		if ev.Type == agent.EventTypeTurnCompleted {
			break
		}
	}
}

func TestHostTool(t *testing.T) {
	type args struct{}
	lookup := agent.NewTool("lookup", "Looks up a ticket.", json.RawMessage(`{"type":"object"}`),
		func(context.Context, args) (agent.ToolResult, error) {
			return agent.TextResult("ticket 42"), nil
		})
	ctx, sess := start(t, agent.WithTools(lookup))
	res, err := sess.Run(ctx, agent.Text("tool:lookup"))
	if err != nil {
		t.Fatal(err)
	}
	if res.Text != "ticket 42" {
		t.Fatalf("result %q", res.Text)
	}
}

func TestInterruptCancelsToolCall(t *testing.T) {
	type args struct{}
	started := make(chan struct{})
	cancelled := make(chan struct{})
	slow := agent.NewTool("slow", "Waits until cancelled.", json.RawMessage(`{"type":"object"}`),
		func(ctx context.Context, _ args) (agent.ToolResult, error) {
			close(started)
			<-ctx.Done()
			close(cancelled)
			return agent.ErrorResult("cancelled"), nil
		})
	ctx, sess := start(t, agent.WithTools(slow))
	turn, err := sess.Send(ctx, agent.Text("tool:slow"))
	if err != nil {
		t.Fatal(err)
	}
	<-started
	if err := sess.Interrupt(ctx, ""); err != nil {
		t.Fatal(err)
	}
	<-cancelled
	// An interrupted turn returns its result, and Err names it.
	if res, err := turn.Wait(ctx); err != nil || res.Status != agent.TurnStatusInterrupted || !errors.Is(res.Err(), agent.ErrInterrupted) {
		t.Fatalf("result %+v, error %v", res, err)
	}
}

// An empty list means "none", so it must reach the library; only a nil list
// is left out.
func TestEmptyListIsSent(t *testing.T) {
	got, err := json.Marshal(agent.ClaudeSessionOptions{BuiltinTools: []string{}})
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != `{"builtin_tools":[]}` {
		t.Errorf("empty list: got %s", got)
	}
	got, err = json.Marshal(agent.ClaudeSessionOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != `{}` {
		t.Errorf("nil list: got %s", got)
	}
}
