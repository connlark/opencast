"""Validate original generative attempts and the balanced ad suite offline."""

import json
import math
from collections import Counter
from pathlib import Path

import run

WINDOW_SIZE = 800
WINDOW_STEP = WINDOW_SIZE - 120


def claim(seen, kind, identity, source):
    key = (kind, identity)
    if key in seen:
        raise ValueError(f"duplicate {kind} in {source} and {seen[key]}")
    seen[key] = source


def validate_inputs(label, records, seen, strict, slots):
    if not records:
        raise ValueError(f"{label}: no results")
    settings = set()
    for record in records:
        source = Path(record["source"]).resolve()
        claim(seen, "source", source if record["replay"] else (source / "summary.json").resolve(), source)
        summary = record["summary"]
        settings.add(tuple(json.dumps(summary.get(key), sort_keys=True) for key in (
            "model", "policy", "thinking", "provider", "vendor_model", "route",
            "provider_thinking", "schema_enforcement",
        )))
        if record["replay"]:
            if strict:
                raise ValueError(f"{label}: a replay cannot qualify")
            continue
        for call in summary.get("calls") or []:
            if call.get("reservation"):
                claim(seen, "reservation", call["reservation"], source)
        if slots is not None:
            spec = slots.get(label, {})
            tags = spec.get("tags", [])
            tag = record["dir"].parent.name
            if (not isinstance(tags, list) or len(tags) != 2 or len(set(tags)) != 2 or tag not in tags
                    or record["repeat"] != 1
                    or any(summary.get(k) != spec.get(k) for k in ("model", "thinking"))):
                raise ValueError(f"{label}: unexpected slot or settings for {source}")
            record["replicate"] = tags.index(tag) + 1
            claim(seen, "slot", (label, record["fixture"], tag), source)
    if len(settings) != 1:
        raise ValueError(f"{label}: mixed configurations")


def sends(record, responses, seen, strict, segments, answers):
    summary = record["summary"]
    calls = summary.get("calls") or []
    source = record["source"]
    names = {p.parent.name for p, _ in responses}
    bindings, raw = [], {}
    errors = []
    for path, reply in responses:
        stage = path.parent.name
        if not isinstance(reply, dict):
            errors.append(f"{stage} invalid reply")
            continue
        ident = reply.get("responseId") or reply.get("id")
        if isinstance(ident, str) and ident and not record["replay"]:
            claim(seen, "response", ident, source)
        if not strict:
            continue
        if not isinstance(ident, str) or not ident.strip():
            errors.append(f"{stage} missing response ID")
        adapter = run.adapter_of(summary["model"], reply)
        served = run.served_model(adapter, reply)
        if (not served.get("served_model_match") or adapter.model != summary["model"]
                or adapter.vendor_model != summary.get("vendor_model") or adapter.route != summary.get("route")
                or adapter.provider != summary.get("provider")):
            errors.append(f"{stage} wrong served model")
        request_path = path.with_name("request.json")
        request = json.loads(request_path.read_bytes()) if request_path.exists() else {}
        index = int(stage.split("-")[1])
        offset = index * WINDOW_STEP
        try:
            prompt = json.loads(run.archived_window_text(request))
        except (ValueError, TypeError, IndexError, KeyError):
            prompt = {}
        if prompt.get("policy") != summary.get("policy") or prompt.get("segments") != [
            {"id": s["id"], "text": s["text"].strip()} for s in segments[offset:offset + WINDOW_SIZE]
        ]:
            errors.append(f"{stage} request differs from fixture")
        if adapter.provider == "gemini":
            thinking = request.get("generationConfig", {}).get("thinkingConfig", {}).get("thinkingLevel")
        elif adapter.provider == "openrouter":
            wire_path = path.with_name("wire-request.json")
            wire = json.loads(wire_path.read_bytes()) if wire_path.exists() else {}
            thinking = wire.get("reasoning_effort")
            if not request or wire != adapter.build(request, thinking, request["generationConfig"]["maxOutputTokens"]):
                errors.append(f"{stage} wrong OpenRouter wire request")
        else:
            thinking = (reply.get("reasoning") or {}).get("effort")
        if not thinking or thinking != summary.get("thinking"):
            errors.append(f"{stage} wrong effort")
        if stage.startswith("repair-"):
            parent = stage.replace("repair-", "window-")
            if (parent not in names or not (path.parent.parent / parent / "initial-validation.json").exists()
                    or not path.with_name("validation.json").exists()):
                errors.append(f"{stage} missing parent or validation")
        if stage.startswith("repair-") or f"repair-{index}" not in names:
            raw[index] = answers.get(stage, [])
        bindings.append({"stage": stage, "response_id": ident, **served})
    if strict:
        count = max(1, math.ceil((len(segments) - WINDOW_SIZE) / WINDOW_STEP) + 1)
        expected = {f"window-{i}" for i in range(count)}
        if not expected <= names or not names <= expected | {f"repair-{i}" for i in range(count)}:
            errors.append("missing or unexpected windows")
        if (summary.get("validation") or {}).get("complete") and summary.get("raw_spans") != [
            span for index in sorted(raw) for span in raw[index]
        ]:
            errors.append("raw spans disagree with original responses")
        if len(bindings) != len(calls):
            errors.append("call count differs from replies")
        bindings.sort(key=lambda b: (int(b["stage"].split("-")[1]), b["stage"].startswith("repair-")))
        replies = {path.parent.name: reply for path, reply in responses}
        for binding, call in zip(bindings, calls):
            binding["reservation"] = call.get("reservation")
            if binding["stage"].startswith("repair-"):
                binding["parent"] = binding["stage"].replace("repair-", "window-")
            reply = replies[binding["stage"]]
            parsed = run.adapter_of(summary["model"], reply).parse(reply)
            if not (call.get("reservation") and parsed.usage and parsed.usage == call.get("usage")
                    and parsed.finish_reason and parsed.finish_reason == call.get("finish_reason")):
                errors.append(f"{binding['stage']} inconsistent call metadata")
    return bindings, errors


def qualify(runs, fixtures):
    counts = Counter(r["fixture"] for r in runs)
    failures = [f"{name}: {counts[name]}/2 attempts" for name in sorted(fixtures) if counts[name] != 2]
    if len({r["eval_binary_sha256"] for r in runs}) != 1:
        failures.append("mixed validation binaries")
    for r in runs:
        reasons = list(r["evidence_errors"])
        if r["policy"] != "promo_ad_breaks_v3" or not r["eval_binary_sha256"]:
            reasons.append("missing v3 contract")
        if not r["request_sha256"] or not r["request_sha256_match"]:
            reasons.append("wrong fixture")
        if not r["complete"]:
            reasons.append(r["status"])
        if r["whole_pod_misses"]:
            reasons.append("whole pod miss")
        for key, value in r["disqualifiers"].items():
            if value and not (key == "negative_hit" and r["review"]["sole_p21"]):
                reasons.append(key)
        if reasons:
            failures.append(f"{r['source']}: {', '.join(reasons)}")
    return {
        "frozen_gate": "fail" if failures else "pass",
        "failures": failures,
        "review_required": any(r["review"]["unknown_ids"] or r["review"]["delayed_handoff"] for r in runs),
    }
