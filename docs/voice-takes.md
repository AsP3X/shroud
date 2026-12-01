# Voice takes longer than one note

A voice note may be at most 20 minutes long. A recording that runs longer is not cut off: it
carries on into a further note, and the notes of one recording (a *take*) are sent one after the
other and played back as one. This page is the contract the three clients share.

## Why 20 minutes

Receivers refuse a voice note of more than 64 MiB (the download ceiling for media that loads
without a tap). The web client sends uncompressed audio, 16-bit mono at 22.05 kHz, about 44 KB per
second: 20 minutes is about 53 MB. The phones send AAC and are far below that.

## Recording

- A note is full at 1 200 seconds of audio. The recording then continues in the next note.
- **Nothing is lost or repeated at the boundary.** The notes of a take, laid end to end, are the
  microphone's samples exactly. The microphone is not stopped or reopened between notes.
- The timer counts the whole take. Discarding drops every note of the take.
- A last note shorter than 0.6 s is dropped. Alone it is a mis-tap; after full notes it is the
  moment between a note filling up and the finger lifting, and the notes before it are kept.
- Nothing is sent before the sender sends: full notes wait on the device.
- Past the first note, the composer shows "Continues as voice message N" above the recording bar,
  N being the note being recorded (2, 3, …).

## Sending

- The notes go out one after the other, oldest first, each as its own voice message. A reply
  belongs to the first note only.
- A note that fails to send keeps its bubble for Retry and does not hold back the ones after it.
- When a take has two or more notes, each note's sealed media payload carries three more fields:

| Field | Type | Meaning |
| ----- | ---- | ------- |
| `tk` | string | The take's id: a random UUID in lower case, the same in every note of the take |
| `tp` | integer | This note's place in the take, from 1 |
| `tn` | integer | How many notes the take has |

  A take of one note carries none of them, so ordinary voice notes are unchanged.

## Reading the fields

The fields are the sender's word. A reader keeps them only when all three are well-formed:
`tk` a non-empty string of at most 64 characters, `tn` an integer from 2 to 1000, `tp` an integer
from 1 to `tn`. Otherwise the note is an ordinary one. Clients that do not know the fields ignore
them.

`tp` and `tn` must be JSON numbers with a whole value (`2` or `2.0`). A string (`"2"`), a fraction
(`2.5`) or a boolean makes the note an ordinary one; unlike some older fields they are not read
leniently, so every client reads a malformed sender the same way. `tk` is compared as it is, not
trimmed.

## Playback

- When a note plays to its end and it is not the last of its take (`tp < tn`), the next note
  starts at once, from its beginning, at the same playback speed: the message in the same chat,
  from the same sender, with the same `tk` and `tp + 1`.
- If that note is not there or its audio is not available, playback stops.
- After the last note of a take, and after any ordinary voice note, playback stops as before. It
  never runs on into another take or another message.
- Only reaching the end continues: pausing, stopping, seeking or starting another note does not.
