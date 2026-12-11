//! How a session's events reach the program: the session and turn streams,
//! subscriptions, and [`SessionEvent`] with its request helpers.
use std::collections::HashMap;
use std::pin::Pin;
use std::sync::{Arc, Mutex, MutexGuard, Weak};
use std::task::{Context, Poll, Waker};

use futures_core::Stream;
use serde_json::Value;
use tokio::sync::OwnedMutexGuard;
use tokio::sync::mpsc::UnboundedReceiver;

use crate::error::{Error, Result};
use crate::protocol::*;
use crate::session::{Session, SessionInner, SessionState};

/// An event as kept for the streams: shared, with whether a handler answers it.
#[derive(Clone)]
pub(crate) struct Delivered {
    pub(crate) event: Arc<Event>,
    pub(crate) handled: bool,
}

/// The events of one turn, kept for every [`TurnEvents`] that reads it.
#[derive(Default)]
pub(crate) struct TurnLog {
    state: Mutex<TurnLogState>,
}

#[derive(Default)]
struct TurnLogState {
    events: Vec<Delivered>,
    ended: bool,
    /// The readers waiting for the next event.
    wakers: Vec<Waker>,
}

impl TurnLog {
    pub(crate) fn add(&self, event: Delivered) {
        let mut state = self.state.lock().unwrap();
        if state.ended {
            return;
        }
        state.events.push(event);
        wake_readers(state);
    }

    /// Marks the log complete; later events are not added.
    pub(crate) fn end(&self) {
        let mut state = self.state.lock().unwrap();
        if state.ended {
            return;
        }
        state.ended = true;
        wake_readers(state);
    }

    pub(crate) fn is_ended(&self) -> bool {
        self.state.lock().unwrap().ended
    }

    fn poll_event(&self, index: usize, cx: &mut Context<'_>) -> Poll<Option<Delivered>> {
        let mut state = self.state.lock().unwrap();
        if let Some(event) = state.events.get(index) {
            return Poll::Ready(Some(event.clone()));
        }
        if state.ended {
            return Poll::Ready(None);
        }
        if !state.wakers.iter().any(|w| w.will_wake(cx.waker())) {
            state.wakers.push(cx.waker().clone());
        }
        Poll::Pending
    }
}

/// Wakes the readers waiting for the log, after releasing its lock.
fn wake_readers(mut state: MutexGuard<'_, TurnLogState>) {
    let wakers = std::mem::take(&mut state.wakers);
    drop(state);
    wakers.into_iter().for_each(Waker::wake);
}

/// A session's event stream; see [`Session::events`]. Read it with
/// [`next`](Self::next) or as a [`Stream`].
pub struct Events {
    pub(crate) rx: OwnedMutexGuard<UnboundedReceiver<Delivered>>,
    pub(crate) session: Weak<SessionInner>,
}

impl Events {
    /// The next event; `None` once the session closed and every event was read.
    pub async fn next(&mut self) -> Option<SessionEvent> {
        let delivered = self.rx.recv().await?;
        Some(SessionEvent::new(delivered, &self.session))
    }

    /// The next event if one is queued.
    pub fn try_next(&mut self) -> Option<SessionEvent> {
        let delivered = self.rx.try_recv().ok()?;
        Some(SessionEvent::new(delivered, &self.session))
    }
}

impl Stream for Events {
    type Item = SessionEvent;

    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<SessionEvent>> {
        let this = self.get_mut();
        let session = &this.session;
        this.rx
            .poll_recv(cx)
            .map(|d| d.map(|d| SessionEvent::new(d, session)))
    }
}

/// One turn's events; see [`Turn::events`](crate::Turn::events). Read it
/// with [`next`](Self::next) or as a [`Stream`].
pub struct TurnEvents {
    pub(crate) log: Arc<TurnLog>,
    pub(crate) next: usize,
    pub(crate) session: Weak<SessionInner>,
}

impl TurnEvents {
    /// The turn's next event; `None` after its `turn_completed`, or once the
    /// session closed.
    pub async fn next(&mut self) -> Option<SessionEvent> {
        std::future::poll_fn(|cx| self.poll_event(cx)).await
    }

    fn poll_event(&mut self, cx: &mut Context<'_>) -> Poll<Option<SessionEvent>> {
        let event = std::task::ready!(self.log.poll_event(self.next, cx));
        if event.is_some() {
            self.next += 1;
        }
        Poll::Ready(event.map(|d| SessionEvent::new(d, &self.session)))
    }
}

impl Stream for TurnEvents {
    type Item = SessionEvent;

    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<SessionEvent>> {
        self.get_mut().poll_event(cx)
    }
}

/// Keeps a [`Session::subscribe`] listener registered; dropping it, or
/// [`unsubscribe`](Self::unsubscribe), removes the listener.
#[must_use = "dropping the subscription removes the listener"]
pub struct Subscription {
    pub(crate) state: Weak<SessionState>,
    pub(crate) id: u64,
}

impl Subscription {
    /// Removes the listener; it sees no later event.
    pub fn unsubscribe(self) {}
}

impl Drop for Subscription {
    fn drop(&mut self) {
        if let Some(state) = self.state.upgrade() {
            state.unsubscribe(self.id);
        }
    }
}

// ---------------------------------------------------------------- session events

/// An event as a stream or subscriber gets it: the [`Event`] (through
/// `Deref`), whether a handler answers it, and a weak link to its session,
/// so a request event is answered with its own helpers such as
/// [`allow`](Self::allow) or [`cancel`](Self::cancel). The link does not
/// keep the session open.
#[derive(Clone)]
pub struct SessionEvent {
    event: Arc<Event>,
    handled: bool,
    session: Weak<SessionInner>,
}

impl std::fmt::Debug for SessionEvent {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("SessionEvent")
            .field("event", &self.event)
            .field("handled", &self.handled)
            .finish_non_exhaustive()
    }
}

impl std::ops::Deref for SessionEvent {
    type Target = Event;

    fn deref(&self) -> &Event {
        &self.event
    }
}

impl From<SessionEvent> for Event {
    fn from(event: SessionEvent) -> Event {
        event.into_event()
    }
}

/// The kind names of request events, as in their `type`.
const PERMISSION: &str = "permission_request";
const USER_INPUT: &str = "user_input_request";
const ELICITATION: &str = "elicitation_request";
const NATIVE: &str = "native_request";

impl SessionEvent {
    pub(crate) fn new(delivered: Delivered, session: &Weak<SessionInner>) -> Self {
        Self {
            event: delivered.event,
            handled: delivered.handled,
            session: session.clone(),
        }
    }

    pub fn event(&self) -> &Event {
        &self.event
    }

    /// The event itself, copied only when another stream still holds it.
    pub fn into_event(self) -> Event {
        Arc::try_unwrap(self.event).unwrap_or_else(|shared| Event::clone(&shared))
    }

    /// True for a request event that a [`SessionOptions`](crate::SessionOptions)
    /// handler answers; it is shown for information and needs no answer.
    pub fn handled(&self) -> bool {
        self.handled
    }

    /// The session the event came from, if it is still open in this process.
    pub fn session(&self) -> Option<Session> {
        self.session.upgrade().map(Session::from_inner)
    }

    /// The kind name and ID of a request event.
    fn request(&self) -> Option<(&'static str, &str)> {
        match &self.event.payload {
            EventPayload::PermissionRequest(r) => Some((PERMISSION, &r.id)),
            EventPayload::UserInputRequest(r) => Some((USER_INPUT, &r.id)),
            EventPayload::ElicitationRequest(r) => Some((ELICITATION, &r.id)),
            EventPayload::NativeRequest(r) => Some((NATIVE, &r.id)),
            _ => None,
        }
    }

    /// The request ID of a request event.
    pub fn request_id(&self) -> Option<&str> {
        self.request().map(|(_, id)| id)
    }

    /// Answers this request event in its session with the response of its
    /// kind. Fails with [`ErrorKind::InvalidParams`] for an event that is
    /// not a request and [`ErrorKind::Closed`] once the session was dropped.
    pub async fn respond(&self, response: impl Into<Response>) -> Result<()> {
        let id = self
            .request_id()
            .ok_or_else(|| Error::new(ErrorKind::InvalidParams, "not a request event"))?;
        self.session_or_closed()?.respond(id, response).await
    }

    fn session_or_closed(&self) -> Result<Session> {
        self.session()
            .ok_or_else(|| Error::closed("the session was dropped"))
    }

    /// Answers a request event of `kind`; another kind fails with
    /// [`ErrorKind::InvalidParams`] without sending.
    async fn respond_as(&self, kind: &'static str, response: impl Into<Response>) -> Result<()> {
        match self.request() {
            Some((actual, _)) if actual == kind => self.respond(response).await,
            _ => Err(Error::new(
                ErrorKind::InvalidParams,
                format!("not a {kind} event"),
            )),
        }
    }

    /// Allows a permission request's call once.
    pub async fn allow(&self) -> Result<()> {
        let response = PermissionResponse {
            decision: PermissionDecision::Allow,
            ..Default::default()
        };
        self.respond_as(PERMISSION, response).await
    }

    /// Denies a permission request's call, telling the model why.
    pub async fn deny(&self, message: &str) -> Result<()> {
        let response = PermissionResponse {
            decision: PermissionDecision::Deny,
            message: message.into(),
            ..Default::default()
        };
        self.respond_as(PERMISSION, response).await
    }

    /// Answers a user input request by question ID: the selected labels or
    /// text.
    pub async fn answer(&self, answers: HashMap<String, Vec<String>>) -> Result<()> {
        let response = UserInputResponse {
            answers: Some(answers),
            ..Default::default()
        };
        self.respond_as(USER_INPUT, response).await
    }

    /// Accepts an elicitation with the form content.
    pub async fn accept(&self, content: Value) -> Result<()> {
        let response = ElicitationResponse {
            action: ElicitationResponseAction::Accept,
            content: Some(content),
            ..Default::default()
        };
        self.respond_as(ELICITATION, response).await
    }

    /// Declines an elicitation.
    pub async fn decline(&self) -> Result<()> {
        let response = ElicitationResponse {
            action: ElicitationResponseAction::Decline,
            ..Default::default()
        };
        self.respond_as(ELICITATION, response).await
    }

    /// Answers a native request with an optional result.
    pub async fn reply(&self, result: Option<Value>) -> Result<()> {
        let response = NativeResponse {
            result,
            error: None,
        };
        self.respond_as(NATIVE, response).await
    }

    /// Answers a native request with a JSON-RPC error.
    pub async fn fail(&self, code: i64, message: &str) -> Result<()> {
        self.respond_as(NATIVE, native_error(code, message)).await
    }

    /// Cancels a request of any kind: a permission is refused and the turn
    /// stopped, a user input request and an elicitation are dismissed, and a
    /// native request gets error -32603 "cancelled", which Claude dialogs
    /// read as cancelled.
    pub async fn cancel(&self) -> Result<()> {
        let response: Response = match &self.event.payload {
            EventPayload::PermissionRequest(_) => PermissionResponse {
                decision: PermissionDecision::Cancel,
                ..Default::default()
            }
            .into(),
            EventPayload::UserInputRequest(_) => UserInputResponse {
                cancelled: true,
                ..Default::default()
            }
            .into(),
            EventPayload::ElicitationRequest(_) => ElicitationResponse {
                action: ElicitationResponseAction::Cancel,
                ..Default::default()
            }
            .into(),
            EventPayload::NativeRequest(_) => native_error(-32603, "cancelled").into(),
            _ => return Err(Error::new(ErrorKind::InvalidParams, "not a request event")),
        };
        self.respond(response).await
    }
}

fn native_error(code: i64, message: &str) -> NativeResponse {
    NativeResponse {
        result: None,
        error: Some(NativeResponseError {
            code,
            message: message.into(),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Client, Config, Options};

    fn request_event(payload: EventPayload, session: &Session) -> SessionEvent {
        let event = Event {
            payload,
            session_id: String::new(),
            turn_id: String::new(),
            time_ms: 0,
            seq: 0,
            raw: None,
        };
        let delivered = Delivered {
            event: Arc::new(event),
            handled: false,
        };
        SessionEvent::new(delivered, &session.downgrade())
    }

    #[tokio::test]
    async fn cancel_on_every_request_kind() {
        let options = Options::default().provider("fake", serde_json::json!({}));
        let client = Client::open(options).await.unwrap();
        let session = client.start("fake", Config::default()).await.unwrap();
        let mut events = session.events().await;
        let turn = session.send("permission").await.unwrap();
        let permission = loop {
            let ev = events.next().await.expect("a permission request");
            if matches!(ev.payload, EventPayload::PermissionRequest(_)) {
                break ev;
            }
        };
        let id = permission.request_id().unwrap().to_owned();
        // The library reads each tagged answer and finds a permission
        // request under the ID.
        let others = [
            EventPayload::UserInputRequest(UserInputRequest {
                id: id.clone(),
                ..Default::default()
            }),
            EventPayload::ElicitationRequest(ElicitationRequest {
                id: id.clone(),
                ..Default::default()
            }),
            EventPayload::NativeRequest(NativeRequest {
                id: id.clone(),
                ..Default::default()
            }),
        ];
        for payload in others {
            let err = request_event(payload, &session).cancel().await.unwrap_err();
            assert_eq!(err.kind(), ErrorKind::InvalidAnswer, "{err}");
            assert!(err.message().contains("is a permission request"), "{err}");
        }
        permission.cancel().await.unwrap();
        assert_eq!(turn.wait(None).await.unwrap().text, "permission denied");

        for prompt in ["native", "dialog"] {
            let turn = session.send(prompt).await.unwrap();
            let mut turn_events = turn.events().await;
            while let Some(ev) = turn_events.next().await {
                if matches!(ev.payload, EventPayload::NativeRequest(_)) {
                    ev.cancel().await.unwrap();
                }
            }
            let text = turn.wait(None).await.unwrap().text;
            assert_eq!(text, "native error -32603 cancelled");
        }
    }
}
