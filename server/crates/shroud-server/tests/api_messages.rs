//! Integration tests for HTTP message relay.

use axum::body::Body;
use axum::http::{Request, StatusCode, header};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use http_body_util::BodyExt;
use serde_json::{Value, json};
use shroud_server::routes;
use sqlx::postgres::PgPoolOptions;
use tower::ServiceExt;
use uuid::Uuid;

mod block_race;
use block_race::{stage_block, stage_removal, until_waiting_on};

fn test_state(pool: sqlx::PgPool) -> shroud_server::state::AppState {
    shroud_server::state::AppState::for_integration_tests(pool)
}

async fn test_app() -> Option<axum::Router> {
    test_app_with(axum::Router::new()).await
}

/// Bearer token for `/operator/*`, where the metrics are served.
const OPERATOR_TOKEN: &str = "operator-test-token";

/// [`test_app`] with `extra` routes merged in, on the same state.
async fn test_app_with(
    extra: axum::Router<shroud_server::state::AppState>,
) -> Option<axum::Router> {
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
            .merge(extra)
            .with_state(test_state(pool)),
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

fn unique_user() -> (String, String) {
    let id = &Uuid::new_v4().simple().to_string()[..12];
    (format!("m_{id}"), "correct-horse-battery".into())
}

async fn register(app: &axum::Router) -> (String, String) {
    let (username, password) = unique_user();
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/auth/register")
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(
                    json!({ "username_hash": shroud_server::auth::username_hash_b64(&username), "password": password }).to_string(),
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

async fn become_contacts(
    app: &axum::Router,
    token_a: &str,
    user_a: &str,
    token_b: &str,
    user_b: &str,
) {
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
    let r2 = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/contacts/requests")
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(json!({ "user_id": user_a }).to_string()))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(r2.status(), StatusCode::OK);
}

#[tokio::test]
async fn send_list_idempotent_and_delivered() {
    let Some(app) = test_app().await else {
        eprintln!("skipping send_list_idempotent_and_delivered: no DATABASE_URL");
        return;
    };

    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;

    let client_message_id = Uuid::new_v4();
    let ciphertext = BASE64.encode(b"sealed-hello");

    let send = app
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
                        "client_message_id": client_message_id,
                        "content_type": "text",
                        "ciphertext": ciphertext
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(send.status(), StatusCode::CREATED);
    let msg = json_body(send).await;
    let message_id = msg["id"].as_str().unwrap().to_string();
    assert_eq!(msg["ciphertext"], ciphertext);
    assert_eq!(msg["deleted_for_everyone"], false);

    // Idempotent replay
    let send2 = app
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
                        "client_message_id": client_message_id,
                        "content_type": "text",
                        "ciphertext": ciphertext
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(send2.status(), StatusCode::OK);
    let msg2 = json_body(send2).await;
    assert_eq!(msg2["id"], message_id);

    let list = app
        .clone()
        .oneshot(
            Request::builder()
                .uri(format!("/api/v1/messages?peer_user_id={user_a}"))
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(list.status(), StatusCode::OK);
    let history = json_body(list).await;
    assert_eq!(history["messages"].as_array().unwrap().len(), 1);

    let delivered = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/api/v1/messages/{message_id}/delivered"))
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(delivered.status(), StatusCode::NO_CONTENT);

    let convos = app
        .oneshot(
            Request::builder()
                .uri("/api/v1/conversations")
                .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(convos.status(), StatusCode::OK);
    let c = json_body(convos).await;
    assert_eq!(c["conversations"].as_array().unwrap().len(), 1);
    assert_eq!(c["conversations"][0]["peer"]["id"], user_b);
}

/// A Saved Messages send of `bytes` of ciphertext; the status and the body.
async fn send_note(
    app: &axum::Router,
    token: &str,
    user: &str,
    bytes: usize,
) -> (StatusCode, Value) {
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/messages")
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(
                    json!({
                        "peer_user_id": user,
                        "client_message_id": Uuid::new_v4(),
                        "content_type": "text",
                        "ciphertext": BASE64.encode(vec![7u8; bytes])
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    let status = response.status();
    (status, json_body(response).await)
}

async fn quota_app(quota_bytes: u64) -> Option<axum::Router> {
    Some(quota_app_and_pool(quota_bytes).await?.0)
}

async fn quota_app_and_pool(quota_bytes: u64) -> Option<(axum::Router, sqlx::PgPool)> {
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
    let mut state = test_state(pool.clone());
    state.message_quota_bytes = quota_bytes;
    Some((
        axum::Router::new()
            .merge(routes::router())
            .with_state(state),
        pool,
    ))
}

/// What the quota counts for `user`, and what is really stored for them.
async fn counted_and_stored(pool: &sqlx::PgPool, user: &str) -> (i64, i64) {
    let user: Uuid = user.parse().expect("user id");
    let counted: Option<i64> =
        sqlx::query_scalar("SELECT bytes FROM message_usage WHERE user_id = $1")
            .bind(user)
            .fetch_optional(pool)
            .await
            .expect("usage");
    let stored: i64 = sqlx::query_scalar(
        "SELECT COALESCE(SUM(octet_length(ciphertext)), 0)::bigint FROM messages WHERE sender_user_id = $1",
    )
    .bind(user)
    .fetch_one(pool)
    .await
    .expect("stored");
    (counted.unwrap_or(0), stored)
}

async fn send_to(app: &axum::Router, token: &str, peer: &str, bytes: usize) -> String {
    let (status, body) = send_note(app, token, peer, bytes).await;
    assert_eq!(status, StatusCode::CREATED);
    body["id"].as_str().expect("message id").to_string()
}

async fn delete(app: &axum::Router, token: &str, path: &str) {
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/v1/{path}"))
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert!(
        response.status().is_success(),
        "DELETE {path}: {}",
        response.status()
    );
}

/// The count follows the ciphertext wherever it goes: an unsend clears it, a chat deleted for
/// both removes the rows, and each sender's count is still exactly what is stored for them.
#[tokio::test]
async fn message_quota_count_matches_what_is_stored() {
    let Some((app, pool)) = quota_app_and_pool(1_000_000).await else {
        eprintln!("skipping message_quota_count_matches_what_is_stored: no DATABASE_URL");
        return;
    };
    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;

    let first = send_to(&app, &token_a, &user_b, 100).await;
    send_to(&app, &token_a, &user_b, 200).await;
    send_to(&app, &token_b, &user_a, 50).await;
    send_to(&app, &token_a, &user_a, 30).await;
    assert_eq!(counted_and_stored(&pool, &user_a).await, (330, 330));
    assert_eq!(counted_and_stored(&pool, &user_b).await, (50, 50));

    // An unsend clears the ciphertext and keeps the row.
    delete(&app, &token_a, &format!("messages/{first}?scope=everyone")).await;
    assert_eq!(counted_and_stored(&pool, &user_a).await, (230, 230));

    // Both clear the chat: nobody can read its rows any more, and they are purged.
    delete(&app, &token_a, &format!("conversations/{user_b}?scope=me")).await;
    delete(&app, &token_b, &format!("conversations/{user_a}?scope=me")).await;
    assert_eq!(counted_and_stored(&pool, &user_a).await, (30, 30));
    assert_eq!(counted_and_stored(&pool, &user_b).await, (0, 0));
}

/// Messages stay until both people clear them and Saved Messages needs no contact, so each
/// account has a quota of stored ciphertext (`MESSAGE_QUOTA_MIB`; security audit).
#[tokio::test]
async fn message_quota_refuses_a_send_past_it() {
    let Some(app) = quota_app(100).await else {
        eprintln!("skipping message_quota_refuses_a_send_past_it: no DATABASE_URL");
        return;
    };
    let (token, user) = register(&app).await;

    assert_eq!(
        send_note(&app, &token, &user, 60).await.0,
        StatusCode::CREATED
    );
    let (status, body) = send_note(&app, &token, &user, 60).await;
    assert_eq!(status, StatusCode::PAYLOAD_TOO_LARGE);
    assert_eq!(body["error"]["code"], "MESSAGE_QUOTA_EXCEEDED");
    // What still fits is still taken.
    assert_eq!(
        send_note(&app, &token, &user, 40).await.0,
        StatusCode::CREATED
    );
}

/// The quota counts what is stored now: unsending a message gives its bytes back.
#[tokio::test]
async fn message_quota_is_given_back_when_a_message_is_deleted() {
    let Some(app) = quota_app(100).await else {
        eprintln!(
            "skipping message_quota_is_given_back_when_a_message_is_deleted: no DATABASE_URL"
        );
        return;
    };
    let (token, user) = register(&app).await;

    let (status, sent) = send_note(&app, &token, &user, 80).await;
    assert_eq!(status, StatusCode::CREATED);
    assert_eq!(
        send_note(&app, &token, &user, 80).await.0,
        StatusCode::PAYLOAD_TOO_LARGE
    );

    let message_id = sent["id"].as_str().expect("message id");
    let deleted = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/v1/messages/{message_id}?scope=me"))
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert!(
        deleted.status().is_success(),
        "delete: {}",
        deleted.status()
    );

    assert_eq!(
        send_note(&app, &token, &user, 80).await.0,
        StatusCode::CREATED
    );
}

/// One account's stored messages never count against another's quota.
#[tokio::test]
async fn message_quota_is_per_sender() {
    let Some(app) = quota_app(100).await else {
        eprintln!("skipping message_quota_is_per_sender: no DATABASE_URL");
        return;
    };
    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;

    assert_eq!(
        send_note(&app, &token_a, &user_a, 90).await.0,
        StatusCode::CREATED
    );
    assert_eq!(
        send_note(&app, &token_b, &user_b, 90).await.0,
        StatusCode::CREATED
    );
}

#[tokio::test]
async fn delete_for_me_and_everyone() {
    let Some(app) = test_app().await else {
        eprintln!("skipping delete_for_me_and_everyone: no DATABASE_URL");
        return;
    };

    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;

    let send = app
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
                        "ciphertext": BASE64.encode(b"secret")
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    let msg = json_body(send).await;
    let message_id = msg["id"].as_str().unwrap().to_string();

    let hide = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/v1/messages/{message_id}?scope=me"))
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(hide.status(), StatusCode::NO_CONTENT);

    let list_b = app
        .clone()
        .oneshot(
            Request::builder()
                .uri(format!("/api/v1/messages?peer_user_id={user_a}"))
                .header(header::AUTHORIZATION, format!("Bearer {token_b}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    let history_b = json_body(list_b).await;
    assert_eq!(history_b["messages"].as_array().unwrap().len(), 0);

    let unsend = app
        .clone()
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/api/v1/messages/{message_id}?scope=everyone"))
                .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(unsend.status(), StatusCode::NO_CONTENT);

    let list_a = app
        .oneshot(
            Request::builder()
                .uri(format!("/api/v1/messages?peer_user_id={user_b}"))
                .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    let history_a = json_body(list_a).await;
    assert_eq!(history_a["messages"][0]["deleted_for_everyone"], true);
    assert!(history_a["messages"][0]["ciphertext"].is_null());
}

#[tokio::test]
async fn cannot_message_non_contact() {
    let Some(app) = test_app().await else {
        eprintln!("skipping cannot_message_non_contact: no DATABASE_URL");
        return;
    };

    let (token_a, _) = register(&app).await;
    let (_, user_b) = register(&app).await;

    let send = app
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
                        "ciphertext": BASE64.encode(b"nope")
                    })
                    .to_string(),
                ))
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(send.status(), StatusCode::FORBIDDEN);
}

async fn post_message(app: &axum::Router, token: &str, body: Value) -> axum::response::Response {
    app.clone()
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/api/v1/messages")
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .header(header::CONTENT_TYPE, "application/json")
                .body(Body::from(body.to_string()))
                .expect("request"),
        )
        .await
        .expect("response")
}

async fn last_message_at(app: &axum::Router, token: &str) -> Value {
    let convos = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/api/v1/conversations")
                .header(header::AUTHORIZATION, format!("Bearer {token}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(convos.status(), StatusCode::OK);
    json_body(convos).await["conversations"][0]["last_message_at"].clone()
}

#[tokio::test]
async fn annotation_is_delivered_without_bumping_the_chat() {
    let Some(app) = test_app().await else {
        eprintln!("skipping annotation_is_delivered_without_bumping_the_chat: no DATABASE_URL");
        return;
    };

    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;

    let voice = post_message(
        &app,
        &token_a,
        json!({
            "peer_user_id": user_b,
            "client_message_id": Uuid::new_v4(),
            "content_type": "text",
            "ciphertext": BASE64.encode(b"sealed-voice-stand-in")
        }),
    )
    .await;
    assert_eq!(voice.status(), StatusCode::CREATED);
    let before = last_message_at(&app, &token_a).await;
    assert!(before.is_string(), "sending a message sets last_message_at");

    // The recipient shares a transcript back.
    let annotation = post_message(
        &app,
        &token_b,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "annotation",
            "ciphertext": BASE64.encode(b"sealed-transcript")
        }),
    )
    .await;
    assert_eq!(annotation.status(), StatusCode::CREATED);
    let annotation = json_body(annotation).await;
    assert_eq!(annotation["content_type"], "annotation");

    assert_eq!(
        last_message_at(&app, &token_a).await,
        before,
        "an annotation must not reorder the chat list"
    );

    let list = app
        .clone()
        .oneshot(
            Request::builder()
                .uri(format!("/api/v1/messages?peer_user_id={user_b}"))
                .header(header::AUTHORIZATION, format!("Bearer {token_a}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(list.status(), StatusCode::OK);
    let history = json_body(list).await;
    let messages = history["messages"].as_array().unwrap();
    assert_eq!(
        messages.len(),
        2,
        "annotations stay in history so every device can apply them"
    );
    assert_eq!(messages[0]["content_type"], "annotation");

    let with_media = post_message(
        &app,
        &token_b,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "annotation",
            "ciphertext": BASE64.encode(b"sealed"),
            "media_object_id": Uuid::new_v4()
        }),
    )
    .await;
    assert_eq!(with_media.status(), StatusCode::BAD_REQUEST);

    let unknown = post_message(
        &app,
        &token_b,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "reaction",
            "ciphertext": BASE64.encode(b"sealed")
        }),
    )
    .await;
    assert_eq!(unknown.status(), StatusCode::BAD_REQUEST);
}

/// Reads `shroud_messages_sent_total` from the operator metrics endpoint.
async fn messages_sent_total(app: &axum::Router) -> u64 {
    let response = app
        .clone()
        .oneshot(
            Request::builder()
                .uri("/operator/metrics")
                .header(header::AUTHORIZATION, format!("Bearer {OPERATOR_TOKEN}"))
                .body(Body::empty())
                .expect("request"),
        )
        .await
        .expect("response");
    assert_eq!(response.status(), StatusCode::OK);
    let body = response
        .into_body()
        .collect()
        .await
        .expect("body")
        .to_bytes();
    let text = String::from_utf8(body.to_vec()).expect("utf-8");
    text.lines()
        .find_map(|line| line.strip_prefix("shroud_messages_sent_total "))
        .expect("shroud_messages_sent_total sample")
        .parse()
        .expect("counter value")
}

#[tokio::test]
async fn each_send_counts_one_message_sent() {
    let operator = routes::operator::router(std::sync::Arc::from(OPERATOR_TOKEN));
    let Some(app) = test_app_with(operator).await else {
        eprintln!("skipping each_send_counts_one_message_sent: no DATABASE_URL");
        return;
    };

    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;
    assert_eq!(messages_sent_total(&app).await, 0);

    let client_message_id = Uuid::new_v4();
    let text = json!({
        "peer_user_id": user_b,
        "client_message_id": client_message_id,
        "content_type": "text",
        "ciphertext": BASE64.encode(b"sealed-one")
    });
    let first = post_message(&app, &token_a, text.clone()).await;
    assert_eq!(first.status(), StatusCode::CREATED);
    assert_eq!(messages_sent_total(&app).await, 1);

    let second = post_message(
        &app,
        &token_b,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "text",
            "ciphertext": BASE64.encode(b"sealed-two")
        }),
    )
    .await;
    assert_eq!(second.status(), StatusCode::CREATED);
    assert_eq!(messages_sent_total(&app).await, 2);

    // Saved Messages are messages the user sent.
    let note = post_message(
        &app,
        &token_a,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "text",
            "ciphertext": BASE64.encode(b"sealed-note")
        }),
    )
    .await;
    assert_eq!(note.status(), StatusCode::CREATED);
    assert_eq!(messages_sent_total(&app).await, 3);

    // A retried send stores nothing new.
    let replay = post_message(&app, &token_a, text).await;
    assert_eq!(replay.status(), StatusCode::OK);
    assert_eq!(
        messages_sent_total(&app).await,
        3,
        "a replay is not a new message"
    );

    let annotation = post_message(
        &app,
        &token_b,
        json!({
            "peer_user_id": user_a,
            "client_message_id": Uuid::new_v4(),
            "content_type": "annotation",
            "ciphertext": BASE64.encode(b"sealed-transcript")
        }),
    )
    .await;
    assert_eq!(annotation.status(), StatusCode::CREATED);
    assert_eq!(
        messages_sent_total(&app).await,
        3,
        "an annotation is not a message sent"
    );
}

/// [`test_app`] and its state, for a test that holds rows or listens on the hub itself.
async fn test_app_and_state() -> Option<(axum::Router, shroud_server::state::AppState)> {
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
    let state = test_state(pool);
    Some((
        axum::Router::new()
            .merge(routes::router())
            .with_state(state.clone()),
        state,
    ))
}

/// Every event queued for a socket right now.
fn drain(events: &mut tokio::sync::mpsc::Receiver<String>) -> Vec<Value> {
    let mut out = Vec::new();
    while let Ok(text) = events.try_recv() {
        out.push(serde_json::from_str(&text).expect("json event"));
    }
    out
}

/// Human: A message sent while its recipient's block commits (security audit S6). The send
/// passes its first block check, then waits on the pair lock the block holds; once the block
/// commits it must answer 403, store nothing and publish no `message.new`.
#[tokio::test]
async fn a_send_racing_a_block_is_refused_and_not_delivered() {
    let Some((app, state)) = test_app_and_state().await else {
        eprintln!("skipping a_send_racing_a_block_is_refused_and_not_delivered: no DATABASE_URL");
        return;
    };
    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;
    let (a, b) = (
        user_a.parse::<Uuid>().unwrap(),
        user_b.parse::<Uuid>().unwrap(),
    );
    let b_device: Uuid = sqlx::query_scalar("SELECT id FROM devices WHERE user_id = $1")
        .bind(b)
        .fetch_one(&state.pool)
        .await
        .expect("b's device");
    let mut b_events = state
        .realtime
        .subscribe(b, b_device, Uuid::new_v4())
        .await
        .expect("subscribe")
        .events;

    // The socket hears a send that lands before the block.
    let before = post_message(
        &app,
        &token_a,
        json!({
            "peer_user_id": user_b,
            "client_message_id": Uuid::new_v4(),
            "content_type": "text",
            "ciphertext": BASE64.encode(b"before")
        }),
    )
    .await;
    assert_eq!(before.status(), StatusCode::CREATED);
    assert!(
        drain(&mut b_events)
            .iter()
            .any(|event| event["type"] == "message.new")
    );

    let (holder, holder_pid) = stage_block(&state.pool, b, a).await;
    let client_message_id = Uuid::new_v4();
    let sending = tokio::spawn({
        let app = app.clone();
        let token_a = token_a.clone();
        let body = json!({
            "peer_user_id": user_b,
            "client_message_id": client_message_id,
            "content_type": "text",
            "ciphertext": BASE64.encode(b"racing")
        });
        async move { post_message(&app, &token_a, body).await.status() }
    });
    until_waiting_on(&state.pool, holder_pid, &sending).await;
    holder.commit().await.expect("commit block");

    assert_eq!(sending.await.expect("send task"), StatusCode::FORBIDDEN);
    let stored: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM messages WHERE sender_user_id = $1 AND client_message_id = $2",
    )
    .bind(a)
    .bind(client_message_id)
    .fetch_one(&state.pool)
    .await
    .expect("count messages");
    assert_eq!(stored, 0, "a message slipped past the block");
    assert!(
        drain(&mut b_events)
            .iter()
            .all(|event| event["type"] != "message.new"),
        "the blocker received the message"
    );
}

/// Human: A message sent while its recipient removes the sender as a contact (SHRO-14). The
/// send passes its first contact check, then waits on the pair lock the removal holds; once
/// the removal commits it must answer 403, store nothing and publish no `message.new`.
#[tokio::test]
async fn a_send_racing_a_contact_removal_is_refused_and_not_delivered() {
    let Some((app, state)) = test_app_and_state().await else {
        eprintln!(
            "skipping a_send_racing_a_contact_removal_is_refused_and_not_delivered: no DATABASE_URL"
        );
        return;
    };
    let (token_a, user_a) = register(&app).await;
    let (token_b, user_b) = register(&app).await;
    become_contacts(&app, &token_a, &user_a, &token_b, &user_b).await;
    let (a, b) = (
        user_a.parse::<Uuid>().unwrap(),
        user_b.parse::<Uuid>().unwrap(),
    );
    let b_device: Uuid = sqlx::query_scalar("SELECT id FROM devices WHERE user_id = $1")
        .bind(b)
        .fetch_one(&state.pool)
        .await
        .expect("b's device");
    let mut b_events = state
        .realtime
        .subscribe(b, b_device, Uuid::new_v4())
        .await
        .expect("subscribe")
        .events;

    let (holder, holder_pid) = stage_removal(&state.pool, b, a).await;
    let client_message_id = Uuid::new_v4();
    let sending = tokio::spawn({
        let app = app.clone();
        let token_a = token_a.clone();
        let body = json!({
            "peer_user_id": user_b,
            "client_message_id": client_message_id,
            "content_type": "text",
            "ciphertext": BASE64.encode(b"racing")
        });
        async move { post_message(&app, &token_a, body).await.status() }
    });
    until_waiting_on(&state.pool, holder_pid, &sending).await;
    holder.commit().await.expect("commit removal");

    assert_eq!(sending.await.expect("send task"), StatusCode::FORBIDDEN);
    let stored: i64 = sqlx::query_scalar(
        "SELECT count(*) FROM messages WHERE sender_user_id = $1 AND client_message_id = $2",
    )
    .bind(a)
    .bind(client_message_id)
    .fetch_one(&state.pool)
    .await
    .expect("count messages");
    assert_eq!(stored, 0, "a message slipped past the contact removal");
    assert!(
        drain(&mut b_events)
            .iter()
            .all(|event| event["type"] != "message.new"),
        "the former contact received the message"
    );
}
