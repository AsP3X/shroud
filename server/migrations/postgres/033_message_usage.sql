-- How many bytes of message ciphertext each account has stored, for the per-account quota.
-- Human: A message is kept until both people have cleared it, and Saved Messages needs no
-- contact, so without a quota one account could fill the database at the send rate limit, about
-- 11 GiB a day (security audit 2026-11-30). Summing an account's messages on every send would
-- read all of them each time, so the total is kept here and a trigger moves it whenever a
-- message's ciphertext is stored, cleared or deleted. A trigger, not the handlers: ciphertext
-- goes away in many places (unsend, chat delete, the purge once both sides cleared, cascades
-- from a deleted conversation or account), and a path that forgot to subtract would lock its
-- account out of sending for good.
-- Agent: DB forward-only. WRITTEN only by the trigger `messages_usage` on `messages`; READ by
-- routes::messages::send_message, which refuses a send that takes `bytes` past
-- MESSAGE_QUOTA_MIB. Counts `messages.ciphertext` by `sender_user_id`; reactions are not counted.
-- The function names its tables through a fixed search_path and holds no rights of its own
-- (SECURITY INVOKER): it does what the role changing `messages` may do anyway.

CREATE TABLE message_usage (
    user_id UUID PRIMARY KEY REFERENCES users (id) ON DELETE CASCADE,
    bytes BIGINT NOT NULL DEFAULT 0
);

INSERT INTO message_usage (user_id, bytes)
SELECT sender_user_id, sum(octet_length(ciphertext))
FROM messages
WHERE ciphertext IS NOT NULL
GROUP BY sender_user_id;

CREATE FUNCTION messages_usage_move() RETURNS trigger
LANGUAGE plpgsql
SET search_path = pg_catalog, public
AS $$
DECLARE
    stored BIGINT := 0;
    dropped BIGINT := 0;
BEGIN
    IF TG_OP <> 'DELETE' THEN
        stored := coalesce(octet_length(NEW.ciphertext), 0);
    END IF;
    IF TG_OP <> 'INSERT' THEN
        dropped := coalesce(octet_length(OLD.ciphertext), 0);
    END IF;

    IF stored > dropped THEN
        INSERT INTO message_usage (user_id, bytes)
        VALUES (NEW.sender_user_id, stored - dropped)
        ON CONFLICT (user_id) DO UPDATE SET bytes = message_usage.bytes + EXCLUDED.bytes;
    ELSIF dropped > stored THEN
        -- No row to update when the account itself is being deleted: its total went with it.
        UPDATE message_usage
        SET bytes = greatest(0, bytes - (dropped - stored))
        WHERE user_id = OLD.sender_user_id;
    END IF;
    RETURN NULL;
END;
$$;

CREATE TRIGGER messages_usage
AFTER INSERT OR DELETE OR UPDATE OF ciphertext ON messages
FOR EACH ROW EXECUTE FUNCTION messages_usage_move();
