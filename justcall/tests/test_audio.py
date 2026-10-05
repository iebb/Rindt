import asyncio
import base64
import json
import struct
from types import SimpleNamespace

from pytgcalls.types import RecordStream

from justcall.telegram import (
    TELEGRAM_FRAME_BYTES,
    TelegramSink,
    _AudioMeter,
    _downsample_48k_to_8k,
    _establishment_beep,
    _is_e164,
    _upsample_8k_to_48k,
)


def test_audio_levels_distinguish_pcma_silence_from_signal() -> None:
    meter = _AudioMeter()
    meter.add(struct.pack("<hh", 8, -8) * 80)
    assert (meter.frames, meter.signal_frames, meter.peak, meter.rms) == (1, 0, 8, 8)
    meter.add(struct.pack("<hh", 1000, -1000) * 80)
    assert meter.signal_frames == 1
    assert meter.peak == 1000
    assert 707 <= meter.rms <= 708


class _FakeCalls:
    def __init__(self) -> None:
        self.record_stream = None

    async def play(self, *_args, **_kwargs) -> None:
        return None

    async def record(self, _target, stream) -> None:
        self.record_stream = stream


class _FakeWriter:
    def __init__(self) -> None:
        self.data = bytearray()

    def write(self, data: bytes) -> None:
        self.data.extend(data)

    async def drain(self) -> None:
        return None


def test_audio_resampling_preserves_samples() -> None:
    pcm_8k = b"".join(struct.pack("<h", sample) for sample in range(160))
    pcm_48k = _upsample_8k_to_48k(pcm_8k)
    assert len(pcm_48k) == 1920
    assert _downsample_48k_to_8k(pcm_48k) == pcm_8k


def test_e164_validation() -> None:
    assert _is_e164("+442071234567")
    assert not _is_e164("442071234567")
    assert not _is_e164("+01234567")
    assert not _is_e164("+123-456")


def test_connect_telegram_enables_microphone_capture() -> None:
    sink = TelegramSink.__new__(TelegramSink)
    sink.ready = True
    sink.config = SimpleNamespace(
        notifications=SimpleNamespace(
            record_after_seconds=30,
            record_unanswered=True,
        )
    )
    sink.calls = _FakeCalls()

    outcome = asyncio.run(sink._connect_telegram(123, "call", asyncio.Event()))

    assert outcome == "connected"
    assert isinstance(sink.calls.record_stream, RecordStream)
    assert sink.calls.record_stream.microphone is not None


def test_remote_audio_is_forwarded_to_monitor() -> None:
    sink = TelegramSink.__new__(TelegramSink)
    sink.ready = True
    sink._active_call_id = "3:42"
    sink._call_modes = {"3:42": "bridge"}
    sink._call_accounts = {"3:42": 3}
    sink._monitor_input = _FakeWriter()
    sink._monitor_lock = asyncio.Lock()
    pcm_8k = b"".join(struct.pack("<h", sample) for sample in range(160))
    update = SimpleNamespace(frames=[SimpleNamespace(frame=_upsample_8k_to_48k(pcm_8k))])

    asyncio.run(sink._on_remote_audio(None, update))

    command = json.loads(sink._monitor_input.data)
    assert command["type"] == "call_audio"
    assert command["account_index"] == 3
    assert command["call_id"] == "42"


def test_provider_audio_reaches_telegram_playback_with_levels() -> None:
    sink = TelegramSink.__new__(TelegramSink)
    sink.ready = True
    sink._active_call_id = "3:42"
    sink._call_modes = {"3:42": "bridge"}
    sink._call_accounts = {"3:42": 3}
    sink._telegram_connected = True
    sink._pstn_connected = True
    sink._playback_buffer = bytearray()
    sink._reset_audio_diagnostics()
    sent = []

    async def send_frame(_target, _device, pcm):
        sent.append(pcm)
        sink._telegram_connected = False

    sink.calls = SimpleNamespace(send_frame=send_frame)
    source = struct.pack("<h", 1000) * 160

    async def run():
        await sink.call_audio({"account_index": 3, "call_id": "42", "audio": base64.b64encode(source).decode()})
        await sink._playback_loop(123, "3:42")

    asyncio.run(run())

    assert sent == [struct.pack("<h", 1000) * (TELEGRAM_FRAME_BYTES // 2)]
    assert sink._audio_meter("provider").rms == 1000
    assert sink._audio_meter("playback").signal_frames == 1
    assert sink._last_provider_audio_at > 0


def test_establishment_beep_is_frame_aligned() -> None:
    beep = _establishment_beep()
    assert len(beep) == 48_000 * 2 // 5
    assert len(beep) % TELEGRAM_FRAME_BYTES == 0
    assert any(beep)


def test_dial_account_buttons_include_phone_numbers() -> None:
    sink = TelegramSink.__new__(TelegramSink)
    sink.ready = True
    sink.config = SimpleNamespace(notifications=SimpleNamespace(call_telegram_user=True, call_ios=False))
    sink._account_status = {0: ("+15551234567", "online")}
    sink._account_balances = {0: "12"}
    sink._dial_choices = {}

    response = sink._dial_account_response(123, "+442071234567")

    assert response["buttons"][0][0][0] == "Account 0 - +15551234567 - 12 min"
