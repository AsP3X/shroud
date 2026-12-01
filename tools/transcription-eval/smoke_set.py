#!/usr/bin/env python3
"""Build the smoke set: text-to-speech clips with known references, for a pipeline self-test.

    python3 smoke_set.py --out "$SHROUD_EVAL_HOME/sets/smoke"

Writes <out>/<id>.aiff with macOS `say` (eight sentences each in German, English, French, Spanish
and Italian, one German passage of about 45 s so the runner packs more than one stretch, and three
seconds of silence with an empty reference) and <out>/manifest.json. Text-to-speech is not a voice
note: this set proves the runner and the scorer work end to end, it does not measure the model.
Nothing here is recorded speech; the sentences are written for this file.
"""
import argparse
import json
import pathlib
import subprocess
import sys

VOICES = {"de": "Anna", "en": "Samantha", "fr": "Thomas", "es": "Mónica", "it": "Alice"}

SENTENCES = {
    "de": [
        "Willst du mit zu Rewe kommen?",
        "Ich bin gegen halb sieben zu Hause und bringe Brot mit.",
        "Kannst du mir bitte morgen das Buch für die Prüfung mitbringen?",
        "Der Zug nach Hamburg fährt heute von Gleis vier.",
        "Wir treffen uns am Samstag um elf vor dem Kino.",
        "Hast du die Rechnung schon überwiesen?",
        "Mein Akku ist fast leer, ich rufe dich später zurück.",
        "Die Besprechung wurde auf Donnerstag verschoben.",
    ],
    "en": [
        "Could you please bring the book tomorrow?",
        "I will be home around half past six and I am bringing bread.",
        "The train to Manchester leaves from platform four today.",
        "Let us meet on Saturday at eleven in front of the cinema.",
        "Have you paid the invoice yet?",
        "My battery is almost empty, I will call you back later.",
        "The meeting was moved to Thursday afternoon.",
        "Please send me the address of the restaurant.",
    ],
    "fr": [
        "Peux-tu m'apporter le livre demain, s'il te plaît ?",
        "Je serai à la maison vers six heures et demie.",
        "Le train pour Lyon part du quai quatre aujourd'hui.",
        "On se retrouve samedi à onze heures devant le cinéma.",
        "As-tu déjà payé la facture ?",
        "Ma batterie est presque vide, je te rappelle plus tard.",
        "La réunion a été déplacée à jeudi.",
        "Envoie-moi l'adresse du restaurant, s'il te plaît.",
    ],
    "es": [
        "¿Puedes traerme el libro mañana, por favor?",
        "Estaré en casa sobre las seis y media y traigo pan.",
        "El tren a Sevilla sale hoy del andén cuatro.",
        "Nos vemos el sábado a las once delante del cine.",
        "¿Ya has pagado la factura?",
        "Mi batería está casi vacía, te llamo más tarde.",
        "La reunión se ha movido al jueves.",
        "Mándame la dirección del restaurante, por favor.",
    ],
    "it": [
        "Puoi portarmi il libro domani, per favore?",
        "Sarò a casa verso le sei e mezza e porto il pane.",
        "Il treno per Bologna parte oggi dal binario quattro.",
        "Ci vediamo sabato alle undici davanti al cinema.",
        "Hai già pagato la fattura?",
        "La mia batteria è quasi scarica, ti richiamo più tardi.",
        "La riunione è stata spostata a giovedì.",
        "Mandami l'indirizzo del ristorante, per favore.",
    ],
}

PASSAGE_DE = (
    "Ich wollte dir kurz erzählen, wie das Wochenende gelaufen ist. Am Samstag sind wir früh "
    "aufgestanden und mit dem Zug an die Küste gefahren. Das Wetter war besser als angekündigt, "
    "nur am Nachmittag hat es für eine halbe Stunde geregnet. Wir haben in einem kleinen Café "
    "am Hafen gesessen und zugesehen, wie die Boote zurückgekommen sind. Am Sonntag haben wir "
    "lange geschlafen, dann die Wohnung aufgeräumt und abends mit meinen Eltern telefoniert. "
    "Sie lassen dich grüßen und fragen, ob du im Januar zum Geburtstag kommst. Melde dich, wenn "
    "du den Termin weißt, dann buche ich die Fahrkarten. Bis später."
)


def say(voice, text, path):
    subprocess.run(["say", "-v", voice, "-o", str(path), text], check=True)


def build(out: pathlib.Path):
    out.mkdir(parents=True, exist_ok=True)
    manifest = []
    for lang, sentences in SENTENCES.items():
        for index, sentence in enumerate(sentences, 1):
            clip_id = f"{lang}-{index:02d}"
            say(VOICES[lang], sentence, out / f"{clip_id}.aiff")
            manifest.append({"id": clip_id, "file": f"{clip_id}.aiff", "lang": lang, "ref": sentence})
    say(VOICES["de"], PASSAGE_DE, out / "de-passage.aiff")
    manifest.append({"id": "de-passage", "file": "de-passage.aiff", "lang": "de", "ref": PASSAGE_DE})
    say(VOICES["en"], "[[slnc 3000]]", out / "silence.aiff")
    manifest.append({"id": "silence", "file": "silence.aiff", "lang": "en", "ref": ""})
    (out / "manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1) + "\n", encoding="utf-8")
    return manifest


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--out", required=True, help="the set folder to create")
    args = parser.parse_args(argv)
    manifest = build(pathlib.Path(args.out))
    print(f"{len(manifest)} clips written to {args.out}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
