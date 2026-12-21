# Bergr privacy policy

Effective December 20, 2026.

Bergr is an app for watching and talking to the coding agents on your own computers. It has no
account, no analytics, no advertising and no tracking.

## What stays on your device and your computers

Bergr connects directly from your iPhone, iPad or Mac to computers you add, over SSH. What it shows
(your agents' conversations, terminals, files and images) comes from those computers and goes back to
them. It is not sent to the developer or to anyone else.

Your SSH keys are made and kept on your device (in the Secure Enclave where possible) and never
leave it. The machines you add and your settings are stored on your device.

## Notifications through the helpers (optional)

When you turn on notifications, a small helper on each of your computers sends updates to your
device through Bergr's push relay. For your device, the relay stores only:

- your device's push token from Apple, and the app's identifier (and whether it's a development build),
- one-way hashes of the credentials your device and each computer's helper use; never the credentials,
- for each computer, the time of its last check-in, and an encrypted "went quiet" alert that its
  helper prepared in advance. A check-in is deleted after 24 hours.

What the relay passes on is encrypted on your computer with a key only your device has, and decrypted
on your device: neither the relay nor Apple can read it; Apple sees only a generic alert. If a computer
stops checking in while its agents were working, the relay sends that computer's prepared alert, still
encrypted, with the generic text "A machine went quiet".

When you answer an agent from a notification's buttons, the answer is encrypted on your device for
that computer. The relay holds it until the computer picks it up, at most 10 minutes, and deletes it
then. The relay can't read it.

The relay keeps no logs and no other database. To limit abuse it counts requests per network
address, using a keyed hash of the address that changes every day, never the address itself.
A registration that hasn't been used for 90 days is deleted. Turning notifications off deletes the
registration and everything stored with it right away.

The relay runs on Cloudflare Workers; notifications are delivered by Apple Push Notification service.

## Pairing a phone from the Mac

When you pair an iPhone from Bergr on a Mac, the phone sends its SSH public key, encrypted so only
that Mac can read it, through the relay. The relay holds it for at most five minutes and only until
the Mac picks it up. No private key leaves either device.

## On your device

Unsent message drafts and your approval rules are kept in a file protected by the device's data
protection and excluded from iCloud and device backups. Text Bergr copies stays on this device
(not shared through Universal Clipboard) and is cleared from the clipboard after 10 minutes.

## Dictation

When you dictate a message, Bergr uses Apple's speech recognition, on your device when it supports
that. Otherwise Apple processes the audio under Apple's own privacy policy.

## Children

Bergr is a developer tool and isn't directed at children.

## Changes and contact

Changes to this policy are published here, with a new effective date. Questions:
https://github.com/MaroonBrian1928/bergr/issues
