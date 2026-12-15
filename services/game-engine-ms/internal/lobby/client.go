// Package lobby queries rooms-lobby-ms for the room a WebSocket wants to join.
package lobby

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/url"
	"strings"
	"time"

	"game-engine-ms/internal/resilience"
)

// ErrNotFound means the lobby does not know the room.
var ErrNotFound = errors.New("room not found")

// Player is a participant registered in the lobby.
type Player struct {
	PlayerID string `json:"player_id"`
	Alias    string `json:"alias"`
}

// Room is the lobby's view of a room (GET /rooms/{code}).
type Room struct {
	RoomCode    string   `json:"room_code"`
	Mode        string   `json:"mode"` // bot | pvp
	Difficulty  string   `json:"difficulty"`
	TargetScore int      `json:"target_score"`
	Status      string   `json:"status"` // open | in_progress | closed
	CreatedBy   string   `json:"created_by"`
	Players     []Player `json:"players"`
}

// HostAlias returns the alias of the creator, if listed.
func (r Room) HostAlias() string {
	for _, p := range r.Players {
		if p.PlayerID == r.CreatedBy {
			return p.Alias
		}
	}
	return ""
}

// Client calls rooms-lobby-ms.
type Client struct {
	base  string
	http  *http.Client
	guard *resilience.Guard
}

// NewClient creates a client with the default resilience budget: 3 s timeout, one retry,
// breaker after 5 consecutive failures and a bulkhead of 128 concurrent lookups.
func NewClient(base string) *Client {
	return NewClientWithGuard(base, resilience.New(resilience.Options{
		Name: "rooms-lobby-ms", Failures: 5, Cooldown: 10 * time.Second,
		Timeout: 3 * time.Second, Retries: 1, RetryBase: 100 * time.Millisecond, Concurrency: 128,
	}))
}

// NewClientWithGuard creates a client with an explicit guard (tests and metrics).
func NewClientWithGuard(base string, g *resilience.Guard) *Client {
	return &Client{base: strings.TrimRight(base, "/"), http: &http.Client{Timeout: 3 * time.Second}, guard: g}
}

// Guard exposes the guard so the engine can publish its state in /metrics.
func (c *Client) Guard() *resilience.Guard { return c.guard }

// GetRoom fetches GET /rooms/{code}. A 404 is a valid answer (not a dependency failure) and
// does not open the circuit breaker.
func (c *Client) GetRoom(ctx context.Context, code string) (*Room, error) {
	var (
		room     Room
		notFound bool
	)
	err := c.guard.Do(ctx, func(cctx context.Context) error {
		notFound = false
		req, err := http.NewRequestWithContext(cctx, http.MethodGet, c.base+"/rooms/"+url.PathEscape(code), nil)
		if err != nil {
			return err
		}
		resp, err := c.http.Do(req)
		if err != nil {
			return fmt.Errorf("rooms-lobby-ms unavailable: %w", err)
		}
		defer resp.Body.Close()
		switch resp.StatusCode {
		case http.StatusOK:
		case http.StatusNotFound:
			notFound = true
			return nil
		default:
			return fmt.Errorf("rooms-lobby-ms answered %d", resp.StatusCode)
		}
		if err := json.NewDecoder(resp.Body).Decode(&room); err != nil {
			return fmt.Errorf("invalid lobby response: %w", err)
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	if notFound {
		return nil, ErrNotFound
	}
	return &room, nil
}
