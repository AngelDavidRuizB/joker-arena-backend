package handlers

import (
	"context"
	"net/http"
	"time"
)

// HandleReady implements readiness, the probe the load balancer and the service discovery
// use to decide whether an instance may receive traffic.
//
// Difference with /health (liveness): /ready answers 503 when the instance cannot take new
// work (database required and down, rooms at capacity, WebSocket connections exhausted).
// /health keeps answering 200 while the engine is degraded, because a running match must not
// be killed by the orchestrator.
func (h *Handler) HandleReady(w http.ResponseWriter, r *http.Request) {
	ctx, cancel := context.WithTimeout(r.Context(), time.Second)
	defer cancel()

	deps := map[string]string{"postgres": "ok", "rabbitmq": "ok"}
	reasons := []string{}

	if h.d.Repo != nil && h.d.Repo.Mode() != "memory" {
		if err := h.d.Repo.Ping(ctx); err != nil {
			deps["postgres"] = "down"
			reasons = append(reasons, "postgres_down")
		}
	} else {
		deps["postgres"] = "not-used"
	}
	// The broker is not critical for readiness: without it the engine keeps playing (events
	// are dropped with a counter), so it is reported as degraded but does not fail the probe.
	if h.d.BrokerUp == nil {
		deps["rabbitmq"] = "not-used"
	} else if !h.d.BrokerUp() {
		deps["rabbitmq"] = "degraded"
	}

	limits := map[string]int{}
	if h.d.Rooms != nil {
		st := h.d.Rooms.Stats()
		limits["max_rooms"], limits["active_rooms"] = st.MaxRooms, st.ActiveRooms
		limits["max_clients_per_room"] = st.MaxClientsPerRoom
		if st.MaxRooms > 0 && st.ActiveRooms >= st.MaxRooms {
			reasons = append(reasons, "room_capacity_reached")
		}
	}
	if max := h.d.MaxWSConnections; max > 0 {
		limits["max_ws_connections"] = max
		limits["ws_connections"] = int(h.wsActive.Load())
		if int(h.wsActive.Load()) >= max {
			reasons = append(reasons, "ws_capacity_reached")
		}
	}

	status, code := "ready", http.StatusOK
	if len(reasons) > 0 {
		status, code = "not_ready", http.StatusServiceUnavailable
		w.Header().Set("Retry-After", "5")
	}
	WriteJSON(w, code, map[string]any{
		"status": status, "service": "game-engine-ms", "deps": deps, "limits": limits, "reasons": reasons,
	})
}
