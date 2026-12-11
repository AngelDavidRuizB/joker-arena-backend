// Package botclient calls bot-ai-ms (POST /bot/decide).
package botclient

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"

	"game-engine-ms/internal/resilience"
	"game-engine-ms/internal/room"
)

// Client is a room.BotDecider backed by bot-ai-ms.
type Client struct {
	url   string
	http  *http.Client
	guard *resilience.Guard
}

// New creates a client for the given base URL with the default resilience budget:
// short timeout, one retry, breaker after 5 consecutive failures and a bulkhead of 64 calls.
func New(base string) *Client {
	return NewWithGuard(base, resilience.New(resilience.Options{
		Name: "bot-ai-ms", Failures: 5, Cooldown: 5 * time.Second,
		Timeout: 800 * time.Millisecond, Retries: 1, RetryBase: 50 * time.Millisecond, Concurrency: 64,
	}))
}

// NewWithGuard creates a client with an explicit guard (tests and metrics).
func NewWithGuard(base string, g *resilience.Guard) *Client {
	return &Client{url: strings.TrimRight(base, "/") + "/bot/decide", http: &http.Client{Timeout: 3 * time.Second}, guard: g}
}

// Guard exposes the guard so the engine can publish its state in /metrics.
func (c *Client) Guard() *resilience.Guard { return c.guard }

type card struct {
	Rank string `json:"rank"`
	Suit string `json:"suit"`
}

type request struct {
	Hand         []card `json:"hand"`
	HandsLeft    int    `json:"hands_left"`
	DiscardsLeft int    `json:"discards_left"`
	TargetScore  int    `json:"target_score"`
	CurrentScore int    `json:"current_score"`
	Difficulty   string `json:"difficulty"`
	Ruleset      any    `json:"ruleset"`
}

type response struct {
	Action      string `json:"action"`
	CardIndices []int  `json:"card_indices"`
}

// Decide implements room.BotDecider. The caller sets the timeout through ctx; the guard adds
// the bulkhead, the circuit breaker and one bounded retry with jitter.
func (c *Client) Decide(ctx context.Context, req room.BotRequest) (string, []int, error) {
	body := request{
		HandsLeft: req.HandsLeft, DiscardsLeft: req.DiscardsLeft, TargetScore: req.TargetScore,
		CurrentScore: req.CurrentScore, Difficulty: req.Difficulty, Ruleset: req.Ruleset,
	}
	if body.Difficulty == "" {
		body.Difficulty = "normal"
	}
	for _, cd := range req.Hand {
		body.Hand = append(body.Hand, card{Rank: cd.Rank, Suit: cd.Suit})
	}
	raw, err := json.Marshal(body)
	if err != nil {
		return "", nil, err
	}
	var out response
	err = c.guard.Do(ctx, func(cctx context.Context) error {
		httpReq, err := http.NewRequestWithContext(cctx, http.MethodPost, c.url, bytes.NewReader(raw))
		if err != nil {
			return err
		}
		httpReq.Header.Set("Content-Type", "application/json")
		resp, err := c.http.Do(httpReq)
		if err != nil {
			return err
		}
		defer resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			return fmt.Errorf("bot-ai-ms answered %d", resp.StatusCode)
		}
		if err := json.NewDecoder(resp.Body).Decode(&out); err != nil {
			return fmt.Errorf("invalid bot-ai response: %w", err)
		}
		return nil
	})
	if err != nil {
		return "", nil, err
	}
	return out.Action, out.CardIndices, nil
}
