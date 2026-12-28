import json
import urllib.request

from budget import MUSE_EMBER, rates

from .base import Adapter, canonical_turns, close_objects, single_text


class OpenRouterAdapter(Adapter):
    provider = "openrouter"
    route = "chat-completions"
    supported_thinking = ("medium",)

    def __init__(self):
        super().__init__(MUSE_EMBER, context_limit=1_048_576)

    def provider_thinking(self, thinking):
        return {"reasoning_effort": thinking}

    def build(self, canonical, thinking, max_output):
        instructions, turns = canonical_turns(canonical)
        messages = [{"role": "system", "content": instructions}] if instructions else []
        messages.extend({"role": role, "content": text} for role, text in turns)
        prompt, _, _, completion = rates(self.model, 0)
        return {
            "model": self.vendor_model,
            "messages": messages,
            "max_tokens": max_output,
            **self.provider_thinking(thinking),
            "response_format": {
                "type": "json_schema",
                "json_schema": {
                    "name": "podcast_ad_breaks",
                    "strict": True,
                    "schema": close_objects(canonical["generationConfig"]["responseJsonSchema"]),
                },
            },
            "provider": {
                "require_parameters": True,
                "max_price": {"prompt": prompt, "completion": completion, "request": 0},
            },
        }

    def reserved_input(self, wire, tokens):
        # No count endpoint. Hold the entire context until the gateway returns its charge.
        return self.context_limit

    def call(self, wire, creds):
        request = urllib.request.Request(
            "https://openrouter.ai/api/v1/chat/completions",
            data=json.dumps(wire).encode(),
            headers={"content-type": "application/json"},
        )
        request.add_unredirected_header("authorization", f"Bearer {creds['api_key']}")
        with urllib.request.urlopen(request, timeout=300) as response:
            return json.load(response)

    def usage(self, raw):
        usage = raw["usage"]
        details = usage.get("prompt_tokens_details") or {}
        return {
            "input": usage["prompt_tokens"],
            "cached": details.get("cached_tokens") or 0,
            "write": details.get("cache_write_tokens") or 0,
            "output": usage["completion_tokens"],
            "reasoning": (usage.get("completion_tokens_details") or {}).get("reasoning_tokens") or 0,
            "cost_usd": usage["cost"],
        }

    def answer_text(self, raw):
        if raw.get("error") or len(raw.get("choices") or []) != 1:
            raise ValueError("Expected one OpenRouter choice")
        choice = raw["choices"][0]
        if choice.get("error") or choice.get("finish_reason") != "stop" or choice["message"].get("refusal"):
            raise ValueError("Incomplete or refused OpenRouter output")
        return single_text([choice["message"]["content"]])

    def finish_reason(self, raw):
        return raw["choices"][0]["finish_reason"]

    def recognizes(self, doc):
        return isinstance(doc, dict) and doc.get("model") == self.vendor_model and "choices" in doc
