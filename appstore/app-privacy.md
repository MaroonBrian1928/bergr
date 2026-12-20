# App Privacy answers (App Store Connect → App Privacy)

Based on what the app and the relay actually do (see privacy-policy.md and relay/src/index.js).

**Do you or your third-party partners collect data from this app?** Yes, only with notifications on
(they come through the helpers on the user's computers): the push token, and each computer's
check-ins. The App Store build has no Live Activity and no "Bergr stays running" (Debug only).

| Data type | Collected | Linked to the user | Tracking | Purpose |
|---|---|---|---|---|
| Identifiers → Device ID (the APNs push token) | Yes, only when updates come through the helpers | No (no account; the relay knows nothing else about the person) | No | App Functionality |
| Other Data (each computer's check-in: its name, how many agents need you / are working / are done, the helper version, when it was last heard) | Yes, only with notifications on | No | No | App Functionality |

Everything else: **not collected**. Specifically:

- Contact info, health, financial, location, contacts, browsing and search history, purchases: no.
- User content (agent conversations, terminal output, images): **not collected**. It travels
  directly between the device and the user's own computers over SSH; alerts through the relay are
  end-to-end encrypted, so the relay can't read them.
- Diagnostics, usage data: no analytics or crash reporting SDKs.
- The hashed IP address used for rate limiting is handled by Cloudflare's rate limiter and not
  stored by Bergr; Apple treats data processed only transiently like this as not collected.
- Location: not used in the App Store build.
- Check-ins are kept per computer and dropped 30 days after a computer stops sending them; all of
  it goes when the registration is deleted (notifications off).
- "Went quiet" alerts: the relay writes these itself from a check-in (computer name, agents
  working), unencrypted, and sends them through APNs. Covered by the check-in row above.
- Answers from notification buttons: sealed on the device for the computer, held by the relay at
  most 10 minutes and deleted on pickup; the relay can't read them, so not collected.
- Linked: the records hang off a random registration secret and the push token, with no account or
  contact details. "Not linked" is our reading; declaring them linked is the safer choice if
  unsure.

**Tracking:** No. `PrivacyInfo.xcprivacy` declares `NSPrivacyTracking` false.

Note: whether an APNs token counts as a "Device ID" is a judgement call (it identifies the app
install, not the person). Declaring it is the conservative choice and costs nothing.
