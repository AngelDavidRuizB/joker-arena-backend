// Package resilience implements the reliability tactics of Prototype 4 for the calls between
// microservices: a circuit breaker, a bulkhead (bounded concurrency per dependency) and
// bounded retries with jitter. It has no external dependencies.
//
// Why: without these tactics a slow dependency (bot-ai-ms, rooms-lobby-ms, liveops-rules-ms)
// makes every goroutine of the engine wait, and a dead dependency is retried forever. With
// them each dependency has its own budget, failures stop being retried once the breaker opens
// and the engine keeps serving games with its local fallback.
package resilience

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"time"
)

// ErrOpen is returned when the circuit breaker is open: the call is not attempted.
var ErrOpen = errors.New("circuit breaker open")

// ErrBulkheadFull is returned when this instance has no capacity left for the dependency.
var ErrBulkheadFull = errors.New("bulkhead full")

// State is the circuit breaker state.
type State int

const (
	// Closed lets calls through and counts failures.
	Closed State = iota
	// Open rejects calls until the cooldown expires.
	Open
	// HalfOpen lets a single trial call through to probe the dependency.
	HalfOpen
)

func (s State) String() string {
	switch s {
	case Open:
		return "open"
	case HalfOpen:
		return "half_open"
	default:
		return "closed"
	}
}

// Breaker is a consecutive-failure circuit breaker with a half-open probe.
type Breaker struct {
	mu           sync.Mutex
	failures     int
	threshold    int
	cooldown     time.Duration
	state        State
	openedAt     time.Time
	trips        atomic.Int64
	shortCircuit atomic.Int64
}

// NewBreaker creates a breaker that opens after `failures` consecutive errors and stays open
// for `cooldown`. threshold <= 0 disables the breaker (Allow always returns nil).
func NewBreaker(failures int, cooldown time.Duration) *Breaker {
	return &Breaker{threshold: failures, cooldown: cooldown}
}

// Allow reports whether a call may be attempted. When the cooldown of an open breaker has
// expired the breaker moves to half-open and lets one trial through.
func (b *Breaker) Allow() error {
	if b == nil || b.threshold <= 0 {
		return nil
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if b.state == Open {
		if time.Since(b.openedAt) < b.cooldown {
			b.shortCircuit.Add(1)
			return ErrOpen
		}
		b.state = HalfOpen
	}
	return nil
}

// Success closes the breaker and resets the failure count.
func (b *Breaker) Success() {
	if b == nil || b.threshold <= 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.failures, b.state = 0, Closed
}

// Failure records an error and opens the breaker when the threshold is reached (or
// immediately when the failing call was the half-open probe).
func (b *Breaker) Failure() {
	if b == nil || b.threshold <= 0 {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	b.failures++
	if b.state == HalfOpen || b.failures >= b.threshold {
		b.state, b.openedAt = Open, time.Now()
		b.trips.Add(1)
	}
}

// State returns the current state.
func (b *Breaker) State() State {
	if b == nil {
		return Closed
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	return b.state
}

// Trips returns how many times the breaker opened.
func (b *Breaker) Trips() int64 {
	if b == nil {
		return 0
	}
	return b.trips.Load()
}

// ShortCircuits returns how many calls were rejected without being attempted.
func (b *Breaker) ShortCircuits() int64 {
	if b == nil {
		return 0
	}
	return b.shortCircuit.Load()
}

// Bulkhead bounds how many calls to one dependency can be in flight at the same time.
type Bulkhead struct {
	sem chan struct{}
}

// NewBulkhead creates a bulkhead with `size` slots. size <= 0 disables it.
func NewBulkhead(size int) *Bulkhead {
	if size <= 0 {
		return &Bulkhead{}
	}
	return &Bulkhead{sem: make(chan struct{}, size)}
}

// TryAcquire takes a slot, waiting at most `wait`. It returns the release function.
func (b *Bulkhead) TryAcquire(ctx context.Context, wait time.Duration) (func(), error) {
	if b == nil || b.sem == nil {
		return func() {}, nil
	}
	select {
	case b.sem <- struct{}{}:
		return func() { <-b.sem }, nil
	default:
	}
	if wait <= 0 {
		return nil, ErrBulkheadFull
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case b.sem <- struct{}{}:
		return func() { <-b.sem }, nil
	case <-ctx.Done():
		return nil, ctx.Err()
	case <-timer.C:
		return nil, ErrBulkheadFull
	}
}

// Capacity returns the number of slots (0 means unlimited).
func (b *Bulkhead) Capacity() int {
	if b == nil || b.sem == nil {
		return 0
	}
	return cap(b.sem)
}

// InFlight returns how many slots are currently taken.
func (b *Bulkhead) InFlight() int {
	if b == nil || b.sem == nil {
		return 0
	}
	return len(b.sem)
}
