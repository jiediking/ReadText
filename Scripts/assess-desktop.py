#!/usr/bin/env python3
"""Check each Chinese desktop trial against the matching recording."""

import argparse
import json
import math
from pathlib import Path
from statistics import median

BASELINES = {
    "mlx": {"textedit": 0.743, "brave": 0.739},
    "voicebox": {"textedit": 0.709, "brave": 0.623},
}
LEGACY_MLX = {"textedit": 0.773, "brave": 0.780}
LATER_WORDS = ("早上", "邮车", "白鹭")


def number(value):
    return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)


def assess_trial(record, reference):
    first_sound = record.get("keyToVoice")
    delays = {"今天": record.get("firstWordLagMs")}
    painted = record.get("painted", {})
    for word in LATER_WORDS:
        shown = painted.get(word, {}).get("paint")
        onset = reference.get(word)
        delays[word] = 1000 * (shown - onset) if number(shown) and number(onset) else None

    missing = [word for word, delay in delays.items() if not number(delay)]
    late = [
        word for word, delay in delays.items()
        if number(delay) and not ((0 if word in ("今天", "早上") else -100) <= delay <= 100.000001)
    ]
    problems = []
    if not number(first_sound) or not 0 < first_sound < 2:
        problems.append("First sound must be below 2 seconds.")
    if missing:
        problems.append("Missing word timing: " + ", ".join(missing))
    if late:
        problems.append("Word timing outside its window: " + ", ".join(late))
    if (record.get("paintedDuringQuiet") is not False or record.get("hideBeforeHandoff") != []
            or record.get("nextShownRange") != [2, 2] or record.get("backAfterHandoff") is not False):
        problems.append("Leading silence or the transition to the second word did not pass.")
    return {
        "firstSound": first_sound,
        **{word: round(delay, 1) if number(delay) else None for word, delay in delays.items()},
        "problems": problems,
        "passed": not problems,
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path, help="Directory with per-trial JSON and references.jsonl")
    parser.add_argument("--single", action="store_true", help="Check one formal-build trial per application")
    parser.add_argument("--provider", choices=BASELINES, required=True)
    parser.add_argument("--baseline", type=int, choices=(22, 23), default=23)
    args = parser.parse_args()
    if args.baseline == 22 and args.provider != "mlx":
        parser.error("Build 22 only has an MLX baseline")
    medians = LEGACY_MLX if args.baseline == 22 else BASELINES[args.provider]
    references = {}
    for line in (args.directory / "references.jsonl").read_text().splitlines():
        row = json.loads(line)
        name = row["recording"]
        if name in references or row.get("provider", args.provider) != args.provider:
            parser.error("Duplicate recording or wrong service")
        references[name] = row["wordOnsets"]
    results = {}
    for app, baseline in medians.items():
        trials = {}
        names = [app] if args.single else [f"{app}-{index}" for index in (1, 2, 3)]
        for name in names:
            path = args.directory / f"{name}.json"
            if path.is_file():
                record = json.loads(path.read_text())
                if record.get("recording", name) != name or record.get("provider", args.provider) != args.provider:
                    parser.error("Trial and recording do not match")
                trials[name] = assess_trial(record, references.get(name, {}))
            else:
                trials[name] = {"passed": False, "problems": ["Trial recording is missing."]}

        starts = [trial.get("firstSound") for trial in trials.values()]
        comparable = all(number(start) for start in starts)
        measured = median(starts) if comparable else None
        passed = all(trial["passed"] for trial in trials.values())
        results[app] = {"trials": trials, "median": measured, "passed": passed}
        if not args.single:
            cap = round(baseline + 0.10, 3)
            results[app].update(baselineBuild=args.baseline, provider=args.provider, baselineMedian=baseline, medianLimit=cap, passed=passed and comparable and measured <= cap)

    print(json.dumps(results, ensure_ascii=False, indent=2))
    return 0 if all(app["passed"] for app in results.values()) else 1


if __name__ == "__main__":
    raise SystemExit(main())
