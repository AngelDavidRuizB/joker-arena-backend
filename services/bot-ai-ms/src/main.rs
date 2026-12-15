//! bot-ai-ms: decide la jugada del oponente bot. Servicio sin estado.
//!
//! Prototipo 4: el servicio aplica un *bulkhead* (máximo de decisiones concurrentes) para no
//! agotar sus hilos si el motor lo inunda, y publica `/ready` y `/metrics` para el balanceador
//! y para el stack de observabilidad.
mod poker;
mod strategy;

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use axum::{
    extract::rejection::JsonRejection,
    extract::State,
    http::{header, StatusCode},
    response::{IntoResponse, Response},
    routing::{get, post},
    Json, Router,
};
use serde::{Deserialize, Serialize};
use serde_json::json;
use tokio::sync::Semaphore;

use poker::{valid_suit, rank_value, Card, Ruleset};
use strategy::{decide, Difficulty};

/// Capacidad del bulkhead: decisiones concurrentes que este servicio acepta.
const MAX_CONCURRENT_DECISIONS: usize = 64;

#[derive(Debug, Deserialize)]
pub struct DecideRequest {
    pub hand: Vec<Card>,
    #[serde(default = "default_hands")]
    pub hands_left: i64,
    #[serde(default)]
    pub discards_left: i64,
    #[serde(default)]
    pub target_score: i64,
    #[serde(default)]
    pub current_score: i64,
    #[serde(default)]
    pub difficulty: String,
    #[serde(default)]
    pub ruleset: Option<Ruleset>,
}

fn default_hands() -> i64 {
    1
}

#[derive(Debug, Serialize)]
pub struct DecideResponse {
    pub action: &'static str,
    pub card_indices: Vec<usize>,
    pub difficulty: &'static str,
    pub expected_hand: Option<poker::HandType>,
    pub expected_score: Option<i64>,
}

fn error(status: StatusCode, code: &str, message: &str) -> Response {
    (status, Json(json!({ "error": code, "message": message }))).into_response()
}

/// Estado compartido: cupos del bulkhead y contadores para /metrics.
#[derive(Clone)]
pub struct AppState {
    bulkhead: Arc<Semaphore>,
    capacity: usize,
    accepted: Arc<AtomicU64>,
    rejected: Arc<AtomicU64>,
    invalid: Arc<AtomicU64>,
}

impl AppState {
    /// Crea el estado con `capacity` decisiones concurrentes como máximo.
    pub fn new(capacity: usize) -> Self {
        let capacity = capacity.max(1);
        Self {
            bulkhead: Arc::new(Semaphore::new(capacity)),
            capacity,
            accepted: Arc::new(AtomicU64::new(0)),
            rejected: Arc::new(AtomicU64::new(0)),
            invalid: Arc::new(AtomicU64::new(0)),
        }
    }

    fn in_flight(&self) -> usize {
        self.capacity.saturating_sub(self.bulkhead.available_permits())
    }
}

impl Default for AppState {
    fn default() -> Self {
        Self::new(MAX_CONCURRENT_DECISIONS)
    }
}

async fn health() -> Json<serde_json::Value> {
    Json(json!({ "status": "ok", "service": "bot-ai-ms", "deps": {} }))
}

/// Readiness: el servicio no depende de nada externo, así que está listo mientras el proceso viva.
async fn ready(State(st): State<AppState>) -> Json<serde_json::Value> {
    Json(json!({
        "status": "ready",
        "service": "bot-ai-ms",
        "deps": {},
        "limits": { "max_concurrent_decisions": st.capacity, "in_flight": st.in_flight() },
        "reasons": [],
    }))
}

/// Contadores en formato de texto Prometheus (escenario de interoperabilidad del P4).
async fn metrics(State(st): State<AppState>) -> Response {
    let processed = st.accepted.load(Ordering::Relaxed);
    let rejected = st.rejected.load(Ordering::Relaxed);
    let invalid = st.invalid.load(Ordering::Relaxed);
    let body = format!(
        "# HELP jokerarena_bot_decisions_total Decisiones de bot respondidas.\n\
         # TYPE jokerarena_bot_decisions_total counter\n\
         jokerarena_bot_decisions_total {processed}\n\
         # HELP jokerarena_bot_rejections_total Peticiones rechazadas por el bulkhead.\n\
         # TYPE jokerarena_bot_rejections_total counter\n\
         jokerarena_bot_rejections_total {rejected}\n\
         # HELP jokerarena_bot_invalid_total Peticiones invalidas rechazadas con 400.\n\
         # TYPE jokerarena_bot_invalid_total counter\n\
         jokerarena_bot_invalid_total {invalid}\n\
         # HELP jokerarena_bot_in_flight Decisiones en curso.\n\
         # TYPE jokerarena_bot_in_flight gauge\n\
         jokerarena_bot_in_flight {}\n\
         # HELP jokerarena_bot_bulkhead_capacity Cupos del bulkhead.\n\
         # TYPE jokerarena_bot_bulkhead_capacity gauge\n\
         jokerarena_bot_bulkhead_capacity {}\n",
        st.in_flight(),
        st.capacity
    );
    (
        [(header::CONTENT_TYPE, "text/plain; version=0.0.4; charset=utf-8")],
        body,
    )
        .into_response()
}

async fn decide_handler(
    State(st): State<AppState>,
    payload: Result<Json<DecideRequest>, JsonRejection>,
) -> Response {
    // Bulkhead: si no hay cupo se responde 503 en vez de acumular trabajo sin límite.
    let _permit = match st.bulkhead.clone().try_acquire_owned() {
        Ok(permit) => permit,
        Err(_) => {
            st.rejected.fetch_add(1, Ordering::Relaxed);
            return error(
                StatusCode::SERVICE_UNAVAILABLE,
                "bulkhead_full",
                "El servicio esta al limite de capacidad; reintente en unos segundos.",
            );
        }
    };
    let out = decide_inner(payload);
    if out.status() == StatusCode::OK {
        st.accepted.fetch_add(1, Ordering::Relaxed);
    } else if out.status() == StatusCode::BAD_REQUEST {
        st.invalid.fetch_add(1, Ordering::Relaxed);
    }
    out
}

fn decide_inner(payload: Result<Json<DecideRequest>, JsonRejection>) -> Response {
    let Json(req) = match payload {
        Ok(p) => p,
        Err(e) => return error(StatusCode::BAD_REQUEST, "invalid_request", &e.body_text()),
    };
    if req.hand.is_empty() || req.hand.len() > 8 {
        return error(StatusCode::BAD_REQUEST, "invalid_hand", "La mano debe tener entre 1 y 8 cartas.");
    }
    if req.hand.iter().any(|c| rank_value(&c.rank).is_none() || !valid_suit(&c.suit)) {
        return error(StatusCode::BAD_REQUEST, "invalid_card", "Carta inválida: rango 2-10,J,Q,K,A y palo SPADES|HEARTS|CLUBS|DIAMONDS.");
    }
    let Some(difficulty) = Difficulty::parse(&req.difficulty) else {
        return error(StatusCode::BAD_REQUEST, "invalid_difficulty", "difficulty debe ser easy, normal o hard.");
    };
    let rs = req.ruleset.unwrap_or_default();
    let d = decide(&req.hand, req.hands_left, req.discards_left, difficulty, &rs);
    let name = match difficulty {
        Difficulty::Easy => "easy",
        Difficulty::Normal => "normal",
        Difficulty::Hard => "hard",
    };
    Json(DecideResponse { action: d.action, card_indices: d.card_indices, difficulty: name, expected_hand: d.expected_hand, expected_score: d.expected_score }).into_response()
}

/// Router con el estado por defecto (tests y `main`).
pub fn app() -> Router {
    app_with_state(AppState::default())
}

/// Router con un estado explícito (tests del bulkhead).
pub fn app_with_state(state: AppState) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/ready", get(ready))
        .route("/metrics", get(metrics))
        .route("/bot/decide", post(decide_handler))
        .fallback(|| async { error(StatusCode::NOT_FOUND, "not_found", "Ruta no encontrada.") })
        .with_state(state)
}

#[tokio::main]
async fn main() {
    if std::env::args().any(|a| a == "--healthcheck") {
        // La imagen final no trae curl/wget: el HEALTHCHECK de Docker usa este modo.
        let port = std::env::var("PORT").unwrap_or_else(|_| "8084".into());
        let ok = tokio::net::TcpStream::connect(format!("127.0.0.1:{port}")).await.is_ok();
        std::process::exit(if ok { 0 } else { 1 });
    }
    let port = std::env::var("PORT").unwrap_or_else(|_| "8084".into());
    let capacity = std::env::var("MAX_CONCURRENT_DECISIONS")
        .ok()
        .and_then(|v| v.parse::<usize>().ok())
        .unwrap_or(MAX_CONCURRENT_DECISIONS);
    let listener = tokio::net::TcpListener::bind(format!("0.0.0.0:{port}")).await.expect("no se pudo abrir el puerto");
    println!("bot-ai-ms escuchando en :{port} (bulkhead {capacity})");
    axum::serve(listener, app_with_state(AppState::new(capacity)))
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await
        .expect("error del servidor");
}

#[cfg(test)]
mod tests;
