package agent

import (
	"context"
	"sync"
)

// Provider is one provider the library offers, by key: a harness ("claude")
// or a named instance of one ("claude:work"). Get it with
// [Client.Provider]. All methods are safe for concurrent use.
type Provider struct {
	client *Client
	key    string

	mu sync.Mutex
	// buffering is set by the first Events call; only then are events
	// queued for it.
	buffering  bool
	finished   bool
	queue      eventQueue
	eventsOnce sync.Once
	events     chan Event
}

func newProvider(c *Client, key string) *Provider {
	return &Provider{client: c, key: key, queue: newEventQueue()}
}

// Key returns the provider's key, as given to WithProviders.
func (p *Provider) Key() string { return p.key }

// Info returns the harness and capabilities initialize reported, and false
// for a key the library does not offer.
func (p *Provider) Info() (ProviderInfo, bool) {
	for _, info := range p.client.Providers() {
		if info.Name == p.key {
			return info, true
		}
	}
	return ProviderInfo{}, false
}

// Start starts a new or resumed session. It returns once the harness is
// ready for input.
func (p *Provider) Start(ctx context.Context, cfg Config, opts ...SessionOption) (*Session, error) {
	return p.client.startSession(ctx, MethodSessionStart, p.key, func(cfg Config, handle string) any {
		return StartParams{Provider: p.key, Config: cfg, Session: handle}
	}, cfg, collectOptions(opts))
}

// Events returns the provider's events that belong to no session, such as
// AuthUpdated after a sign-in, from the first call on. The same channel is
// returned on every call; it is closed after the client closed and the
// last event was read. Events are queued without limit until read.
func (p *Provider) Events() <-chan Event {
	p.eventsOnce.Do(func() {
		p.mu.Lock()
		p.buffering = true
		p.mu.Unlock()
		p.events = make(chan Event)
		go func() {
			defer close(p.events)
			drain(&p.mu, &p.queue, &p.finished, func(ev Event) { p.events <- ev })
		}()
	})
	return p.events
}

// deliver takes one event from the reader goroutine. It never blocks.
func (p *Provider) deliver(ev Event) {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.buffering && !p.finished {
		p.queue.push(ev)
	}
}

// finish ends the event stream after the queued events.
func (p *Provider) finish() {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.finished = true
	p.queue.signal()
}
