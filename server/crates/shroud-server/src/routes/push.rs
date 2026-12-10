//! Push registration: APNs tokens (alerts and PushKit VoIP), Web Push subscriptions (browsers,
//! and the Android app through UnifiedPush), and a test notification.
//!
//! Human: One device, one relay: an iPhone registers APNs tokens, a browser or an Android
//! phone a Web Push subscription. A token or endpoint that moves to another device of the
//! same account (a reinstall) is taken away from the device that had it, so one person's
//! notifications never ring on someone else's screen. Another account's signed-in device
//! keeps it, and the registration is refused (`409 PUSH_TOKEN_IN_USE`): knowing a token must
//! not be enough to take someone's notifications. Signing out frees it. A browser endpoint is
//! the exception: several accounts signed in on one browser share it, one row each, since a row
//! only adds a recipient and takes nothing from the others.
//!
//! A browser can keep several accounts, so a second account may register the same endpoint as
//! a wake-up (`web_push_wake_subscriptions`): it carries only the push that tells the device it
//! was removed, never a notification, so it takes nothing from the account that holds the
//! endpoint.
//! Agent: DB push_tokens (PK device_id + kind), web_push_subscriptions (+ `client`),
//! web_push_wake_subscriptions (PK device_id, endpoint not unique); CALLS PushService.

use axum::{
    Json,
    extract::{Query, State},
    http::StatusCode,
};
use base64::{Engine as _, engine::general_purpose::STANDARD as BASE64};
use serde::{Deserialize, Serialize};

use crate::auth::session::AuthContext;
use crate::error::AppError;
use crate::push::web_push::parse_subscription_keys;
use crate::push::{SubscriptionClient, TestPushOutcome};
use crate::rate_limit::budgets;
use crate::state::AppState;

#[derive(Debug, Deserialize)]
pub struct PutPushTokenRequest {
    pub token: String,
    pub environment: String,
    /// `alert` (default) or `voip`. Older builds sent VoIP tokens with a `voip:` prefix.
    pub kind: Option<String>,
    /// Base64 of 32 random bytes (alerts only): the notification extension opens the sender's
    /// name with it, so Apple never reads the name.
    pub payload_key: Option<String>,
}

/// `PUT /push/token` — bind an APNs token to this device.
pub async fn put_token(
    State(state): State<AppState>,
    auth: AuthContext,
    Json(body): Json<PutPushTokenRequest>,
) -> Result<StatusCode, AppError> {
    let mut token = body.token.trim();
    let mut kind = body
        .kind
        .as_deref()
        .unwrap_or("alert")
        .trim()
        .to_ascii_lowercase();
    if let Some(rest) = token.strip_prefix("voip:") {
        token = rest;
        kind = "voip".into();
    }
    if kind != "alert" && kind != "voip" {
        return Err(AppError::validation("kind must be 'alert' or 'voip'."));
    }
    if token.is_empty() || token.len() > 200 || !token.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(AppError::validation("Invalid APNs token."));
    }
    let token = token.to_ascii_lowercase();
    let token = token.as_str();
    let environment = body.environment.trim().to_ascii_lowercase();
    if environment != "sandbox" && environment != "production" {
        return Err(AppError::validation(
            "environment must be 'sandbox' or 'production'.",
        ));
    }
    let payload_key = match (&body.payload_key, kind.as_str()) {
        (None, _) => None,
        (Some(key), "alert") => {
            let bytes = BASE64
                .decode(key.trim())
                .map_err(|_| AppError::validation("payload_key must be base64."))?;
            if bytes.len() != 32 {
                return Err(AppError::validation("payload_key must be 32 bytes."));
            }
            Some(bytes)
        }
        (Some(_), _) => {
            return Err(AppError::validation(
                "payload_key belongs to the alert token.",
            ));
        }
    };

    let mut tx = state
        .pool
        .begin()
        .await
        .map_err(|err| AppError::Internal(format!("begin transaction failed: {err}")))?;
    // Human: The same token on another device means a reinstall, or a phone that changed
    // accounts. It moves from this account's other devices, and from a device nothing is
    // pushed to any more (signed out by a password change). Another account's signed-in
    // device keeps it: whoever learned the token would otherwise take that person's
    // notifications and calls for an account of their own (security audit L11). Signing out
    // forgets the device's registration, so switching accounts on one phone never meets this.
    // Agent: one transaction per token, serialized by an advisory lock on it.
    lock_push_address(&mut tx, token).await?;
    sqlx::query(
        r#"
        DELETE FROM push_tokens pt USING devices d
        WHERE pt.device_id = d.id
          AND pt.apns_token = $1 AND pt.kind = $2 AND pt.device_id <> $3
          AND (d.user_id = $4 OR NOT EXISTS (
              SELECT 1 FROM sessions s WHERE s.device_id = d.id AND s.revoked_at IS NULL
          ))
        "#,
    )
    .bind(token)
    .bind(&kind)
    .bind(auth.device_id)
    .bind(auth.user_id)
    .execute(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("release push token failed: {err}")))?;
    let held: bool = sqlx::query_scalar(
        r#"
        SELECT EXISTS (
            SELECT 1 FROM push_tokens WHERE apns_token = $1 AND kind = $2 AND device_id <> $3
        )
        "#,
    )
    .bind(token)
    .bind(&kind)
    .bind(auth.device_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("check push token holder failed: {err}")))?;
    if held {
        tracing::debug!(device_id = %auth.device_id, %kind, "push.token held by another account");
        return Err(AppError::push_token_in_use());
    }
    sqlx::query(
        r#"
        INSERT INTO push_tokens (device_id, kind, apns_token, environment, payload_key, updated_at)
        VALUES ($1, $2, $3, $4, $5, now())
        ON CONFLICT (device_id, kind) DO UPDATE SET
            apns_token = EXCLUDED.apns_token,
            environment = EXCLUDED.environment,
            payload_key = COALESCE(EXCLUDED.payload_key, push_tokens.payload_key),
            updated_at = now()
        "#,
    )
    .bind(auth.device_id)
    .bind(&kind)
    .bind(token)
    .bind(&environment)
    .bind(payload_key)
    .execute(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("upsert push token failed: {err}")))?;
    tx.commit()
        .await
        .map_err(|err| AppError::Internal(format!("commit push token failed: {err}")))?;

    tracing::debug!(device_id = %auth.device_id, %kind, %environment, "push.token registered");
    Ok(StatusCode::NO_CONTENT)
}

/// Holds `address` (an APNs token or a Web Push endpoint) until the transaction ends, so two
/// accounts registering it at once cannot both keep it.
async fn lock_push_address(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    address: &str,
) -> Result<(), AppError> {
    sqlx::query(r#"SELECT pg_advisory_xact_lock(hashtextextended($1, 0))"#)
        .bind(address)
        .execute(&mut **tx)
        .await
        .map_err(|err| AppError::Internal(format!("lock push address failed: {err}")))?;
    Ok(())
}

#[derive(Debug, Deserialize)]
pub struct DeletePushTokenQuery {
    /// `alert` or `voip`; omitted removes both.
    pub kind: Option<String>,
}

/// `DELETE /push/token` — stop APNs pushes to this device.
pub async fn delete_token(
    State(state): State<AppState>,
    auth: AuthContext,
    Query(query): Query<DeletePushTokenQuery>,
) -> Result<StatusCode, AppError> {
    let kind = query.kind.as_deref().map(str::to_ascii_lowercase);
    if let Some(kind) = kind.as_deref()
        && kind != "alert"
        && kind != "voip"
    {
        return Err(AppError::validation("kind must be 'alert' or 'voip'."));
    }
    sqlx::query(
        r#"DELETE FROM push_tokens WHERE device_id = $1 AND ($2::text IS NULL OR kind = $2)"#,
    )
    .bind(auth.device_id)
    .bind(kind)
    .execute(&state.pool)
    .await
    .map_err(|err| AppError::Internal(format!("delete push token failed: {err}")))?;
    Ok(StatusCode::NO_CONTENT)
}

#[derive(Debug, Serialize)]
pub struct WebPushKeyResponse {
    /// The VAPID public key (base64url, uncompressed P-256): `applicationServerKey`.
    pub public_key: String,
}

/// `GET /push/web/key` — what a browser subscribes with.
pub async fn web_key(
    State(state): State<AppState>,
    _auth: AuthContext,
) -> Result<Json<WebPushKeyResponse>, AppError> {
    let public_key = state
        .push
        .web_public_key()
        .ok_or_else(|| AppError::not_found("Web Push is not available on this server."))?;
    Ok(Json(WebPushKeyResponse { public_key }))
}

/// The browser's `PushSubscription.toJSON()`, or the Android app's UnifiedPush endpoint and
/// the RFC 8291 keys it generated, with `"client": "android"`.
#[derive(Debug, Deserialize)]
pub struct WebSubscriptionRequest {
    pub endpoint: String,
    pub keys: WebSubscriptionKeys,
    /// `browser` (absent: what browsers have always sent) or `android`.
    pub client: Option<String>,
}

#[derive(Debug, Deserialize)]
pub struct WebSubscriptionKeys {
    pub p256dh: String,
    pub auth: String,
}

/// The refusal an Android app shows as "this server refuses your distributor".
const REFUSED_DISTRIBUTOR: &str = "This server doesn’t send to that UnifiedPush distributor.";

/// `PUT /push/web/subscription` — this browser's push subscription, or this Android app's
/// (`client: "android"`, an endpoint from its UnifiedPush distributor).
///
/// Human: Browsers subscribe on the push services browsers use. An Android endpoint is on a
/// UnifiedPush server — the built-in public ones, the operator's own
/// (`UNIFIEDPUSH_ALLOWED_HOSTS`), or with `UNIFIEDPUSH_PUBLIC_HOSTS` any public host — and
/// never on Google's (`web_push::android_endpoint`).
pub async fn put_web_subscription(
    State(state): State<AppState>,
    auth: AuthContext,
    Json(body): Json<WebSubscriptionRequest>,
) -> Result<StatusCode, AppError> {
    if state.push.web_public_key().is_none() {
        return Err(AppError::not_found(
            "Web Push is not available on this server.",
        ));
    }
    let client = match body.client.as_deref().map(str::trim) {
        None => SubscriptionClient::Browser,
        Some(value) => SubscriptionClient::parse(value)
            .ok_or_else(|| AppError::validation("client must be 'browser' or 'android'."))?,
    };
    // Stored as parsed: the form the HTTP client will contact.
    let endpoint = state
        .push
        .accept_web_endpoint(body.endpoint.trim(), client)
        .await
        .ok_or_else(|| match client {
            SubscriptionClient::Browser => {
                AppError::validation("endpoint must be an https URL of a browser push service.")
            }
            SubscriptionClient::Android => {
                tracing::debug!(device_id = %auth.device_id, "push.web android endpoint refused");
                AppError::validation(REFUSED_DISTRIBUTOR)
            }
        })?;
    let endpoint = endpoint.as_str();
    let (p256dh, auth_secret) = parse_subscription_keys(&body.keys.p256dh, &body.keys.auth)
        .ok_or_else(|| AppError::validation("keys must be a P-256 point and a 16-byte secret."))?;

    let mut tx = state
        .pool
        .begin()
        .await
        .map_err(|err| AppError::Internal(format!("begin transaction failed: {err}")))?;
    // As for APNs tokens (`put_token`): a browser's or distributor's endpoint moves within
    // the account, never away from another account's signed-in device.
    lock_push_address(&mut tx, endpoint).await?;
    sqlx::query(
        r#"
        DELETE FROM web_push_subscriptions w USING devices d
        WHERE w.device_id = d.id
          AND w.endpoint = $1 AND w.device_id <> $2
          AND (d.user_id = $3 OR NOT EXISTS (
              SELECT 1 FROM sessions s WHERE s.device_id = d.id AND s.revoked_at IS NULL
          ))
        "#,
    )
    .bind(endpoint)
    .bind(auth.device_id)
    .bind(auth.user_id)
    .execute(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("release web push endpoint failed: {err}")))?;
    // A browser's endpoint is shared by the accounts signed in on that browser, one row each. An
    // Android app's belongs to one account: no other account's live device may hold it beside
    // an Android row, whichever kind registers second.
    let held: bool = sqlx::query_scalar(
        r#"
        SELECT EXISTS (
            SELECT 1 FROM web_push_subscriptions
            WHERE endpoint = $1 AND device_id <> $2 AND (client = 'android' OR $3 = 'android')
        )
        "#,
    )
    .bind(endpoint)
    .bind(auth.device_id)
    .bind(client.as_str())
    .fetch_one(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("check web push endpoint holder failed: {err}")))?;
    if held {
        tracing::debug!(device_id = %auth.device_id, "push.web endpoint held by another account");
        return Err(AppError::push_token_in_use());
    }
    sqlx::query(
        r#"
        INSERT INTO web_push_subscriptions (device_id, endpoint, p256dh, auth, client, updated_at)
        VALUES ($1, $2, $3, $4, $5, now())
        ON CONFLICT (device_id) DO UPDATE SET
            endpoint = EXCLUDED.endpoint,
            p256dh = EXCLUDED.p256dh,
            auth = EXCLUDED.auth,
            client = EXCLUDED.client,
            updated_at = now()
        "#,
    )
    .bind(auth.device_id)
    .bind(endpoint)
    .bind(p256dh)
    .bind(auth_secret)
    .bind(client.as_str())
    .execute(&mut *tx)
    .await
    .map_err(|err| AppError::Internal(format!("save web push subscription failed: {err}")))?;
    tx.commit()
        .await
        .map_err(|err| AppError::Internal(format!("commit web push subscription failed: {err}")))?;

    // Never the endpoint: its path is the subscription's secret push token.
    tracing::debug!(device_id = %auth.device_id, client = client.as_str(), "push.web subscribed");
    Ok(StatusCode::NO_CONTENT)
}

/// `PUT /push/web/wake-subscription` — this browser's endpoint, for the push that tells this
/// device it was removed and nothing else (plan step 9, D1).
///
/// Human: The browser's notifications may belong to another account kept on it, which holds
/// the endpoint (`409 PUSH_TOKEN_IN_USE` above). This account still has to learn at once that
/// it was removed, so it registers the same endpoint here. Several accounts may: nothing but a
/// removal is ever sent to it, so whoever registers someone else's endpoint can only cause
/// their own removal notice there, which that browser shows as a neutral line and ignores.
/// Browsers only: the Android app has an endpoint of its own.
/// Agent: same checks as `put_web_subscription` (VAPID key, browser endpoint, keys); UPSERT
/// web_push_wake_subscriptions by device_id.
pub async fn put_web_wake_subscription(
    State(state): State<AppState>,
    auth: AuthContext,
    Json(body): Json<WebSubscriptionRequest>,
) -> Result<StatusCode, AppError> {
    if state.push.web_public_key().is_none() {
        return Err(AppError::not_found(
            "Web Push is not available on this server.",
        ));
    }
    let endpoint = state
        .push
        .accept_web_endpoint(body.endpoint.trim(), SubscriptionClient::Browser)
        .await
        .ok_or_else(|| {
            AppError::validation("endpoint must be an https URL of a browser push service.")
        })?;
    let (p256dh, auth_secret) = parse_subscription_keys(&body.keys.p256dh, &body.keys.auth)
        .ok_or_else(|| AppError::validation("keys must be a P-256 point and a 16-byte secret."))?;
    sqlx::query(
        r#"
        INSERT INTO web_push_wake_subscriptions (device_id, endpoint, p256dh, auth, updated_at)
        VALUES ($1, $2, $3, $4, now())
        ON CONFLICT (device_id) DO UPDATE SET
            endpoint = EXCLUDED.endpoint,
            p256dh = EXCLUDED.p256dh,
            auth = EXCLUDED.auth,
            updated_at = now()
        "#,
    )
    .bind(auth.device_id)
    .bind(endpoint.as_str())
    .bind(p256dh)
    .bind(auth_secret)
    .execute(&state.pool)
    .await
    .map_err(|err| AppError::Internal(format!("save web push wake-up failed: {err}")))?;
    // Never the endpoint: its path is the subscription's secret push token.
    tracing::debug!(device_id = %auth.device_id, "push.web wake-up registered");
    Ok(StatusCode::NO_CONTENT)
}

/// `DELETE /push/web/wake-subscription` — no removal push through this browser's endpoint.
pub async fn delete_web_wake_subscription(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<StatusCode, AppError> {
    sqlx::query(r#"DELETE FROM web_push_wake_subscriptions WHERE device_id = $1"#)
        .bind(auth.device_id)
        .execute(&state.pool)
        .await
        .map_err(|err| AppError::Internal(format!("delete web push wake-up failed: {err}")))?;
    Ok(StatusCode::NO_CONTENT)
}

/// `DELETE /push/web/subscription` — stop Web Push to this browser.
pub async fn delete_web_subscription(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<StatusCode, AppError> {
    sqlx::query(r#"DELETE FROM web_push_subscriptions WHERE device_id = $1"#)
        .bind(auth.device_id)
        .execute(&state.pool)
        .await
        .map_err(|err| AppError::Internal(format!("delete web push subscription failed: {err}")))?;
    Ok(StatusCode::NO_CONTENT)
}

/// `POST /push/test` — a notification to this device through its relay, even while the app
/// is open, so the settings screen can prove the whole path works.
pub async fn test_push(
    State(state): State<AppState>,
    auth: AuthContext,
) -> Result<Json<TestPushOutcome>, AppError> {
    state
        .rate_limiter
        .check_budget(
            "push_test_device",
            &auth.device_id.to_string(),
            budgets::PUSH_TEST_DEVICE,
        )
        .await?;
    let outcome = state.push.send_test(auth.user_id, auth.device_id).await;
    tracing::debug!(
        device_id = %auth.device_id,
        channel = ?outcome.channel,
        status = outcome.status,
        "push.test"
    );
    Ok(Json(outcome))
}
