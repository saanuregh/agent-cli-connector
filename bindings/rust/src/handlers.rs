//! A session's options: config, host tools, and the handlers that answer
//! requests.
use std::future::Future;
use std::sync::Arc;

use crate::client::Shared;
use crate::error::Result;
use crate::protocol::*;
use crate::tool::{BoxFuture, Tool};

type Handler<Req, Resp> = Arc<dyn Fn(Req) -> BoxFuture<Resp> + Send + Sync>;

fn boxed_handler<Req, Resp, F, Fut>(handler: F) -> Handler<Req, Resp>
where
    F: Fn(Req) -> Fut + Send + Sync + 'static,
    Fut: Future<Output = Resp> + Send + 'static,
{
    Arc::new(move |request| Box::pin(handler(request)))
}

/// A session's configuration, host tools, and request handlers. A plain
/// [`Config`] converts into it.
#[derive(Clone, Default)]
pub struct SessionOptions {
    pub config: Config,
    hooks: Hooks,
    /// Whether the host tools were set, possibly to none.
    tools_set: bool,
}

impl SessionOptions {
    pub fn new(config: Config) -> Self {
        Self {
            config,
            ..Default::default()
        }
    }

    /// Adds a host tool the model can call; its definition goes in
    /// `config.tools`.
    pub fn tool(mut self, tool: Tool) -> Self {
        self.hooks.tools.push(tool);
        self.tools_set = true;
        self
    }

    /// Sets the host tools the model can call, replacing any added before.
    /// For [`Session::fork`](crate::Session::fork), `tools([])` starts the
    /// fork without the parent's tools.
    pub fn tools(mut self, tools: impl IntoIterator<Item = Tool>) -> Self {
        self.hooks.tools = tools.into_iter().collect();
        self.tools_set = true;
        self
    }

    /// Answers every permission request with `handler`, as its own tokio
    /// task. The request still appears in the event streams, marked
    /// [`handled`](crate::SessionEvent::handled). If `handler` panics, the
    /// request is denied with the panic message.
    pub fn on_permission<F, Fut>(mut self, handler: F) -> Self
    where
        F: Fn(PermissionRequest) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = PermissionResponse> + Send + 'static,
    {
        self.hooks.on_permission = Some(boxed_handler(handler));
        self
    }

    /// Answers every user input request with `handler`, as its own tokio
    /// task; a panic cancels the request.
    pub fn on_user_input<F, Fut>(mut self, handler: F) -> Self
    where
        F: Fn(UserInputRequest) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = UserInputResponse> + Send + 'static,
    {
        self.hooks.on_user_input = Some(boxed_handler(handler));
        self
    }

    /// Answers every MCP elicitation with `handler`, as its own tokio task;
    /// a panic cancels the elicitation.
    pub fn on_elicitation<F, Fut>(mut self, handler: F) -> Self
    where
        F: Fn(ElicitationRequest) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = ElicitationResponse> + Send + 'static,
    {
        self.hooks.on_elicitation = Some(boxed_handler(handler));
        self
    }

    /// Answers every native request, including Claude dialogs (method
    /// `request_user_dialog`), with `handler`, as its own tokio task; a
    /// panic answers with error code -32603 and the panic message.
    pub fn on_native_request<F, Fut>(mut self, handler: F) -> Self
    where
        F: Fn(NativeRequest) -> Fut + Send + Sync + 'static,
        Fut: Future<Output = NativeResponse> + Send + 'static,
    {
        self.hooks.on_native_request = Some(boxed_handler(handler));
        self
    }

    /// The config to send, with the tool definitions, and the client-side
    /// hooks.
    pub(crate) fn split(self) -> (Config, Hooks) {
        let mut config = self.config;
        config
            .tools
            .extend(self.hooks.tools.iter().map(|t| t.def.clone()));
        (config, self.hooks)
    }

    /// Fills the tools and handlers these options leave unset with
    /// `parent`'s, for a fork. The library gives a fork tool definitions
    /// only with their handlers, so the inherited tools are sent with it.
    pub(crate) fn inherit(mut self, parent: &Hooks) -> Self {
        let hooks = &mut self.hooks;
        if !self.tools_set {
            hooks.tools = parent.tools.clone();
        }
        hooks.on_permission = hooks.on_permission.take().or(parent.on_permission.clone());
        hooks.on_user_input = hooks.on_user_input.take().or(parent.on_user_input.clone());
        hooks.on_elicitation = hooks
            .on_elicitation
            .take()
            .or(parent.on_elicitation.clone());
        hooks.on_native_request = hooks
            .on_native_request
            .take()
            .or(parent.on_native_request.clone());
        self
    }
}

impl From<Config> for SessionOptions {
    fn from(config: Config) -> Self {
        Self::new(config)
    }
}

#[derive(Clone, Default)]
pub(crate) struct Hooks {
    pub(crate) tools: Vec<Tool>,
    on_permission: Option<Handler<PermissionRequest, PermissionResponse>>,
    on_user_input: Option<Handler<UserInputRequest, UserInputResponse>>,
    on_elicitation: Option<Handler<ElicitationRequest, ElicitationResponse>>,
    on_native_request: Option<Handler<NativeRequest, NativeResponse>>,
}

/// Starts the handler for a request event as a task, if the hooks have one,
/// and reports whether it did.
pub(crate) fn start_handler(
    hooks: &Hooks,
    shared: &Arc<Shared>,
    handle: &str,
    event: &Event,
) -> bool {
    let answer = match &event.payload {
        EventPayload::PermissionRequest(r) => {
            auto_answer(&hooks.on_permission, r, &r.id, handle, |message| {
                PermissionResponse {
                    decision: PermissionDecision::Deny,
                    message,
                    ..Default::default()
                }
            })
        }
        EventPayload::UserInputRequest(r) => {
            auto_answer(&hooks.on_user_input, r, &r.id, handle, |_| {
                UserInputResponse {
                    cancelled: true,
                    ..Default::default()
                }
            })
        }
        EventPayload::ElicitationRequest(r) => {
            auto_answer(&hooks.on_elicitation, r, &r.id, handle, |_| {
                ElicitationResponse {
                    action: ElicitationResponseAction::Cancel,
                    ..Default::default()
                }
            })
        }
        EventPayload::NativeRequest(r) => {
            auto_answer(&hooks.on_native_request, r, &r.id, handle, |message| {
                NativeResponse {
                    result: None,
                    error: Some(NativeResponseError {
                        code: -32603,
                        message,
                    }),
                }
            })
        }
        _ => None,
    };
    let Some(answer) = answer else {
        return false;
    };
    let task_shared = shared.clone();
    shared.runtime.spawn(async move {
        let params = answer.await;
        let _: Result<()> = task_shared.request(method::SESSION_RESPOND, params).await;
    });
    true
}

/// The answer `handler` gives `request`, computed later as a task. If the
/// handler panics, the answer is `on_panic` of the panic message.
fn auto_answer<Req, Resp>(
    handler: &Option<Handler<Req, Resp>>,
    request: &Req,
    request_id: &str,
    handle: &str,
    on_panic: fn(String) -> Resp,
) -> Option<BoxFuture<RespondParams>>
where
    Req: Clone + Send + 'static,
    Resp: Into<Response> + Send + 'static,
{
    let handler = handler.clone()?;
    let (request, request_id, handle) = (request.clone(), request_id.to_owned(), handle.to_owned());
    // The handler is called inside its own task, so its synchronous part
    // never runs on the reader and a panic is caught by the join.
    Some(Box::pin(async move {
        let response = match tokio::spawn(async move { handler(request).await }).await {
            Ok(response) => response,
            Err(e) if e.is_panic() => on_panic(panic_message(e.into_panic())),
            Err(e) => on_panic(e.to_string()),
        };
        RespondParams {
            session: handle,
            request_id,
            response: response.into(),
        }
    }))
}

fn panic_message(payload: Box<dyn std::any::Any + Send>) -> String {
    match payload.downcast::<String>() {
        Ok(message) => *message,
        Err(payload) => payload
            .downcast_ref::<&str>()
            .map_or_else(|| "the handler panicked".into(), |m| (*m).into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fork_inherits_tools() {
        let tool = |name: &str| {
            Tool::new(
                name,
                "",
                serde_json::Value::Null,
                |_: serde_json::Value, _| async { Ok(ToolResult::text("ok")) },
            )
        };
        let (_, parent) = SessionOptions::default()
            .tool(tool("lookup"))
            .on_permission(|_| async { PermissionResponse::default() })
            .split();

        let inherited = SessionOptions::default().inherit(&parent);
        let names: Vec<_> = inherited
            .hooks
            .tools
            .iter()
            .map(|t| t.def.name.clone())
            .collect();
        assert_eq!(names, ["lookup"]);
        assert!(inherited.hooks.on_permission.is_some());
        assert!(inherited.hooks.on_native_request.is_none());

        let own = SessionOptions::default()
            .tool(tool("own"))
            .on_native_request(|_| async { NativeResponse::default() })
            .inherit(&parent);
        let names: Vec<_> = own.hooks.tools.iter().map(|t| t.def.name.clone()).collect();
        assert_eq!(names, ["own"]);
        assert!(own.hooks.on_permission.is_some() && own.hooks.on_native_request.is_some());
        let (config, _) = own.split();
        assert_eq!(config.tools.len(), 1);

        // An explicit empty list forks without the parent's tools.
        let none = SessionOptions::default().tools([]).inherit(&parent);
        assert!(none.hooks.tools.is_empty());
    }
}
