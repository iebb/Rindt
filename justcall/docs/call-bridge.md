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

The subsequent 2026-09-14 call reached `accepted=true media=true`, but both
provider RX and TX remained zero while microphone PCM accumulated. Transmit
previously waited for a received five-byte ContentDirect prefix. The bridge
now generates its own prefix and starts transmitting immediately after
acceptance and media setup. An idle bridge or voicemail sends paced silence
to prime the route; actual microphone audio is sent when available. Pending
microphone PCM is limited to the most recent 500 ms.

The original SDK's Mpath encoder at ARM64 address `0x659d60` packs a big-endian
32-bit header as `fragment:2 | path:2 | sequence:14 | time:14`, where time is
milliseconds divided by four. The media channel byte follows. ContentDirect
uses relay path 2 (`0x4a7568`); each transmitted packet gets the sender's own
sequence and clock, independently of received packets. Audio starts on channel
0 and follows the received audio channel when available. The peer's changing
sequence/timestamp must never be echoed as the sender's header.

The 2026-09-14 owned-account test confirmed path 2, channel 0 and the new
packet/level diagnostics on live early media (three PCMA silence packets,
peak/RMS 8). The provider released that call before acceptance or an incoming
invitation. This does not verify audible incoming media; that remains a live
listening check after deployment.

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
answer state, received/sent provider audio frame counts, and queued PCM duration.
Every five seconds, and even for calls ending with zero audio, diagnostics show:

- Provider datagrams, reliable controls, keepalives, RTCP, malformed packets,
  fragmented packets and unsupported RTP payload types. Fragment reassembly
  and codecs other than PCMA are not implemented; their counters expose them.
- RTP sequence gaps, late/duplicate packets, SSRC changes, send errors,
  independent media/RTP sequence metadata and time since the last RX/TX frame.
- Microphone, provider and Telegram playback levels (`peak`, `rms`, `signal`),
  queue drops, playback underruns and the age of the last microphone callback.
  `signal` means peak PCM magnitude above 32; A-law silence decodes to +/-8.
  The short connection beep contributes to playback levels, so increasing
  provider RX/signal counts are needed to confirm that caller audio arrives.

For a silent call, `media waiting_for_first_rtp` with increasing TX means that
the monitor has sent audio but has decoded no provider RTP. Check datagram and
discard counters to distinguish no incoming traffic from an unsupported format.
Increasing provider RX with Telegram `provider_age=never` points to IPC/call
matching; provider frames with growing playback underruns or stale microphone
age identify the respective Telegram audio direction. Sequence-gap counts are
observed gaps, not final network loss estimates: late packets can fill a gap.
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
replace the live listening check. A gateway regression also withholds inbound
RTP until Jochen sends first, and packet fixtures cover the native header,
sequence/timestamp rollover, digital silence and discarded packet diagnostics.
