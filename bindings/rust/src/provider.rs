use std::pin::Pin;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::task::{Context, Poll};

use futures_core::Stream;
use serde::Serialize;
use serde::de::DeserializeOwned;
use tokio::sync::Mutex as AsyncMutex;
use tokio::sync::OwnedMutexGuard;
use tokio::sync::mpsc::{self, UnboundedReceiver, UnboundedSender};

use crate::client::ClientInner;
use crate::error::Result;
use crate::handlers::SessionOptions;
use crate::protocol::*;
use crate::session::{Session, Source};

/// One provider the library offers, by key: a harness (`claude`) or a named
/// instance of one (`claude:work`). Get it with
/// [`Client::provider`](crate::Client::provider). Cloning is cheap; it keeps
/// the connection open like a [`Session`].
#[derive(Clone)]
pub struct Provider {
    client: Arc<ClientInner>,
    state: Arc<ProviderState>,
    key: String,
}

/// The reader's view of a provider: its event queue, made by the first
/// [`Provider::events`] call.
#[derive(Default)]
pub(crate) struct ProviderState {
    queue: Mutex<ProviderQueue>,
    closed: AtomicBool,
}

#[derive(Default)]
struct ProviderQueue {
    tx: Option<UnboundedSender<Event>>,
    rx: Option<Arc<AsyncMutex<UnboundedReceiver<Event>>>>,
}

impl ProviderState {
    /// Queues an event for the stream, if one was made. Never blocks.
    pub(crate) fn deliver(&self, event: Event) {
        if let Some(tx) = &self.queue.lock().unwrap().tx {
            let _ = tx.send(event);
        }
    }

    /// Ends the stream after the queued events.
    pub(crate) fn mark_closed(&self) {
        self.closed.store(true, Ordering::Release);
        self.queue.lock().unwrap().tx.take();
    }

    fn reader(&self) -> Arc<AsyncMutex<UnboundedReceiver<Event>>> {
        let mut queue = self.queue.lock().unwrap();
        if let Some(rx) = &queue.rx {
            return rx.clone();
        }
        let (tx, rx) = mpsc::unbounded_channel();
        // `mark_closed` sets `closed` before it drops the sender under this lock.
        if !self.closed.load(Ordering::Acquire) {
            queue.tx = Some(tx);
        }
        let rx = Arc::new(AsyncMutex::new(rx));
        queue.rx = Some(rx.clone());
        rx
    }
}

impl Provider {
    pub(crate) fn new(client: Arc<ClientInner>, state: Arc<ProviderState>, key: &str) -> Self {
        Self {
            client,
            state,
            key: key.into(),
        }
    }

    /// The provider's key, as given to [`Options::provider`](crate::Options::provider).
    pub fn key(&self) -> &str {
        &self.key
    }

    /// The harness and capabilities `initialize` reported; `None` for a key
    /// the library does not offer.
    pub fn info(&self) -> Option<&ProviderInfo> {
        self.client.providers().iter().find(|p| p.name == self.key)
    }

    /// Starts a new or resumed session. `options` is a [`Config`] or a
    /// [`SessionOptions`] with host tools and request handlers.
    pub async fn start(&self, options: impl Into<SessionOptions>) -> Result<Session> {
        Session::start(
            &self.client,
            Source::Provider(&self.key),
            &self.key,
            options.into(),
        )
        .await
    }

    /// The provider's events that belong to no session, such as
    /// `auth_updated` after a sign-in, from the first call on. They are
    /// buffered without a limit until read; the stream ends when the client
    /// closes. One reader at a time: a second call waits until the first
    /// [`ProviderEvents`] is dropped.
    pub async fn events(&self) -> ProviderEvents {
        ProviderEvents {
            rx: self.state.reader().lock_owned().await,
        }
    }

    pub(crate) async fn request<R: DeserializeOwned>(
        &self,
        method: &str,
        params: impl Serialize,
    ) -> Result<R> {
        self.client.shared.request(method, params).await
    }
}

/// A provider's event stream; see [`Provider::events`]. Read it with
/// [`next`](Self::next) or as a [`Stream`].
pub struct ProviderEvents {
    rx: OwnedMutexGuard<UnboundedReceiver<Event>>,
}

impl ProviderEvents {
    /// The next event; `None` once the client closed and every event was read.
    pub async fn next(&mut self) -> Option<Event> {
        self.rx.recv().await
    }

    /// The next event if one is queued.
    pub fn try_next(&mut self) -> Option<Event> {
        self.rx.try_recv().ok()
    }
}

impl Stream for ProviderEvents {
    type Item = Event;

    fn poll_next(self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<Option<Event>> {
        self.get_mut().rx.poll_recv(cx)
    }
}
