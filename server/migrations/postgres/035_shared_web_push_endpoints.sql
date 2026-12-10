-- One browser can keep several accounts signed in, and has one push endpoint
-- (docs/web-account-switching-plan.md §4). Each account's device on it registers the endpoint in
-- its own row, so the browser gets every account's notifications; the service worker shows the
-- ones for an account that is not open as a neutral line.
--
-- The endpoint is no longer unique. A row only adds a recipient, encrypted with that row's own
-- keys, so registering someone else's endpoint takes nothing from its holder. An Android app's
-- endpoint stays one account's: `put_web_subscription` refuses to share it, under the advisory
-- lock it takes on the endpoint.
DROP INDEX web_push_subscriptions_endpoint_idx;
CREATE INDEX web_push_subscriptions_endpoint_lookup_idx ON web_push_subscriptions (endpoint);
