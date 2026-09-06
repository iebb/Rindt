# Call bridge architecture

JustCall connects one Telegram private call to one JegoTrip/Justalk PSTN call.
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

## Reliable media control

Endpoint and ContentDirect carry reliable encrypted control packets alongside
RTP. The bridge continues polling both streams for their entire lifetime,
answers peer keepalive requests, and sends periodic keepalives on both streams.

ACK-only and retransmission packets consume wire sequence numbers but are not
new reliable payloads. The next data packet's dependency gap releases those
intervening slots. Treating either packet class as new data causes the provider
to reset the virtual stream and can cut audio after only a few seconds.

## Diagnostics and verification

Set `JUSTCALL_VERBOSE=1` for metadata-only transport traces. Logs include RPC
IDs, sequence and acknowledgement state, call transitions, frame counters, and
timings. They exclude raw audio, credentials, numbers, and RPC argument bodies.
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
