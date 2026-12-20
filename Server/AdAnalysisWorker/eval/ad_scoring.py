"""Offline transcript-clock review shared by generation and decision reports."""

import hashlib
import json

import run

ADJUDICATED_SHA256 = "485f30cc6cb1694a81ae1d7f4498a1591caad752e7963178c682e71680f921f4"
P21 = {"sn1085": 1118, "sn1085-long-window-derived": 1878}
D26 = {"sn1085": (818, 850), "sn1085-long-window-derived": (1342, 1408)}
SEPTEMBER_OVERLAYS = {
    "sn1085": [(349, 362), (596, 598)],
    "sn1094": [(1037, 1043)],
    "sn1085-long-window-derived": [(578, 599), (968, 972)],
}


def suite_digest(entries):
    frozen = {entry["name"]: [entry.get("request_sha256"), entry["ground_truth"]] for entry in entries}
    return hashlib.sha256(json.dumps(frozen, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def intersection(left, right):
    return run.union(
        (max(a, c), min(b, d)) for a, b in left for c, d in right
        if min(b, d) > max(a, c)
    )


def length(intervals):
    return sum(end - start for start, end in intervals)


def review(name, request, truth, metrics):
    segments = request["segments"]
    by_id = {s["id"]: s for s in segments}

    def interval(a, b):
        return [by_id[a]["start"], by_id[b]["end"]]

    def hits(pair):
        if pair and all(i in by_id for i in pair):
            return length(intersection(zones, [interval(*pair)]))
        return None

    zones = metrics["zones"]
    allowed = [interval(*p) for key in ("pods", "optional") for p in truth.get(key, [])]
    negatives = [interval(*p) for p in truth.get("negatives", [])]
    negative_hits = intersection(zones, negatives)
    mixed = P21.get(name)
    p21 = mixed in by_id and negative_hits == [interval(mixed, mixed)]
    speech = run.union((s["start"], s["end"]) for s in segments if s["text"].strip())
    outside_gap_s = length(zones) - length(intersection(zones, speech + allowed))

    labelled = run.union(allowed + negatives)
    unknown_ids, unknown_ranges = [], []
    for segment in segments:
        if not segment["text"].strip():
            continue
        cut = intersection(zones, [(segment["start"], segment["end"])])
        if length(cut) - length(intersection(cut, labelled)) > 1e-6:
            unknown_ids.append(segment["id"])
            unknown_ranges.extend(cut)
    unknown = run.union(unknown_ranges)
    overlays = [interval(a, b) for a, b in SEPTEMBER_OVERLAYS.get(name, []) if a in by_id and b in by_id]
    delayed = hits((671, 710)) if name == "sn1094" else None
    return {
        "unknown_ids": unknown_ids,
        "unknown_segment_s": round(length(unknown) - length(intersection(unknown, labelled)), 3),
        "outside_gap_s": round(max(0, outside_gap_s), 3),
        "september_overlay_only_s": round(length(intersection(zones, overlays + allowed))
                                            - length(intersection(zones, allowed)), 3),
        "negative_intersections": negative_hits,
        "sole_p21": p21,
        "d26_s": hits(D26.get(name)),
        "sn1094_671_710_s": delayed,
        "sn1094_711_s": hits((711, 711)) if name == "sn1094" else None,
        "delayed_handoff": delayed is not None and delayed > 1,
    }
