import asyncio
from types import SimpleNamespace

from justcall.telegram import TelegramSink


def test_ios_destination_disables_telegram_dial_commands_buttons_and_pending_calls():
    async def exercise():
        sink = TelegramSink.__new__(TelegramSink)
        sink.config = SimpleNamespace(
            target_user_id=123,
            notifications=SimpleNamespace(call_telegram_user=False, call_ios=True),
        )
        sink._awaiting_dial_number = set()
        sink._dial_choices = {}
        sink._call_tasks = set()
        sink._call_lock = asyncio.Lock()
        sink.can_start_calls = lambda: True

        for message in ("/dial", "/dial +442071234567", "callback:menu:dial", "callback:dial:old-choice:0"):
            response = await sink._handle_bot_command(message, 123)
            assert response["text"] == "Telegram calling is disabled."
        # A number entered after a previously issued prompt is also blocked.
        sink._awaiting_dial_number.add(123)
        response = await sink._handle_bot_command("+442071234567", 123)
        assert response["text"] == "Telegram calling is disabled."
        assert not sink._awaiting_dial_number
        assert not sink._dial_choices
        assert not sink._call_tasks
        # A scheduled dial must recheck the destination before creating a call.
        await sink._dial_outgoing(123, 0, "+442071234567")

        sink.config.notifications.call_telegram_user = True
        response = await sink._handle_bot_command("/dial", 123)
        assert "Send the destination" in response["text"]
        assert 123 in sink._awaiting_dial_number

    asyncio.run(exercise())
