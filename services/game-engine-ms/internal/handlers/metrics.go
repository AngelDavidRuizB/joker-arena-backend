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

	// Circuit breakers and bulkheads of the outgoing calls (reliability scenario 4).
	if h.d.Guards != nil {
		fmt.Fprintf(&b, "# HELP jokerarena_engine_circuit_breaker_state Estado del breaker (0 cerrado, 1 medio abierto, 2 abierto).\n")
		fmt.Fprintf(&b, "# TYPE jokerarena_engine_circuit_breaker_state gauge\n")
		fmt.Fprintf(&b, "# HELP jokerarena_engine_circuit_breaker_trips_total Veces que el breaker se abrió.\n")
		fmt.Fprintf(&b, "# TYPE jokerarena_engine_circuit_breaker_trips_total counter\n")
		fmt.Fprintf(&b, "# HELP jokerarena_engine_circuit_breaker_short_circuits_total Llamadas rechazadas con el breaker abierto.\n")
		fmt.Fprintf(&b, "# TYPE jokerarena_engine_circuit_breaker_short_circuits_total counter\n")
		fmt.Fprintf(&b, "# HELP jokerarena_engine_bulkhead_in_flight Llamadas en curso hacia la dependencia.\n")
		fmt.Fprintf(&b, "# TYPE jokerarena_engine_bulkhead_in_flight gauge\n")
		fmt.Fprintf(&b, "# HELP jokerarena_engine_bulkhead_capacity Cupos del bulkhead de la dependencia.\n")
		fmt.Fprintf(&b, "# TYPE jokerarena_engine_bulkhead_capacity gauge\n")
		for _, g := range h.d.Guards() {
			state := 0
			switch g.State {
			case "half_open":
				state = 1
			case "open":
				state = 2
			}
			fmt.Fprintf(&b, "jokerarena_engine_circuit_breaker_state{dependency=%q} %d\n", g.Name, state)
			fmt.Fprintf(&b, "jokerarena_engine_circuit_breaker_trips_total{dependency=%q} %d\n", g.Name, g.Trips)
			fmt.Fprintf(&b, "jokerarena_engine_circuit_breaker_short_circuits_total{dependency=%q} %d\n", g.Name, g.ShortCircuits)
			fmt.Fprintf(&b, "jokerarena_engine_bulkhead_in_flight{dependency=%q} %d\n", g.Name, g.InFlight)
			fmt.Fprintf(&b, "jokerarena_engine_bulkhead_capacity{dependency=%q} %d\n", g.Name, g.Capacity)
		}
	}

	w.Header().Set("Content-Type", "text/plain; version=0.0.4; charset=utf-8")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write([]byte(b.String()))
}
