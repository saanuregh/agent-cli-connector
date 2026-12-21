//! The tool relay entry, outside a relay.

#[test]
fn the_tool_relay_entry_returns_outside_a_relay() {
    assert!(std::env::var_os("AGENT_CLI_TOOLS").is_none());
    assert_eq!(
        unsafe { agent_cli_connector::sys::agent_tool_relay_main(0) },
        -1
    );
    agent_cli_connector::enable_tool_relay();
}
