from __future__ import annotations

import contextlib
import hashlib
import hmac
import os
import pathlib
import secrets
import sqlite3
import time


SESSION_SECONDS = 12 * 60 * 60


class AdminSessions:
    """Keep browser sessions across bridge reloads and daemon restarts."""

    def __init__(self, path: pathlib.Path) -> None:
        self.path = path
        path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        with self._connection() as connection:
            connection.execute(
                """CREATE TABLE IF NOT EXISTS sessions (
                    token_hash TEXT PRIMARY KEY,
                    expires_at REAL NOT NULL,
                    csrf TEXT NOT NULL,
                    password_tag TEXT NOT NULL)"""
            )
        os.chmod(path, 0o600)

    @contextlib.contextmanager
    def _connection(self):
        connection = sqlite3.connect(self.path)
        try:
            with connection:
                yield connection
        finally:
            connection.close()

    @staticmethod
    def _token_hash(token: str) -> str:
        return hashlib.sha256(token.encode()).hexdigest()

    @staticmethod
    def _password_tag(token: str, password: str) -> str:
        return hmac.new(password.encode(), token.encode(), hashlib.sha256).hexdigest()

    def create(self, password: str) -> tuple[str, str]:
        token, csrf = secrets.token_urlsafe(32), secrets.token_urlsafe(24)
        with self._connection() as connection:
            connection.execute("DELETE FROM sessions WHERE expires_at <= ?", (time.time(),))
            self._insert(connection, token, csrf, password)
        return token, csrf

    def _insert(self, connection, token: str, csrf: str, password: str) -> None:
        connection.execute(
            "INSERT OR REPLACE INTO sessions VALUES (?, ?, ?, ?)",
            (self._token_hash(token), time.time() + SESSION_SECONDS, csrf,
             self._password_tag(token, password)),
        )

    def get(self, token: str, password: str) -> tuple[float, str] | None:
        if not token:
            return None
        token_hash = self._token_hash(token)
        with self._connection() as connection:
            row = connection.execute(
                "SELECT expires_at, csrf, password_tag FROM sessions WHERE token_hash = ?",
                (token_hash,),
            ).fetchone()
            if row is None:
                return None
            if row[0] <= time.time() or not hmac.compare_digest(
                row[2], self._password_tag(token, password)
            ):
                connection.execute("DELETE FROM sessions WHERE token_hash = ?", (token_hash,))
                return None
            expires_at = time.time() + SESSION_SECONDS
            connection.execute(
                "UPDATE sessions SET expires_at = ? WHERE token_hash = ?",
                (expires_at, token_hash),
            )
            return expires_at, row[1]

    def forget(self, token: str) -> None:
        with self._connection() as connection:
            connection.execute(
                "DELETE FROM sessions WHERE token_hash = ?", (self._token_hash(token),)
            )

    def change_password(self, token: str, csrf: str, password: str) -> None:
        """Keep the saving browser signed in and revoke other browser sessions."""
        with self._connection() as connection:
            connection.execute("DELETE FROM sessions")
            self._insert(connection, token, csrf, password)
