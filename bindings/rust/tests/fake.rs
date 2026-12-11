//! Behavior tests against the library's scripted `fake` provider.
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

use agent_cli_connector::{
    CancelToken, Client, Config, ErrorKind, EventPayload, Input, ItemKind, NativeResponse, Options,
    PermissionDecision, PermissionResponse, SessionEvent, SessionOptions, Tool, ToolResult,
    Transcript, TurnStatus,
};
use serde::Deserialize;
use serde_json::{Value, json};

fn fake() -> Options {
    Options::default().provider("fake", json!({}))
}

async fn text_of(mut events: agent_cli_connector::TurnEvents) -> String {
    let mut text = String::new();
    while let Some(ev) = events.next().await {
        if let EventPayload::TextDelta(d) = &ev.payload {
            text.push_str(&d.delta);
        }
    }
    text
}

#[tokio::test]
async fn run_streams_text_deltas() {
    let client = Client::open(fake()).await.unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    let mut events = session.events().await;
    let turn = session.send("hello streaming world").await.unwrap();
    assert_eq!(text_of(turn.events().await).await, "hello streaming world");
    assert_eq!(turn.wait(None).await.unwrap().text, "hello streaming world");
    assert_eq!(session.run("again", None).await.unwrap().text, "again");

    // A finished turn's stream starts again at its first event.
    assert_eq!(text_of(turn.events().await).await, "hello streaming world");

    // Reading the turn took nothing from the session stream.
    session.close().await.unwrap();
    let (mut text, mut completed) = (String::new(), 0);
    while let Some(ev) = events.next().await {
        match &ev.payload {
            EventPayload::TextDelta(d) => text.push_str(&d.delta),
            EventPayload::TurnCompleted(_) => completed += 1,
            _ => {}
        }
    }
    assert_eq!(text, "hello streaming worldagain");
    assert_eq!(completed, 2);
}

#[tokio::test]
async fn permission_requests_are_answered() {
    let client = Client::open(fake()).await.unwrap();

    // By hand, from the event stream.
    let session = client.start("fake", Config::default()).await.unwrap();
    let mut events = session.events().await;
    let turn = session.send("needs permission").await.unwrap();
    let request = first_permission_request(&mut events).await;
    let deny = PermissionResponse {
        decision: PermissionDecision::Deny,
        message: "not now".into(),
        ..Default::default()
    };
    session.respond(&request.id, deny).await.unwrap();
    assert_eq!(turn.wait(None).await.unwrap().text, "permission denied");
    let allow = PermissionResponse {
        decision: PermissionDecision::Allow,
        ..Default::default()
    };
    assert_eq!(
        session
            .respond(&request.id, allow)
            .await
            .unwrap_err()
            .kind(),
        ErrorKind::RequestDone
    );

    // By the helper on the request itself.
    let turn = session.send("needs permission").await.unwrap();
    let request = first_request(&mut events).await;
    request.allow().await.unwrap();
    assert_eq!(turn.wait(None).await.unwrap().text, "needs permission");
    assert_eq!(
        request.deny("too late").await.unwrap_err().kind(),
        ErrorKind::RequestDone
    );

    // By a handler set at start.
    let options = SessionOptions::new(Config::default()).on_permission(|_| async {
        PermissionResponse {
            decision: PermissionDecision::Allow,
            ..Default::default()
        }
    });
    let session = client.start("fake", options).await.unwrap();
    assert_eq!(
        session.run("needs permission", None).await.unwrap().text,
        "needs permission"
    );
}

async fn first_permission_request(
    events: &mut agent_cli_connector::Events,
) -> agent_cli_connector::PermissionRequest {
    while let Some(ev) = events.next().await {
        if let EventPayload::PermissionRequest(r) = ev.into_event().payload {
            return r;
        }
    }
    panic!("the session closed before a permission request");
}

#[derive(Deserialize)]
struct LookupArgs {
    #[serde(default)]
    ticket: Option<u32>,
}

#[tokio::test]
async fn host_tool_answers_tool_calls() {
    let client = Client::open(fake()).await.unwrap();
    let lookup = Tool::new(
        "lookup",
        "Looks up a ticket",
        json!({"type": "object"}),
        |args: LookupArgs, _| async move {
            Ok(ToolResult::text(format!(
                "ticket {}",
                args.ticket.unwrap_or(42)
            )))
        },
    );
    let session = client
        .start("fake", SessionOptions::new(Config::default()).tool(lookup))
        .await
        .unwrap();
    assert_eq!(
        session.run("tool:lookup", None).await.unwrap().text,
        "ticket 42"
    );

    let failing = Tool::new("broken", "", json!(null), |_: Value, _| async {
        Err("no database".to_string())
    });
    let session = client
        .start("fake", SessionOptions::new(Config::default()).tool(failing))
        .await
        .unwrap();
    assert_eq!(
        session.run("tool:broken", None).await.unwrap().text,
        "no database"
    );
}

#[tokio::test]
async fn agentd_subprocess_runs_a_turn() {
    // agentd comes from AGENTD_PATH or a repository build; the library itself
    // may have been downloaded, which brings no agentd.
    let agentd = std::env::var_os("AGENTD_PATH")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../zig-out/bin/agentd")
        });
    if !agentd.exists() {
        eprintln!("skipped: no agentd at {}", agentd.display());
        return;
    }
    let client = Client::open(fake().agentd(agentd)).await.unwrap();
    assert_eq!(client.providers()[0].name, "fake");
    let session = client.start("fake", Config::default()).await.unwrap();
    let mut events = session.events().await;
    assert_eq!(
        session.run("over a pipe", None).await.unwrap().text,
        "over a pipe"
    );
    session.close().await.unwrap();
    let mut completed = false;
    while let Some(ev) = events.next().await {
        completed |= matches!(ev.payload, EventPayload::TurnCompleted(_));
    }
    assert!(completed);
    client.close().await;
    assert_eq!(session.state().await.unwrap_err().kind(), ErrorKind::Closed);
}

#[test]
fn unknown_event_types_keep_their_json() {
    let ev: agent_cli_connector::Event =
        serde_json::from_value(json!({"type": "from_the_future", "x": 1, "turn_id": "t1"}))
            .unwrap();
    assert_eq!(ev.turn_id, "t1");
    assert_eq!(
        ev.payload,
        EventPayload::Unknown(json!({"type": "from_the_future", "x": 1}))
    );
}

#[tokio::test]
async fn interrupting_cancels_a_running_tool_call() {
    let (started_tx, mut started_rx) = tokio::sync::mpsc::unbounded_channel();
    let slow = Tool::new(
        "slow",
        "Waits until cancelled.",
        json!({"type": "object"}),
        move |_: Value, cancel: CancelToken| {
            let started_tx = started_tx.clone();
            async move {
                started_tx.send(()).unwrap();
                cancel.cancelled().await;
                assert!(cancel.is_cancelled());
                Ok(ToolResult::text("stopped"))
            }
        },
    );
    let client = Client::open(fake()).await.unwrap();
    let session = client
        .start("fake", SessionOptions::new(Config::default()).tool(slow))
        .await
        .unwrap();
    let turn = session.send("tool:slow").await.unwrap();
    started_rx.recv().await.unwrap();
    session.interrupt("").await.unwrap();
    let result = turn.wait(None).await.unwrap();
    assert_eq!(result.status, TurnStatus::Interrupted);
}

/// The runtime is blocked while the reader handles `tool/call` and then
/// `tool/cancel`, so the cancel arrives before the tool's task runs.
#[tokio::test]
async fn a_cancel_before_the_tool_task_runs_is_kept() {
    let (returned_tx, mut returned_rx) = tokio::sync::mpsc::unbounded_channel();
    let slow = Tool::new(
        "slow",
        "Waits until cancelled.",
        json!({"type": "object"}),
        move |_: Value, cancel: CancelToken| {
            let returned_tx = returned_tx.clone();
            async move {
                cancel.cancelled().await;
                returned_tx.send(()).unwrap();
                Ok(ToolResult::text("stopped"))
            }
        },
    );
    let client = Client::open(fake()).await.unwrap();
    let session = client
        .start("fake", SessionOptions::new(Config::default()).tool(slow))
        .await
        .unwrap();
    let turn = session.send("tool:slow").await.unwrap();
    let interrupter = session.clone();
    std::thread::spawn(move || {
        let pause = std::time::Duration::from_millis(200);
        std::thread::sleep(pause);
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(interrupter.interrupt(""))
            .unwrap();
        std::thread::sleep(pause);
    })
    .join()
    .unwrap();
    tokio::time::timeout(std::time::Duration::from_secs(5), returned_rx.recv())
        .await
        .expect("the tool call never saw its cancel")
        .unwrap();
    assert_eq!(
        turn.wait(None).await.unwrap().status,
        TurnStatus::Interrupted
    );
}

#[tokio::test(flavor = "multi_thread")]
async fn futures_are_send_and_spawnable() {
    let client = Client::open(fake()).await.unwrap();
    let task = tokio::spawn(async move {
        let session = client.start("fake", Config::default()).await?;
        let turn = session.send("from a task").await?;
        let mut events = turn.events().await;
        while events.next().await.is_some() {}
        let text = turn.wait(None).await?.text;
        let _: Value = client
            .request(
                agent_cli_connector::method::SESSION_STATE,
                json!({"session": session.handle()}),
            )
            .await?;
        Ok::<_, agent_cli_connector::Error>(text)
    });
    assert_eq!(task.await.unwrap().unwrap(), "from a task");
}

#[test]
fn crate_version_names_the_release_it_downloads() {
    // build.rs downloads the release for CARGO_PKG_VERSION.
    assert_eq!(
        env!("CARGO_PKG_VERSION"),
        agent_cli_connector::LIBRARY_VERSION
    );
}

#[tokio::test]
async fn native_helpers_answer_from_the_event() {
    let client = Client::open(fake()).await.unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    let mut events = session.events().await;

    // Claude dialogs are native requests too.
    let turn = session.send("dialog").await.unwrap();
    let ev = first_request(&mut events).await;
    assert!(!ev.handled());
    assert!(
        matches!(&ev.payload, EventPayload::NativeRequest(r) if r.method == "request_user_dialog")
    );
    ev.reply(Some(json!({"ok": 1}))).await.unwrap();
    assert_eq!(
        turn.wait(None).await.unwrap().text,
        r#"native result {"ok":1}"#
    );

    let turn = session.send("native").await.unwrap();
    let ev = first_request(&mut events).await;
    assert!(matches!(&ev.payload, EventPayload::NativeRequest(r) if r.method == "fake/ping"));
    ev.reply(Some(json!("pong"))).await.unwrap();
    assert_eq!(
        turn.wait(None).await.unwrap().text,
        r#"native result "pong""#
    );

    let turn = session.send("native").await.unwrap();
    first_request(&mut events)
        .await
        .fail(7, "nope")
        .await
        .unwrap();
    assert_eq!(turn.wait(None).await.unwrap().text, "native error 7 nope");

    // A helper for another kind of request fails without sending.
    let turn = session.send("native").await.unwrap();
    let ev = first_request(&mut events).await;
    assert_eq!(
        ev.allow().await.unwrap_err().kind(),
        ErrorKind::InvalidParams
    );
    ev.reply(None).await.unwrap();
    assert_eq!(turn.wait(None).await.unwrap().text, "native result null");
}

#[tokio::test]
async fn handled_requests_are_delivered_and_marked() {
    let client = Client::open(fake()).await.unwrap();
    let options = SessionOptions::new(Config::default()).on_native_request(|r| async move {
        NativeResponse {
            result: Some(json!(r.method)),
            ..Default::default()
        }
    });
    let session = client.start("fake", options).await.unwrap();
    let mut events = session.events().await;
    let turn = session.send("dialog").await.unwrap();
    assert_eq!(
        turn.wait(None).await.unwrap().text,
        r#"native result "request_user_dialog""#
    );
    let mut turn_events = turn.events().await;
    let mut in_turn = false;
    while let Some(ev) = turn_events.next().await {
        in_turn |= ev.handled() && matches!(ev.payload, EventPayload::NativeRequest(_));
    }
    assert!(in_turn);
    assert_eq!(
        session.run("native", None).await.unwrap().text,
        r#"native result "fake/ping""#
    );
    session.close().await.unwrap();
    let mut handled = Vec::new();
    while let Some(ev) = events.next().await {
        if matches!(ev.payload, EventPayload::NativeRequest(_)) {
            handled.push(ev.handled());
        }
    }
    assert_eq!(handled, [true, true]);
}

#[tokio::test]
async fn failing_callbacks_answer_fail_closed() {
    let client = Client::open(fake()).await.unwrap();
    let options = SessionOptions::new(Config::default())
        .on_permission(|_| async { panic!("permission broke") })
        .on_native_request(|_| async { panic!("native broke") });
    let session = client.start("fake", options).await.unwrap();
    for prompt in ["dialog", "native"] {
        assert_eq!(
            session.run(prompt, None).await.unwrap().text,
            "native error -32603 native broke"
        );
    }
    assert_eq!(
        session.run("needs permission", None).await.unwrap().text,
        "permission denied"
    );
}

#[tokio::test]
async fn wait_does_not_interrupt_run_does() {
    let client = Client::open(Options::default().provider("fake", json!({"delay_ms": 40})))
        .await
        .unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    let words = "one two three four five six seven eight";
    let short = Some(std::time::Duration::from_millis(30));
    let turn = session.send(words).await.unwrap();
    assert_eq!(
        turn.wait(short).await.unwrap_err().kind(),
        ErrorKind::Timeout
    );
    assert_eq!(
        session.wait(&turn.id, short).await.unwrap_err().kind(),
        ErrorKind::Timeout
    );
    // Zero does not wait.
    let zero = Some(std::time::Duration::ZERO);
    let began = std::time::Instant::now();
    assert_eq!(
        turn.wait(zero).await.unwrap_err().kind(),
        ErrorKind::Timeout
    );
    assert!(began.elapsed() < std::time::Duration::from_millis(200));
    let done = turn.wait(None).await.unwrap();
    assert_eq!(
        (done.status, done.text.as_str()),
        (TurnStatus::Completed, words)
    );
    assert_eq!(turn.wait(zero).await.unwrap().status, TurnStatus::Completed);

    let started = Arc::new(Mutex::new(Vec::new()));
    let sink = started.clone();
    let subscription = session.subscribe(move |ev| {
        if matches!(ev.payload, EventPayload::TurnStarted(_)) {
            sink.lock().unwrap().push(ev.turn_id.clone());
        }
    });
    assert_eq!(
        session.run(words, short).await.unwrap_err().kind(),
        ErrorKind::Timeout
    );
    drop(subscription);
    let id = started.lock().unwrap()[0].clone();
    assert_eq!(
        session.wait(&id, None).await.unwrap().status,
        TurnStatus::Interrupted
    );
}

#[tokio::test]
async fn a_failed_turn_returns_its_result_and_an_error_item() {
    let client = Client::open(fake()).await.unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    let input = Input {
        text: "please fail".into(),
        turn_id: "my-turn".into(),
        ..Default::default()
    };
    let turn = session.send(input).await.unwrap();
    assert_eq!(turn.id, "my-turn");
    let mut transcript = Transcript::default();
    let mut events = turn.events().await;
    while let Some(ev) = events.next().await {
        transcript.apply(&ev);
    }
    let result = turn.wait(None).await.unwrap();
    assert_eq!(result.status, TurnStatus::Failed);
    assert_eq!(result.error.unwrap().code, "fake_failure");
    let errors: Vec<_> = transcript
        .items()
        .iter()
        .filter(|i| i.kind == ItemKind::Error)
        .collect();
    assert_eq!(errors.len(), 1);
    assert_eq!(errors[0].turn_id, "my-turn");
}

#[tokio::test]
async fn provider_call() {
    let client = Client::open(fake()).await.unwrap();
    let info = &client.providers()[0];
    assert_eq!(
        (info.name.as_str(), info.harness.as_str()),
        ("fake", "fake")
    );
    let fake = client.provider("fake");
    assert_eq!(fake.info().unwrap().harness, "fake");
    assert_eq!(
        fake.call("echo", json!({"a": 1}), "").await.unwrap(),
        json!({"a": 1})
    );
    assert_eq!(
        fake.call("cwd", Value::Null, "/tmp").await.unwrap(),
        json!("/tmp")
    );
    assert!(fake.check().await.unwrap().installed);
    assert_eq!(fake.rate_limits("").await.unwrap()[0].name, "five_hour");

    let mut events = fake.events().await;
    let login = fake.login(Default::default()).await.unwrap();
    assert!(login.needs_code);
    fake.finish_login(&login.login_id, "ok").await.unwrap();
    let ev = events.next().await.unwrap();
    assert!(
        matches!(&ev.payload, EventPayload::AuthUpdated(a) if a.ok && a.login_id == login.login_id)
    );

    let session = fake
        .start(Config {
            title: "stored".into(),
            ..Default::default()
        })
        .await
        .unwrap();
    assert_eq!(session.provider(), "fake");
    assert_eq!(session.info().harness, "fake");
    fake.archive_session(&session.id(), "").await.unwrap();
    let archived = agent_cli_connector::ListSessionsOptions {
        archived: true,
        ..Default::default()
    };
    let stored = fake.list_sessions(archived).await.unwrap();
    assert_eq!(stored.len(), 1);
    assert_eq!(stored[0].id, session.id());
    fake.delete_session(&session.id(), "").await.unwrap();
    assert_eq!(
        client.provider("missing").check().await.unwrap_err().kind(),
        ErrorKind::NotFound
    );
}

#[tokio::test]
async fn subscribers_see_every_event_and_events_buffers_lazily() {
    let client = Client::open(fake()).await.unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    let seen = Arc::new(Mutex::new(String::new()));
    let sink = seen.clone();
    let subscription = session.subscribe(move |ev| {
        if let EventPayload::TextDelta(d) = &ev.payload {
            sink.lock().unwrap().push_str(&d.delta);
        }
    });
    let _panicking = session.subscribe(|_| panic!("listener broke"));
    session.run("before", None).await.unwrap();
    let mut events = session.events().await;
    session.run("after", None).await.unwrap();
    subscription.unsubscribe();
    session.run("ignored", None).await.unwrap();
    session.close().await.unwrap();

    assert_eq!(*seen.lock().unwrap(), "beforeafter");
    let mut text = String::new();
    while let Some(ev) = events.next().await {
        if let EventPayload::TextDelta(d) = &ev.payload {
            text.push_str(&d.delta);
        }
    }
    assert_eq!(text, "afterignored");
}

async fn first_request(events: &mut agent_cli_connector::Events) -> SessionEvent {
    while let Some(ev) = events.next().await {
        if matches!(
            ev.payload,
            EventPayload::PermissionRequest(_) | EventPayload::NativeRequest(_)
        ) {
            return ev;
        }
    }
    panic!("the session closed before a request");
}

#[tokio::test]
async fn the_session_stream_starts_with_session_started() {
    let client = Client::open(fake()).await.unwrap();
    let session = client.start("fake", Config::default()).await.unwrap();
    session.run("before the stream", None).await.unwrap();
    let mut events = session.events().await;
    let first = events.next().await.unwrap();
    assert!(matches!(first.payload, EventPayload::SessionStarted(_)));
    session.close().await.unwrap();
    while let Some(ev) = events.next().await {
        assert!(!matches!(ev.payload, EventPayload::TextDelta(_)));
    }
}
