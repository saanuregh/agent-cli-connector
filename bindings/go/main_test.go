package agent_test

import (
	"os"
	"path/filepath"
	"runtime"
	"testing"

	agent "github.com/saanuregh/agent-cli-connector/bindings/go"
)

// TestMain points the shared-library backend (cgo off, or -tags
// agent_use_lib) at the library built in this repository, unless
// AGENT_CLI_CONNECTOR_LIB is already set. With cgo the static backend ignores
// it and uses the committed bindings/go/lib archive.
//
// The test binary is also the host tool relay of its ACP sessions and, with
// AGENT_FAKE_ACP=1, the fake ACP agent they start (acp_fake_agent_test.go).
// The library path comes first, so a relay finds the library too; the path
// is absolute because the agent and the relay may run elsewhere.
func TestMain(m *testing.M) {
	if os.Getenv("AGENT_CLI_CONNECTOR_LIB") == "" {
		name := "libagent-cli-connector.so"
		if runtime.GOOS == "darwin" {
			name = "libagent-cli-connector.dylib"
		}
		if path, err := filepath.Abs("../../zig-out/lib/" + name); err == nil {
			if _, err := os.Stat(path); err == nil {
				os.Setenv("AGENT_CLI_CONNECTOR_LIB", path)
			}
		}
	}
	agent.EnableToolRelay()
	if os.Getenv(fakeAgentVariable) == "1" {
		os.Exit(runFakeAgent())
	}
	os.Exit(m.Run())
}
