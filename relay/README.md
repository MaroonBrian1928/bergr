# bergr-relay

Cloudflare Worker + Durable Objects that relay push notifications from a user's machines to the Bergr iOS app through APNs. Protocol v3: see `docs/push-v3.md` (no v2 compatibility). The relay stores the minimum: the APNs token, a credential hash per helper, last-heartbeat records and short-lived opaque answer envelopes. Alert text is end-to-end encrypted; Apple and the relay see only a generic alert.

## Deploy

1. `npm i`, `npx wrangler login`
2. Secrets (`npx wrangler secret put <NAME>`): `APNS_TEAM_ID`, `APNS_SANDBOX_KEY_ID`, `APNS_SANDBOX_KEY`, `APNS_PRODUCTION_KEY_ID`, `APNS_PRODUCTION_KEY`, `IP_HASH_KEY` (random, 32+ bytes; keys the rate limiter).
3. Var `ALLOWED_BUNDLE_IDS` (comma list). Registration answers 503 without it or `IP_HASH_KEY`.
4. Check the `[[ratelimits]]` `namespace_id`s, then `npx wrangler deploy`. Existing KV data is not used any more (no KV binding).

**Deploying v3 breaks older builds**: apps and helpers that speak v2 stop getting notifications until they update (and re-register). Deploy together with, or after, the app release that speaks v3.

Tests: `npm test` (no wrangler needed).

## Credentials and storage

`<route>.<secret>`: the route names the device's Durable Object (`Device`), only SHA-256(secret) is kept. The phone holds the admin credential; each machine's helper gets its own, which can only push, heartbeat and fetch answers for that machine. Logs and traces are disabled; code logs only fixed strings and an allowlisted APNs reason.

Pairing mailboxes (`Pair`, named by SHA-256 of the token) hold one message for 5 minutes, read once.
