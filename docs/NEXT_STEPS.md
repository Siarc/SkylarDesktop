# Next steps (as of 2026-12-03)

## State
- UI redesigned (sidebar, chat list, conversation, calls stage, link screen, settings; light and dark).
- Developer sign-in to the local ejabberd; chats run over XMPP in plain text with real ticks (server ack, delivery receipt, read marker) and typing indicators.
- LiveKit calls: the call button in a chat joins room `dm-<a>-<b>`; tested with two participants.
- Tests passing: `flutter test` (19), `integration_test/dev_server_test.dart` (3), `integration_test/app_e2e_test.dart` (UI end to end), and the Rust tests, including the `--ignored` live-server tests.
- **Not committed yet.** Everything since commit `b2a1aa6` is uncommitted on `develop`.

## To do
1. Review and commit the current work to `develop`.
2. Presence: contacts never show "online" because there are no roster subscriptions. Add roster fetch and subscription (or a shared roster on the dev server).
3. Message history (MAM) and persistence: chats are lost on restart.
4. Call invite and ringing over XMPP. Today both sides must press call to meet in the same room.
5. Check a real camera and microphone call by hand (the tests join without media to avoid the permission prompts).
6. Windows and Linux builds of the Rust XMPP and LiveKit parts: untested, needs CI on `main` or a machine.
7. Decide the call encryption design: the blueprint's per-sender key via LiveKit's key provider, or Android's `skylar-callcrypto`.
8. Wire spec plus the Rust encryption core (needed before talking to the Android app in its own encrypted format).
