"""The reasoning socket. Everything talks to LLMClient, never to Gemini directly,
so the model is swappable and the rest of the platform never notices.
"""
from __future__ import annotations

import json
import os
import sys
import time
import urllib.error
import urllib.request
from abc import ABC, abstractmethod

try:  # traces model calls to LangSmith when configured; optional
    from . import telemetry
except ImportError:  # pragma: no cover - imported as a top-level module
    try:
        import telemetry
    except ImportError:
        telemetry = None


class LLMClient(ABC):
    """One job: turn a prompt into text."""

    @abstractmethod
    def ask(self, prompt: str) -> str: ...


class GeminiClient(LLMClient):
    """Real plug. Uses plain urllib to stay dependency-light."""

    ENDPOINT = "https://generativelanguage.googleapis.com/v1beta/models"

    def __init__(self, model: str = "gemini-3.5-flash-lite", timeout: int = 30,
                 max_retries: int = 4):
        self.model = model
        self.timeout = timeout
        self.max_retries = max_retries
        self.key = os.environ["GEMINI_API_KEY"]  # raises early if missing

    def ask(self, prompt: str) -> str:
        url = f"{self.ENDPOINT}/{self.model}:generateContent"
        body = json.dumps(
            {
                "contents": [{"parts": [{"text": prompt}]}],
                "generationConfig": {"temperature": 0},
            }
        ).encode()
        # Pass the key as a header (x-goog-api-key). This works for both the new
        # AQ.* "auth keys" and legacy AIza keys, and keeps the key out of URLs/logs.
        headers = {"Content-Type": "application/json", "x-goog-api-key": self.key}

        last_err: Exception | None = None
        for attempt in range(self.max_retries):
            try:
                req = urllib.request.Request(url, data=body, headers=headers)
                with urllib.request.urlopen(req, timeout=self.timeout) as r:
                    data = json.load(r)
                text = data["candidates"][0]["content"]["parts"][0]["text"]
                if telemetry is not None:
                    telemetry.record_llm("gemini.ask", prompt, text, self.model)
                return text
            except urllib.error.HTTPError as e:
                last_err = e
                # 429 (rate limit) / 503 (overloaded) are transient — back off and retry.
                if e.code in (429, 503) and attempt < self.max_retries - 1:
                    retry_after = e.headers.get("Retry-After") if e.headers else None
                    delay = int(retry_after) if (retry_after and retry_after.isdigit()) \
                        else min(2 ** attempt * 5, 40)
                    print(f"[ai] {e.code}; retrying in {delay}s "
                          f"(attempt {attempt + 1}/{self.max_retries})", file=sys.stderr)
                    time.sleep(delay)
                    continue
                raise
        raise last_err  # pragma: no cover


class ScriptedLLMClient(LLMClient):
    """Test/demo plug: returns canned responses (or raises to simulate an outage)."""

    def __init__(self, responses=None, raise_error: Exception | None = None):
        self._responses = list(responses or [])
        self._raise = raise_error
        self.calls: list[str] = []

    def ask(self, prompt: str) -> str:
        self.calls.append(prompt)
        if self._raise is not None:
            raise self._raise
        if not self._responses:
            raise RuntimeError("ScriptedLLMClient ran out of responses")
        return self._responses.pop(0)


def ask_json(client: LLMClient, prompt: str, fallback: dict) -> dict:
    """Ask for JSON, but NEVER raise: on any error (429, bad JSON, timeout)
    return the provided fallback. This is what keeps the agent alive when the
    model is unavailable.
    """
    try:
        raw = client.ask(prompt + "\n\nReturn ONLY valid JSON, no markdown, no prose.")
        raw = raw.strip()
        if raw.startswith("```"):
            raw = raw.split("```", 2)[1] if raw.count("```") >= 2 else raw.strip("`")
            if raw.startswith("json"):
                raw = raw[4:]
        return json.loads(raw.strip())
    except Exception as e:  # never crash on a bad/rate-limited response
        print(f"[ai] falling back (reason: {e})", file=sys.stderr)
        return dict(fallback)
