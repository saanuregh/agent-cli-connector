package agent

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"sync"
)

// Session is one live conversation with a harness. All methods are safe
// for concurrent use. Methods that talk to the harness take a context that
// bounds only that call.
type Session struct {
	client   *Client
	handle   string
	provider string
	caps     Capabilities
	opts     sessionOptions
	tools    map[string]*Tool

	mu   sync.Mutex
	info SessionInfo
	// infoReported is set once an event reported info, which is then newer
	// than the start result.
	infoReported bool
	// buffering is set by the first Events call; only then are events
	// queued for it.
	buffering bool
	// sessionStarted is the session_started event received before the
	// first Events call, which Events yields first.
	sessionStarted *Event
	queue          eventQueue
	finished       bool
	err            error
	done           chan struct{}
	// turnLogs holds the events of the turns Send started, by ID, from
	// before the request until the turn ends.
	turnLogs map[string]*turnLog

	eventsOnce sync.Once
	events     chan Event

	// listeners is replaced, never modified, so delivery reads it without
	// copying.
	listenersMu  sync.Mutex
	listeners    []listenerEntry
	nextListener uint64
	// listening is set by the first Subscribe; from then on events are
	// queued in listenQueue for the goroutine that calls listeners.
	listening   bool
	listenQueue eventQueue
}

type listenerEntry struct {
	id uint64
	fn func(Event)
}

// eventQueue is a FIFO guarded by the owning Session's mu; wake tells its
// drain goroutine that an event arrived or the session finished.
type eventQueue struct {
	events []Event
	wake   chan struct{}
}

func newEventQueue() eventQueue { return eventQueue{wake: make(chan struct{}, 1)} }

// push must be called with Session.mu held.
func (q *eventQueue) push(ev Event) {
	q.events = append(q.events, ev)
	q.signal()
}

func (q *eventQueue) signal() {
	select {
	case q.wake <- struct{}{}:
	default:
	}
}

// drain calls deliver with each event of q in order until *finished is set
// and q is empty. mu guards q and finished.
func drain(mu *sync.Mutex, q *eventQueue, finished *bool, deliver func(Event)) {
	for {
		mu.Lock()
		if len(q.events) > 0 {
			ev := q.events[0]
			q.events[0] = Event{}
			q.events = q.events[1:]
			mu.Unlock()
			deliver(ev)
			continue
		}
		done := *finished
		mu.Unlock()
		if done {
			return
		}
		<-q.wake
	}
}

func newSession(c *Client, handle, provider string, o sessionOptions) *Session {
	s := &Session{
		client:      c,
		handle:      handle,
		provider:    provider,
		opts:        o,
		tools:       map[string]*Tool{},
		queue:       newEventQueue(),
		listenQueue: newEventQueue(),
		done:        make(chan struct{}),
		turnLogs:    map[string]*turnLog{},
	}
	for i := range o.tools {
		s.tools[o.tools[i].Name] = &o.tools[i]
	}
	return s
}

// started records the session/start or session/fork result, before the
// session is returned to the caller.
func (s *Session) started(res StartResult) {
	s.caps = res.Capabilities
	s.mu.Lock()
	if !s.infoReported {
		s.info = res.Info
	}
	s.mu.Unlock()
}

// Handle returns the library's handle for the session. It stays the same
// when the native ID changes.
func (s *Session) Handle() string { return s.handle }

// ID returns the native session ID, the value for Config.ResumeID.
func (s *Session) ID() string { return s.Info().ID }

// Provider returns the key of the provider that started the session, such
// as "claude" or "codex:work". Info().Harness names the harness.
func (s *Session) Provider() string { return s.provider }

// Capabilities reports which uniform features the session supports.
func (s *Session) Capabilities() Capabilities { return s.caps }

// Info returns the latest session metadata: from the start result, or a
// later SessionStarted or SessionUpdated event. State reads it live.
func (s *Session) Info() SessionInfo {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.info
}

// Done is closed after the session ended.
func (s *Session) Done() <-chan struct{} { return s.done }

// Err returns why the session ended, or nil while it runs and after a
// clean close.
func (s *Session) Err() error {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.err
}

// Events returns the session's events in arrival order, from the first
// call on; of the earlier events only session_started is kept, and it
// comes first (Subscribe sees every event as it arrives). The same
// channel is returned on every call; it is closed after the session ended
// and the last event was read. Events are queued without
// limit until read (set Config.EventBufferLimit to cap them in the
// library), so read the channel until it closes once you call Events.
func (s *Session) Events() <-chan Event {
	s.eventsOnce.Do(func() {
		s.mu.Lock()
		s.buffering = true
		if s.sessionStarted != nil {
			s.queue.events = append(s.queue.events, *s.sessionStarted)
			s.sessionStarted = nil
		}
		s.mu.Unlock()
		s.events = make(chan Event)
		go s.pump()
	})
	return s.events
}

func (s *Session) pump() {
	defer close(s.events)
	drain(&s.mu, &s.queue, &s.finished, func(ev Event) { s.events <- ev })
}

// signal wakes both drain goroutines after the session finished.
func (s *Session) signal() {
	s.queue.signal()
	s.listenQueue.signal()
}

// deliver takes one event from the reader goroutine. It never blocks.
func (s *Session) deliver(ev Event) {
	switch p := ev.Payload.(type) {
	case SessionStarted:
		s.setInfo(p.Info)
	case SessionUpdated:
		s.setInfo(p.Info)
	default:
		s.startHandler(ev)
	}

	s.mu.Lock()
	if log := s.turnLogs[ev.TurnID]; log != nil {
		log.add(ev)
		if tc, ok := ev.Payload.(TurnCompleted); ok && (tc.Result.TurnID == "" || tc.Result.TurnID == ev.TurnID) {
			log.end()
			delete(s.turnLogs, ev.TurnID)
		}
	}
	if s.buffering {
		s.queue.push(ev)
	} else if ev.Type == EventTypeSessionStarted {
		s.sessionStarted = &ev
	}
	if s.listening {
		s.listenQueue.push(ev)
	}
	s.mu.Unlock()
}

// notifyListeners calls the Subscribe listeners with each queued event, in
// order, until the session ended and the queue is empty.
func (s *Session) notifyListeners() {
	drain(&s.mu, &s.listenQueue, &s.finished, func(ev Event) {
		s.listenersMu.Lock()
		listeners := s.listeners
		s.listenersMu.Unlock()
		for _, l := range listeners {
			func() {
				defer func() { _ = recover() }()
				l.fn(ev)
			}()
		}
	})
}

// Subscribe calls listener with every later session event. Listeners run
// in order on one goroutine per session, apart from the goroutine that
// reads the library's events, so a listener may call session methods; a
// slow listener delays only later listener calls of this session. A panic
// in a listener is ignored. Call the returned function to stop; an event
// already being delivered may still reach the listener. It is idempotent.
func (s *Session) Subscribe(listener func(Event)) (unsubscribe func()) {
	s.listenersMu.Lock()
	s.nextListener++
	id := s.nextListener
	s.listeners = append(slices.Clone(s.listeners), listenerEntry{id: id, fn: listener})
	s.listenersMu.Unlock()
	s.mu.Lock()
	if !s.listening {
		s.listening = true
		go s.notifyListeners()
	}
	s.mu.Unlock()
	return func() {
		s.listenersMu.Lock()
		s.listeners = slices.DeleteFunc(slices.Clone(s.listeners), func(x listenerEntry) bool { return x.id == id })
		s.listenersMu.Unlock()
	}
}

func (s *Session) setInfo(info SessionInfo) {
	s.mu.Lock()
	s.info = info
	s.infoReported = true
	s.mu.Unlock()
}

// finish marks the session ended. It runs on the reader goroutine.
func (s *Session) finish(errInfo *ErrorInfo) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.finished {
		return
	}
	s.finished = true
	if errInfo != nil {
		s.err = &Error{ErrorInfo: *errInfo}
	}
	for _, log := range s.turnLogs {
		log.end()
	}
	close(s.done)
	s.signal()
}

// ---------------------------------------------------------------- controls

// Fork copies the conversation into a new, independent session, cut after
// turn atTurn (a library or native turn ID) unless it is empty. cfg sets
// the new session; fields it leaves unset are this session's. Tools and
// handlers the options leave unset are this session's too.
func (s *Session) Fork(ctx context.Context, cfg Config, atTurn string, opts ...SessionOption) (*Session, error) {
	return s.client.startSession(ctx, MethodSessionFork, s.provider, func(cfg Config, handle string) any {
		return ForkParams{Session: s.handle, Config: cfg, AtTurn: atTurn, NewSession: handle}
	}, cfg, s.forkOptions(collectOptions(opts)))
}

// forkOptions fills the tools and handlers o leaves unset with this
// session's. The library gives a fork tool definitions only with their
// handlers, so the inherited tools are sent with the fork.
func (s *Session) forkOptions(o sessionOptions) sessionOptions {
	if !o.toolsSet {
		o.tools = s.opts.tools
	}
	h, parent := &o.handlers, s.opts.handlers
	if h.Permission == nil {
		h.Permission = parent.Permission
	}
	if h.UserInput == nil {
		h.UserInput = parent.UserInput
	}
	if h.Elicitation == nil {
		h.Elicitation = parent.Elicitation
	}
	if h.Native == nil {
		h.Native = parent.Native
	}
	return o
}

// marshalRaw encodes v as JSON; a nil v gives no value.
func marshalRaw(v any) (json.RawMessage, error) {
	if v == nil {
		return nil, nil
	}
	return json.Marshal(v)
}

// Close ends the session and waits until it ended. It is idempotent.
func (s *Session) Close() error {
	select {
	case <-s.done:
		return nil
	default:
	}
	err := s.client.call(context.Background(), MethodSessionClose, SessionParams{Session: s.handle}, nil)
	if err != nil && !errors.Is(err, ErrClosed) && !errors.Is(err, ErrSessionNotFound) {
		return err
	}
	// The session/closed notification, or the client closing, ends it.
	<-s.done
	return nil
}
