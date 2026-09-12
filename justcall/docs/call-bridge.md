# Call bridge architecture

Jochen connects one Telegram private call to one JegoTrip/Justalk PSTN call.
The Python process owns Telegram and call lifecycle state. The Go monitor owns
the proprietary Router signaling session and ContentDirect RTP media.

## Outgoing call flow

1. The bot asks which configured account should place the call.
2. It calls the Telegram user and waits for the user to answer.
3. The monitor creates the PSTN call and acknowledges `onInformed`,
   `onWaitingAcception`, and `onAccepted` events.
4. The Endpoint and ContentDirect virtual streams are established when media
   routing arrives. Early media is forwarded to Telegram immediately.
5. After acceptance, Telegram microphone PCM is downsampled to 8 kHz, encoded
   as PCMA RTP, and sent to ContentDirect. Received PCMA is decoded and
   upsampled for Telegram playback.
6. Either Telegram hangup or provider hangup releases the other side. There is
   no independent duration limit for an established call.

## Incoming call flow

1. The monitor receives `onInvited.CallClientEx.CallEx`, acknowledges the
   invitation, and reports the ringing call to Python.
2. Python calls the configured Telegram user. When the user answers, it starts
   Telegram playback and microphone capture, then asks the monitor to answer
   the incoming call. If unanswered-call recording is enabled, the same answer
   path starts voicemail after the configured delay.
3. The monitor sends `accept.CallServerEx.CallEx` to the invitation's call
   server. Its result contains a version byte, an acceptance boolean, an output
   parameter map, and a trailing zero word. The `endpoint` and `content` values
   in that map identify the media route.
4. A valid answer result marks the incoming call connected and starts Endpoint
   and ContentDirect using that route. It does not wait for `onAccepted`, which
   is delivered to the caller. An invalid result or missing route closes the
   call with an explicit diagnostic instead of leaving a silent bridge open.
5. Audio and hangup use the same media loop as outgoing calls. A later duplicate
   `onAccepted` event does not emit a second connected event.

The silent incoming call observed on 2026-09-13 had a successful 508-byte answer
result, but the monitor discarded its body and waited for `onAccepted`.
Telegram kept sending microphone frames while the provider side remained
`accepted=false media=false rx_frames=0`. The answer-result decoder fixes that
missing transition and route handling. The wire layout and route keys were
cross-checked against the original Android SDK's accept-result handler.

## Reliable media control

Endpoint and ContentDirect carry reliable encrypted control packets alongside
RTP. The bridge continues polling both streams for their entire lifetime,
answers peer keepalive requests, and sends periodic keepalives on both streams.

ACK-only and retransmission packets consume wire sequence numbers but are not
new reliable payloads. The next data packet's dependency gap releases those
intervening slots. Treating either packet class as new data causes the provider
to reset the virtual stream and can cut audio after only a few seconds.

## Diagnostics and verification

Set `JOCHEN_VERBOSE=1` for metadata-only transport traces. Logs include RPC
IDs, sequence and acknowledgement state, call transitions, frame counters, and
timings. They exclude raw audio, credentials, numbers, and RPC argument bodies.
Incoming answer diagnostics include response length and output field names,
followed by media connection status. Progress includes direction, pending
answer state, received/sent provider audio frame counts, and queued PCM bytes.
Do not enable `ARCL_TRACE` in the daemon because that legacy trace can include
packet prefixes.

Before deployment, run:

```bash
go test -race ./...
go vet ./...
.venv/bin/pytest -q
```

A complete live check must show dialing, ringing, acceptance, audio continuing
past the former four-second cutoff, and a clean release when either side hangs
up. The 2026-09-06 Telegram verification received 558 provider audio frames
over 11 seconds and ended only after the Telegram participant hung up.

For incoming calls, verify `call answer result`, `media route received with
answer result`, `call accepted locally (incoming)`, and `ContentDirect media
connected`, followed by increasing provider RX/TX and Telegram playback counters.
Listen in both directions for at least 15 seconds, then hang up. Unit tests cover
both bridge and voicemail acceptance without `onAccepted`, malformed/rejected
responses, missing media routes, and duplicate acceptance events; they do not
replace the live listening check.
