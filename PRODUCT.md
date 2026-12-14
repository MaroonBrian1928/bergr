<!-- impeccable:product-schema 1 -->
# Product

Bergr: "the shepherd for your agent herd." A native iPhone, iPad and Mac app for the terminal
coding agents (Claude Code, Codex, Antigravity) that herdr runs on the user's own machines.

## Platform

adaptive

## Stack

SwiftUI app (iOS and macOS targets sharing `bergr/`), UIKit terminal canvas, Swift packages in
HerdrKit; small Python helpers run on the user's machines over SSH.

## Users

Developers who run several coding agents at once on their own computers and servers, and check on
them from their phone. Technical, opinionated, live in terminals. (Inferred from the README and
the owner's use.)

## Product Purpose

Watch every agent at once, see which need you, answer in a tap, read the work as a chat instead of
a terminal.

## Positioning

Native and private: SSH straight to your machines, Apple's on-device model for summaries, no
middle server for the work itself.

## Operating Context

Mostly on an iPhone, glanced at between other things, often while the agents work on a Mac or a
Linux box elsewhere.

## Capabilities and Constraints

Can read what the agents leave on each machine (prompt history, transcripts, session files) over
SSH. Year-in-review ("Wrapped") is computed on the machines; only totals and, if the user opts in,
short prompt snippets reach the phone.

## Brand Commitments

Terminal heritage: real terminal rendering (libghostty), terminal themes that can restyle the whole
app (App Looks, e.g. Miami), bundled monospace fonts. The app's icon is a shepherd's crook motif.
(Inferred from the codebase.)

## Product Principles

- Respect the user's machines and data: say what is read and what is sent, before doing it.
- One glance, one tap.

## Accessibility & Inclusion

Dynamic Type and VoiceOver on native screens; reduced motion respected.
