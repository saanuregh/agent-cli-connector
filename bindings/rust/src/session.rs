use std::collections::HashMap;
use std::panic::AssertUnwindSafe;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock, Weak};
use std::time::Duration;

use serde::Serialize;
use serde::de::DeserializeOwned;
use serde_json::Value;
use tokio::sync::Mutex as AsyncMutex;
use tokio::sync::mpsc::{self, UnboundedReceiver, UnboundedSender};

use crate::client::{ClientInner, Shared};
use crate::error::{Error, Result};
use crate::events::{Delivered, Events, SessionEvent, Subscription, TurnEvents, TurnLog};
use crate::handlers::{Hooks, SessionOptions, start_handler};
use crate::protocol::*;
use crate::tool::CancelToken;

/// The session stream's queue, made by the first [`Session::events`] call.
#[derive(Default)]
struct EventQueue {
    tx: Option<UnboundedSender<Delivered>>,
    /// Held by the one [`Events`] reading the session.
    rx: Option<Arc<AsyncMutex<UnboundedReceiver<Delivered>>>>,
    /// The `session_started` event, kept until the stream is made so that
    /// the stream starts with it.
    started: Option<Delivered>,
}

type Listener = Arc<dyn Fn(&SessionEvent) + Send + Sync>;

#[derive(Clone)]
struct Subscriber {
    id: u64,
    listener: Listener,
}

/// The reader's view of a session: its event queue, turn logs, and hooks.
pub(crate) struct SessionState {
    events: Mutex<EventQueue>,
    /// Replaced whole on subscribe and unsubscribe, so delivery clones one
    /// `Arc` and runs the listeners without holding the lock.
    subscribers: Mutex<Arc<[Subscriber]>>,
    /// The session the events belong to, set by the first subscribe.
    session: OnceLock<Weak<SessionInner>>,
    next_subscriber: AtomicU64,
    closed: AtomicBool,
    close_error: Mutex<Option<ErrorInfo>>,
    /// The latest info, from the start result or a `session_started` or
    /// `session_updated` event, with whether an event reported it.
    info: Mutex<(SessionInfo, bool)>,
    hooks: Hooks,
    /// The logs of the turns `send` started, by ID, from before the request
    /// until the turn ends.
    turns: Mutex<HashMap<String, Arc<TurnLog>>>,
    /// Running tool calls by ID, cancelled by `tool/cancel`.
    tool_calls: Mutex<HashMap<String, CancelToken>>,
}

impl SessionState {
    pub(crate) fn new(hooks: Hooks) -> Self {
        Self {
            events: Mutex::default(),
            subscribers: Mutex::new(Arc::from([])),
            session: OnceLock::new(),
            next_subscriber: AtomicU64::new(0),
            closed: AtomicBool::new(false),
            close_error: Mutex::new(None),
            info: Mutex::default(),
            hooks,
            turns: Mutex::new(HashMap::new()),
            tool_calls: Mutex::new(HashMap::new()),
        }
    }

    /// Starts the matching request handler, if any, passes an event to the
    /// subscribers, and queues it for its turn's log and the session stream.
    /// Runs on the reader, so it never blocks, unless a subscriber does.
    pub(crate) fn deliver(&self, shared: &Arc<Shared>, handle: &str, event: Event) {
        if let EventPayload::SessionStarted(SessionStarted { info, .. })
        | EventPayload::SessionUpdated(SessionUpdated { info }) = &event.payload
        {
            *self.info.lock().unwrap() = (info.clone(), true);
        }
        let event = Arc::new(event);
        let handled = start_handler(&self.hooks, shared, handle, &event);
        let delivered = Delivered { event, handled };
        self.notify_subscribers(&delivered);
        if !delivered.event.turn_id.is_empty() {
            self.log_turn_event(&delivered);
        }
        let mut queue = self.events.lock().unwrap();
        if let Some(tx) = &queue.tx {
            let _ = tx.send(delivered);
        } else if queue.rx.is_none()
            && matches!(delivered.event.payload, EventPayload::SessionStarted(_))
        {
            queue.started = Some(delivered);
        }
    }

    /// Records the start result's info unless an event reported newer info.
    fn started(&self, info: SessionInfo) {
        let mut current = self.info.lock().unwrap();
        if !current.1 {
            current.0 = info;
        }
    }

    fn notify_subscribers(&self, delivered: &Delivered) {
        let subscribers = self.subscribers.lock().unwrap().clone();
        let Some(session) = self.session.get() else {
            return;
        };
        for subscriber in subscribers.iter() {
            let event = SessionEvent::new(delivered.clone(), session);
            // A panicking listener does not stop delivery to the others.
            let _ = std::panic::catch_unwind(AssertUnwindSafe(|| (subscriber.listener)(&event)));
        }
    }

    fn subscribe(&self, listener: Listener, session: Weak<SessionInner>) -> u64 {
        let id = self.next_subscriber.fetch_add(1, Ordering::Relaxed);
        self.session.get_or_init(|| session);
        let mut subscribers = self.subscribers.lock().unwrap();
        *subscribers = subscribers
            .iter()
            .cloned()
            .chain([Subscriber { id, listener }])
            .collect();
        id
    }

    pub(crate) fn unsubscribe(&self, id: u64) {
        let mut subscribers = self.subscribers.lock().unwrap();
        *subscribers = subscribers.iter().filter(|s| s.id != id).cloned().collect();
    }

    /// The session stream's receiver, made on the first call. It starts with
    /// the `session_started` event; other events delivered before it are not
    /// queued.
    fn event_reader(&self) -> Arc<AsyncMutex<UnboundedReceiver<Delivered>>> {
        let mut queue = self.events.lock().unwrap();
        if let Some(rx) = &queue.rx {
            return rx.clone();
        }
        let (tx, rx) = mpsc::unbounded_channel();
        if let Some(started) = queue.started.take() {
            let _ = tx.send(started);
        }
        // `mark_closed` sets `closed` before it drops the sender under this lock.
        if !self.closed.load(Ordering::Acquire) {
            queue.tx = Some(tx);
        }
        let rx = Arc::new(AsyncMutex::new(rx));
        queue.rx = Some(rx.clone());
        rx
    }

    fn log_turn_event(&self, delivered: &Delivered) {
        let event = &delivered.event;
        let mut turns = self.turns.lock().unwrap();
        let Some(log) = turns.get(&event.turn_id) else {
            return;
        };
        log.add(delivered.clone());
        let ends_turn = matches!(&event.payload, EventPayload::TurnCompleted(c)
            if c.result.turn_id.is_empty() || c.result.turn_id == event.turn_id);
        if ends_turn {
            log.end();
            turns.remove(&event.turn_id);
        }
    }

    /// Adds the log of a turn about to be sent.
    fn add_turn(&self, turn_id: &str) -> Arc<TurnLog> {
        let log = Arc::new(TurnLog::default());
        let mut turns = self.turns.lock().unwrap();
        // `mark_closed` sets `closed` before it ends the logs under this lock.
        if self.closed.load(Ordering::Acquire) {
            log.end();
        } else {
            turns.insert(turn_id.into(), log.clone());
        }
        log
    }

    fn remove_turn(&self, turn_id: &str) {
        self.turns.lock().unwrap().remove(turn_id);
    }

    pub(crate) fn mark_closed(&self, error: Option<ErrorInfo>) {
        *self.close_error.lock().unwrap() = error;
        self.closed.store(true, Ordering::Release);
        self.events.lock().unwrap().tx.take();
        for log in self.turns.lock().unwrap().values() {
            log.end();
        }
    }

    /// Registers a tool call before its task starts, so a `tool/cancel`
    /// that the reader handles first still reaches it.
    pub(crate) fn register_tool_call(&self, call_id: &str) -> CancelToken {
        let cancel = CancelToken::default();
        self.tool_calls
            .lock()
            .unwrap()
            .insert(call_id.into(), cancel.clone());
        cancel
    }

    pub(crate) async fn run_tool(&self, call: ToolCallRequest, cancel: CancelToken) -> ToolResult {
        // The last tool of a name wins, as when the tools were a map.
        let tool = self
            .hooks
            .tools
            .iter()
            .rev()
            .find(|t| t.def.name == call.name)
            .cloned();
        let result = match tool {
            Some(tool) => {
                tool.call(call.arguments.unwrap_or(Value::Null), cancel)
                    .await
            }
            None => ToolResult::error(format!("unknown tool {}", call.name)),
        };
        self.tool_calls.lock().unwrap().remove(&call.id);
        result
    }

    pub(crate) fn cancel_tool(&self, call_id: &str) {
        if let Some(cancel) = self.tool_calls.lock().unwrap().get(call_id) {
            cancel.cancel();
        }
    }
}

/// Runs its function when dropped, unless disarmed: it undoes a
/// registration when the request that needed it fails or is dropped.
struct Undo<F: FnOnce()>(Option<F>);

impl<F: FnOnce()> Undo<F> {
    fn disarm(mut self) {
        self.0 = None;
    }
}

impl<F: FnOnce()> Drop for Undo<F> {
    fn drop(&mut self) {
        if let Some(undo) = self.0.take() {
            undo();
        }
    }
}

// ---------------------------------------------------------------- session

/// A running session. Cloning is cheap and shares it; it closes when the
/// last clone is dropped, or on [`Session::close`].
#[derive(Clone)]
pub struct Session {
    inner: Arc<SessionInner>,
}

pub(crate) struct SessionInner {
    client: Arc<ClientInner>,
    state: Arc<SessionState>,
    handle: String,
    /// The key of the provider that started the session.
    provider: String,
    capabilities: Capabilities,
}

impl Drop for SessionInner {
    fn drop(&mut self) {
        // Sent without waiting for the response, so dropping never blocks.
        if !self.state.closed.load(Ordering::Acquire) {
            self.client
                .shared
                .send_without_reply(method::SESSION_CLOSE, self.params());
        }
    }
}

impl SessionInner {
    fn params(&self) -> SessionParams {
        SessionParams {
            session: self.handle.clone(),
        }
    }
}

/// Where a new session comes from: a provider, or a session to copy.
pub(crate) enum Source<'a> {
    Provider(&'a str),
    Fork { session: &'a str, at_turn: &'a str },
}

impl Session {
    /// Starts a session with `session/start` or `session/fork` under a
    /// handle it chooses. The session's state exists before the request,
    /// so every event finds it. `provider` is the key of the session's
    /// provider.
    pub(crate) async fn start(
        client: &Arc<ClientInner>,
        source: Source<'_>,
        provider: &str,
        options: SessionOptions,
    ) -> Result<Session> {
        let (config, hooks) = options.split();
        let shared = &client.shared;
        let handle = shared.new_id("s");
        let state = shared.add_session(&handle, hooks);
        // If the caller gives up after the request was sent, the library may
        // have started the session; nobody owns it now. Closing an unknown
        // handle fails harmlessly.
        let undo = Undo(Some(|| {
            shared.remove_session(&handle);
            shared.send_without_reply(
                method::SESSION_CLOSE,
                SessionParams {
                    session: handle.clone(),
                },
            );
        }));
        let (method, started): (&str, Result<StartResult>) = match source {
            Source::Provider(key) => {
                let params = StartParams {
                    provider: key.into(),
                    config,
                    session: handle.clone(),
                };
                let method = method::SESSION_START;
                (method, shared.request(method, params).await)
            }
            Source::Fork { session, at_turn } => {
                let params = ForkParams {
                    session: session.into(),
                    config,
                    at_turn: at_turn.into(),
                    new_session: handle.clone(),
                };
                let method = method::SESSION_FORK;
                (method, shared.request(method, params).await)
            }
        };
        let started = started?;
        if started.session != handle {
            return Err(Error::protocol(format!("invalid {method} result")));
        }
        undo.disarm();
        state.started(started.info);
        Ok(Session {
            inner: Arc::new(SessionInner {
                client: client.clone(),
                state,
                handle,
                provider: provider.into(),
                capabilities: started.capabilities,
            }),
        })
    }

    pub(crate) fn from_inner(inner: Arc<SessionInner>) -> Self {
        Self { inner }
    }

    pub(crate) fn downgrade(&self) -> Weak<SessionInner> {
        Arc::downgrade(&self.inner)
    }

    /// The library's handle for the session, stable for its lifetime.
    pub fn handle(&self) -> &str {
        &self.inner.handle
    }

    /// The key of the provider that started the session, such as `claude`
    /// or `codex:work`. [`info`](Self::info)`().harness` names the harness.
    pub fn provider(&self) -> &str {
        &self.inner.provider
    }

    pub fn capabilities(&self) -> &Capabilities {
        &self.inner.capabilities
    }

    /// The latest session info: from the start result, or a later
    /// `session_started` or `session_updated` event. [`state`](Self::state)
    /// reads it live.
    pub fn info(&self) -> SessionInfo {
        self.inner.state.info.lock().unwrap().0.clone()
    }

    /// The harness's own session ID, the value for `Config::resume_id`; it
    /// can change, as after a reset.
    pub fn id(&self) -> String {
        self.inner.state.info.lock().unwrap().0.id.clone()
    }

    pub(crate) async fn request<R: DeserializeOwned>(
        &self,
        method: &str,
        params: impl Serialize,
    ) -> Result<R> {
        self.inner.client.shared.request(method, params).await
    }

    pub(crate) fn session_handle(&self) -> String {
        self.inner.handle.clone()
    }

    fn session_params(&self) -> SessionParams {
        self.inner.params()
    }

    /// Sends input (a `&str`, `String`, or [`Input`]) and returns the turn
    /// without waiting for it. `Input::turn_id` names the turn; when it is
    /// empty the binding picks a UUID.
    pub async fn send(&self, input: impl Into<Input>) -> Result<Turn> {
        let input = input.into();
        let turn_id = if input.turn_id.is_empty() {
            crate::client::new_uuid()
        } else {
            input.turn_id.clone()
        };
        let state = &self.inner.state;
        let log = state.add_turn(&turn_id);
        let undo = Undo(Some(|| state.remove_turn(&turn_id)));
        let params = SendParams {
            session: self.session_handle(),
            input,
            turn_id: turn_id.clone(),
        };
        let _: SendResult = self.request(method::SESSION_SEND, params).await?;
        undo.disarm();
        if !log.is_ended() {
            self.end_log_if_never_run(&turn_id, &log);
        }
        Ok(Turn {
            id: turn_id,
            session: self.clone(),
            log,
        })
    }

    /// Input that never runs, such as queued input dropped by an interrupt,
    /// produces no `turn_completed`, so its log ends, and is dropped, when
    /// waiting for the turn fails. The task holds neither the [`Session`] nor the
    /// [`Client`](crate::Client), so it does not keep them open.
    fn end_log_if_never_run(&self, turn_id: &str, log: &Arc<TurnLog>) {
        let shared = self.inner.client.shared.clone();
        let turn_id = turn_id.to_owned();
        let params = WaitParams {
            session: self.session_handle(),
            turn_id: turn_id.clone(),
            timeout_ms: None,
        };
        let (log, state) = (log.clone(), self.inner.state.clone());
        self.inner.client.shared.runtime.spawn(async move {
            let waited: Result<Value> = shared.request(method::SESSION_WAIT, params).await;
            if waited.is_err() {
                log.end();
                state.remove_turn(&turn_id);
            }
        });
    }

    /// Sends input and waits up to `timeout` (`None`: no limit) for the turn
    /// to end. A failed or interrupted turn returns its result; check
    /// `status`. On timeout the turn is interrupted and the call fails with
    /// [`ErrorKind::Timeout`].
    pub async fn run(
        &self,
        input: impl Into<Input>,
        timeout: Option<Duration>,
    ) -> Result<TurnResult> {
        let turn = self.send(input).await?;
        let result = turn.wait(timeout).await;
        if matches!(&result, Err(e) if e.kind() == ErrorKind::Timeout) {
            let _ = turn.interrupt().await;
        }
        result
    }

    /// Waits up to `timeout` (`None`: no limit; zero: no wait) for the turn
    /// `turn_id` to end; it never interrupts the turn. A failed or
    /// interrupted turn returns its result; check `status`. [`Turn::wait`]
    /// is the usual way.
    pub async fn wait(&self, turn_id: &str, timeout: Option<Duration>) -> Result<TurnResult> {
        let timeout_ms = timeout.map(|d| d.as_millis().min(i64::MAX as u128) as i64);
        self.request(
            method::SESSION_WAIT,
            WaitParams {
                session: self.session_handle(),
                turn_id: turn_id.into(),
                timeout_ms,
            },
        )
        .await
    }

    /// The session's events in arrival order. Buffering starts at the first
    /// call: the stream begins with the `session_started` event, and other
    /// earlier events are not kept for it. They are buffered
    /// without a limit until read; the stream ends when the session closes.
    /// One reader at a time: a second call waits until the first [`Events`]
    /// is dropped.
    pub async fn events(&self) -> Events {
        Events {
            rx: self.inner.state.event_reader().lock_owned().await,
            session: self.downgrade(),
        }
    }

    /// Calls `listener` with every later event of the session, in order, on
    /// the connection's reader, before the event reaches any stream. It
    /// must not block; a panic is caught and does not stop delivery. The
    /// listener is removed when the [`Subscription`] is dropped.
    pub fn subscribe(
        &self,
        listener: impl Fn(&SessionEvent) + Send + Sync + 'static,
    ) -> Subscription {
        let state = &self.inner.state;
        let id = state.subscribe(Arc::new(listener), self.downgrade());
        Subscription {
            state: Arc::downgrade(state),
            id,
        }
    }

    /// Starts a new session that continues this one, cut after turn
    /// `at_turn` (a library or native turn ID) unless it is empty. Config
    /// fields left unset are this session's, and so are the tools and
    /// request handlers `options` leaves unset.
    pub async fn fork(&self, options: impl Into<SessionOptions>, at_turn: &str) -> Result<Session> {
        let options = options.into().inherit(&self.inner.state.hooks);
        let source = Source::Fork {
            session: &self.inner.handle,
            at_turn,
        };
        Session::start(&self.inner.client, source, &self.inner.provider, options).await
    }

    /// Answers a request with the response of its kind: a
    /// [`PermissionResponse`], [`UserInputResponse`],
    /// [`ElicitationResponse`], or [`NativeResponse`]. The request events'
    /// helpers, such as [`SessionEvent::allow`], call it.
    pub async fn respond(&self, request_id: &str, response: impl Into<Response>) -> Result<()> {
        let params = RespondParams {
            session: self.session_handle(),
            request_id: request_id.into(),
            response: response.into(),
        };
        self.request(method::SESSION_RESPOND, params).await
    }

    /// Why the session closed: `None` while open or after a clean close.
    pub fn close_error(&self) -> Option<ErrorInfo> {
        self.inner.state.close_error.lock().unwrap().clone()
    }

    /// Closes the session. Its event stream ends after the last event.
    pub async fn close(&self) -> Result<()> {
        if self.inner.state.closed.load(Ordering::Acquire) {
            return Ok(());
        }
        self.request(method::SESSION_CLOSE, self.session_params())
            .await
    }
}

/// A sent turn.
#[derive(Clone)]
pub struct Turn {
    pub id: String,
    session: Session,
    log: Arc<TurnLog>,
}

impl Turn {
    pub fn session(&self) -> &Session {
        &self.session
    }

    /// Waits up to `timeout` (`None`: no limit) for the turn to end; it
    /// never interrupts the turn. On timeout it fails with
    /// [`ErrorKind::Timeout`] and the turn keeps running. A failed or
    /// interrupted turn returns its result; check `status`.
    pub async fn wait(&self, timeout: Option<Duration>) -> Result<TurnResult> {
        self.session.wait(&self.id, timeout).await
    }

    /// Drops the turn when it is queued, and interrupts it when it runs.
    pub async fn interrupt(&self) -> Result<()> {
        self.session.interrupt(&self.id).await
    }

    /// This turn's events, from its first through `turn_completed`. Each
    /// call starts again at the first event, and several streams may read at
    /// once. Reading takes nothing from [`Session::events`], which still gets
    /// every event, of this turn, of other turns, and of the session. The
    /// stream also ends when the session closes or the input never ran.
    pub async fn events(&self) -> TurnEvents {
        TurnEvents {
            log: self.log.clone(),
            next: 0,
            session: self.session.downgrade(),
        }
    }
}
