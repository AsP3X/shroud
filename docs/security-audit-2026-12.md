# Security assessment, December 2026

An authorized external assessment of the owner's server estate on 2026-12-09, run by the owner
with their own tooling. This file records the Shroud findings (A1 to A5) and their fixes. The
findings about other services on the same host (Nginx Proxy Manager, Portainer, Jellyfin, open
ports and stale virtual hosts) are not Shroud code. They live in the owner's runbook for that
host. The fixes below were written from source and tested locally. They have not been deployed
or checked against the live server.

## Summary

| # | Severity | Area | Finding | Status | Tests |
| - | -------- | ---- | ------- | ------ | ----- |
| A1 | Medium | Server | Registration had only the login budget (10 a minute per IP, shared with login), so one address could create accounts continuously | Fixed | `api_rate_limit`: `registration_is_rate_limited_per_ip_and_leaves_other_ips_alone`, `registrations_from_one_ipv6_64_share_the_ip_budget`; `rate_limit_check::every_budget_is_enforced_in_process` |
| A2 | High (lead) | Server, deploy | With no `*_MIN_VERSION`, builds that accept forged unsigned messages are still served, and nothing said so | Fixed (warning; minimum is the operator's to set) | `client_version`: `platforms_without_a_minimum_are_named_for_the_boot_warning`, `a_spoofed_or_mangled_header_cannot_slip_an_old_app_past_the_minimum` |
| A3 | Medium | Deploy | The console shares the messenger's origin unless `ADMIN_HOST` is set, and the deploy never suggested setting it | Fixed (prompt and warning; opt-in, since the host needs DNS and TLS) | `web/scripts/test-admin-host.sh` (`npm run test:nginx`) |
| A4 | Low | Nebular | `/health` and `/health/ready` give anyone the node and instance ids, storage classes, replication lag and readiness checks | Fixed in `nebular-os` (`NOS_HEALTH_TOKEN`); its example compose now publishes on 127.0.0.1 | `nebular-os` `tests/integration.rs`: `health_details_need_the_health_token_when_one_is_set` |
| A5 | Hygiene | Data | Five test accounts are left from the assessment | Owner deletes them in the console | — |

## A1: registration budget

`POST /auth/register` now counts two more per-IP budgets after the shared `auth_ip` one:
`REGISTER_IP` (3 an hour) and `REGISTER_IP_DAY` (10 a day), in `rate_limit::budgets`. Every attempt
counts, before any Argon2 work, so a taken name costs the same as a new one. IPv6 clients are
counted per /64, as for every IP budget. Over a budget the answer is the usual
`429 RATE_LIMITED` with `Retry-After`. Registration stays open. An invite code or operator
approval would be a product decision and is not built.

The console's Rate limits page lists the two budgets, and its check tries them.

## A2: minimum app versions

The version gate already refused, once any minimum is set, every request that doesn't name an app
at or above it. That covers a missing header, an unreadable version, an unknown platform, and a
header spelled differently (`IOS/9.9`, `ios /1.1`). The new unit test pins those cases. Health checks,
`GET /client-version` and `GET /auth/username-kdf` stay open on purpose, so an old app can still learn
that it has to update.

The API now logs a warning at every start while either minimum is empty. To close the lead, once
the current builds are out:

```
IOS_MIN_VERSION=1.1
ANDROID_MIN_VERSION=<VERSION_NAME of the APK you ship now>
```

Then run `./deploy.sh`. Web tabs need nothing: an old one that sends no header gets `426`, and a reload
fixes it.

## A3: the console's own host

`./deploy.sh --admin` and `.\deploy.ps1 -Admin` now warn while `ADMIN_HOST` is empty. From a
terminal they offer `admin.` plus the web host. They write the value only if the operator accepts:
the host needs a DNS record and TLS (an NPM proxy host to `http://shroud-web:80`) before it answers.
Without a terminal, or with `--yes`, they only warn. `web/scripts/test-admin-host.sh` runs the
web image's nginx with each setting. It checks that the web host answers `404` on `/admin` and
`/api/admin`, including `//admin/`, `/%61dmin/` and `/api//admin/`, and that the console's host
serves only the console. With `ADMIN_HOST` set, the `__Host-admin` cookie is host-only on the
console's host, so the messenger's origin never receives it.

## A4: Nebular health details

In `nebular-os`, `NOS_HEALTH_TOKEN` follows the `NOS_METRICS_TOKEN` pattern. When it is set,
`/health` and `/health/ready` answer only `{"status":"ok"}`, `{"status":"ready"}` or
`503 {"error":"not ready"}`, unless the request sends `Authorization: Bearer <token>`. Status codes
don't change, so container probes need no token. Shroud's compose passes `NOS_HEALTH_TOKEN`
through. The pinned Nebular 0.2.0 ignores it, so it takes effect only once a Nebular release with
the change is pinned. Closing port 9000 to the internet is the main fix. Shroud's own compose
already publishes it on 127.0.0.1 only.

## A5: removing the test accounts

The console finds accounts by id only, since usernames are stored as salted hashes. The
assessment's register responses hold each account's `user.id`. If those are lost, list the
accounts created that day, read-only:

```
docker exec -i shroud-postgres psql -U shroud -d shroud -c \
  "SELECT id, created_at FROM public.users WHERE deleted_at IS NULL
   AND created_at >= '2026-12-09' AND created_at < '2026-12-10' ORDER BY created_at;"
```

Then, in the console: **Users**, search by the id's first characters, open the account, choose
**Delete account**, and type the full id to confirm. This writes `user.delete` to the audit log.
It runs the same code as a user deleting their own account (`delete_user_account`), in one
transaction:

- Every device is revoked. Its sessions are revoked, and its identity key, signed and one-time
  prekeys, push tokens, Web Push subscriptions and wake subscriptions, notification settings and
  PIN guards are deleted. Undelivered messages to it are dropped, and its sealed name is cleared.
- Chats are cleared for both sides, and Saved Messages is deleted.
- Contacts, contact requests, blocks, hides, reads, mutes, sealed contact names and the message
  quota row are deleted, and calls are ended.
- Every blob the account uploaded is deleted from the media store after the commit. A blob the
  store refuses stays unlinked, and the orphan GC retries it.
- The `users` row stays as a placeholder with `deleted_at` set. Its username hash, share code and
  password hash are cleared, so the name can be registered again. Revoked device rows stay
  because delivered messages reference them.

The probe accounts had no contacts, so no real user sees a "Deleted account" row.
