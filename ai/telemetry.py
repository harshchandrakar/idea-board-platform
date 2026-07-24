"""Observability for the agent's reasoning.

Every decision and every LLM call becomes a structured JSON log line (always) and,
when LANGSMITH_API_KEY is set, a run in LangSmith via the native `langsmith` SDK.
Tracing is best-effort: it never raises into the agent, and the agent runs fine
with no key and no `langsmith` package installed.
"""
from __future__ import annotations

import json
import os
from datetime import datetime, timezone

try:  # optional dependency
    from langsmith import Client
except Exception:  # pragma: no cover
    Client = None

_PROJECT = os.environ.get("LANGSMITH_PROJECT", "idea-agent")


def _make_client():
    if Client is None or not os.environ.get("LANGSMITH_API_KEY"):
        return None
    try:  # pragma: no cover - needs a key
        return Client()
    except Exception:
        return None


_LS = _make_client()


def _emit_log(payload: dict) -> None:
    print(json.dumps(payload, default=str))


def _log_run(name: str, run_type: str, inputs: dict, outputs: dict) -> None:
    """Send one completed run to LangSmith (best-effort)."""
    if _LS is None:
        return
    try:  # pragma: no cover - needs a key
        now = datetime.now(timezone.utc)
        _LS.create_run(name=name, run_type=run_type, project_name=_PROJECT,
                       inputs=inputs, outputs=outputs, start_time=now, end_time=now)
        if hasattr(_LS, "flush"):
            _LS.flush()   # short-lived CLI runs must flush before exit
    except Exception:
        pass


def record_llm(name: str, prompt: str, response: str, model: str = "") -> None:
    """Trace a single model call so the prompt + reasoning show up in LangSmith."""
    _log_run(name, "llm", {"prompt": prompt, "model": model}, {"response": response})


def record_decision(signals: dict, decision: dict, guardrail: str, result: dict) -> None:
    payload = {
        "trigger": _trigger(signals),
        "source": decision.get("source", "model"),
        "action": decision.get("action"),
        "diagnosis": decision.get("diagnosis"),
        "params": decision.get("params"),
        "guardrail": guardrail,
        "confidence": decision.get("confidence"),
        "verified": result.get("verified"),
    }
    _emit_log({"agent_decision": payload})
    _log_run("agent.decision", "chain",
             {"signals": signals, "trigger": payload["trigger"]}, payload)


def _trigger(signals: dict) -> str:
    if signals.get("pod_reason"):
        return f"pod {signals['pod_reason']}"
    if signals.get("error_rate_rising"):
        return "error rate rising"
    if signals.get("network_analysis"):
        return f"analysis: {signals['network_analysis']}"
    return "routine check"
