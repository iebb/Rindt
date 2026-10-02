# Call session renewal

Router, AccountAlive, and Endpoint/ContentDirect heartbeats keep their respective
connections alive. They do not renew a CallEx call. The reported disconnect at
90.043 seconds, with `onReleased` / `Keep Alive Expired` while audio still flowed,
is consistent with missing call-session renewal. Both create and accept already
advertised `keepAlive="30000"`, but the monitor never sent periodic call renewals.

## Original client evidence

This implementation was checked against `lib/arm64-v8a/libmtc.so` from the original
JegoTrip 8.8.4.0 APK. It is byte-identical to Rindt's bundled library, SHA-256:

```text
57086cd624d8227dc1b1b64a63d7c8b2258f87b261779b681a9bfd306ad9d2e8
```

The following are ARM64 virtual addresses, not file offsets:

| Address | Observed behavior |
| --- | --- |
| `0x5fb748` | Reads the configured call timer, defaulting to 30 seconds. |
| `0x612368–0x61237c` | Multiplies by 1000 and stores the millisecond interval at session offset `0x380`. |
| `0x60ca3c–0x60ca70` | Creates the repeating session timer and starts it with that interval. |
| `0x60470c`, `0x60b6e8–0x60b748` | Dispatches timer type 1 to `SessTmr` at `0x608634`. |
| `0x608660–0x6086b0` | Constructs the string-map entry `keepAlive=30000`. |
| `0x6086b4–0x6087bc` | Optionally adds one-time `RseEx.AcceptDuration` and `RseEx.ConnDuration` telemetry when their timestamps exist. These are absent from subsequent steady-state renewals. |
| `0x6087c0–0x608858` | Uses the call's saved server OID and 64-bit call ID, invoking `inform_begin` at `0x476ec4`. |
| `0x476b78–0x476cd0` | Serializes `inform.CallServerEx.CallEx`: request preamble, 64-bit call ID, then a string map. |
| `0x60b280`, `0x60bfe8`, `0x611178` | Also invokes `SessTmr` when entering the talking state. |
| `0x604a44`, `0x4756a8–0x475700` | Decodes the inform result as the standard boolean success response. |

The saved original-client call trace independently contains `keepAlive=30000`
in call setup. It is a short call; it does not prove long-duration renewal.
The prior experimental request that reset the connection at approximately
25 seconds was not available for comparison, so its exact defect remains
unconfirmed. The method name alone cannot establish that a request is valid.

## Monitor behavior

The monitor now queues the verified inform payload through the existing
`SwapSession`, addressed to the current routed `callServerEx.oid` (with the same
`#CallServerEx` fallback as accept/release). The timer starts when an outgoing
call receives its ID or an incoming call is answered. Entering the connected
state schedules an immediate renewal. Periodic renewals use the same 30-second
constant advertised in create/accept, independent of audio activity.

There is at most one renewal RPC in flight. Replies are consumed without blocking
the audio loop. Only a successful status and valid boolean-success body count
as an acknowledgement. Rejections, malformed replies, and replies pending for
30 seconds are logged using request IDs, response codes, byte counts, and timing.
A rejected reply permits another attempt at the normal interval; a pending
reply prevents duplicate requests. This patch does not tear down a working call
solely because a renewal reply is late. The existing account connection recovery
policy remains responsible for failed signaling connections.

Renewals stop when hangup begins. The answer response can update the routed
call-server OID before the first renewal. Progress logs distinguish queued
renewals from acknowledged renewals; raw RPC bodies, account credentials, and
audio are not logged.

## Validation and deployment boundary

Regression tests cover the native request-byte layout, millisecond units, routed
and fallback OIDs, immediate renewal at acceptance, a deterministic 185-second
call-lease simulation for incoming and outgoing calls, delayed/rejected replies,
audio progress while awaiting acknowledgement, and hangup cancellation.

The lease simulation is an offline model of the reported 90-second timeout.
Automated tests never dial a number. Live validation must independently check
elapsed time after acceptance, successful renewal replies, audio reception and
transmission, and the actual release reason.

### Live 10086 test, 2026-10-03 JST

The Linux amd64 monitor called 10086 with a configured account. The bridge was
temporarily paused to avoid duplicate account sessions and was restored after
each bounded test. The successful call connected at `2026-10-02T20:16:11Z`.

| Check | Observed result |
| --- | --- |
| Requested hangup | 120.003 seconds after acceptance |
| Call ended | 120.061 seconds after acceptance, following our release request |
| Successful call renewals | 0.058, 30.067, 60.077, and 90.093 seconds after acceptance |
| Recording | 120.000 seconds; 6,000 received PCM frames, 8 kHz mono, 16-bit |
| Last recorded audio frame | 119.983 seconds after acceptance |
| Largest PCM arrival gap | 76 ms |
| Media transport | No RTP sequence gaps, malformed packets, or send errors |
| Transmitted media | 2,862 frames, including IVR digits and synthesized test speech |
| Expiry | No `Keep Alive Expired` release or signaling reconnect during the call |

Earlier attempts ended because of the hotline's input timeouts or an incoming
callback, before reaching the requested duration; they are not counted as
passing tests. Account heartbeats continued during the successful call. The
recording and detailed logs are kept privately outside Git, without account
credentials or raw RPC payloads in the diagnostic logs.

This live test validates outgoing provider signaling and media, including
renewal beyond the original 90-second failure. Incoming renewal uses the same
controller and has regression coverage, but this test does not independently
validate incoming PSTN-to-Telegram audio or calls longer than 120 seconds.
Only the Go monitor needs replacement; no PyInstaller rebuild is needed.
