# Integrated playlist enhancements

This branch shows how the playlist features I use in Moonfin Dev fit together. It is an architectural reference, not a merge proposal. Feedback on implementation, boundaries and submission order is welcome. Maintainers are welcome to adapt any part under the project's [GPL-3.0-or-later license](LICENSE).

[Compare the complete client changes](https://github.com/RayRayElite/Moonfin-Core/compare/f6cef31218806a9eeaa9da2eeed6b60bf0b4f81b...preview/playlist-enhancements) with [upstream `f6cef31218806a9eeaa9da2eeed6b60bf0b4f81b`](https://github.com/Moonfin-Client/Moonfin-Core/commit/f6cef31218806a9eeaa9da2eeed6b60bf0b4f81b). The snapshot keeps the earlier detail layouts and incorporates selected later fixes. Each contribution still needs reconciliation with current upstream.

## Following a playlist

1. **Browse and start.** The Plex adapter exposes a Playlists library. An explicit launch records the server, user and playlist. A server playlist entry can expose the queue without creating a saved session.
2. **Play and edit.** [QueueService](packages/playback_core/lib/src/queue_service.dart) tracks repeated entries separately in active and original order. The [Flutter panel](lib/ui/screens/playback/video_queue_panel.dart) supports shuffle and restore, Repeat Off/All/One, move, remove, search, position jump and return to the current entry. Queue edits leave the server playlist intact.
3. **Advance.** [PlaybackManager](packages/playback_core/lib/src/playback_manager.dart) coordinates completion and playback replacement with Next Up and Still Watching. Prompts belong to a source and queue entry. Newer commands can supersede a transition, and shared playback retains control of intercepted commands.
4. **Return later.** [Checkpoints](lib/playback/playlist_session_checkpoint.dart) save playback position, order and modes in the [local store](lib/playback/playlist_session_store.dart). Resume, Restart, Dismiss and Continue Playlists use that state. Artwork options and runtime summaries help identify sessions.
5. **Handle large lists.** [Restore](lib/playback/playlist_session_restore.dart) limits concurrent lookups. Detail and modal lists build rows on demand, bound focus nodes and restore focus and scrolling. Queue snapshots reduce work during mode changes.

## Optional Moonbase sync

Local sessions work without Moonbase. [Cross-device sync](lib/playback/playlist_session_sync.dart) handles offline edits, ownership, explicit takeover and conflicts. It requires separate server changes advertising `playlistSessionsV1` at `/Moonfin/Ping` and serving `/Moonfin/PlaylistSessions/v1`. See the [protocol](lib/playback/playlist_sync_protocol.dart) and [transport](lib/playback/playlist_sync_transport.dart). The server implementation and Go fixture are not bundled. Fixture-backed tests use `MOONFIN_PLAYLIST_SYNC_FIXTURE`.

## Proposed contributions

[Library browsing](https://github.com/Moonfin-Client/Moonfin-Core/pull/2618) and [queue navigation](https://github.com/Moonfin-Client/Moonfin-Core/pull/2636) landed upstream. [Shuffle and repeat](https://github.com/Moonfin-Client/Moonfin-Core/pull/2751) is separate. I propose queue editing next, then search and navigation, local sessions and Continue Playlists, performance and TV refinements, then optional sync with a separately reviewed server API. Independent performance changes can come earlier.

## Coverage and limits

Earlier integrated builds were exercised on Windows and Fire TV with Plex and an isolated Moonbase. The reconciled client passed 1,594 targeted tests. The sanitized snapshot passed 62 Plex tests and 154 integration checks, including loopback sync. It uses normal server configuration and omits private packaging and endpoint selection. Generate localization sources with `flutter gen-l10n` after dependency setup.

This revision has no new physical acceptance results. Non-Plex parity, Apple hardware and performance across devices remain unverified. Native Apple TV supports queue selection. The mode, editing and search controls are in Flutter.

Built on Moonfin and the linked contributions, including RadicalMuffinMan's queue adaptations and [focus fix](https://github.com/Moonfin-Client/Moonfin-Core/commit/de71d291f), and Chris Williams's [resume fix](https://github.com/Moonfin-Client/Moonfin-Core/pull/2808). Claude Code, Hermes and Codex assisted with implementation, review, testing and documentation.
