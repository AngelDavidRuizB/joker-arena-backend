package main

import (
	"context"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"game-engine-ms/internal/auth"
	"game-engine-ms/internal/botclient"
	"game-engine-ms/internal/config"
	"game-engine-ms/internal/db"
	"game-engine-ms/internal/events"
	"game-engine-ms/internal/handlers"
	"game-engine-ms/internal/lobby"
	"game-engine-ms/internal/resilience"
	"game-engine-ms/internal/room"
	"game-engine-ms/internal/ruleset"
)

func main() {
	cfg := config.Load()
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Storage: game schema in PostgreSQL (memory only for local tests).
	var repo db.Repository
	if cfg.StorageMode == "memory" {
		log.Printf("[WARN] STORAGE_MODE=memory: matches will NOT be persisted")
		repo = db.NewMemory()
	} else {
		pg, err := db.NewPostgres(ctx, cfg.PostgresURL)
		if err != nil {
			log.Fatalf("invalid POSTGRES_URL: %v", err)
		}
		repo = pg
	}
	defer repo.Close()

	// LiveOps ruleset: default first, then GET from liveops and hot reload by events.
	rules := ruleset.NewProvider()
	rules.SeedInBackground(ctx, cfg.LiveopsURL)

	// Broker: publish domain events and consume liveops.ruleset.*.
	var publisher room.EventPublisher = events.Noop{}
	var brokerUp func() bool
	var eventStats func() (published, dropped int64)
	if cfg.RabbitMQURL != "" {
		bus := events.NewBusWithOptions(cfg.RabbitMQURL, func(b []byte) error { return rules.ApplyJSON(b, "liveops-event") },
			events.Options{QueueSize: cfg.EventQueueSize, MaxLength: cfg.QueueMaxLength, MaxBytes: cfg.QueueMaxBytes, QueueType: cfg.QueueType})
		go bus.Run(ctx)
		publisher, brokerUp = bus, bus.Connected
		eventStats = func() (int64, int64) { return bus.Published(), bus.Dropped() }
	} else {
		log.Printf("[WARN] RABBITMQ_URL not set: events disabled (standalone mode)")
	}

	// Bot: remote bot-ai-ms with the local strategy as fallback.
	var bot room.BotDecider
	guards := make([]*resilience.Guard, 0, 3)
	if cfg.BotAIURL != "" {
		bc := botclient.New(cfg.BotAIURL)
		bot = bc
		guards = append(guards, bc.Guard())
	}
	lobbyClient := lobby.NewClient(cfg.RoomsLobbyURL)
	guards = append(guards, lobbyClient.Guard(), rules.Guard())

	// Bounded engine: rooms, connections and queues have explicit limits (Prototype 4).
	mgr := room.NewManagerWithLimit(repo, cfg.MaxActiveRooms)
	mgr.SetDefaults(room.Options{
		Publisher: publisher, Rules: rules.Current, Bot: bot,
		MaxClients: cfg.MaxClientsPerRoom, CmdTimeout: cfg.RoomCmdTimeout,
	})
	defer mgr.Close()
	mgr.StartJanitor(ctx, min(cfg.RoomIdleTimeout/4, time.Minute), cfg.RoomIdleTimeout)

	router := handlers.NewRouter(handlers.Deps{
		Repo:             repo,
		Rooms:            mgr,
		Verifier:         auth.NewVerifier(cfg.AuthJWKSURL),
		Lobby:            lobbyClient,
		Rules:            rules.Current,
		RulesSource:      rules.Source,
		BrokerUp:         brokerUp,
		AllowedOrigins:   cfg.AllowedOrigins,
		MaxWSConnections: cfg.MaxWSConnections,
		WSSendBuffer:     cfg.WSSendBuffer,
		EventStats:       eventStats,
		Guards: func() []resilience.Snapshot {
			out := make([]resilience.Snapshot, 0, len(guards))
			for _, g := range guards {
				out = append(out, g.Snapshot())
			}
			return out
		},
	})

	addr := fmt.Sprintf("0.0.0.0:%s", cfg.Port)
	server := &http.Server{Addr: addr, Handler: router, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 60 * time.Second}
	log.Printf("game-engine-ms listening on %s (storage=%s, bot-ai=%t, liveops=%t)", addr, repo.Mode(), cfg.BotAIURL != "", cfg.LiveopsURL != "")
	log.Printf("[INFO] limits: rooms<=%d clients/room<=%d ws<=%d send_buffer=%d cmd_timeout=%s event_queue=%d",
		cfg.MaxActiveRooms, cfg.MaxClientsPerRoom, cfg.MaxWSConnections, cfg.WSSendBuffer, cfg.RoomCmdTimeout, cfg.EventQueueSize)

	errs := make(chan error, 1)
	go func() { errs <- server.ListenAndServe() }()
	stop := make(chan os.Signal, 1)
	signal.Notify(stop, os.Interrupt, syscall.SIGTERM)
	select {
	case err := <-errs:
		if err != nil && err != http.ErrServerClosed {
			log.Fatalf("server error: %v", err)
		}
	case sig := <-stop:
		log.Printf("received %v, shutting down", sig)
		cancel()
		sctx, scancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer scancel()
		_ = server.Shutdown(sctx)
	}
}
