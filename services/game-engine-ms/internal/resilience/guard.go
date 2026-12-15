package resilience

import (
	"context"
	"errors"
	"math/rand"
	"time"
)

// maxBackoff caps the retry delay.
const maxBackoff = 2 * time.Second

// Options configures the guard of one dependency.
type Options struct {
	Name        string
	Failures    int           // consecutive failures that open the breaker (0 = disabled)
	Cooldown    time.Duration // how long the breaker stays open before the half-open probe
	Timeout     time.Duration // timeout of each attempt (0 = rely on the caller's context)
	Retries     int           // extra attempts after the first one
	RetryBase   time.Duration // base backoff: doubles per attempt, with full jitter
	Concurrency int           // bulkhead slots (0 = unlimited)
}

// Snapshot is the observable state of a guard, exported in the metrics endpoint.
type Snapshot struct {
	Name          string `json:"name"`
	State         string `json:"state"`
	Trips         int64  `json:"trips"`
	ShortCircuits int64  `json:"short_circuits"`
	InFlight      int    `json:"in_flight"`
	Capacity      int    `json:"capacity"`
}

// Guard applies bulkhead + circuit breaker + bounded retries to the calls of one dependency.
type Guard struct {
	name     string
	breaker  *Breaker
	bulkhead *Bulkhead
	timeout  time.Duration
	retries  int
	base     time.Duration
}

// New builds a guard from its options.
func New(o Options) *Guard {
	return &Guard{
		name:     o.Name,
		breaker:  NewBreaker(o.Failures, o.Cooldown),
		bulkhead: NewBulkhead(o.Concurrency),
		timeout:  o.Timeout,
		retries:  max(o.Retries, 0),
		base:     o.RetryBase,
	}
}

// Name returns the dependency name.
func (g *Guard) Name() string { return g.name }

// Do runs fn under the guard. It returns ErrOpen when the breaker is open, ErrBulkheadFull
// when this instance has no capacity for the dependency, or the last error of fn.
func (g *Guard) Do(ctx context.Context, fn func(context.Context) error) error {
	if g == nil {
		return fn(ctx)
	}
	var err error
	for attempt := 0; attempt <= g.retries; attempt++ {
		err = g.attempt(ctx, fn)
		if err == nil {
			return nil
		}
		// These are decisions of this instance, not dependency failures: do not retry.
		if errors.Is(err, ErrOpen) || errors.Is(err, ErrBulkheadFull) || errors.Is(err, context.Canceled) {
			return err
		}
		if attempt < g.retries {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case <-time.After(backoff(g.base, attempt)):
			}
		}
	}
	return err
}

// attempt performs one call: breaker check, bulkhead slot, timeout and outcome accounting.
func (g *Guard) attempt(ctx context.Context, fn func(context.Context) error) error {
	if err := g.breaker.Allow(); err != nil {
		return err
	}
	release, err := g.bulkhead.TryAcquire(ctx, g.timeout)
	if err != nil {
		return err
	}
	defer release()

	cctx := ctx
	if g.timeout > 0 {
		var cancel context.CancelFunc
		cctx, cancel = context.WithTimeout(ctx, g.timeout)
		defer cancel()
	}
	err = fn(cctx)
	if err != nil && !errors.Is(err, context.Canceled) {
		g.breaker.Failure()
	} else {
		g.breaker.Success()
	}
	return err
}

// Snapshot returns the current state of the guard.
func (g *Guard) Snapshot() Snapshot {
	if g == nil {
		return Snapshot{}
	}
	return Snapshot{
		Name:          g.name,
		State:         g.breaker.State().String(),
		Trips:         g.breaker.Trips(),
		ShortCircuits: g.breaker.ShortCircuits(),
		InFlight:      g.bulkhead.InFlight(),
		Capacity:      g.bulkhead.Capacity(),
	}
}

// backoff returns a full-jitter delay for the given attempt.
func backoff(base time.Duration, attempt int) time.Duration {
	if base <= 0 {
		return 0
	}
	d := base << attempt
	if d > maxBackoff || d <= 0 {
		d = maxBackoff
	}
	half := d / 2
	if half <= 0 {
		return d
	}
	return half + time.Duration(rand.Int63n(int64(half)+1))
}
