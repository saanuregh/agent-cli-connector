// Command relayhelper is only a host tool relay: the Windows test
// TestToolRelayGUISubsystem builds it with -ldflags=-H=windowsgui and uses
// it as AcpOptions.ToolRelay, to check a relay without a console.
package main

import agent "github.com/saanuregh/agent-cli-connector/bindings/go"

func main() {
	agent.EnableToolRelay()
}
