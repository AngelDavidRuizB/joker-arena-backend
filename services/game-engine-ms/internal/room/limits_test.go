package room

import (
	"errors"
	"testing"
	"time"
)

// Prototype 4: the engine must refuse new sessions instead of growing without limit.
func TestManagerRefusesRoomsBeyondCapacity(t *testing.T) {
	m := NewManagerWithLimit(nil, 2)
	defer m.Close()

	if _, err := m.TryCreate(Options{Code: "JKR-AAAA", Host: PlayerInfo{ID: "p1", Alias: "A"}}); err != nil {
		t.Fatalf("first room must be accepted: %v", err)
	}
	if _, err := m.TryCreate(Options{Code: "JKR-BBBB", Host: PlayerInfo{ID: "p2", Alias: "B"}}); err != nil {
		t.Fatalf("second room must be accepted: %v", err)
	}
	if _, err := m.TryCreate(Options{Code: "JKR-CCCC", Host: PlayerInfo{ID: "p3", Alias: "C"}}); !errors.Is(err, ErrCapacityReached) {
		t.Fatalf("third room must be rejected with ErrCapacityReached, got %v", err)
	}
	// A reconnect to a live room is never rejected by the capacity limit.
	if _, err := m.TryCreate(Options{Code: "jkr-aaaa", Host: PlayerInfo{ID: "p1", Alias: "A"}}); err != nil {
		t.Fatalf("reconnect must reuse the live session: %v", err)
	}
	st := m.Stats()
	if st.ActiveRooms != 2 || st.MaxRooms != 2 || st.RejectedRooms != 1 {
		t.Fatalf("unexpected stats: %+v", st)
	}
}

// A room with no limit (standalone tests) keeps accepting sessions.
func TestManagerWithoutLimitAcceptsEveryRoom(t *testing.T) {
	m := NewManager(nil)
	defer m.Close()
	for _, code := range []string{"JKR-AAA1", "JKR-AAA2", "JKR-AAA3"} {
		if _, err := m.TryCreate(Options{Code: code, Host: PlayerInfo{ID: code}}); err != nil {
			t.Fatalf("room %s: %v", code, err)
		}
	}
}

// The actor wait is bounded: a full command queue must return false instead of hanging the
// caller (the WebSocket read loop) forever.
func TestSubmitTimesOutWhenTheActorQueueIsFull(t *testing.T) {
	r := &Room{
		opts:    Options{Code: "JKR-TEST", CmdTimeout: 50 * time.Millisecond},
		cmds:    make(chan command, 1),
		done:    make(chan struct{}),
		clients: map[*Client]struct{}{},
	}
	r.cmds <- command{kind: cmdResend} // fills the buffer; no actor is running

	start := time.Now()
	if r.Resend(NewClient("p1")) {
		t.Fatal("submit must fail when the actor does not accept the command in time")
	}
	if elapsed := time.Since(start); elapsed < 40*time.Millisecond {
		t.Fatalf("submit returned before the timeout: %s", elapsed)
	}
}
