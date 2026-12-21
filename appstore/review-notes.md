# App Review notes

Paste into App Store Connect → App Review Information → Notes. Sign-in required: **No**.

---

Bergr is a client for herdr, an open-source tool that runs AI coding agents (such as Claude Code,
Codex and Antigravity) on a developer's own computers. Bergr connects to those computers over SSH to
show the agents and their conversations. It has no account and no server of its own for content.

No server or account is needed to review Bergr. The three demo machines, their terminals and five
conversations run locally from scripts. They make no SSH connections. If you have already added
real machines, those connections and enabled notifications can still operate. Other app features,
including purchases and update checks, may use the network.

1. Tap **Try the Demo** on the empty Agents list, or **Settings → Try Demo**. Use **Reset Demo**
   in Settings to replay the examples. Demo machines disappear when the app process ends.
2. Open **Add a dark mode toggle** to see a Claude conversation. Expand a tool group to see the
   failed test and its fix. Drag left for timestamps. Open Changes for the diff and Usage for plan
   limits and history. The terminal button shows the simulated terminal behind the chat.
3. Open **Run the database migration?** and tap **Yes**. Bergr flags the next command as dangerous
   and explains that it would delete a table. Tap **No** to keep the table.
4. Open **Where should product images be cached?** on the linked worktree. Pick a Codex answer or
   type your own. The other Codex chat shows a database upgrade. Open **Fix flaky checkout test**
   for the Antigravity example on a simulated Windows machine.
5. In **Machines**, choose **studio** and **Terminals**. Try `git status` in the shell or watch
   tests stream. New Terminal can start a simulated shell or agent.

Demo replies, summaries, suggestions and usage are scripted. Real summaries and suggestions use
Apple's on-device model when available. New Session, creating worktrees, web previews, Hand Off
and transcript search require a real machine. Settings offers **Send Sample Notification** with
system permission. Remote alerts require a real machine and the helper.

About the helper: when the user turns on notifications for one of their own computers, Bergr installs
a small Python script there over the SSH connection the user set up (a per-user background service;
nothing system-wide, no root). It watches the herdr agents on that computer and sends end-to-end
encrypted alerts through Bergr's push relay to the user's device, and picks up answers given from
notification buttons. Turning notifications off for a computer uninstalls it. Bergr runs nothing on a
computer the user hasn't added and signed in to.

Tips: Settings → Support Bergr offers three optional tips (consumable in-app purchases). They
unlock nothing; every feature is free without them.

The app names Claude, Codex and Antigravity only to say which agents it works with. It is not
affiliated with Anthropic, OpenAI or Google (stated in Settings → About and in the description).

Encryption: the app uses only standard cryptography (SSH, TLS, CryptoKit) and is exempt;
`ITSAppUsesNonExemptEncryption` is NO (see app-privacy.md).

Age rating: answer **Unrestricted Web Access: Yes**, to be safe. Bergr has an in-app browser, but it
only opens local previews (ports on the user's own computer forwarded over SSH, e.g. a dev server);
any other link opens in Safari.

Bergr is open source (https://github.com/MaroonBrian1928/bergr), based on Hirte under the Apache
License 2.0.
