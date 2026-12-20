# Push relay protocol v3

Breaking change (TestFlight only): no compatibility with v2 clients, helpers or relay data. Goal:
the relay and Apple learn as little as possible, and one compromised machine can't act for others.
Shared crypto test vector: docs/push-v3-vector.json (every implementation must reproduce it).

## Keys and ids (phone)

- root: 32 random bytes; routing: 32 random bytes. Both new (never reuse the v2 alert key), kept in
  the Keychain in the App Group access group (kSecAttrAccessibleAfterFirstUnlock), services
  "dev.bergr.push.v3.root" and "dev.bergr.push.v3.routing". The v2 alert key (keychain service
  "dev.bergr.push.alertKey" and App Group defaults "bergr.push.alertKey") is deleted.
- Machine id: m = b64url_nopad(HMAC-SHA256(routing, "bergr-v3-machine|" + hostUUID.uuidString + "|" + generation))[:22].
  generation: Int per host, starts at 1, +1 when the machine's helper credential is revoked/reissued.
- Machine key (64 bytes): HMAC-SHA256(root, "bergr-v3-machine-enc|" + m) ‖ HMAC-SHA256(root, "bergr-v3-machine-mac|" + m).
  enc = key[0:32], mac = key[32:64]. A helper gets only its machine key, never root or routing.
- The phone keeps m → hostUUID in App Group defaults "bergr.push.v3.machines" ([String: String]),
  so the extension can map an alert to a host. An m not in the map is unknown: generic alert, no routing.

## Envelopes

keystream(enc, nonce, n) = first n bytes of HMAC-SHA256(enc, nonce ‖ uint32be(0)) ‖ HMAC-SHA256(enc, nonce ‖ uint32be(1)) ‖ …
seal(ver, ad, plain): nonce = 16 random bytes; c = plain XOR keystream; tag = HMAC-SHA256(mac, [ver] ‖ nonce ‖ uint32be(len(ad)) ‖ ad ‖ c);
e = base64(standard, padded)([ver] ‖ nonce ‖ c ‖ tag). Verify the tag in constant time before decrypting.
Plaintext = compact JSON with sorted keys, UTF-8, then padded with ASCII spaces to the next multiple of 256 bytes
(JSON parsers ignore trailing whitespace). e must be at most 3000 characters.

- Alert (ver 0x04), ad = "bergr-v3-alert" ‖ 0x00 ‖ m. Plain: {"t": title ≤100, "b": body ≤400, "addr": terminal
  address ≤64, "k": "alert"|"quiet"|"health", "i": 32 hex random event id, "x": expiry unix seconds,
  optional "q": {"title","options","keys"} (as v2), optional "a": 32-hex answerID}.
  Expiry: alerts now+3600, quiet now+86400. The phone drops an alert whose x is past or more than 48 h ahead,
  or whose i it has seen (keep the last 256 ids in App Group defaults "bergr.push.v3.seen"): it then shows the
  generic text, no answer buttons, no routing.
- Answer (ver 0x05), ad = "bergr-v3-answer" ‖ 0x00 ‖ m ‖ 0x00 ‖ answerID. Plain: {"choice": "yes"|"no"|0…8,
  "id": answerID, "m": m}; the opener checks id and m match.
- Collapse id: c = b64url_nopad(HMAC-SHA256(mac, "bergr-v3-collapse|" + kind + "|" + addr))[:22], kind "question"
  for an alert with "q", else "alert". (A finished agent never replaces a pending question.)

## Credentials

"<route>.<secret>": route = b64url_nopad(16 random bytes) (22 chars), secret = b64url_nopad(32 random bytes)
(43 chars). The relay keeps only SHA-256(secret) (hex). Route names the device's Durable Object.
Sent as "Authorization: Bearer <credential>". Admin = the phone's; helper = one per machine.

## Relay endpoints (all responses have "Cache-Control: no-store"; errors {"error": "..."})

- POST /v1/register {token: hex 64–200, bundle_id, sandbox: bool} → 200 {credential} (admin). Requires
  env.ALLOWED_BUNDLE_IDS (comma list) and env.IP_HASH_KEY, else 503. Rate limit REGISTER_LIMITER keyed by
  hex(HMAC-SHA256(IP_HASH_KEY, "register|" + YYYY-MM-DD (UTC) + "|" + ip)). Stores {token, bundle_id, sandbox}; no timestamps.
- DELETE /v1/register (admin) → 204; deletes everything for the route.
- POST /v1/helpers (admin) {machine: m} → 200 {credential} (helper for m). Replaces any earlier credential for m
  and clears m's heartbeat and answers. At most 20 machines → 400 "too many machines".
- DELETE /v1/helpers (admin) {machine} → 204: revokes, clears its heartbeat and answers.
- POST /v1/push (helper) {e, c, level?: "active"|"passive"} → 200 {ok: true}. Rate limit 120/h per machine.
  APNs: headers apns-push-type alert, apns-topic bundle_id, apns-collapse-id c; body
  {"aps": {"alert": {"title": "Bergr", "body": "New activity on a machine"}, "mutable-content": 1, "sound": "default",
  "thread-id": m, "interruption-level"?: level}, "m": m, "e": e}. No plaintext form.
- POST /v1/heartbeat (helper) {quiet?: e} → 200 {ok: true}. Stores hb {at, quiet (or null), alerted: false}.
  Helpers beat every 5 minutes; quiet is present only while that machine's agents work and the phone wants error alerts.
- GET /v1/machines (admin) → 200 {machines: [{id: m, at}], now}.
- POST /v1/answer (admin) {m, id: 32 hex, e} → 204 (≤16 kept per m, 120/h). GET /v1/answers (helper) →
  200 {answers: [{id, e}]}, deleted as read.
- POST /v1/pair with "Authorization: Pair <token>" (token [A-Za-z0-9_-]{22,64}), body ≤4096 bytes → 204,
  create-only (409 if a message exists or was taken for this token). GET /v1/pair (same header) → 200 body once,
  then 404. Mailbox in its own Durable Object (class Pair) named SHA-256(token); gone after 5 minutes.
  Rate limit PAIR_LIMITER keyed by HMAC(IP_HASH_KEY, "pair|" + day + "|" + ip).
- Unknown or revoked credential → 401. APNs 410 or 400 BadDeviceToken → the registration is deleted, push answers 410.
- Removed: KV registrations, /v1/prefs, /v1/activity*, Live Activity relay updates, the cron sweep,
  the /pair/<token> path, badges from the relay, the plaintext push.

Device Durable Object keys: reg, admin (hash), h:<m> → helper hash (and a reverse index), hb:<m>, a:<m>, idle
(last admin call). One alarm at the earliest deadline:
- quiet: hb with quiet, not alerted, at older than 15 minutes → send the stored e as an alert
  (aps alert "Bergr"/"A machine went quiet", mutable-content, thread-id m, interruption-level active; "m", "e"),
  set alerted. 410 → delete registration.
- hb older than 24 h → deleted. Answers older than 10 minutes → deleted. No admin call for 90 days → everything deleted.
Reads enforce the same expiry. Logs: only fixed strings and an allowlisted APNs reason; never tokens, ids, bodies.
wrangler.toml: observability, logs and traces disabled; no KV namespace, no crons; DO classes Device and Pair.

## Helper (bergr-notify) push.json device entry

{"id": installation id (random, from the phone), "relay": URL, "credential": helper credential,
 "machine": m, "key": base64 machine key (64 bytes), "errors": bool, "alerts": bool, "prefs": {...as v2}}
(no "secret", no raw alert key, no "host_id"). User-Agent "bergr-notify" (no version). Never sends text in the
clear: if sealing fails, the alert is skipped and logged. Answers: GET /v1/answers, opened with ver 0x05 and its m.
No Live Activity posts. quiet-drops.json is keyed by the device "id". Files with secrets are 0600.
The phone writes this over SSH through stdin (as today), replacing any entry with the same "id".
