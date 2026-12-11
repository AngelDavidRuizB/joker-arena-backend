package handlers

import (
	"fmt"
	"net/http"
	"strings"
)

// HandleMetrics exposes the engine counters in the Prometheus text exposition format, so an
// external monitoring stack can scrape them without knowing anything about the game
// (interoperability scenario of Prototype 4). No external library is needed.
func (h *Handler) HandleMetrics(w http.ResponseWriter, _ *http.Request) {
	var b strings.Builder

	gauge := func(name, help string, value float64) {
		fmt.Fprintf(&b, "# HELP %s %s\n# TYPE %s gauge\n%s %g\n", name, help, name, name, value)
	}
	counter := func(name, help string, value float64) {
		fmt.Fprintf(&b, "# HELP %s %s\n# TYPE %s counter\n%s %g\n", name, help, name, name, value)
	}

	if h.d.Rooms != nil {
		st := h.d.Rooms.Stats()
		gauge("jokerarena_engine_active_rooms", "Salas con sesión activa en memoria.", float64(st.ActiveRooms))
		gauge("jokerarena_engine_max_rooms", "Cota configurada de salas activas (0 = sin cota).", float64(st.MaxRooms))
		gauge("jokerarena_engine_ws_clients", "Clientes WebSocket conectados a las salas.", float64(st.Clients))
		gauge("jokerarena_engine_max_clients_per_room", "Cota de conexiones por sala.", float64(st.MaxClientsPerRoom))
		counter("jokerarena_engine_room_capacity_rejections_total",
			"Salas rechazadas por alcanzar el límite de capacidad.", float64(st.RejectedRooms))
	}
	gauge("jokerarena_engine_ws_connections", "Conexiones WebSocket abiertas en esta instancia.",
		float64(h.wsActive.Load()))
	gauge("jokerarena_engine_max_ws_connections", "Cota de conexiones WebSocket de esta instancia.",
		float64(h.d.MaxWSConnections))
	counter("jokerarena_engine_ws_capacity_rejections_total",
		"Conexiones rechazadas por alcanzar el límite de WebSocket.", float64(h.wsReject.Load()))

	if h.d.EventStats != nil {
		pub, drop := h.d.EventStats()
		counter("jokerarena_engine_events_published_total", "Eventos de dominio publicados en el bus.", float64(pub))
		counter("jokerarena_engine_events_dropped_total",
			"Eventos descartados por cola de salida llena (backpressure).", float64(drop))
	}
	if h.d.Rules != nil {
		gauge("jokerarena_engine_ruleset_version", "Versión del ruleset de LiveOps en vigor.",
			float64(h.d.Rules().Version))
	}

	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(b.String()))
}
