# InterviewPilot audit report (December 2026)

## Summary

**Before:** the app usually worked for the first few questions, then degraded or stopped. Four independent causes produced the reported "breaks after a few back and forth":

1. The phone microphone hears the candidate as well as the interviewer. Every spoken answer became a new "question", the model answered it, and the suggestion on screen was replaced with a reply to the candidate's own words.
2. The connection gave up permanently after three failures per session, and almost anything counted as a failure: a half-second network stall, a slow answer, an audio route change.
3. A 20-second timeout and every audio hiccup paused the whole session (microphone and connection), waiting for someone to tap Resume.
4. Locking the screen paused the interview, and the provider connection had no plan for long sessions (growing context, a two-hour hard limit).

**After:** a session is built to run unattended for a full interview. It ignores the candidate's own speech, recovers from drops and offline periods without an attempt limit, keeps audio and context across reconnects, restarts the microphone by itself, and keeps running with the screen locked. The automated suite went from 35 to 135 tests, including scripted simulations of drops, stalls, offline periods, renewals and 60-turn conversations.

**What could not be verified here:** behavior on a physical iPhone (microphone pickup, interruptions, background audio) and live latency against Deepgram. See [Device checks](#device-checks).

## Scope

- **iOS app:** all Swift sources under `InterviewPilot/`.
- **"Backend":** `main` has had no server since PR #31. The app connects directly to Deepgram's Voice Agent API, so that connection and its Settings were audited as the backend. If the old Railway service from before PR #31 is still deployed, it is unused by this app and still billing.

## Method

1. Line-by-line read of the live-session path (connection, audio, session state, prompt, storage).
2. Verification of every Deepgram field and message against Deepgram's official AsyncAPI specification (developers.deepgram.com was not reachable from the audit environment; its hourly spec mirror was).
3. Rework, then an independent review by four reviewers over connection, conversation and UI, audio, and storage and imports, each finding re-checked by an adversarial verifier: 51 findings, 50 confirmed, all fixed.
4. A final independent review of the committed code (audio real-time path and end-to-end scenarios of a 90-minute interview, a practice session, storage failures): 12 findings, all fixed (see below).
5. Tests run in Swift 6.2; app-level files typechecked on Linux with the Xcode target's isolation settings; iOS build in GitHub CI.

## Root causes and fixes

### Answers breaking after a few turns

| Problem | Fix |
| --- | --- |
| Candidate speech treated as questions | Assist prompt: answer the interviewer's most recent unanswered question (even when filler like "great question" follows); otherwise reply `[[LISTENING]]`. The app hides the marker in all its forms, keeps the last answer and labels it "Answer for" the question it answers. |
| Typed questions could be mistaken for chatter | Typed questions carry a `Typed question:` prefix the model always answers; if one still gets the marker, the app asks for it explicitly once. |
| Shorter / Add example referred to an answer the model might not have as its latest turn | Follow-ups now include the visible answer and question. |
| Muting mid-speech left input disabled | Muting ends the open turn first (`ForceEndTurn`); speech with no transcript clears after 15 s. |
| A question split by a pause was labeled with only its second half; a candidate monologue could be merged into the next label | Merge only when speech resumes within 2 s, cap length, show the end of long questions. |
| `AgentThinking` could open a phantom turn | It never opens a turn now. |

### Long interviews stopping

| Problem | Fix |
| --- | --- |
| Three failures per session ended it | No attempt cap: backoff 0.25 s to 5 s, reset after a healthy connection. Offline periods wait for the network (`NWPathMonitor`) without spending attempts. Only a continuous 10-minute outage stops. |
| 0.5 s audio queue; any overflow reconnected | 3 s queue; overflow drops the oldest audio with a notice. A send stuck for 3 s or a missing pong (5 s ping, 6 s timeout) reconnects. |
| Audio sent into a dead connection was lost | Up to 20 s of audio since the last confirmed turn is replayed to the replacement whenever the microphone heard speech, even if a silently dead socket never reported it. A Wi-Fi to cellular handover or loss of the network triggers an immediate socket check. A question that lost its answer is retried once, and an answer cut off mid-stream is rewritten for the same question. |
| 20 s timeout paused everything | Soft 12 s spinner timeout that keeps the question open for retry and offers **Answer last question**; the connection watchdog reconnects after 30 s; repeated model failures show an actionable notice and keep retrying. |
| Audio issues paused the session; engine reconfiguration silently stopped capture | Capture restarts itself (route change, engine reconfiguration, media reset, stall, interruption end, foreground return) with backoff. Call alerts no longer interrupt capture. |
| Screen lock paused the interview | With the mic on, the session continues in the background (background audio mode). |
| Context grew all session; Deepgram closes sessions at 2 hours | Rare renewal (before 100 minutes or at very large context), only at a confirmed quiet turn boundary, with pre-roll audio and the conversation re-seeded (same-role turns merged, older turns summarized). |
| Rate limit during a reconnect ended the session | Retried with a 5 s minimum delay once the session has connected before. |
| Every checkpoint rewrote all saved sessions; launch decoded everything on the main thread | One file per session, coalesced checkpoints, loading off the main thread, failed writes tracked and retried. |

## Latency

Changes that shorten time from the end of a question to the first suggestion text:

- Flux eager end-of-turn at 0.4 (Deepgram's low-latency profile): the model starts before the turn is confirmed.
- **Answer now** sends `ForceEndTurn` to skip the end-of-turn wait.
- Low-latency capture through `AVAudioSinkNode` (about 20 ms I/O buffers instead of roughly 100 ms tap buffers), 80 ms chunks as Flux recommends, and the microphone warmed up while connecting.
- Prompt whitespace compacted; context bounded and summarized so later answers do not slow down.
- 8 kHz mulaw for the discarded speech output, leaving more bandwidth for microphone upload.
- `keyterms` from the company, role and job vocabulary, for fewer misheard technical terms.
- Lighter UI work per event (no whole-store rewrite, no full re-render at 10 Hz).

No live latency was measured in this audit. Measure it with the procedure in [RELIABILITY.md](RELIABILITY.md#measuring-latency-and-answer-quality).

## Deepgram configuration (verified against the API spec)

| Field | Value | Note |
| --- | --- | --- |
| `listen` | Flux `flux-general-en`, `version: v2`, eot 0.7, eager 0.4, timeout 5000 ms, `keyterms` | Ranges: eager 0.3 to 0.9 and not above eot |
| `think` | `gpt-4.1-mini`, then `gpt-4.1-nano` as ordered fallback | Gemini 2.5 Flash, the previous fallback, is being retired by Deepgram |
| `speak` | `flux-kit-en` (v2), then `aura-2-thalia-en` (v1) | Speech cannot be disabled; it is discarded |
| `audio.output` | mulaw, 8000 Hz | Smallest supported output |
| `ForceEndTurn` | Used by Answer now and on mute | Requires Flux |
| Fallback | If Deepgram rejects these Settings, the session retries once with a minimal configuration | Protects against catalog or schema drift |

Before relying on a different fallback vendor, check `GET https://agent.deepgram.com/v1/agent/settings/think/models` for current model names.

## Added features

- "Answer for" and "Heard" labels; **Shorter**, **Add example**, **Answer now** and **Answer last question**.
- Haptic and VoiceOver announcement when a suggestion starts.
- Expiring status notices; clear offline and reconnecting states.
- **Use external microphone** setting (built-in microphone preferred by default).

## Verification

- `swift test`: 135 tests pass (Swift 6.2, Linux and the macOS CI runner). New suites cover `LiveTranscript` (including a 60-turn session), the connection service through a scripted transport (drops, flapping, offline, outage ceiling, replay, stuck sends, missing answers, rate limits, renewals, compatibility fallback, `ForceEndTurn` ordering), Deepgram settings and history planning, prompt construction and sanitizing, storage (migration, dirty tracking, load ordering), and job import (NAT64, hidden content, escaped JSON-LD).
- Timing-sensitive tests passed six of six repeated runs on one CPU.
- App-level code (view model, connection service, storage) typechecked with the Xcode target's isolation settings.
- iOS simulator build: GitHub CI on this branch passes with no compiler warnings in app code.

## Final review round

| Finding | Fix |
| --- | --- |
| A question whose answer never came was not retried after the 30 s reconnect, because the 12 s spinner timeout closed the turn | The soft timeout keeps the turn open; the reconnect retries it once; **Answer last question** is offered meanwhile. Reconnect notices no longer promise a retry that is not sent. |
| A silently dead socket swallowed the start of a question, and replay only triggered on provider events | Replay also triggers on the microphone's own speech level; 20 s window; the in-flight batch is recorded before sending; immediate socket check on network loss or handover. |
| An answer cut off by a drop stayed truncated with no notice | Detected and rewritten for the same question after reconnecting. |
| The 15 s speech timeout disabled **Answer now** during long questions | It only fires after the microphone has been quiet; **Answer now** also follows the provider's own speaking state. |
| A quick mute then unmute could leave capture stopped | Only the latest toggle takes effect after the end-of-turn send. |
| Refused hidden requests (Shorter, Add example, Answer last question) were silent after the provider echo | The request kind is tracked for the whole turn; each refusal gets a specific notice. |
| Filler starting more than 2 s after a question relabeled the answer | Short filler within 10 s keeps the question's label; short real questions are not treated as filler. |
| A text-only session backgrounded mid-question lost the question | The automatic background pause keeps it for retry on resume. |
| Practice mode labeled typed answers as typed questions | The prefix is used in assist mode only. |
| The stale-audio notice could be hidden by "Reconnected." | It is reported after the reconnected state. |
| One transient failure switched off the low-latency audio path for the session | The input tap fallback needs two failed starts; a sink node that starts but never delivers audio is abandoned at once for that input, and the decision is kept per input so it is not retried with a stall on every unmute. |

## Regression check of the final round

A last adversarial pass over the final-round changes found 8 issues those changes introduced; all are fixed:

- **Answer now** label, availability and action now share one signal (transcript speech, or provider speech while the microphone is still loud), so a stale provider flag cannot make **Answer last question** send the wrong request. A forced end of a turn with no words clears the speaking state.
- The loud-microphone re-arm of the speech timer is capped at 90 s, so steady room noise cannot keep typed input disabled.
- Speech after an answer clears its "incomplete" state, so a drop while the candidate reads the answer does not rewrite it under them.
- Retries repeat the exact hidden request that was interrupted (a **Shorter** request stays a shorter rewrite); retry wording is neutral and mode-aware for practice.
- A stalled refinement no longer turns into **Answer last question**; a notice says the rewrite is slow and the answer is unchanged.
- Trimming silence from the replay buffer no longer reports a false audio gap; a real gap is combined with the retry notice instead of replacing it.

## Device checks

These need a real iPhone with the intended setup; see the full table in [RELIABILITY.md](RELIABILITY.md#physical-device-acceptance):

- A 60 to 90 minute session with the screen locked, including a Wi-Fi drop and a declined call.
- The microphone picks up the interviewer from the laptop; your own answers do not replace the suggestion.
- The answer haptic and an ignored call's ringtone do not produce stray turns.
- Latency: end of question to first text, over at least 20 questions.

## Not done, and why

- **Lightweight session index for History:** full sessions now load off the main thread, which removes the launch stall; an index only matters with hundreds of long sessions.
- **Make-before-break renewal:** renewal is now rare and gated on quiet turn boundaries with pre-roll audio; opening a second socket would briefly double concurrent sessions against Deepgram's limit.
- **`64:ff9b:1::/48` NAT64 prefix:** rare local-use prefix; addresses in it are still rejected safely.
