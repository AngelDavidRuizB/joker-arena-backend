package resilience

import (
	"context"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestBreakerOpensAfterConsecutiveFailuresAndShortCircuits(t *testing.T) {
	b := NewBreaker(3, 20*time.Millisecond)
	for i := 0; i < 3; i++ {
		if err := b.Allow(); err != nil {
			t.Fatalf("call %d should be allowed: %v", i, err)
		}
		b.Failure()
	}
	if b.State() != Open {
		t.Fatalf("breaker should be open, got %s", b.State())
	}
	if err := b.Allow(); !errors.Is(err, ErrOpen) {
		t.Fatalf("open breaker must reject the call, got %v", err)
	}
	if b.ShortCircuits() != 1 || b.Trips() != 1 {
		t.Fatalf("unexpected counters: trips=%d short=%d", b.Trips(), b.ShortCircuits())
	}
	// After the cooldown the breaker lets one probe through (half-open).
	time.Sleep(25 * time.Millisecond)
	if err := b.Allow(); err != nil {
		t.Fatalf("half-open probe must be allowed: %v", err)
	}
	if b.State() != HalfOpen {
		t.Fatalf("expected half_open, got %s", b.State())
	}
	b.Success()
	if b.State() != Closed {
		t.Fatalf("success must close the breaker, got %s", b.State())
	}
}

func TestBulkheadRejectsWhenFull(t *testing.T) {
	b := NewBulkhead(1)
	release, err := b.TryAcquire(context.Background(), 0)
	if err != nil {
		t.Fatalf("first slot must be granted: %v", err)
	}
	if _, err := b.TryAcquire(context.Background(), 0); !errors.Is(err, ErrBulkheadFull) {
		t.Fatalf("second slot must be rejected, got %v", err)
	}
	if b.InFlight() != 1 || b.Capacity() != 1 {
		t.Fatalf("unexpected bulkhead state: %+v", b)
	}
	release()
	if _, err := b.TryAcquire(context.Background(), 0); err != nil {
		t.Fatalf("slot must be reusable after release: %v", err)
	}
}

func TestGuardRetriesWithJitterAndCountsSuccess(t *testing.T) {
	var calls atomic.Int32
	g := New(Options{Name: "dep", Failures: 5, Cooldown: time.Second, Retries: 2, RetryBase: time.Millisecond, Concurrency: 4})
	err := g.Do(context.Background(), func(context.Context) error {
		if calls.Add(1) < 2 {
			return errors.New("transient")
		}
		return nil
	})
	if err != nil {
		t.Fatalf("second attempt must succeed: %v", err)
	}
	if calls.Load() != 2 {
		t.Fatalf("expected 2 attempts, got %d", calls.Load())
	}
	if snap := g.Snapshot(); snap.State != "closed" || snap.Name != "dep" || snap.Capacity != 4 {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}
}

func TestGuardStopsCallingAnOpenBreaker(t *testing.T) {
	var calls atomic.Int32
	g := New(Options{Name: "dep", Failures: 2, Cooldown: time.Minute, Retries: 0, Concurrency: 2})
	failing := func(context.Context) error { calls.Add(1); return errors.New("down") }

	if err := g.Do(context.Background(), failing); err == nil {
		t.Fatal("first call must fail")
	}
	if err := g.Do(context.Background(), failing); err == nil {
		t.Fatal("second call must fail")
	}
	if err := g.Do(context.Background(), failing); !errors.Is(err, ErrOpen) {
		t.Fatalf("third call must be short-circuited, got %v", err)
	}
	if calls.Load() != 2 {
		t.Fatalf("the open breaker must not call the dependency, calls=%d", calls.Load())
	}
}

// The guard must not leak bulkhead slots even when the function panics or times out.
func TestGuardReleasesTheSlotOnTimeout(t *testing.T) {
	g := New(Options{Name: "slow", Failures: 1, Cooldown: time.Millisecond, Timeout: 10 * time.Millisecond, Concurrency: 1})
	var wg sync.WaitGroup
	wg.Add(1)
	go func() {
		defer wg.Done()
		_ = g.Do(context.Background(), func(ctx context.Context) error {
			<-ctx.Done()
			return ctx.Err()
		})
	}()
	wg.Wait()
	if got := g.Snapshot().InFlight; got != 0 {
		t.Fatalf("bulkhead slot was not released: in_flight=%d", got)
	}
}
