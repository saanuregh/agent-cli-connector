package agent

import (
	"context"
	"errors"
	"iter"
	"sync"
	"time"
)

// Send submits input. When the session is idle a new turn starts; when a
// turn runs, Input.Delivery decides whether the input is queued, steered
// into it, or interrupts it. Input.TurnID names the turn; when it is empty
// the binding picks a UUID.
func (s *Session) Send(ctx context.Context, in Input) (*Turn, error) {
	id := in.TurnID
	if id == "" {
		id = newUUID()
	}
	log := &turnLog{}
	s.mu.Lock()
	if s.finished {
		log.end()
	} else {
		s.turnLogs[id] = log
	}
	s.mu.Unlock()
	if err := s.client.call(ctx, MethodSessionSend, SendParams{Session: s.handle, Input: in, TurnID: id}, nil); err != nil {
		s.dropTurnLog(id)
		return nil, err
	}
	t := &Turn{id: id, session: s, log: log, done: make(chan struct{})}
	go t.await()
	return t, nil
}

func (s *Session) dropTurnLog(id string) {
	s.mu.Lock()
	delete(s.turnLogs, id)
	s.mu.Unlock()
}

// interruptTimeout bounds the calls made after a context ended: the
// interrupt Run sends, and the no-wait call of Session.Wait.
const interruptTimeout = 10 * time.Second

// Run sends input and waits for its turn to end. A turn that ran returns
// its result without an error, also when it failed or was interrupted;
// TurnResult.Err reports those. When ctx ends first, as at its deadline,
// the turn is interrupted and ctx's error returned.
func (s *Session) Run(ctx context.Context, in Input) (*TurnResult, error) {
	t, err := s.Send(ctx, in)
	if err != nil {
		return nil, err
	}
	res, err := t.Wait(ctx)
	if err != nil && ctx.Err() != nil {
		stop, cancel := context.WithTimeout(context.Background(), interruptTimeout)
		defer cancel()
		_ = t.Interrupt(stop)
	}
	return res, err
}

// Wait waits for turn turnID to end; it never interrupts the turn.
// Turn.Wait is the usual way. A turn that ran returns its result without
// an error, also when it failed or was interrupted; input that never ran
// returns an error, such as ErrCancelled.
//
// A context whose deadline passed does not wait: it returns the result of
// a turn that already ended, else the context's error.
func (s *Session) Wait(ctx context.Context, turnID string) (*TurnResult, error) {
	params := WaitParams{Session: s.handle, TurnID: turnID}
	call := ctx
	if errors.Is(ctx.Err(), context.DeadlineExceeded) {
		noWait := int64(0)
		params.TimeoutMs = &noWait
		var cancel context.CancelFunc
		call, cancel = context.WithTimeout(context.WithoutCancel(ctx), interruptTimeout)
		defer cancel()
	}
	var res TurnResult
	if err := s.client.call(call, MethodSessionWait, params, &res); err != nil {
		if errors.Is(err, ErrTimeout) && ctx.Err() != nil {
			return nil, ctx.Err()
		}
		return nil, err
	}
	return &res, nil
}

// Err returns an *Error for a turn that failed or was interrupted, with
// the details of TurnResult.Error, and nil for a completed turn or a nil
// result.
func (r *TurnResult) Err() error {
	if r == nil || r.Status == TurnStatusCompleted || r.Status == "" {
		return nil
	}
	info := ErrorInfo{Kind: ErrorKindTurnFailed, Message: "turn failed"}
	if r.Status == TurnStatusInterrupted {
		info = ErrorInfo{Kind: ErrorKindInterrupted, Message: "turn interrupted"}
	}
	if r.Error != nil {
		info = *r.Error
	}
	return &Error{ErrorInfo: info}
}

// Turn is input submitted with Send and the turn it runs as.
type Turn struct {
	id      string
	session *Session
	log     *turnLog

	done   chan struct{}
	result *TurnResult
	err    error
}

// ID returns the turn ID, as in TurnResult.TurnID and EventMeta.TurnID.
func (t *Turn) ID() string { return t.id }

// Done is closed after the turn ended.
func (t *Turn) Done() <-chan struct{} { return t.done }

func (t *Turn) await() {
	t.result, t.err = t.session.Wait(t.session.client.ctx, t.id)
	if t.result == nil {
		// A turn that never ran produces no turn_completed event.
		t.log.end()
		t.session.dropTurnLog(t.id)
	}
	close(t.done)
}

// Wait waits for the turn to end; it never interrupts the turn. When ctx
// ends first it returns ctx's error and the turn keeps running. A turn
// that ran returns its result without an error, also when it failed or was
// interrupted (see TurnResult.Err); input that never ran returns only an
// error, such as ErrCancelled.
func (t *Turn) Wait(ctx context.Context) (*TurnResult, error) {
	// A turn that already ended wins over a context that already ended.
	select {
	case <-t.done:
		return t.result, t.err
	default:
	}
	select {
	case <-t.done:
		return t.result, t.err
	case <-ctx.Done():
		return nil, ctx.Err()
	}
}

// Interrupt drops the turn when it is queued, and interrupts it when it
// runs. A turn that already ended is not an error.
func (t *Turn) Interrupt(ctx context.Context) error {
	return t.session.Interrupt(ctx, t.id)
}

// Events yields the turn's events, from its first to its TurnCompleted.
// Every event also goes to Session.Events.
func (t *Turn) Events() iter.Seq[Event] {
	return func(yield func(Event) bool) {
		l := t.log
		for i := 0; ; {
			l.mu.Lock()
			if i < len(l.events) {
				ev := l.events[i]
				i++
				l.mu.Unlock()
				if !yield(ev) {
					return
				}
				continue
			}
			if l.ended {
				l.mu.Unlock()
				return
			}
			if l.notify == nil {
				l.notify = make(chan struct{})
			}
			ch := l.notify
			l.mu.Unlock()
			<-ch
		}
	}
}

// turnLog is the events of one turn, guarded by mu. notify exists only
// while a reader waits.
type turnLog struct {
	mu     sync.Mutex
	events []Event
	notify chan struct{}
	ended  bool
}

func (l *turnLog) add(ev Event) {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.ended {
		return
	}
	l.events = append(l.events, ev)
	l.wake()
}

// wake releases waiting readers. The caller holds mu.
func (l *turnLog) wake() {
	if l.notify != nil {
		close(l.notify)
		l.notify = nil
	}
}

// end marks the log complete; later events are not added.
func (l *turnLog) end() {
	l.mu.Lock()
	defer l.mu.Unlock()
	if l.ended {
		return
	}
	l.ended = true
	l.wake()
}
