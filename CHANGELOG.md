# Changelog

All notable changes to InterviewPilot are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Fixed
- Assist mode no longer treats the candidate's own spoken answer as a new question. The model answers the interviewer's most recent unanswered question (even when filler such as "great question" follows) and otherwise returns a hidden `[[LISTENING]]` marker; the last suggestion stays on screen.
- Sessions no longer end after a few network blips. Retryable failures have no attempt cap (backoff up to 5 s), wait for the network while offline, and stop only after a continuous 10-minute outage.
- Audio sent into a connection that dropped is replayed to the replacement (also when a silently dead socket never reported the speech), a question that lost its answer to a drop is retried once, and an answer cut off by a drop is rewritten for the same question.
- A short network stall no longer tears the connection down; a dead link is detected within about 11 s, or 2 to 3 s after losing the network or a Wi-Fi to cellular handover.
- A slow answer no longer pauses the whole session; repeated model failures show an actionable notice and keep retrying.
- Audio capture restarts itself after route changes, engine reconfiguration, media-services resets, stalls and interruptions, with backoff, and on return to the foreground. Ignored call alerts no longer interrupt capture.
- With the microphone on, locking the screen or switching apps no longer pauses the interview.
- Muting while someone is speaking ends the turn instead of leaving input disabled.
- Failed session saves are tracked and retried instead of being hidden by the next successful save.
- Job import works on IPv6-only (NAT64) networks, checks the address actually connected to, upgrades http links to https, keeps visible text on Tailwind pages, and decodes escaped HTML in structured data. Windows-1252 text resumes import correctly.
- Saving a different profile or importing a job no longer silently overwrites the current role and candidate facts.

### Changed
- Deepgram settings: Flux eager end-of-turn 0.4, `keyterms` from the company, role and job vocabulary, `gpt-4.1-nano` as the ordered fallback model (Gemini 2.5 Flash is being retired), a fallback voice, and 8 kHz mulaw output since speech is discarded. If Deepgram rejects these, the session retries once with a minimal known-good configuration.
- Microphone audio is captured with a low-latency sink node and sent in 80 ms chunks as Flux recommends.
- The connection renews rarely (before Deepgram's 2-hour limit or with very large context), only at a confirmed quiet turn boundary, with pre-roll audio, and re-seeds the full conversation with older turns summarized.
- The built-in microphone is preferred; **Use external microphone** in Settings allows wired or USB inputs. Bluetooth headset microphones are not used.
- Sessions are stored one file per interview and loaded off the main thread; live checkpoints write only that file. Version 1 stores migrate automatically.
- Reference text in the prompt is sanitized so imported pages cannot close their section or inject the marker.

### Added
- "Answer for" label (showing the end of long questions) and the latest heard speech, shown separately.
- **Shorter** and **Add example** refinements built from the answer on screen; **Answer now** (Deepgram `ForceEndTurn`) and **Answer last question**.
- Haptic and a VoiceOver announcement with the start of each new suggestion; expiring status notices.
- `LiveTranscript`, `ReconnectPolicy`, `RenewalPolicy`, `SentAudioHistory`, an `AgentTransport` seam and a network path monitor, with tests for long sessions, candidate speech, interruptions, typed questions, follow-ups, drops, offline periods, stuck sends, missing answers, renewals and storage.

## Earlier unreleased backend work (removed by the Deepgram-only refactor)

### Added
- `/health` now probes Redis with `PING` in addition to PostgreSQL, surfacing `redis: connected | unconfigured | disconnected` for readiness checks.
- `PrivacyInfo.xcprivacy` declaring required-reason API use (`UserDefaults` CA92.1) and collected data types — required for App Store submission.
- `gitleaks` pre-commit hook (opt-in via `.githooks/install.sh`) to block accidentally-committed secrets.
- Centralized password policy schema (≥12 chars, complexity classes) in `backend/src/shared/validation/password.ts`, shared by registration and password-reset flows.
- Atomic password-reset token consumption inside a database transaction, preventing replay across concurrent requests.
- Atomic failed-login increment with automatic 15-minute lockout after 5 failures.
- Soft-delete extension now intercepts `deleteMany` (in addition to `delete`) and covers `interviewProfile`.

### Changed
- `AuthenticatedAPIClient` (iOS) uses a dedicated `URLSession` with 15s request and 30s resource timeouts, isolated from `URLSession.shared` (which handles long-running SSE streams).
- `KeychainService.save` is now atomic — `SecItemUpdate` first, falling through to `SecItemAdd` only on `errSecItemNotFound`.
- Replaced `nonisolated(unsafe) Timer` in live + practice interview view models with cancellable `Task<Void, Never>` loops aligned with Swift 6 structured concurrency.
- `DELETE /users/me` now uses `prisma.user.delete` so the soft-delete extension intercepts it.
- Tightened `bodyLimit` to 4 KB on auth and profile-update routes.
- Tightened rate limit on `GET /api-keys/:provider/decrypt` to 5 requests per hour with a structured audit log.

### Removed
- Force-unwrapped `URL(string:)` constructors in `AuthService` (now throws a typed `AuthError.invalidConfiguration`).
- Redundant `@@index([tokenHash])` on `RefreshToken` — the existing `@unique` constraint already provides an equivalent B-tree index.
- Cached AI master keys from local Keychain — the AI proxy now mints ephemeral credentials server-side.

### Security
- Closed C-01 (AI key exposure on client), C-02 (upload IDOR), C-03 (Apple PEM in `.env.example`), and quick-win findings QW-02 through QW-20 from the internal audit.

## [1.0.0] — 2026-04-05

### Added
- Initial production release.
- iOS client with real-time interview assistance: live transcription via Deepgram Nova-3, classified routing to OpenAI GPT-4.1 / GPT-4.1-mini / o4-mini, streamed responses.
- Practice interview mode with bi-directional voice AI via the OpenAI Realtime API.
- Session history with SwiftData local storage and authenticated remote sync.
- Subscription tiers (`TRIAL`, `PLUS`, `PRO`, `SANDBOX`) gated through StoreKit 2 and `BillingEntitlement` feature flags.
- Resume + job-listing parsing for context-aware prompts.
- Sign in with Apple (server-side Apple ID token verification) and email/password authentication with Argon2id hashes.
- Backend deployed to Railway (Fastify 5, Prisma 6, PostgreSQL, optional Redis cache).

[Unreleased]: https://github.com/jwillz7667/InterviewPilot/compare/v1.0.0...HEAD
[1.0.0]: https://github.com/jwillz7667/InterviewPilot/releases/tag/v1.0.0
