# App Privacy answers (App Store Connect → App Privacy)

Based on what the app and the relay actually do (see privacy-policy.md, docs/push-v3.md and
relay/src/index.js).

**Do you or your third-party partners collect data from this app?** Yes, only with notifications on:
the push token.

| Data type | Collected | Linked to the user | Tracking | Purpose |
|---|---|---|---|---|
| Identifiers → Device ID (the APNs push token) | Yes, only with notifications on | No | No | App Functionality |

Everything else: **not collected**.

- User content (conversations, terminal output, images, notification text, answers from
  notification buttons, "went quiet" alerts): end-to-end encrypted or never sent to the relay; the
  relay can't read it, so not collected.
- Per-computer check-in times and credential hashes: operational data with no content, deleted after
  24 hours (check-ins), 90 days idle or when notifications are turned off. No Other Data row.
- IP addresses: only a keyed hash that rotates daily, for rate limiting; not stored otherwise.
- No logs, analytics, crash reporting, location (App Store build), contacts or tracking.
- Not linked: no account, name or contact details; the records hang off a random secret and the
  push token.

**Tracking:** No. `bergr/PrivacyInfo.xcprivacy` declares `NSPrivacyTracking` false and Device ID only.

## Encryption export compliance

`ITSAppUsesNonExemptEncryption` is NO (`INFOPLIST_KEY_ITSAppUsesNonExemptEncryption` in the iOS
and Mac targets). Bergr uses only standard, published cryptography: SSH (through Citadel/swift-crypto),
TLS, and Apple CryptoKit for end-to-end push encryption. That's exempt (standard protocols in a
mass-market app, Category 5 Part 2 note 3 / §740.17(b)(1)); no export documentation needed.
