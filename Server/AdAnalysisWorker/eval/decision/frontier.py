#!/usr/bin/env python3
"""Frontier table: one row per configuration (a tag dir of runs). No inference.

Columns: $/episode (actual mean and 60-minute normalised), the same cost if
every question were its own request (pplx-decider-flash's documented default;
estimated from each call's input tokens minus ~95 tokens per extra question),
requests/episode, call p95, per-episode serial elapsed (wall time of the
run, every page in order) and the per-episode sum of call latencies (vendor
time only), min pod coverage, raw
and calibrated FP seconds, negative hits (> 1 s), whole-pod misses
(coverage < 0.5), junk zones, editorial runs (> 60 s), pods below the 0.8
floor, repeatability (max |delta p| on pod chunks,
boundary drift), fallback rate (incomplete runs) and complete %, $/day at 50
episodes and a forecast for 2027-01-01. Local gate checks and the separate
September overlays both use the supplied manifest. Reported, never gated.
"""

from __future__ import annotations

import argparse
import datetime
import statistics
import sys
from pathlib import Path

if __package__ in (None, ""):
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    __package__ = "decision"  # noqa: A001

from .common import load_manifest, percentile, read, write  # noqa: E402
from .jitter import compare  # noqa: E402
from .oracle import evaluate  # noqa: E402
import ad_qualification  # noqa: E402
import ad_scoring  # noqa: E402
import budget  # noqa: E402
import run as harness  # noqa: E402

# Billed tokens per added question with this question set (criteria included):
# 2026-10-18 pplx-flash bugged-tiny, 1-question requests 19,986 vs 32-question
# pages 22,917-22,969 (31 extra questions). Step 0's 39 had no criteria.
TOKENS_PER_EXTRA_QUESTION = 95
EPISODES_PER_DAY = 50
FORECAST_DATE = datetime.date(2027, 1, 1)


def per_question_cost(calls):
    total = 0.0
    for call in calls:
        tokens, q = call["usage"]["input"], max(1, call.get("questions", 1))
        if not tokens:
            continue
        price = (call.get("cost_usd") or 0.0) / tokens
        state = max(0, tokens - TOKENS_PER_EXTRA_QUESTION * (q - 1))
        total += q * state * price
    return total


def row(label, directory, manifest, *, seen=None):
    runs, reviews, withheld = [], {}, {}
    repeats = {}
    if seen is None:
        seen = {}
    for path in sorted(directory.glob("*/summary.json")):
        summary = read(path)
        name = path.parent.name.rpartition("-")[0]
        if name not in manifest:
            continue
        fixture, request, _ = manifest[name]
        source = path.parent.name
        ad_qualification.claim(seen, "source", path.resolve(), path)
        for call in summary["calls"]:
            if call.get("reservation"):
                ad_qualification.claim(seen, "reservation", call["reservation"], path)
        metadata = read(path.with_name("fixture.json"))
        if metadata["request_sha256"] != fixture["request_sha256"] or metadata["fixture"]["name"] != name:
            raise ValueError(f"fixture mismatch: {path}")
        truth, validation = fixture["ground_truth"], summary["validation"]
        judged = None
        if validation["complete"] and not summary.get("error"):
            metrics = harness.measure(request, validation["spans"], truth)
            if path.with_name("probabilities.json").exists() and (summary.get("metrics") or {}).get("zones") == metrics["zones"]:
                repeats.setdefault(name, []).append(path.parent)
            summary["metrics"] = metrics
            judged = evaluate(name, request, truth, validation, metrics)
            reviews[source] = ad_scoring.review(name, request, truth, metrics)
        else:
            withheld[source] = truth.get("pods", [])
        runs.append((source, name, summary, judged))
    if not runs:
        return None
    hours = [max(1e-9, (s.get("audio_duration_s") or 3600) / 3600) for _, _, s, _ in runs]
    costs = [s.get("cost_usd") or 0.0 for _, _, s, _ in runs]
    alt = [per_question_cost(s["calls"]) for _, _, s, _ in runs]
    elapsed = [c.get("elapsed_s") for _, _, s, _ in runs for c in s["calls"] if c.get("elapsed_s") is not None]
    complete = [item for item in runs if item[3] is not None]
    coverages = [p["coverage"] for _, _, s, _ in complete for p in s["metrics"]["pods"]]
    jitter = {
        name: compare(dirs, manifest[name][1], manifest[name][0]["ground_truth"])
        for name, dirs in repeats.items() if len(dirs) >= 2
    }
    dq = [f"{source}: {d}" for source, _, _, j in complete for d in j["disqualifiers"]]
    calibrated = [
        round(max(0, j["false_skip_s"] - reviews[source]["september_overlay_only_s"]), 3)
        for source, _, _, j in complete
    ]
    first = runs[0][2]
    summaries = [s for _, _, s, _ in runs]

    def stage_cost(s, stage):
        return sum(c.get("cost_usd") or 0.0 for c in s["calls"] if c.get("stage") == stage)

    try:
        projection = sum(
            budget.cost_usd(c["model"], c["usage"], on_date=FORECAST_DATE)
            for s in summaries for c in s["calls"]
        )
    except (KeyError, ValueError, TypeError):
        projection = None
    hybrid = [s["hybrid"] for s in summaries if s.get("hybrid")]
    fallback = len(withheld) / len(summaries)
    return {
        "configuration": label,
        "suite_sha256": ad_scoring.suite_digest(fixture for fixture, _, _ in manifest.values()),
        "reviews": reviews,
        "unknown_speech_runs": sum(bool(r["unknown_ids"]) for r in reviews.values()),
        "delayed_handoff_runs": sum(r["delayed_handoff"] for r in reviews.values()),
        "withheld": withheld,
        "withheld_episodes": len(withheld),
        "withheld_pods": sum(map(len, withheld.values())),
        "missed_ad_s_complete": round(sum(s["metrics"]["missed_ad_s"] for _, _, s, _ in complete), 3),
        "model": first["model"],
        "design": first["design"],
        "chunking": first["chunking"].get("id"),
        "derive_params_sha256": first["derive_params"]["sha256"],
        "runs": len(runs),
        "usd_per_episode": round(statistics.mean(costs), 6),
        "usd_per_60min": round(statistics.mean(c / h for c, h in zip(costs, hours)), 6),
        "usd_per_60min_one_question_per_request": round(statistics.mean(a / h for a, h in zip(alt, hours)), 6),
        "usd_per_day_50": round(statistics.mean(costs) * EPISODES_PER_DAY, 4),
        "usd_per_day_50_2027": round(projection * EPISODES_PER_DAY / len(runs), 4) if projection is not None else None,
        "localiser": first.get("localiser"),
        "localiser_usd_per_episode": round(statistics.mean(stage_cost(s, "decision") for s in summaries), 6) if hybrid else None,
        "generative_usd_per_episode": round(statistics.mean(stage_cost(s, "generative") for s in summaries), 6) if hybrid else None,
        "neighbourhoods_per_episode": round(statistics.mean(h.get("neighbourhood_count", len(h["neighbourhoods"])) for h in hybrid), 2) if hybrid else None,
        "neighbourhood_share": round(statistics.mean(h["neighbourhood_seconds"] / h["audio_seconds"] for h in hybrid if h.get("audio_seconds")), 3) if hybrid and all(h.get("audio_seconds") for h in hybrid) else None,
        "final_validate_pass": f"{sum(bool(h.get('final_validate_complete')) for h in hybrid)}/{len(summaries)}" if hybrid else None,
        "requests_per_episode": round(statistics.mean(s["requests_total"] for _, _, s, _ in runs), 2),
        "call_p95_s": percentile(elapsed, 0.95),
        "serial_elapsed_s_mean": round(statistics.mean(s["elapsed_s"] for _, _, s, _ in runs), 3),
        "serial_elapsed_s_max": max(s["elapsed_s"] for _, _, s, _ in runs),
        "call_s_sum_per_episode": round(
            statistics.mean(sum(c.get("elapsed_s") or 0.0 for c in s["calls"]) for _, _, s, _ in runs), 3
        ),
        "min_pod_coverage": round(min(coverages), 4) if coverages else None,
        "raw_fp_s_max": max((j["false_skip_s"] for _, _, _, j in complete), default=None),
        "calibrated_fp_s_max": max(calibrated) if calibrated else None,
        "negative_hits": sum(len(j["negative_hits"]) for _, _, _, j in complete),
        "whole_pod_misses": sum(value < 0.5 for value in coverages),
        "junk_zones": sum(d.startswith("junk zone") for _, _, _, j in complete for d in j["disqualifiers"]),
        "editorial_runs": sum(d.startswith("editorial run") for _, _, _, j in complete for d in j["disqualifiers"]),
        "pods_below_floor": sum(j["pods_below_floor"] for _, _, _, j in complete),
        "max_pod_jitter": max((v["max_abs_delta_p_pod"] for v in jitter.values()), default=None),
        "boundary_drift_s": max((v["boundary_drift_s"] for v in jitter.values()), default=None),
        "fallback_rate": round(fallback, 3),
        "complete_pct": round(100 * (1 - fallback), 1),
        "gates_passed": f"{sum(j['passed'] for _, _, _, j in complete)}/{len(runs)}",
        "disqualifiers": dq,
    }


COLUMNS = [
    ("configuration", "config"), ("design", "design"), ("chunking", "chunks"), ("usd_per_60min", "$/60min"),
    ("usd_per_episode", "$/ep"), ("usd_per_day_50", "$/day@50"), ("usd_per_day_50_2027", "$/day@50 2027"),
    ("usd_per_60min_one_question_per_request", "$/60min 1q/req"),
    ("requests_per_episode", "req/ep"), ("call_p95_s", "call p95 s"), ("serial_elapsed_s_max", "serial s max"), ("call_s_sum_per_episode", "call s/ep"),
    ("min_pod_coverage", "min pod cov"), ("raw_fp_s_max", "raw FP s"), ("calibrated_fp_s_max", "cal FP s"),
    ("withheld_episodes", "withheld maps"), ("withheld_pods", "withheld pods"),
    ("unknown_speech_runs", "unknown speech"), ("delayed_handoff_runs", "delayed handoff"),
    ("negative_hits", "neg hits"), ("whole_pod_misses", "whole misses"), ("junk_zones", "junk"),
    ("editorial_runs", "editorial"), ("pods_below_floor", "<0.8 pods"), ("max_pod_jitter", "pod jitter"),
    ("boundary_drift_s", "drift s"), ("complete_pct", "complete %"), ("gates_passed", "gates"),
    ("localiser_usd_per_episode", "loc $/ep"), ("generative_usd_per_episode", "gen $/ep"),
    ("neighbourhoods_per_episode", "hoods/ep"), ("neighbourhood_share", "hood share"), ("final_validate_pass", "final validate"),
]


def render(rows):
    lines = ["# Decision-pipeline frontier (generated by eval/decision/frontier.py)", ""]
    lines.append("| " + " | ".join(h for _, h in COLUMNS) + " | disqualifiers |")
    lines.append("| " + " | ".join("---" for _ in COLUMNS) + " | --- |")
    for r in rows:
        cells = ["-" if r[k] is None else str(r[k]) for k, _ in COLUMNS]
        dq = "; ".join(r["disqualifiers"][:4]) + (f" (+{len(r['disqualifiers']) - 4})" if len(r["disqualifiers"]) > 4 else "")
        lines.append("| " + " | ".join(cells) + f" | {dq or 'none'} |")
    return "\n".join(lines) + "\n"


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--manifest", type=Path, required=True)
    parser.add_argument("--runs", action="append", required=True, help="LABEL=DIR (a tag directory)")
    parser.add_argument("--comparison", type=Path, help="deprecated, previous judgments are ignored")
    parser.add_argument("--out", type=Path, required=True, help="markdown path; JSON sidecar beside it")
    args = parser.parse_args(argv)
    manifest = load_manifest(args.manifest)
    if args.comparison:
        print("Ignoring --comparison. Recomputing all scores from the supplied manifest.", file=sys.stderr)
    if len(manifest) != len(read(args.manifest)["fixtures"]):
        parser.error("duplicate fixture name")
    seen = {}
    rows = []
    for item in args.runs:
        label, _, directory = item.partition("=")
        if not label or not directory or any(r["configuration"] == label for r in rows):
            parser.error(f"invalid or duplicate label: {label}")
        r = row(label, Path(directory), manifest, seen=seen)
        if not r:
            parser.error(f"no matching results: {directory}")
        rows.append(r)
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(render(rows))
    write(args.out.with_suffix(".json"), rows)
    print(render(rows))


if __name__ == "__main__":
    main()
