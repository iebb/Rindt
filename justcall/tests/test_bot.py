import asyncio

from justcall.bot import TelegramBot


def test_bot_commands_require_allowlisted_private_user() -> None:
    async def run() -> None:
        bot = TelegramBot("synthetic-token", (123,))
        commands = []
        replies = []

        async def command_handler(text, user_id):
            commands.append((text, user_id))
            return {"text": "reply", "buttons": [[("Dial", "menu:dial")]]}

        async def request(method, data):
            replies.append((method, data))
            return {"ok": True}

        bot._command_handler = command_handler
        bot._request = request
        await bot._handle_update(
            {"message": {"chat": {"id": 999, "type": "private"}, "from": {"id": 999}, "text": "/status"}}
        )
        await bot._handle_update(
            {"message": {"chat": {"id": 123, "type": "group"}, "from": {"id": 123}, "text": "/status"}}
        )
        await bot._handle_update(
            {"message": {"chat": {"id": 123, "type": "private"}, "from": {"id": 123}, "text": "/status"}}
        )
        await bot._handle_update(
            {
                "callback_query": {
                    "id": "callback-id",
                    "from": {"id": 123},
                    "message": {"message_id": 7, "chat": {"id": 123, "type": "private"}},
                    "data": "menu:dial",
                }
            }
        )

        assert commands == [("/status", 123), ("callback:menu:dial", 123)]
        assert replies[0][0] == "sendMessage"
        assert replies[0][1]["reply_markup"]["inline_keyboard"][0][0]["callback_data"] == "menu:dial"
        assert [method for method, _ in replies[1:]] == ["answerCallbackQuery", "editMessageText"]

    asyncio.run(run())
