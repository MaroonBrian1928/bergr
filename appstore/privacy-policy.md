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
device through Bergr's push relay. The relay stores:

- your device's push token from Apple,
- the app's identifier, and whether it's a development build,
- when the registration was made, and your choices for the app icon badge and error alerts,
- for each computer, its latest check-in: the computer's name, how many agents need you, are working
  and are done, the helper's version, and when it was last heard from. These let Bergr tell you when
  a computer goes quiet. A computer's check-in is dropped 30 days after it stops sending them.

Notifications are encrypted on your computer with a key only your device has, and decrypted on your
device: the relay passes them to Apple's push service without being able to read them. One kind is
not: when a computer stops checking in while its agents were working, the relay itself writes a
"went quiet" notification from that computer's check-in (its name and how many agents were working)
and sends it through Apple's push service.

When you answer an agent from a notification's buttons, the answer is encrypted on your device for
that computer, and the relay holds it until the computer picks it up, at most 10 minutes; it's
deleted once picked up. The relay can't read it.

To limit abuse, the relay limits registrations per network address, using a one-way hash of the
address rather than the address itself; Bergr doesn't store it. Turning notifications off
deletes the registration and everything stored with it. Removing a computer's helper stops its
check-ins; that computer's last check-in is dropped after 30 days.

The relay runs on Cloudflare Workers; notifications are delivered by Apple Push Notification service.

## Pairing a phone from the Mac

When you pair an iPhone from Bergr on a Mac, the phone sends its SSH public key, encrypted so only
that Mac can read it, through the relay. The relay holds it for at most five minutes, until the Mac
picks it up. No private key leaves either device.

## Dictation

When you dictate a message, Bergr uses Apple's speech recognition, on your device when it supports
that. Otherwise Apple processes the audio under Apple's own privacy policy.

## Children

Bergr is a developer tool and isn't directed at children.

## Changes and contact

Changes to this policy are published here, with a new effective date. Questions:
https://github.com/MaroonBrian1928/bergr/issues
