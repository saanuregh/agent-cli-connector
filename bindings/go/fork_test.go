package agent

import (
	"context"
	"testing"
)

// The fake provider cannot fork, so this checks the options a fork starts
// with rather than a forked session.
func TestForkInheritsTools(t *testing.T) {
	permission := func(context.Context, *PermissionRequest) PermissionResponse { return PermissionResponse{} }
	native := func(context.Context, *NativeRequest) NativeResponse { return NativeResponse{} }
	parent := newSession(nil, "h", "fake", sessionOptions{
		tools:    []Tool{{ToolDef: ToolDef{Name: "lookup"}}},
		handlers: Handlers{Permission: permission, Native: native},
	})

	o := parent.forkOptions(collectOptions(nil))
	if len(o.tools) != 1 || o.tools[0].Name != "lookup" || o.handlers.Permission == nil || o.handlers.Native == nil {
		t.Fatalf("inherited %+v", o)
	}

	own := Tool{ToolDef: ToolDef{Name: "own"}}
	o = parent.forkOptions(collectOptions([]SessionOption{WithTools(own), WithHandlers(Handlers{
		UserInput: func(context.Context, *UserInputRequest) UserInputResponse { return UserInputResponse{} },
	})}))
	if len(o.tools) != 1 || o.tools[0].Name != "own" {
		t.Fatalf("tools %+v", o.tools)
	}
	if o.handlers.UserInput == nil || o.handlers.Permission == nil || o.handlers.Native == nil {
		t.Fatalf("handlers %+v", o.handlers)
	}

	// WithTools() with no tools forks without this session's tools.
	if o = parent.forkOptions(collectOptions([]SessionOption{WithTools()})); len(o.tools) != 0 {
		t.Fatalf("tools %+v", o.tools)
	}
}
