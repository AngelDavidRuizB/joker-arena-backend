// Package config reads the engine configuration from environment variables
// (names from section 0.4 of the team guide).
package config

import (
	"os"
	"strconv"
	"strings"
	"time"
)

// Config holds runtime configuration parameters for the Game Engine microservice.
type Config struct {
	Port            string
	StorageMode     string // "postgres" (default) or "memory" (tests / standalone)
	PostgresURL     string // never log it: contains the password
	RabbitMQURL     string // empty: events disabled (standalone)
	AuthJWKSURL     string
	LiveopsURL      string // empty: default ruleset only
	BotAIURL        string // empty: local bot strategy only
	RoomsLobbyURL   string
	AllowedOrigins  []string
	RoomIdleTimeout time.Duration // a match without clients for this long is closed as abandoned

	// Capacity limits (Prototype 4). Every in-memory queue of the engine is bounded:
	// rooms, WebSocket connections, per-client frames and the actor command queue.
	MaxActiveRooms    int           // 0 disables the limit (not recommended)
	MaxClientsPerRoom int           // spectators included
	MaxWSConnections  int           // concurrent WebSocket connections of this instance
	WSSendBuffer      int           // outbound frames buffered per connection
	RoomCmdTimeout    time.Duration // how long a handler waits to hand a command to the room actor
	EventQueueSize    int           // outbound event buffer (dropped when full)
	QueueMaxLength    int           // x-max-length of the consumed queue
	QueueMaxBytes     int64         // x-max-length-bytes of the consumed queue
	QueueType         string        // classic | quorum
}

func getenv(key, def string) string {
	if v := strings.TrimSpace(os.Getenv(key)); v != "" {
		return v
	}
	return def
}

// getint reads a positive integer; values <= 0 mean "disabled" for limits, so the default
// is returned when the variable is missing or invalid.
func getint(key string, def int) int {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return def
	}
	n, err := strconv.Atoi(raw)
	if err != nil || n < 0 {
		return def
	}
	return n
}

func getint64(key string, def int64) int64 {
	raw := strings.TrimSpace(os.Getenv(key))
	if raw == "" {
		return def
	}
	n, err := strconv.ParseInt(raw, 10, 64)
	if err != nil || n < 0 {
		return def
	}
	return n
}

// Load loads configuration from environment variables with sensible defaults.
func Load() *Config {
	mode := strings.ToLower(getenv("STORAGE_MODE", "postgres"))
	if mode != "memory" {
		mode = "postgres"
	}
	var origins []string
	for _, o := range strings.Split(os.Getenv("ALLOWED_ORIGINS"), ",") {
		if o = strings.TrimSpace(o); o != "" {
			origins = append(origins, o)
		}
	}
	idle, err := time.ParseDuration(getenv("ROOM_IDLE_TIMEOUT", "15m"))
	if err != nil || idle <= 0 {
		idle = 15 * time.Minute
	}
	cmdTimeout, err := time.ParseDuration(getenv("ROOM_CMD_TIMEOUT", "2s"))
	if err != nil || cmdTimeout <= 0 {
		cmdTimeout = 2 * time.Second
	}
	queueType := strings.ToLower(getenv("QUEUE_TYPE", "classic"))
	if queueType != "quorum" {
		queueType = "classic"
	}
	return &Config{
		Port:            getenv("PORT", "8081"),
		StorageMode:     mode,
		PostgresURL:     os.Getenv("POSTGRES_URL"),
		RabbitMQURL:     os.Getenv("RABBITMQ_URL"),
		AuthJWKSURL:     getenv("AUTH_JWKS_URL", "http://jokerarena-auth-identity-ms:8082/.well-known/jwks.json"),
		LiveopsURL:      os.Getenv("LIVEOPS_URL"),
		BotAIURL:        os.Getenv("BOT_AI_URL"),
		RoomsLobbyURL:   getenv("ROOMS_LOBBY_URL", "http://jokerarena-rooms-lobby-ms:8083"),
		AllowedOrigins:  origins,
		RoomIdleTimeout: idle,

		MaxActiveRooms:    getint("MAX_ACTIVE_ROOMS", 500),
		MaxClientsPerRoom: getint("MAX_CLIENTS_PER_ROOM", 8),
		MaxWSConnections:  getint("MAX_WS_CONNECTIONS", 2000),
		WSSendBuffer:      getint("WS_SEND_BUFFER", 64),
		RoomCmdTimeout:    cmdTimeout,
		EventQueueSize:    getint("EVENT_QUEUE_SIZE", 1024),
		QueueMaxLength:    getint("QUEUE_MAX_LENGTH", 50000),
		QueueMaxBytes:     getint64("QUEUE_MAX_BYTES", 64<<20),
		QueueType:         queueType,
	}
}

