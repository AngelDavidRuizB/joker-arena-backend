package handlers

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"game-engine-ms/internal/db"
	"game-engine-ms/internal/resilience"
	"game-engine-ms/internal/room"
)

// failingRepo simulates a PostgreSQL that does not answer, which is the only dependency
// that makes the engine "not ready" (without the broker it still plays).
type failingRepo struct{ db.Repository }

func (failingRepo) Ping(context.Context) error { return errors.New("postgres down") }
func (failingRepo) Mode() string               { return "postgres" }

func readyHandler(t *testing.T, repo db.Repository, mgr *room.Manager) http.Handler {
	t.Helper()
	return NewRouter(Deps{
		Repo:             repo,
		Rooms:            mgr,
		BrokerUp:         func() bool { return true },
		MaxWSConnections: 10,
		WSSendBuffer:     8,
		EventStats:       func() (int64, int64) { return 7, 1 },
		Guards: func() []resilience.Snapshot {
			return []resilience.Snapshot{{Name: "bot-ai-ms", State: "open", Trips: 2, Capacity: 4}}
		},
	})
}

func TestReadyIs200WhenHealthy(t *testing.T) {
	mem := db.NewMemory()
	mgr := room.NewManagerWithLimit(mem, 2)
	defer mgr.Close()

	rec := httptest.NewRecorder()
	readyHandler(t, mem, mgr).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/ready", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), `"status":"ready"`) {
		t.Fatalf("unexpected body: %s", rec.Body.String())
	}
}

// With the engine full, readiness must fail so the load balancer stops sending new sessions.
func TestReadyIs503WhenTheEngineIsAtCapacity(t *testing.T) {
	mem := db.NewMemory()
	mgr := room.NewManagerWithLimit(mem, 1)
	defer mgr.Close()
	if _, err := mgr.TryCreate(room.Options{Code: "JKR-AAAA", Host: room.PlayerInfo{ID: "p1", Alias: "A"}}); err != nil {
		t.Fatal(err)
	}

	rec := httptest.NewRecorder()
	readyHandler(t, mem, mgr).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/ready", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 at capacity, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatal("a 503 must carry Retry-After")
	}
	if !strings.Contains(rec.Body.String(), "room_capacity_reached") {
		t.Fatalf("unexpected body: %s", rec.Body.String())
	}
}

// A dead database makes the instance unsuitable for traffic, even though /health keeps 200.
func TestReadyIs503WhenTheDatabaseIsDown(t *testing.T) {
	mgr := room.NewManagerWithLimit(nil, 2)
	defer mgr.Close()

	rec := httptest.NewRecorder()
	readyHandler(t, failingRepo{}, mgr).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/ready", nil))
	if rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 without PostgreSQL, got %d (%s)", rec.Code, rec.Body.String())
	}
	if !strings.Contains(rec.Body.String(), "postgres_down") {
		t.Fatalf("unexpected body: %s", rec.Body.String())
	}
}

// The metrics endpoint exposes the bounded resources and the circuit breakers so an external
// monitoring stack (Prometheus) can read them.
func TestMetricsExposesLimitsAndBreakers(t *testing.T) {
	mem := db.NewMemory()
	mgr := room.NewManagerWithLimit(mem, 3)
	defer mgr.Close()

	rec := httptest.NewRecorder()
	readyHandler(t, mem, mgr).ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/metrics", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
	if ct := rec.Header().Get("Content-Type"); !strings.HasPrefix(ct, "text/plain") {
		t.Fatalf("unexpected content type: %s", ct)
	}
	body := rec.Body.String()
	for _, want := range []string{
		"jokerarena_engine_active_rooms 0",
		"jokerarena_engine_max_rooms 3",
		`jokerarena_engine_circuit_breaker_state{dependency="bot-ai-ms"} 2`,
		"jokerarena_engine_events_dropped_total 1",
	} {
		if !strings.Contains(body, want) {
			t.Fatalf("missing %q in metrics:\n%s", want, body)
		}
	}
}

// The default guard values are only used when /ready runs without a manager (standalone),
// so the handler must not panic on a nil Rooms (defensive check for tests and tools).
func TestReadyWithoutManagerDoesNotPanic(t *testing.T) {
	handler := NewRouter(Deps{Repo: db.NewMemory()})
	rec := httptest.NewRecorder()
	handler.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/ready", nil))
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rec.Code)
	}
}
