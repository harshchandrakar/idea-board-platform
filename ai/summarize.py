"""Summarize a pull request's diff for reviewers (used by /ops summarize).

Reads a unified diff on stdin and prints a short AI summary.
Usage: git diff origin/main...HEAD | python -m ai.summarize
"""
from __future__ import annotations

import os
import sys

try:
    from .llm_client import GeminiClient
    from .prompts import render
except ImportError:  # pragma: no cover
    from llm_client import GeminiClient
    from prompts import render


def summarize(diff: str, client=None) -> str:
    if not diff.strip():
        return "No changes detected."
    if client is None:
        return "Summary unavailable (no GEMINI_API_KEY)."
    try:  # pragma: no cover - needs a key
        return client.ask(render("summarize", diff=diff[:8000])).strip()
    except Exception:
        return "Summary unavailable (model error)."


def main() -> int:
    diff = sys.stdin.read()
    client = None
    if os.environ.get("GEMINI_API_KEY"):
        try:  # pragma: no cover - needs a key
            from . import iac_generator
            model = iac_generator.load_spec().get("generation", {}).get("model", "gemini-3.5-flash-lite")
            client = GeminiClient(model=model)
        except Exception:
            client = None
    print(summarize(diff, client))
    return 0


if __name__ == "__main__":  # pragma: no cover
    sys.exit(main())
