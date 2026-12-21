package agent

import (
	"fmt"
	"os"
)

// toolRelayVariable is set when an agent started this program as a host
// tool relay (include/agent.h agent_tool_relay_main).
const toolRelayVariable = "AGENT_CLI_TOOLS"

// EnableToolRelay lets ACP sessions of this program serve host tools
// ([WithTools]). Call it first in main, before any other work:
//
//	func main() {
//		agent.EnableToolRelay()
//		...
//	}
//
// An ACP agent reaches host tools through a small relay program it starts
// as a stdio MCP server; this program is that relay. When an agent started
// it as one (AGENT_CLI_TOOLS is set), EnableToolRelay runs the relay and
// exits the process with its exit code; it never returns. Otherwise it
// makes this executable the default relay of every ACP provider
// ([AcpOptions].ToolRelay overrides it) and returns.
//
// If the native library cannot be loaded, a relay prints the error to
// standard error and exits with code 1; otherwise EnableToolRelay returns
// and [Open] reports the error.
func EnableToolRelay() {
	relay := os.Getenv(toolRelayVariable) != ""
	if err := loadLibrary(); err != nil {
		if relay {
			fmt.Fprintln(os.Stderr, "agent-cli-connector tool relay: cannot load the library:", err)
			os.Exit(1)
		}
		return
	}
	if code := agentToolRelayMain(1); code >= 0 {
		os.Exit(int(code))
	}
}
