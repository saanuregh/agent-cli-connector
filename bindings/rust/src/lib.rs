//! One API over coding-agent CLIs (Claude Code, Codex, Pi).
//!
//! A [`Client`] is one connection to the agent-cli-connector library, linked
//! statically or run as an `agentd` subprocess ([`Options::agentd`]).
//! [`Client::provider`] returns a [`Provider`], which checks the harness,
//! lists models and stored sessions, signs in, and starts [`Session`]s
//! ([`Client::start`] is the shortcut); each session streams [`Event`]s and
//! runs turns.
//!
//! The API is async and runs on tokio: open the client inside a tokio
//! runtime, which also runs host tools and request handlers.
//!
//! ```no_run
//! use agent_cli_connector::{Client, Config, EventPayload, Options};
//! use serde_json::json;
//!
//! # async fn example() -> agent_cli_connector::Result<()> {
//! let client = Client::open(Options::default().provider("claude", json!({}))).await?;
//! let session = client
//!     .start("claude", Config { model: "haiku".into(), ..Default::default() })
//!     .await?;
//! let turn = session.send("Summarize this repository").await?;
//! let mut events = turn.events().await;
//! while let Some(ev) = events.next().await {
//!     if let EventPayload::TextDelta(d) = &ev.payload {
//!         print!("{}", d.delta);
//!     }
//! }
//! let result = turn.wait(None).await?;
//! println!("\n{} output tokens", result.usage.output_tokens);
//! # Ok(())
//! # }
//! ```
//!
//! Every type of the protocol is in [`protocol`] and re-exported here.

mod client;
mod error;
mod events;
mod handlers;
mod methods;
pub mod protocol;
mod provider;
mod session;
pub mod sys;
mod tool;
mod transcript;
mod transport;

pub use client::{Client, Options};
pub use error::{Error, Result};
pub use events::{Events, SessionEvent, Subscription, TurnEvents};
pub use handlers::SessionOptions;
pub use protocol::*;
pub use provider::{Provider, ProviderEvents};
pub use session::{Session, Turn};
pub use tool::{CancelToken, Tool};
pub use transcript::{Transcript, TranscriptChange};
pub use transport::library_version;

/// Lets ACP sessions of this program serve host tools ([`Tool`]). Call it first in `main`,
/// before any other work.
///
/// An ACP agent reaches host tools through a small relay program it starts as a stdio MCP
/// server; this program is that relay. When an agent started it as one (`AGENT_CLI_TOOLS` is
/// set), this runs the relay and exits the process with its exit code; it never returns.
/// Otherwise it makes this executable the default relay of every ACP provider (the
/// `tool_relay` option overrides it) and returns.
pub fn enable_tool_relay() {
    let code = unsafe { sys::agent_tool_relay_main(1) };
    if code >= 0 {
        std::process::exit(code);
    }
}
