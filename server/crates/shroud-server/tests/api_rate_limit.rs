//! Integration tests for enabled in-process rate limiter.
//!
//! Human: Uses unique X-Forwarded-For / user keys so parallel suites do not share windows.
//! Agent: AppState with RateLimiter::new(); forwarded_trust enabled via test helper, which names
//! 172.18.0.5 as the proxy; requests arrive from it (`MockConnectInfo`), so forwarded headers
//! count, except in the test of a peer that is not the proxy.

use std::net::SocketAddr;

use axum::body::Body;
use axum::extract::connect_info::MockConnectInfo;
use axum::http::{Request, StatusCode, header};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use shroud_server::rate_limit::RateLimiter;
use shroud_server::routes;
use sqlx::postgres::PgPoolOptions;
use tower::ServiceExt;
use uuid::Uuid;

fn test_state(pool: sqlx::PgPool, rate_limiter: RateLimiter) -> shroud_server::state::AppState {
    shroud_server::state::AppState::for_integration_tests_with_limiter(pool, rate_limiter)
}

async fn test_app(rate_limiter: RateLimiter) -> Option<axum::Router> {
    test_app_from(rate_limiter, SocketAddr::from(([172, 18, 0, 5], 40000))).await
}

async fn test_app_from(rate_limiter: RateLimiter, peer: SocketAddr) -> Option<axum::Router> {
    let database_url = std::env::var("DATABASE_URL").ok()?;
    let pool = PgPoolOptions::new()
        .max_connections(5)
        .connect(&database_url)
        .await
        .ok()?;
    sqlx::migrate!("../../migrations/postgres")
        .run(&pool)
        .await
        .ok()?;
    Some(
        axum::Router::new()
            .merge(routes::router())
            .with_state(test_state(pool, rate_limiter))
            .layer(MockConnectInfo(peer)),
    )
}

async fn json_body(response: axum::response::Response) -> Value {
    let body = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    serde_json::from_slice(&body).expect("json")
}

#[tokio::test]
async fn auth_login_rate_limited_by_ip_sets_retry_after() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!(
            "skipping auth_login_rate_limited_by_ip_sets_retry_after: DATABASE_URL unavailable"
        );
        return;
    };

    let ip = format!("203.0.113.{}", Uuid::new_v4().as_u128() % 250 + 1);
    let body = json!({
        "username_hash": shroud_server::auth::username_hash_b64("does_not_exist_rl"),
        "password": "wrong-password-here"
    })
    .to_string();

    let mut saw_limited = false;
    for i in 0..15 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/login")
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("x-forwarded-for", &ip)
                    .body(Body::from(body.clone()))
                    .expect("request"),
            )
            .await
            .expect("oneshot");

        if response.status() == StatusCode::TOO_MANY_REQUESTS {
            let retry = response
                .headers()
                .get(header::RETRY_AFTER)
                .and_then(|v| v.to_str().ok())
                .expect("Retry-After");
            assert_eq!(retry, "60");
            let json = json_body(response).await;
            assert_eq!(json["error"]["code"], "RATE_LIMITED");
            saw_limited = true;
            eprintln!("auth_login_rate_limited: limited after {} attempts", i + 1);
            break;
        }

        assert!(
            response.status() == StatusCode::UNAUTHORIZED
                || response.status() == StatusCode::BAD_REQUEST,
            "unexpected status before limit: {}",
            response.status()
        );
    }

    assert!(
        saw_limited,
        "expected RATE_LIMITED within 15 login attempts"
    );
}

/// One `POST /auth/login` from `ip`; returns the status.
async fn login_status(app: &axum::Router, ip: &str, body: Value) -> StatusCode {
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/auth/login")
                .header(header::CONTENT_TYPE, "application/json")
                .header("x-forwarded-for", ip)
                .body(Body::from(body.to_string()))
                .expect("request"),
        )
        .await
        .expect("oneshot")
        .status()
}

/// A fresh address in 203.0.113.0/24 or 198.51.100.0/24 per call, so the IP budget never trips.
fn fresh_ip() -> String {
    let n = Uuid::new_v4().as_u128();
    format!(
        "{}.{}",
        ["203.0.113", "198.51.100"][(n % 2) as usize],
        n % 250 + 1
    )
}

/// One `POST /auth/register` of a fresh name from `ip`; returns the response.
async fn register_from(app: &axum::Router, ip: &str) -> axum::response::Response {
    let username = format!("rg_{}", &Uuid::new_v4().simple().to_string()[..12]);
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/auth/register")
                .header(header::CONTENT_TYPE, "application/json")
                .header("x-forwarded-for", ip)
                .body(Body::from(
                    json!({
                        "username_hash": shroud_server::auth::username_hash_b64(&username),
                        "password": "correct-horse-battery",
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("oneshot")
}

#[tokio::test]
async fn registrations_from_one_ipv6_64_share_the_ip_budget() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!(
            "skipping registrations_from_one_ipv6_64_share_the_ip_budget: DATABASE_URL unavailable"
        );
        return;
    };
    // Human: One /64 is one subscriber; rotating the low 64 bits must not open a fresh budget.
    let n = Uuid::new_v4().as_u128();
    let prefix = format!("2001:db8:{:x}:{:x}", (n >> 16) as u16, n as u16);
    let allowed = shroud_server::rate_limit::budgets::REGISTER_IP.0;
    let mut statuses = Vec::new();
    for host in 1..=allowed + 1 {
        let response = register_from(&app, &format!("{prefix}::{host:x}")).await;
        statuses.push(response.status());
    }
    let (within, over) = statuses.split_at(allowed as usize);
    assert!(
        within.iter().all(|status| *status == StatusCode::CREATED),
        "{statuses:?}"
    );
    assert_eq!(over, [StatusCode::TOO_MANY_REQUESTS]);
}

/// Security audit A1: open registration let one address create accounts without limit.
#[tokio::test]
async fn registration_is_rate_limited_per_ip_and_leaves_other_ips_alone() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!(
            "skipping registration_is_rate_limited_per_ip_and_leaves_other_ips_alone: \
             DATABASE_URL unavailable"
        );
        return;
    };
    let ip = fresh_ip();
    let allowed = shroud_server::rate_limit::budgets::REGISTER_IP.0;
    for i in 0..allowed {
        let status = register_from(&app, &ip).await.status();
        assert_eq!(status, StatusCode::CREATED, "registration {} of {allowed}", i + 1);
    }

    let limited = register_from(&app, &ip).await;
    assert_eq!(limited.status(), StatusCode::TOO_MANY_REQUESTS);
    let retry = limited
        .headers()
        .get(header::RETRY_AFTER)
        .and_then(|v| v.to_str().ok())
        .expect("Retry-After")
        .to_string();
    assert_eq!(retry, "3600");
    assert_eq!(json_body(limited).await["error"]["code"], "RATE_LIMITED");

    // Another address still signs up.
    let mut other = fresh_ip();
    while other == ip {
        other = fresh_ip();
    }
    assert_eq!(
        register_from(&app, &other).await.status(),
        StatusCode::CREATED
    );
}

/// The daily budget stops an address that paces itself under the hourly one.
#[test]
fn the_daily_registration_budget_is_wider_than_one_hour_and_still_small() {
    use shroud_server::rate_limit::budgets::{REGISTER_IP, REGISTER_IP_DAY};
    assert!(REGISTER_IP_DAY.0 > REGISTER_IP.0);
    assert!(REGISTER_IP_DAY.1 > REGISTER_IP.1);
    assert!(REGISTER_IP_DAY.0 <= 24);
}

#[tokio::test]
async fn forged_forwarded_hops_do_not_pick_the_ip_budget() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!(
            "skipping forged_forwarded_hops_do_not_pick_the_ip_budget: DATABASE_URL unavailable"
        );
        return;
    };
    // The client writes the left hop; the proxy appends the one it saw, which never changes.
    let seen = fresh_ip();
    let mut limited = false;
    for _ in 0..15 {
        let forged = format!("{}, {seen}", fresh_ip());
        let body = json!({
            "username_hash": shroud_server::auth::username_hash_b64(Uuid::new_v4().to_string()),
            "password": "wrong-password-here"
        });
        if login_status(&app, &forged, body).await == StatusCode::TOO_MANY_REQUESTS {
            limited = true;
            break;
        }
    }
    assert!(limited, "a forged left hop must not open a fresh IP budget");
}

/// Security audit S3: a LAN client (or Docker's gateway handing on a published port) is on a
/// private address but is not the proxy, so the address it names in `X-Real-IP` is ignored.
#[tokio::test]
async fn a_private_peer_that_is_not_the_proxy_cannot_pick_the_ip_budget() {
    let lan_client = SocketAddr::from(([192, 168, 1, 20], 51000));
    let Some(app) = test_app_from(RateLimiter::new(), lan_client).await else {
        eprintln!(
            "skipping a_private_peer_that_is_not_the_proxy_cannot_pick_the_ip_budget: DATABASE_URL unavailable"
        );
        return;
    };
    let mut statuses = Vec::new();
    for _ in 0..11 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/login")
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("x-real-ip", fresh_ip())
                    .header("x-forwarded-for", fresh_ip())
                    .body(Body::from(
                        json!({
                            "username_hash": shroud_server::auth::username_hash_b64(
                                Uuid::new_v4().to_string()
                            ),
                            "password": "wrong-password-here"
                        })
                        .to_string(),
                    ))
                    .expect("request"),
            )
            .await
            .expect("oneshot");
        statuses.push(response.status());
    }
    assert!(
        statuses[..10]
            .iter()
            .all(|status| *status == StatusCode::UNAUTHORIZED),
        "{statuses:?}"
    );
    assert_eq!(statuses[10], StatusCode::TOO_MANY_REQUESTS);
}

#[tokio::test]
async fn login_budget_counts_one_account_however_its_digest_is_written() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!(
            "skipping login_budget_counts_one_account_however_its_digest_is_written: DATABASE_URL unavailable"
        );
        return;
    };
    let digest = shroud_server::auth::username_hash_b64(Uuid::new_v4().to_string());
    let mut limited = false;
    for padding in 0..8 {
        let body = json!({
            "username_hash": format!("{}{digest}", " ".repeat(padding)),
            "password": "wrong-password-here"
        });
        if login_status(&app, &fresh_ip(), body).await == StatusCode::TOO_MANY_REQUESTS {
            limited = true;
            break;
        }
    }
    assert!(
        limited,
        "leading spaces must not open a fresh account budget"
    );
}

#[tokio::test]
async fn login_budget_counts_the_legacy_digest() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!("skipping login_budget_counts_the_legacy_digest: DATABASE_URL unavailable");
        return;
    };
    let legacy = shroud_server::auth::username_hash_b64(Uuid::new_v4().to_string());
    let mut limited = false;
    for _ in 0..8 {
        let body = json!({
            "username_hash": shroud_server::auth::username_hash_b64(Uuid::new_v4().to_string()),
            "legacy_username_hash": legacy,
            "password": "wrong-password-here"
        });
        if login_status(&app, &fresh_ip(), body).await == StatusCode::TOO_MANY_REQUESTS {
            limited = true;
            break;
        }
    }
    assert!(
        limited,
        "a made-up new digest must not lift the legacy account's budget"
    );
}

#[tokio::test]
async fn untrusted_forwarded_headers_share_unknown_ip_bucket() {
    // Human: When TRUST_FORWARDED_HEADERS is false, XFF must not isolate rate-limit keys.
    let database_url = match std::env::var("DATABASE_URL") {
        Ok(url) => url,
        Err(_) => {
            eprintln!(
                "skipping untrusted_forwarded_headers_share_unknown_ip_bucket: DATABASE_URL unavailable"
            );
            return;
        }
    };
    let pool = PgPoolOptions::new()
        .max_connections(5)
        .connect(&database_url)
        .await
        .expect("pool");
    sqlx::migrate!("../../migrations/postgres")
        .run(&pool)
        .await
        .expect("migrate");

    let mut state = shroud_server::state::AppState::for_integration_tests_with_limiter(
        pool,
        RateLimiter::new(),
    );
    state.forwarded_trust.enabled = false;
    let app = axum::Router::new()
        .merge(routes::router())
        .with_state(state);

    let body = json!({
        "username_hash": shroud_server::auth::username_hash_b64("does_not_exist_xff"),
        "password": "wrong-password-here"
    })
    .to_string();

    let mut limited = 0u32;
    for i in 0..20 {
        let ip = format!("198.51.100.{i}");
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/login")
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("x-forwarded-for", &ip)
                    .body(Body::from(body.clone()))
                    .expect("request"),
            )
            .await
            .expect("oneshot");
        if response.status() == StatusCode::TOO_MANY_REQUESTS {
            limited += 1;
        }
    }

    assert!(
        limited > 0,
        "spoofed XFF must not bypass the shared unknown IP bucket when untrusted"
    );
}

#[tokio::test]
async fn message_send_rate_limited_per_user() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!("skipping message_send_rate_limited_per_user: DATABASE_URL unavailable");
        return;
    };

    async fn register(app: &axum::Router, name: &str) -> (String, String) {
        let id = &Uuid::new_v4().simple().to_string()[..12];
        let username = format!("{name}_{id}");
        let password = "correct-horse-battery";
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/register")
                    .header(header::CONTENT_TYPE, "application/json")
                    .body(Body::from(
                        json!({
                            "username_hash": shroud_server::auth::username_hash_b64(&username),
                            "password": password,
                            "device_name": "RL"
                        })
                        .to_string(),
                    ))
                    .expect("request"),
            )
            .await
            .expect("response");
        assert_eq!(response.status(), StatusCode::CREATED);
        let body = json_body(response).await;
        (
            body["token"].as_str().unwrap().to_string(),
            body["user"]["id"].as_str().unwrap().to_string(),
        )
    }

    let (token_a, user_a) = register(&app, "ra").await;
    let (token_b, user_b) = register(&app, "rb").await;

    // Become contacts.
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/contacts/requests")
                .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(json!({ "user_id": user_b }).to_string()))
                .expect("request"),
        )
        .await
        .expect("response");
    let reqs = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/api/v1/contacts/requests")
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    let reqs_json = json_body(reqs).await;
    let request_id = reqs_json["requests"][0]["id"]
        .as_str()
        .expect("pending incoming contact request id");
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/api/v1/contacts/requests/{request_id}/accept"))
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");

    let ciphertext = "YQ=="; // "a" base64
    let mut saw_limited = false;
    let _ = user_a;
    // MESSAGE_SEND_USER is 120/min — send until RATE_LIMITED.
    for i in 0..125 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/messages")
                    .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                    .header(header::CONTENT_TYPE, "application/json")
                    .body(Body::from(
                        json!({
                            "peer_user_id": user_b,
                            "client_message_id": Uuid::new_v4(),
                            "content_type": "text",
                            "ciphertext": ciphertext
                        })
                        .to_string(),
                    ))
                    .expect("request"),
            )
            .await
            .expect("oneshot");

        if response.status() == StatusCode::TOO_MANY_REQUESTS {
            let retry = response
                .headers()
                .get(header::RETRY_AFTER)
                .and_then(|v| v.to_str().ok())
                .expect("Retry-After");
            assert_eq!(retry, "60");
            saw_limited = true;
            eprintln!("message_send_rate_limited: limited after {} sends", i + 1);
            break;
        }
        assert!(
            response.status() == StatusCode::CREATED || response.status() == StatusCode::OK,
            "unexpected status: {}",
            response.status()
        );
    }

    assert!(
        saw_limited,
        "expected message send RATE_LIMITED within 125 tries"
    );
}

#[tokio::test]
async fn session_status_rate_limited_by_ip() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!("skipping session_status_rate_limited_by_ip: DATABASE_URL unavailable");
        return;
    };

    // A locked browser asks about twice a minute; a script probing hashes hits the budget.
    let ip = format!("198.51.100.{}", Uuid::new_v4().as_u128() % 250 + 1);
    let body = json!({ "token_hash": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=" }).to_string();
    let mut statuses = Vec::new();
    for _ in 0..70 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/session-status")
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("x-forwarded-for", &ip)
                    .body(Body::from(body.clone()))
                    .expect("request"),
            )
            .await
            .expect("oneshot");
        statuses.push(response.status());
    }
    assert!(
        statuses[..60]
            .iter()
            .all(|status| *status == StatusCode::OK)
    );
    assert!(
        statuses[60..]
            .iter()
            .all(|status| *status == StatusCode::TOO_MANY_REQUESTS)
    );
}

#[tokio::test]
async fn ice_servers_rate_limited_per_user() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!("skipping ice_servers_rate_limited_per_user: DATABASE_URL unavailable");
        return;
    };

    let username = format!("ice_{}", &Uuid::new_v4().simple().to_string()[..12]);
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/auth/register")
                .header(header::CONTENT_TYPE, "application/json")
                .header("x-forwarded-for", fresh_ip())
                .body(Body::from(
                    json!({
                        "username_hash": shroud_server::auth::username_hash_b64(&username),
                        "password": "correct-horse-battery",
                        "device_name": "RL"
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(response.status(), StatusCode::CREATED);
    let token = json_body(response).await["token"]
        .as_str()
        .unwrap()
        .to_string();

    // A device fetches once per call it places or answers: 60 a minute is far more than anyone
    // calls, and a script minting TURN logins stops there.
    let mut statuses = Vec::new();
    for _ in 0..62 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri("/api/v1/calls/ice-servers")
                    .header(header::AUTHORIZATION, format!("Bearer {token}"))
                    .body(Body::empty())
                    .expect("request"),
            )
            .await
            .expect("oneshot");
        if response.status() == StatusCode::TOO_MANY_REQUESTS {
            assert_eq!(
                response
                    .headers()
                    .get(header::RETRY_AFTER)
                    .and_then(|v| v.to_str().ok()),
                Some("60")
            );
        }
        statuses.push(response.status());
    }
    assert!(
        statuses[..60]
            .iter()
            .all(|status| *status == StatusCode::OK)
    );
    assert!(
        statuses[60..]
            .iter()
            .all(|status| *status == StatusCode::TOO_MANY_REQUESTS)
    );
}

#[tokio::test]
async fn chat_delete_rate_limited_per_user() {
    let Some(app) = test_app(RateLimiter::new()).await else {
        eprintln!("skipping chat_delete_rate_limited_per_user: DATABASE_URL unavailable");
        return;
    };

    async fn register(app: &axum::Router) -> (String, String) {
        let username = format!("cd_{}", &Uuid::new_v4().simple().to_string()[..12]);
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/api/v1/auth/register")
                    .header(header::CONTENT_TYPE, "application/json")
                    .header("x-forwarded-for", fresh_ip())
                    .body(Body::from(
                        json!({
                            "username_hash": shroud_server::auth::username_hash_b64(&username),
                            "password": "correct-horse-battery",
                            "device_name": "RL"
                        })
                        .to_string(),
                    ))
                    .expect("request"),
            )
            .await
            .expect("response");
        assert_eq!(response.status(), StatusCode::CREATED);
        let body = json_body(response).await;
        (
            body["token"].as_str().unwrap().to_string(),
            body["user"]["id"].as_str().unwrap().to_string(),
        )
    }
    let (token, _) = register(&app).await;
    let (_, peer_id) = register(&app).await;

    // Each delete publishes to the caller's devices, and may to the peer's: a loop of them
    // stops at 30 a minute, far above deleting chats by hand.
    let mut statuses = Vec::new();
    for _ in 0..32 {
        let response = app
            .clone()
            .oneshot(
                Request::builder()
                    .method("DELETE")
                    .uri(format!("/api/v1/conversations/{peer_id}?scope=everyone"))
                    .header(header::AUTHORIZATION, format!("Bearer {token}"))
                    .body(Body::empty())
                    .expect("request"),
            )
            .await
            .expect("oneshot");
        if response.status() == StatusCode::TOO_MANY_REQUESTS {
            assert_eq!(
                response
                    .headers()
                    .get(header::RETRY_AFTER)
                    .and_then(|v| v.to_str().ok()),
                Some("60")
            );
            let body = json_body(response).await;
            assert_eq!(body["error"]["code"], "RATE_LIMITED");
            assert!(body["error"]["message"].is_string());
            statuses.push(StatusCode::TOO_MANY_REQUESTS);
            continue;
        }
        statuses.push(response.status());
    }
    assert!(
        statuses[..30]
            .iter()
            .all(|status| *status == StatusCode::OK)
    );
    assert!(
        statuses[30..]
            .iter()
            .all(|status| *status == StatusCode::TOO_MANY_REQUESTS)
    );
}
