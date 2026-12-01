import { VOICE_NOTE_BYTES, VOICE_NOTE_SECONDS } from "../voice/take";
import { downloadCap } from "./downloadLimits";

/* Selftest for how many bytes each kind of media message may download. */

function check(cond: boolean, msg: string): void {
  if (!cond) throw new Error(`downloadLimits selftest: ${msg}`);
}

const MIB = 1024 * 1024;

// Kinds that load without a tap have ceilings far below what the server stores.
check(downloadCap("voice") === 64 * MIB, "voice ceiling");
check(downloadCap("image") === 128 * MIB, "photo ceiling");
// The longest voice note any client sends is the web's: 20 minutes of 16-bit mono at 22.05 kHz
// (44 100 bytes per second) and a WAV header, about 53 MB (docs/voice-takes.md). It must fit, or
// a full note could be sent and never opened; a longer recording goes on in the next note.
const webNote = 1200 * 44_100 + 44;
check(webNote === 52_920_044, "a 20-minute web note in bytes");
check(webNote < downloadCap("voice"), "a 20-minute web note fits the voice ceiling");
check(downloadCap("voice") - webNote > 8 * MIB, "with room for the sealing around it");
check(VOICE_NOTE_SECONDS === 1200 && VOICE_NOTE_BYTES === webNote, "and that is the note the recorder fills");
// A video downloads on a tap and may be as large as the server stores one.
check(downloadCap("video") === 2048 * MIB, "video ceiling");

console.log("downloadLimits selftest: ok");
