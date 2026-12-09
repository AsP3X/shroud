#!/usr/bin/env python3
"""Prepare your own evaluation set: a reading sheet and a manifest whose references are known
before you record, so the only hand work left is recording and renaming.

    python3 reading_set.py --out "$SHROUD_EVAL_HOME/sets/mine"

Writes <out>/manifest.json (25 clips: 10 German and 8 English sentences with names, times and
numbers, two German passages and one English passage longer than 20 s, and 4 free slots) and
<out>/READ_ALOUD.md, the sheet to record from. Record each line as one Voice Memo on the iPhone,
in your normal voice-note manner, name the memo after the clip id (`de-01`), AirDrop the memos to
the Mac and put the `.m4a` files into <out>. The four free slots are notes you speak without a
script; type what you said into their `ref` afterwards. Existing refs in an existing manifest are
kept, so running this again does not erase what you typed.
"""
import argparse
import json
import pathlib
import sys

GERMAN = [
    "Willst du mit zu Rewe kommen? Ich muss noch Milch, Brot und Kaffee holen.",
    "Ich bin gegen 18:30 Uhr zu Hause, falls der Zug aus Hamburg pünktlich ist.",
    "Kannst du Markus fragen, ob er am Samstag um 11 Uhr Zeit hat?",
    "Die Rechnung von der Werkstatt war 240 Euro, das ist mehr als sie gesagt hatten.",
    "Ich habe den Termin beim Zahnarzt auf Donnerstag, den 14., verschoben.",
    "Petra bringt den Kuchen mit, wir brauchen nur noch Teller und Servietten.",
    "Mein Akku ist fast leer, ich melde mich in einer halben Stunde noch mal.",
    "Hast du die Adresse vom Restaurant? Ich glaube, es war in der Lindenstraße 7.",
    "Das Paket kommt zwischen 8 und 12, kannst du zu Hause sein?",
    "Lass uns das Treffen lieber auf nächste Woche legen, diese Woche ist zu voll.",
]

ENGLISH = [
    "Could you bring the book tomorrow? I need it for the exam on Friday.",
    "I will be home around half past six and I am bringing dinner.",
    "Can you ask Sarah whether she is free on Saturday at eleven?",
    "The invoice from the garage was 240 euros, more than they quoted.",
    "I moved the dentist appointment to Thursday the 14th.",
    "My battery is almost dead, I will call you back in half an hour.",
    "Do you have the address of the restaurant? I think it was 7 Lime Street.",
    "Let us move the meeting to next week, this week is too full.",
]

PASSAGES = {
    "de-p1": (
        "Ich wollte dir kurz erzählen, wie das Wochenende gelaufen ist. Am Samstag sind wir früh "
        "aufgestanden und mit dem Zug an die Küste gefahren. Das Wetter war besser als angekündigt, "
        "nur am Nachmittag hat es für eine halbe Stunde geregnet. Wir haben in einem kleinen Café am "
        "Hafen gesessen und zugesehen, wie die Boote zurückgekommen sind. Am Sonntag haben wir lange "
        "geschlafen, dann die Wohnung aufgeräumt und abends mit meinen Eltern telefoniert."
    ),
    "de-p2": (
        "Wegen der Reise im Januar: Ich habe zwei Verbindungen gefunden. Die erste fährt um 7:12 Uhr "
        "ab und ist um 11:40 Uhr da, die zweite um 9:05 Uhr mit Ankunft um 13:20 Uhr. Die frühere ist "
        "20 Euro billiger, aber dann müssten wir um 6 Uhr aufstehen. Sag mir bis Freitag, welche dir "
        "lieber ist, dann buche ich die Fahrkarten und reserviere Plätze im Ruhebereich."
    ),
    "en-p1": (
        "Quick update on the flat. The landlord came by this morning and looked at the heating. He "
        "thinks the valve on the radiator in the bedroom is stuck and will send someone on Wednesday "
        "between nine and twelve. I also asked about the deposit and he said we should have it back "
        "within two weeks of moving out. Let me know if Wednesday works for you, otherwise I will try "
        "to be there myself."
    ),
}

FREE = [("de-f1", "de"), ("de-f2", "de"), ("en-f1", "en"), ("en-f2", "en")]


def entries():
    out = []
    for index, text in enumerate(GERMAN, 1):
        out.append({"id": f"de-{index:02d}", "file": f"de-{index:02d}.m4a", "lang": "de", "ref": text})
    for index, text in enumerate(ENGLISH, 1):
        out.append({"id": f"en-{index:02d}", "file": f"en-{index:02d}.m4a", "lang": "en", "ref": text})
    for clip_id, text in PASSAGES.items():
        out.append({"id": clip_id, "file": f"{clip_id}.m4a", "lang": clip_id[:2], "ref": text})
    for clip_id, lang in FREE:
        out.append({"id": clip_id, "file": f"{clip_id}.m4a", "lang": lang, "ref": ""})
    return out


def sheet(manifest):
    lines = [
        "# Read aloud, one Voice Memo per line",
        "",
        "Record in the iPhone's Voice Memos app the way you record a Shroud voice note: phone in hand,",
        "normal pace, no special care. Name each memo after its id, AirDrop them to the Mac and put the",
        "`.m4a` files next to `manifest.json`. Record a few of them somewhere noisy (kitchen, street).",
        "",
    ]
    for entry in manifest:
        if entry["ref"]:
            lines.append(f"**{entry['id']}** ({entry['lang']}): {entry['ref']}")
        else:
            lines.append(f"**{entry['id']}** ({entry['lang']}): free, speak a real note of 10 to 30 seconds, then type what you said into `ref`.")
        lines.append("")
    return "\n".join(lines)


def build(out: pathlib.Path):
    out.mkdir(parents=True, exist_ok=True)
    manifest = entries()
    existing = out / "manifest.json"
    if existing.exists():
        kept = {e["id"]: e.get("ref", "") for e in json.loads(existing.read_text(encoding="utf-8"))}
        for entry in manifest:
            if not entry["ref"] and kept.get(entry["id"]):
                entry["ref"] = kept[entry["id"]]
    existing.write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    (out / "READ_ALOUD.md").write_text(sheet(manifest), encoding="utf-8")
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", required=True, help="the set folder to create")
    args = parser.parse_args(argv)
    manifest = build(pathlib.Path(args.out))
    missing = [e["id"] for e in manifest if not (pathlib.Path(args.out) / e["file"]).exists()]
    print(f"{len(manifest)} clips in the manifest; {len(missing)} audio files still to record: {', '.join(missing) if missing else 'none'}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
