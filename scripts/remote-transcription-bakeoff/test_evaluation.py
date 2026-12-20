import hashlib
import json
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parent))
import evaluate
import workers_ai


class EvaluationTests(unittest.TestCase):
    def test_bad_native_times_survive_the_health_check(self):
        payload = {"result": {"segments": [{"words": [
            {"start": 7, "end": 1}, {"start": 0}, {"start": float("nan"), "end": 2},
        ]}], "words": []}}
        report = evaluate.raw_health(payload, 10)
        self.assertEqual((report["invalidRanges"], report["missingTimes"], report["nonfiniteValues"]), (1, 1, 1))

    def test_resume_binds_audio_and_language_and_charges_retries(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            audio = root / "audio"
            audio.write_bytes(b"audio")
            chunk = dict(index=0, path=str(audio), actualDurationSeconds=60, byteCount=5,
                         sha256=hashlib.sha256(b"audio").hexdigest(), requestedStartSeconds=0, requestedDurationSeconds=60)
            manifest = root / "manifest.json"
            manifest.write_text(json.dumps(dict(source={"sha256": "source"}, chunks=[chunk])))
            ledger = root / "ledger"
            args = ["workers_ai", "--manifest", str(manifest), "--output-dir", str(root), "--model",
                    "@cf/openai/whisper-large-v3-turbo", "--ledger", str(ledger), "--language", "es"]
            with patch.object(workers_ai, "credentials", return_value=("mock", "mock")) as auth, \
                    patch.object(workers_ai, "post", side_effect=[(503, b"", {}, 1), (200, b"{}", {}, 2)]) as post, \
                    patch.object(workers_ai.time, "sleep"), patch.object(sys, "argv", args):
                workers_ai.main()
                auth.assert_not_called()
                args.append("--execute")
                workers_ai.main()
                self.assertEqual(json.loads(post.call_args.kwargs["body"])["language"], "es")
                self.assertEqual(json.loads((root / "run.json").read_text())["estimatedPublishedCostDollars"], 0.001)
                workers_ai.main()
                args[-2] = "auto"
                with self.assertRaisesRegex(ValueError, "cached chunk"):
                    workers_ai.main()
                args[-2] = "es"
                (root / "chunk-0000.json").write_bytes(b"other")
                with self.assertRaisesRegex(ValueError, "response has changed"):
                    workers_ai.main()
                self.assertEqual(post.call_count, 2)
            with self.assertRaisesRegex(ValueError, "cap"):
                workers_ai.charge_attempt(ledger, {}, 9.9995)
