#!/usr/bin/env python3
"""Score one or two qwen-runner runs: word error rate per language, and a paired comparison.

    python3 score.py runs/baseline.jsonl                      # one run, a table per language
    python3 score.py runs/baseline.jsonl runs/change.jsonl    # two runs, with Δ and a 95 % interval
    python3 score.py runs/change.jsonl --worst 5              # the five clips with the most errors

A run is the JSONL `qwen-runner` writes: a `{"run": {...}}` header, then one object per clip with
`id`, `lang`, `ref`, `hyp` (or `error` when the clip could not be decoded). Reference and
hypothesis are normalised the same way before scoring (NFKC, case folded, punctuation and symbols
removed); Chinese, Japanese and Thai are scored on characters. Rates per language and overall are
token weighted: total errors over total reference tokens. Two runs are compared clip by clip with a
paired bootstrap (1000 resamples, seed 1); `*` marks an interval that excludes zero. Standard library
only; Python 3.9. Design: docs/superpowers/specs/2026-12-01-transcription-eval-harness-design.md.
"""
import argparse
import json
import random
import sys
import unicodedata
from dataclasses import dataclass
from typing import Dict, List, Optional, Tuple

# Languages written without word spaces: scored on characters (a character error rate).
CHARACTER_LANGUAGES = {"zh", "ja", "th"}
RESAMPLES = 1000
SEED = 1


def normalize(text: str, lang: str) -> List[str]:
    """Tokens to score: NFKC, case folded, punctuation and symbols dropped, whitespace split;
    for the character languages every non-space character is a token."""
    folded = unicodedata.normalize("NFKC", text or "").casefold()
    kept = "".join(c if unicodedata.category(c)[0] not in "PS" else " " for c in folded)
    if lang in CHARACTER_LANGUAGES:
        return [c for c in kept if not c.isspace()]
    return kept.split()


def edit_distance(a: List[str], b: List[str]) -> int:
    """Levenshtein distance between two token lists (insert, delete, substitute cost 1)."""
    if not a:
        return len(b)
    if not b:
        return len(a)
    previous = list(range(len(b) + 1))
    for i, token in enumerate(a, 1):
        current = [i]
        for j, other in enumerate(b, 1):
            current.append(min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (token != other)))
        previous = current
    return previous[-1]


def score_clip(ref: str, hyp: Optional[str], lang: str) -> Tuple[int, int]:
    """(errors, reference tokens) for one clip. A failed decode (`hyp` None) counts every
    reference token as an error; an empty reference makes every hypothesis token an insertion."""
    reference = normalize(ref, lang)
    if hyp is None:
        return len(reference), len(reference)
    return edit_distance(reference, normalize(hyp, lang)), len(reference)


@dataclass
class Row:
    clips: int = 0
    errors: int = 0
    tokens: int = 0
    rate_sum: float = 0.0  # sum of per-clip rates, for the mean
    rated: int = 0  # clips with a non-empty reference
    no_speech: int = 0  # empty hypothesis against a non-empty reference
    failed: int = 0  # clips the runner could not decode

    @property
    def rate(self) -> float:
        return self.errors / self.tokens if self.tokens else 0.0

    @property
    def mean_clip_rate(self) -> float:
        return self.rate_sum / self.rated if self.rated else 0.0


def summarize(clips: Dict[str, dict]) -> Dict[str, Row]:
    """Rows keyed by language plus "all"."""
    rows: Dict[str, Row] = {"all": Row()}
    for clip in clips.values():
        errors, tokens = score_clip(clip["ref"], clip.get("hyp"), clip["lang"])
        for key in ("all", clip["lang"]):
            row = rows.setdefault(key, Row())
            row.clips += 1
            row.errors += errors
            row.tokens += tokens
            if tokens:
                row.rated += 1
                row.rate_sum += errors / tokens
                if clip.get("hyp") == "":
                    row.no_speech += 1
            if clip.get("hyp") is None:
                row.failed += 1
    return rows


def load_run(path: str) -> Tuple[dict, Dict[str, dict]]:
    """(header, clips by id). A clip line with `error` is kept with `hyp` None."""
    header: dict = {}
    clips: Dict[str, dict] = {}
    with open(path, encoding="utf-8") as handle:
        for raw in handle:
            raw = raw.strip()
            if not raw:
                continue
            line = json.loads(raw)
            if "run" in line:
                header = line["run"]
                continue
            if "error" in line:
                clips[line["id"]] = {"id": line["id"], "lang": line.get("lang", "?"), "ref": line.get("ref", ""), "hyp": None, "error": line["error"]}
            else:
                clips[line["id"]] = line
    return header, clips


def _per_clip(clips: Dict[str, dict]) -> Dict[str, Tuple[str, int, int]]:
    return {id_: (clip["lang"], *score_clip(clip["ref"], clip.get("hyp"), clip["lang"])) for id_, clip in clips.items()}


def compare(a: Dict[str, dict], b: Dict[str, dict], seed: int = SEED, resamples: int = RESAMPLES) -> Dict[str, Tuple[float, float, float]]:
    """Per language and overall: (Δ rate = b − a, 95 % interval low, high) from a paired bootstrap
    over clips. Exits 2 when the two runs do not hold the same ids."""
    only_a, only_b = sorted(set(a) - set(b)), sorted(set(b) - set(a))
    if only_a or only_b:
        print(f"The runs hold different clips. Only in the first: {only_a or '-'}. Only in the second: {only_b or '-'}.", file=sys.stderr)
        raise SystemExit(2)
    scored_a, scored_b = _per_clip(a), _per_clip(b)
    ids = sorted(a)
    keys = ["all"] + sorted({a[i]["lang"] for i in ids})
    rng = random.Random(seed)
    result = {}
    for key in keys:
        members = [i for i in ids if key == "all" or a[i]["lang"] == key]

        def delta(sample: List[str]) -> float:
            tokens = sum(scored_a[i][2] for i in sample)
            if not tokens:
                return 0.0
            return (sum(scored_b[i][1] for i in sample) - sum(scored_a[i][1] for i in sample)) / tokens

        point = delta(members)
        draws = sorted(delta([rng.choice(members) for _ in members]) for _ in range(resamples))
        low, high = draws[int(0.025 * resamples)], draws[min(resamples - 1, int(0.975 * resamples))]
        result[key] = (point, low, high)
    return result


def render_table(rows: Dict[str, Row], comparison: Optional[Dict[str, Tuple[float, float, float]]], rows_b: Optional[Dict[str, Row]] = None) -> str:
    """A markdown table: one line per language, "all" first."""
    keys = ["all"] + sorted(k for k in rows if k != "all")
    head = "| lang | clips | WER | mean/clip | no speech | failed |"
    sep = "| --- | ---: | ---: | ---: | ---: | ---: |"
    if comparison is not None:
        head += " WER (2nd) | Δ | 95 % interval |"
        sep += " ---: | ---: | --- |"
    lines = [head, sep]
    for key in keys:
        row = rows[key]
        line = f"| {key} | {row.clips} | {row.rate * 100:.1f} % | {row.mean_clip_rate * 100:.1f} % | {row.no_speech} | {row.failed} |"
        if comparison is not None:
            other = rows_b[key] if rows_b and key in rows_b else Row()
            delta, low, high = comparison.get(key, (0.0, 0.0, 0.0))
            mark = "*" if low > 0 or high < 0 else ""
            line += f" {other.rate * 100:.1f} % | {delta * 100:+.1f} %{mark} | [{low * 100:+.1f}, {high * 100:+.1f}] |"
        lines.append(line)
    return "\n".join(lines)


def unfinished_references(clips: Dict[str, dict]) -> List[str]:
    """Ids whose reference is empty although the model heard something: a `ref` still to be typed
    (the free slots of `reading_set.py`), scored as pure insertions until it is."""
    return sorted(id_ for id_, clip in clips.items() if not normalize(clip["ref"], clip["lang"]) and clip.get("hyp"))


def worst(clips: Dict[str, dict], count: int) -> str:
    scored = sorted(_per_clip(clips).items(), key=lambda item: -item[1][1])[:count]
    out = []
    for id_, (lang, errors, tokens) in scored:
        clip = clips[id_]
        out.append(f"{id_} ({lang}) {errors} errors / {tokens} tokens\n  ref: {clip['ref']}\n  hyp: {clip.get('hyp') if clip.get('hyp') is not None else '<failed: ' + clip.get('error', '?') + '>'}")
    return "\n".join(out)


def main(argv: Optional[List[str]] = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("run", help="a qwen-runner .jsonl")
    parser.add_argument("other", nargs="?", help="a second run on the same set, to compare")
    parser.add_argument("--worst", type=int, default=0, metavar="N", help="print the N clips with the most errors (shows note text)")
    parser.add_argument("--seed", type=int, default=SEED)
    args = parser.parse_args(argv)
    header, clips = load_run(args.run)
    rows = summarize(clips)
    unfinished = unfinished_references(clips)
    if unfinished:
        print(f"Warning: {len(unfinished)} clip(s) have text but an empty reference, counted as insertions: {', '.join(unfinished)}", file=sys.stderr)
    print(f"Run: {args.run}  model {header.get('model', '?')}, language {header.get('language', '?')}")
    if args.other:
        header_b, clips_b = load_run(args.other)
        print(f"Second: {args.other}  model {header_b.get('model', '?')}, language {header_b.get('language', '?')}")
        comparison = compare(clips, clips_b, seed=args.seed)
        print(render_table(rows, comparison, summarize(clips_b)))
    else:
        print(render_table(rows, None))
    if args.worst:
        print()
        print(worst(clips_b if args.other else clips, args.worst))
    return 0


if __name__ == "__main__":
    sys.exit(main())
