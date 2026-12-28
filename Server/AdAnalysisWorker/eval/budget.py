from __future__ import annotations

import contextlib
import datetime
import fcntl
import json
import math
import os
import tempfile
import uuid
from pathlib import Path

MAX_AUTHORIZED_CAP = 50
MUSE_EMBER = "meta/muse-ember-1.1"

PRICES = {
    # input, cached input, cache write, output; per million tokens
    "gemini-3.5-flash": (1.5, 0.15, 1.5, 9),
    "gemini-3.8-flash": (0.75, 0.075, 0.75, 3.75),
    "gpt-6-astra": (10, 1, 12.5, 50),
    "gpt-6.1-sol": (2, 0.10, 2.5, 10),
    "claude-opus-5-5": (4, 0.20, 5, 20),
    "gpt-6.2-sol": (2, 0.10, 2.5, 10),
    "gpt-6.1-terra": (1, 0.05, 1.25, 5),
    "gpt-6.2-astra": (8, 0.40, 10, 40),
    "gemini-helium": (1.5, 0.075, 1.5, 7.5),
    "gemini-4-hydrogen": (1.5, 0.075, 1.5, 7.5),
    "gemini-4-neon": (3, 0.15, 3, 15),
    "gemini-4-argon": (2, 0.10, 2, 10),
    "gemini-4-carbon": (2, 0.10, 2, 10),
    "gpt-5.6-sol": (4, 0.4, 5, 20),
    "gpt-5.6-terra": (2, 0.2, 2.5, 12),
    "gpt-5.6-luna": (0.2, 0.02, 0.25, 1.2),
    # 2026-10 bakeoff: cheap generative models, direct.
    "gemini-3.1-flash-lite": (0.25, 0.025, 0.25, 1.5),
    "gemini-2.5-flash-lite": (0.10, 0.01, 0.10, 0.40),
    "gpt-6-luna": (0.10, 0.01, 0.125, 0.50),
    "claude-haiku-5-5": (0.10, 0.01, 0.125, 0.50),
    MUSE_EMBER: (0.07, 0.07, 0.07, 0.35),
    # Same models through AI Gateway unified billing, at list price.
    "cf/openai/gpt-6-luna": (0.10, 0.01, 0.125, 0.50),
    "cf/anthropic/claude-haiku-5.5": (0.10, 0.01, 0.125, 0.50),
    "cf/google/gemini-3.8-flash": (0.75, 0.075, 0.75, 3.75),
    # Workers AI (token equivalents of neuron pricing), flat input.
    "@cf/google/gemma-4-26b-a4b-it": (0.10, 0.10, 0.10, 0.30),
    "@cf/qwen/qwen3-30b-a3b-fp8": (0.051, 0.051, 0.051, 0.335),
    "@cf/openai/gpt-oss-120b": (0.35, 0.35, 0.35, 0.75),
    # Decision models: input only.
    "@cf/cloudflare/clef": (0.24, 0.24, 0.24, 0),
    "@cf/cloudflare/clef-flash": (0.038, 0.038, 0.038, 0),
    # Jev's page: cached input $0.00 per M (reconciled from providers.json).
    "typesafe/jev": (0.042, 0.0, 0.042, 0),
    "pplx-decider-latest": (0.02, 0.02, 0.02, 0),
    "pplx-decider-flash-latest": (0.01, 0.01, 0.01, 0),
    "decisions/gpt-6-luna": (0.10, 0.10, 0.10, 0),
}


def _long_context_tiers():
    tiers = {}
    for model, row in PRICES.items():
        # OpenAI long-context tier: input classes x2, output x1.5 above 272K.
        if model.startswith(("gpt-", "cf/openai/gpt-", "decisions/gpt-")):
            tiers[model] = (272_000, (*[x * 2 for x in row[:3]], row[3] * 1.5))
    # Haiku 5.5: prompts above 100,000 tokens bill the whole call at 5x.
    for model in ("claude-haiku-5-5", "cf/anthropic/claude-haiku-5.5"):
        tiers[model] = (100_000, (0.50, 0.05, 0.625, 2.50))
    return tiers


# model -> (input tokens above which the tier applies, tier row)
LONG_CONTEXT_TIERS = _long_context_tiers()
GEMINI_3_PRICE_EXPIRY = datetime.date(2026, 12, 31)
GEMINI_4_LAUNCH_PRICE_EXPIRY = datetime.date(2026, 11, 30)
GEMINI_4_LAUNCH_PRICED = ("gemini-4-argon", "gemini-4-carbon")


PRICE_CHANGES = {
    "2026-12-01": {
        "gemini-4-argon": [4, 0.20, 4, 20],
        "gemini-4-carbon": [4, 0.20, 4, 20],
    },
    "2027-01-01": {"gemini-3.8-flash": [1.50, 0.15, 1.50, 7.50]},
    "2027-01-12": {
        "gemini-helium": [1.5, 0.075, 1.875, 7.5],
        "gemini-4-hydrogen": [1.5, 0.075, 1.875, 7.5],
        "gemini-4-neon": [3, 0.15, 3.75, 15],
    },
}
PRICE_FIELDS = ("input", "cached", "write", "output")


def rates(model, tokens, *, for_inference=True, snapshot=None, on_date=None):
    day = on_date or datetime.datetime.now(datetime.UTC).date()
    if for_inference:
        if "gemini-3." in model and model != "gemini-3.8-flash" and day > GEMINI_3_PRICE_EXPIRY:
            raise ValueError("Refresh expired Gemini 3.x pricing before inference")
        if model in GEMINI_4_LAUNCH_PRICED and day > GEMINI_4_LAUNCH_PRICE_EXPIRY:
            raise ValueError("Refresh expired Gemini 4 launch pricing before inference")
        if day >= datetime.date(2027, 1, 12) and model in PRICE_CHANGES["2027-01-12"]:
            raise ValueError("Confirm Gemini cache write usage before inference")
    if snapshot is not None and "per_million" in snapshot:
        row = snapshot["per_million"]
        if "above_input_tokens" in snapshot and tokens > snapshot["above_input_tokens"]:
            row = snapshot["above_per_million"]
        return tuple(row[k] for k in PRICE_FIELDS)
    if snapshot is None:
        row, tier, changes = PRICES[model], LONG_CONTEXT_TIERS.get(model), PRICE_CHANGES
    else:
        row = snapshot["prices"][model]
        tier = snapshot.get("tiers", {}).get(model)
        changes = snapshot.get("changes", {})
        if on_date is None and snapshot.get("as_of"):
            day = datetime.date.fromisoformat(snapshot["as_of"])
    for effective in sorted(changes):
        if effective <= day.isoformat():
            row = changes[effective].get(model, row)
    return tuple(tier[1] if tier and tokens > tier[0] else row)


def cost_usd(model, usage, *, snapshot=None, on_date=None):
    price = rates(model, usage["input"], for_inference=False, snapshot=snapshot, on_date=on_date)
    return (
        (usage["input"] - usage["cached"] - usage["write"]) * price[0]
        + usage["cached"] * price[1]
        + usage["write"] * price[2]
        + usage["output"] * price[3]
    ) / 1_000_000


def settlement_usd(model, usage, snapshot, entry):
    if model == MUSE_EMBER:
        cost = usage.get("cost_usd")
        if type(cost) not in (int, float) or not 0 <= cost < math.inf:
            raise ValueError("Invalid OpenRouter charge")
        return cost
    return cost_usd(model, usage, snapshot=snapshot, on_date=entry_date(entry))


def reserve_usd(model, input_tokens, max_output, *, day, snapshot=None):
    price = rates(model, input_tokens, on_date=day, snapshot=snapshot, for_inference=snapshot is None)
    return (input_tokens * max(price[:3]) + max_output * price[3]) / 1_000_000


def price_snapshot():
    return {
        "as_of": "2026-12-25",
        "changes": PRICE_CHANGES,
        "prices": {k: list(v) for k, v in PRICES.items()},
        "tiers": {k: [t, list(row)] for k, (t, row) in LONG_CONTEXT_TIERS.items()},
    }


class BudgetExceeded(RuntimeError):
    pass


def add_scope_arguments(parser):
    parser.add_argument("--scope-limits", type=Path, help="JSON object of scope names to USD caps")
    parser.add_argument("--scope", choices=("ads", "chapters", "playlists"))


def scope_limits_from(path):
    if path is None:
        return None
    limits = json.loads(path.read_text())
    if not isinstance(limits, dict) or not limits:
        raise ValueError("Expected a nonempty scope limits object")
    return limits


def validate_usage(usage):
    if not isinstance(usage, dict) or any(
        type(usage.get(k)) is not int or usage[k] < 0 for k in PRICE_FIELDS
    ):
        raise ValueError("Unconfirmed usage must retain reservation")
    if usage["cached"] + usage["write"] > usage["input"]:
        raise ValueError("Invalid usage categories")
    reasoning = usage.get("reasoning", 0)
    if type(reasoning) is not int or reasoning < 0:
        raise ValueError("Invalid reasoning usage")


def entry_date(entry):
    return datetime.date.fromisoformat(entry["at"][:10])


class Ledger:
    @classmethod
    def from_args(cls, args):
        if bool(args.scope_limits) != bool(args.scope) or (args.scope and not args.ledger):
            raise ValueError("Scoped runs require --ledger, --scope and --scope-limits together")
        return cls(
            args.ledger or args.out / "budget-ledger.json", args.max_spend,
            scope_limits=scope_limits_from(args.scope_limits), scope=args.scope,
        )

    def __init__(self, path: Path, cap: float, *, scope_limits=None, scope=None):
        if type(cap) not in (int, float) or not 0 < cap <= MAX_AUTHORIZED_CAP:
            raise ValueError(
                f"This bake-off requires a finite cap in (0, ${MAX_AUTHORIZED_CAP}]"
            )
        if scope_limits is not None and (
            not isinstance(scope_limits, dict) or not scope_limits or any(
                not isinstance(name, str) or not name.strip() or type(limit) not in (int, float)
                or not 0 < limit <= MAX_AUTHORIZED_CAP for name, limit in scope_limits.items()
            )
        ):
            raise ValueError("Invalid scope limits")
        if scope is not None and scope not in (scope_limits or {}):
            raise ValueError("Unknown budget scope")
        self.scope_limits = dict(scope_limits) if scope_limits else None
        self.scope = scope
        self.path, self.cap = path, cap
        path.parent.mkdir(parents=True, exist_ok=True)
        snapshot = price_snapshot()
        with self.locked() as doc:
            if not doc:
                doc.update(cap_usd=cap, **snapshot, entries=[])
                if self.scope_limits:
                    doc["scope_limits"] = self.scope_limits
            elif (
                doc["cap_usd"] != cap
                or doc.get("scope_limits") != self.scope_limits
                or any(doc.get(k) != v for k, v in snapshot.items())
            ):
                raise ValueError(
                    "Ledger cap, scopes or prices changed; do not bypass existing reservations"
                )
            elif doc.get("totals") != self.totals(doc) or doc.get("scope_totals", {}) != self.scope_totals(doc):
                raise ValueError("Ledger totals differ from recorded entries")

    def authorize_increase(self, new_cap: float, authorization: str):
        """Record an explicitly authorized increase, never reset prior spend."""
        if (
            not math.isfinite(new_cap)
            or not self.cap < new_cap <= MAX_AUTHORIZED_CAP
            or not authorization.strip()
        ):
            raise ValueError(
                f"Supply an authorized increase within the ${MAX_AUTHORIZED_CAP} ceiling"
            )
        with self.locked() as doc:
            if doc["cap_usd"] != self.cap:
                raise ValueError("Ledger cap changed concurrently")
            if any(e["state"] == "reserved" for e in doc["entries"]):
                raise ValueError("Finish active inference before changing the cap")
            doc.setdefault("cap_authorizations", []).append(
                {
                    "previous_cap_usd": self.cap,
                    "new_cap_usd": new_cap,
                    "authorization": authorization,
                    "at": datetime.datetime.now(datetime.UTC).isoformat(),
                }
            )
            doc["cap_usd"] = new_cap
        self.cap = new_cap

    @contextlib.contextmanager
    def locked(self, *, read_only=False):
        with self.path.with_suffix(".lock").open("a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            doc = json.loads(self.path.read_text()) if self.path.exists() else {}
            yield doc
            if read_only:
                return
            doc["totals"] = self.totals(doc)
            if self.scope_limits:
                doc["scope_totals"] = self.scope_totals(doc)
            with tempfile.NamedTemporaryFile(
                mode="w", dir=self.path.parent, delete=False
            ) as tmp:
                json.dump(doc, tmp, indent=2)
                tmp.write("\n")
                tmp.flush()
                os.fsync(tmp.fileno())
                name = tmp.name
            os.replace(name, self.path)

    @staticmethod
    def totals(doc):
        actual = sum(
            e.get("actual_usd", 0)
            for e in doc.get("entries", [])
            if e["state"] == "settled"
        )
        reserved = sum(
            e["reserved_usd"]
            for e in doc.get("entries", [])
            if e["state"] in ("reserved", "ambiguous")
        )
        return {
            "confirmed_usd": round(actual, 9),
            "reserved_usd": round(reserved, 9),
            "committed_usd": round(actual + reserved, 9),
            "remaining_usd": round(doc.get("cap_usd", 0) - actual - reserved, 9),
        }

    @staticmethod
    def scope_totals(doc):
        return {
            scope: Ledger.totals({
                "cap_usd": limit,
                "entries": [e for e in doc["entries"] if e["context"].get("scope") == scope],
            })
            for scope, limit in doc.get("scope_limits", {}).items()
        }

    def preflight(self, model, input_tokens, max_output, context):
        return self._admit(model, input_tokens, max_output, context, reserve=False)

    def reserve(self, model, input_tokens, max_output, context):
        return self._admit(model, input_tokens, max_output, context, reserve=True)

    def _admit(self, model, input_tokens, max_output, context, *, reserve):
        if (
            type(input_tokens) is not int
            or input_tokens < 0
            or type(max_output) is not int
            or max_output <= 0
        ):
            raise ValueError("Invalid token bounds")
        context = dict(context)
        if self.scope is not None and context.setdefault("scope", self.scope) != self.scope:
            raise ValueError("Conflicting budget scope")
        with self.locked(read_only=not reserve) as doc:
            now = datetime.datetime.now(datetime.UTC)
            amount = reserve_usd(model, input_tokens, max_output, day=now.date())
            if any(doc.get(k) != v for k, v in price_snapshot().items()):
                raise ValueError("Ledger prices changed")
            if doc.get("scope_limits") != self.scope_limits or doc["cap_usd"] != self.cap:
                raise ValueError("Reopen the ledger with its current authorized cap")
            if any(e.get("reservation_exceeded") for e in doc["entries"]):
                raise BudgetExceeded(
                    "A provider exceeded its reservation; review the ledger before any more calls"
                )
            if amount > self.totals(doc)["remaining_usd"]:
                raise BudgetExceeded(
                    f"Next call reserves ${amount:.4f}, exceeding remaining budget"
                )
            if self.scope_limits:
                if any(e["context"].get("scope") not in self.scope_limits for e in doc["entries"]):
                    raise ValueError("Ledger has unscoped reservations")
                scope = context.get("scope")
                if scope not in self.scope_limits:
                    raise ValueError("Missing or unknown budget scope")
                if amount > self.scope_totals(doc)[scope]["remaining_usd"]:
                    raise BudgetExceeded(f"Next call reserves ${amount:.4f}, exceeding {scope} budget")
            if not reserve:
                return amount
            ident = uuid.uuid4().hex
            doc["entries"].append(
                {
                    "id": ident,
                    "model": model,
                    "input_bound": input_tokens,
                    "max_output": max_output,
                    "reserved_usd": amount,
                    "state": "reserved",
                    "context": context,
                    "at": now.isoformat(),
                }
            )
        return ident

    def finish(self, ident, state, usage=None, error=None):
        with self.locked() as doc:
            entry = next(e for e in doc["entries"] if e["id"] == ident)
            if entry["state"] != "reserved":
                raise ValueError("Attempt already settled")
            if state not in ("settled", "ambiguous", "released"):
                raise ValueError("Invalid state")
            if state == "settled":
                validate_usage(usage)
                amount = settlement_usd(entry["model"], usage, doc, entry)
                entry.update(actual_usd=amount, usage=usage)
                if amount > entry["reserved_usd"] + 1e-9:
                    # Record the billed amount and stop future calls, never hide it.
                    entry["reservation_exceeded"] = True
            entry["state"] = state
            if error:
                entry["error"] = error
            return entry

    def snapshot(self):
        with self.locked(read_only=True) as doc:
            return doc


USAGE_FIELDS = ("input", "cached", "write", "output", "reasoning")
VERIFY_TOLERANCE_USD = 1e-9


def staging_usage(accounting):
    usage = accounting.get("reported_usage")
    if (accounting.get("unknown_attempts") == 0 and accounting.get("reserved_input_tokens") == 0
            and accounting.get("dispatched_attempts", 0) > 0 and usage):
        return dict(input=usage["prompt_token_count"], cached=0, write=0,
                    output=max(usage["candidates_token_count"] + usage["thoughts_token_count"],
                               usage["total_token_count"] - usage["prompt_token_count"]))


def receipt_calls(summary):
    if "calls" in summary:
        return summary["calls"]
    if summary.get("call"):
        return [summary["call"]]
    if "reservation" in summary and "accounting" in summary:
        return [{
            "reservation": summary["reservation"],
            "model": summary.get("model", "gemini-3.8-flash"),
            "usage": staging_usage(summary["accounting"]),
        }]
    return None


def amount_matches(value, expected):
    return type(value) in (int, float) and round(value, 9) == round(expected, 9)


def verify(ledger_path, roots):
    doc = json.loads(Path(ledger_path).read_text())
    entries = {e["id"]: e for e in doc["entries"]}
    settled = {i: e for i, e in entries.items() if e["state"] == "settled"}
    ledger_issues = []
    if len(entries) != len(doc["entries"]):
        ledger_issues.append("duplicate reservation IDs")
    totals = Ledger.totals(doc)
    scope_totals = Ledger.scope_totals(doc)
    if totals != doc.get("totals") or scope_totals != doc.get("scope_totals", {}):
        ledger_issues.append("stored totals differ from entries")
    if totals["remaining_usd"] < 0 or any(t["remaining_usd"] < 0 for t in scope_totals.values()):
        ledger_issues.append("committed spend exceeds a limit")
    for ident, entry in entries.items():
        if scope_totals and entry["context"].get("scope") not in scope_totals:
            ledger_issues.append(f"{ident}: invalid scope")
        if entry["state"] not in ("released", "reserved", "ambiguous", "settled"):
            ledger_issues.append(f"{ident}: invalid state")
        if ident not in settled and ("usage" in entry or "actual_usd" in entry):
            ledger_issues.append(f"{ident}: unsettled charge")
        try:
            bound = reserve_usd(entry["model"], entry["input_bound"], entry["max_output"],
                                day=entry_date(entry), snapshot=doc)
            if not amount_matches(entry["reserved_usd"], bound):
                ledger_issues.append(f"{ident}: incorrect reservation")
        except (KeyError, TypeError, ValueError):
            ledger_issues.append(f"{ident}: invalid reservation")
        if ident in settled:
            try:
                validate_usage(entry["usage"])
                cost = settlement_usd(entry["model"], entry["usage"], doc, entry)
                if not amount_matches(entry["actual_usd"], cost):
                    ledger_issues.append(f"{ident}: incorrect settlement")
                if cost > entry["reserved_usd"] + VERIFY_TOLERANCE_USD or entry.get("reservation_exceeded"):
                    ledger_issues.append(f"{ident}: reservation exceeded")
            except (KeyError, TypeError, ValueError):
                ledger_issues.append(f"{ident}: invalid settlement")

    archived = {}
    summary_issues = []
    files = 0
    for root in roots:
        if not Path(root).is_dir():
            summary_issues.append({"summary": str(root), "issue": "missing archive root"})
        paths = [*Path(root).rglob("summary.json"), *Path(root).rglob("spend-receipt.json")]
        for path in sorted(paths):
            try:
                summary = json.loads(path.read_text())
                calls = receipt_calls(summary) if isinstance(summary, dict) else None
                if calls is None:
                    continue
                if not isinstance(calls, list):
                    raise ValueError
            except (ValueError, KeyError, TypeError, AttributeError):
                summary_issues.append({"summary": str(path), "issue": "unreadable receipt"})
                continue
            files += path.name == "summary.json"
            own = 0.0
            seen = set()
            for call in calls:
                try:
                    usage, ident = call.get("usage"), call.get("reservation")
                    model = call.get("model") or summary.get("model")
                    if usage is None and (not ident or (ident in entries and ident not in settled)):
                        continue
                    if not ident and model in ("pcc", "stub:oracle", "oracle:ground-truth"):
                        continue
                    if not isinstance(ident, str) or not ident or ident in seen:
                        raise ValueError("missing or duplicate reservation")
                    seen.add(ident)
                    entry = settled.get(ident)
                    if not entry:
                        archived[ident] = None
                        raise ValueError("no settled reservation")
                    if scope_totals and "context" in call and call["context"] != entry["context"]:
                        raise ValueError("context differs from reservation")
                    if "price_date" in call and call["price_date"] != entry["at"][:10]:
                        raise ValueError("price date differs from reservation")
                    if model is None and "call" in summary:
                        model = call.get("vendor_model")
                    validate_usage(usage)
                    if not isinstance(model, str):
                        raise ValueError("invalid model")
                    cost = settlement_usd(model, usage, doc, entry)
                    if "prices" in call:
                        actual_row = rates(model, usage["input"], for_inference=False, snapshot=call["prices"])
                        saved_row = rates(model, usage["input"], for_inference=False, snapshot=doc,
                                          on_date=entry_date(entry))
                        if actual_row != saved_row:
                            raise ValueError("receipt prices differ from reservation")
                    own += cost
                    archived.setdefault(ident, (model, usage, cost))
                    if model != entry["model"] or not amount_matches(cost, entry["actual_usd"]) or any(
                        usage.get(k, 0) != entry["usage"].get(k, 0) for k in USAGE_FIELDS
                    ):
                        raise ValueError("model or usage differs from settlement")
                    if "cost_usd" in call and not amount_matches(call["cost_usd"], cost):
                        raise ValueError("call cost differs from settlement")
                except (ValueError, KeyError, TypeError, AttributeError) as exc:
                    summary_issues.append({"summary": str(path), "issue": str(exc)})
            if "cost_usd" in summary and not amount_matches(summary["cost_usd"], own):
                summary_issues.append({"summary": str(path), "issue": "cost_usd differs from its calls"})

    def tally(rows):
        out = {}
        for model, usage, amount in rows:
            item = out.setdefault(model, {"calls": 0, "usd": 0.0, **{k: 0 for k in USAGE_FIELDS}})
            item["calls"] += 1
            item["usd"] += amount
            for k in USAGE_FIELDS:
                item[k] += usage.get(k, 0) or 0
        for item in out.values():
            item["usd"] = round(item["usd"], 9)
        return out

    ledger_models = tally((e["model"], e["usage"], e["actual_usd"]) for e in settled.values())
    archive_models = tally(row for row in archived.values() if row)
    per_model = {}
    for model in sorted(set(ledger_models) | set(archive_models)):
        a = ledger_models.get(model, {"usd": 0.0, "calls": 0})
        b = archive_models.get(model, {"usd": 0.0, "calls": 0})
        diff = round(b["usd"] - a["usd"], 9)
        per_model[model] = {"ledger": a, "archives": b, "diff_usd": diff, "agrees": a == b}
    ledger_total = totals["confirmed_usd"]
    archive_total = round(sum(row[2] for row in archived.values() if row), 9)
    unresolved = {i: e["state"] for i, e in entries.items() if e["state"] in ("ambiguous", "reserved")}
    reconciled = (not ledger_issues and not summary_issues and settled.keys() == archived.keys()
                  and ledger_models == archive_models and ledger_total == archive_total)
    ok = reconciled and not unresolved
    report = {
        "ledger": str(ledger_path),
        "roots": [str(r) for r in roots],
        "summaries_with_calls": files,
        "ledger_settled_usd": ledger_total,
        "archived_usd": archive_total,
        "diff_usd": round(archive_total - ledger_total, 9),
        "tolerance_usd": VERIFY_TOLERANCE_USD,
        "ledger_totals": totals,
        "scope_totals": scope_totals,
        "unarchived_settled_reservations": sorted(set(settled) - set(archived)),
        "archived_reservations_not_settled": sorted(set(archived) - set(settled)),
        "unresolved_reservations": unresolved,
        "ledger_issues": ledger_issues,
        "summary_issues": summary_issues,
        "per_model": per_model,
        "reconciled": reconciled,
        "ok": ok,
    }
    return report, ok


if __name__ == "__main__":
    import argparse
    import sys

    parser = argparse.ArgumentParser(
        description="Record an authorized cap increase, or --verify archives against the ledger"
    )
    parser.add_argument("--ledger", type=Path, required=True)
    parser.add_argument("--verify", action="store_true")
    parser.add_argument("--scope-limits", type=Path)
    parser.add_argument("--roots", type=Path, nargs="+")
    parser.add_argument("--previous-cap", type=float)
    parser.add_argument("--new-cap", type=float)
    parser.add_argument("--authorization")
    args = parser.parse_args()
    if args.verify:
        if not args.roots:
            parser.error("--verify needs --roots DIR [DIR ...]")
        report, ok = verify(args.ledger, args.roots)
        print(json.dumps(report, indent=2))
        sys.exit(0 if ok else 1)
    if args.previous_cap is None or args.new_cap is None or not args.authorization:
        parser.error("--previous-cap, --new-cap and --authorization are required")
    ledger = Ledger(args.ledger, args.previous_cap, scope_limits=scope_limits_from(args.scope_limits))
    ledger.authorize_increase(args.new_cap, args.authorization)
    print(json.dumps(ledger.snapshot()["totals"]))
