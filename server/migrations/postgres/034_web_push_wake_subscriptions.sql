-- A browser's push endpoint registered by a device for one thing only: the push that tells it
-- this device was removed (docs/web-account-storage-plan.md step 9, D1).
--
-- One browser can keep several accounts, and its one endpoint belongs to one account's
-- notifications (`web_push_subscriptions_endpoint_idx`). Another account signed in on the same
-- browser registers the endpoint here instead, so its removal still reaches the browser at once.
-- No unique index on the endpoint: several accounts may hold the same one. Nothing but
-- `device_removed` is ever sent to a row here.
CREATE TABLE web_push_wake_subscriptions (
    device_id UUID PRIMARY KEY REFERENCES devices (id) ON DELETE CASCADE,
    endpoint TEXT NOT NULL,
    p256dh BYTEA NOT NULL,
    auth BYTEA NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT web_push_wake_subscriptions_p256dh_len CHECK (length(p256dh) = 65),
    CONSTRAINT web_push_wake_subscriptions_auth_len CHECK (length(auth) = 16)
);
