/*
 * On-device transcription for voice notes recorded in the browser — the web
 * counterpart of iOS `VoiceTranscriber`. Whisper runs in a worker on the
 * finished PCM (not a cloud API), so the text can be sealed into the payload
 * like an iPhone transcript.
 *
 * The first note may go out without a transcript while the model downloads
 * (same rule as iOS: never hold Send for hundreds of megabytes). Later notes
 * transcribe locally. Recipients can still transcribe on their device and
 * share the text back as an annotation. If this device finishes after send,
 * we share the same annotation so the other side still sees it.
 */

import { cleanedTranscript, detectionCandidates, deviceLanguages, history, learningWeight, override, record } from "./language";
import { concatPcm, transcriptionSession } from "./transcription/session";
import { pcmFromWav } from "./wav";

/**
 * The longest note this device transcribes itself, five minutes.
 *
 * Whisper needs the note as 32-bit samples: 88 KB per second for the 22.05 kHz note, copied
 * once to hand it to the worker, and 64 KB per second more there at 16 kHz. Five minutes is
 * about 26 MB at a time on the page and 46 MB in the worker; a full 20-minute note
 * (docs/voice-takes.md) would be four times that, minutes of decoding, and more text than the
 * worker's window cap and `MAX_TRANSCRIPT_BYTES` let through. A longer note is sent without a
 * transcript from here.
 */
export const TRANSCRIBE_MAX_SECONDS = 300;

export function prepareTranscription(): void {
  void transcriptionSession.prepare().catch((err) => {
    console.warn("Whisper prepare failed:", err);
  });
}

/**
 * Transcribe a recorded take. Resolves null when the clip is too short or
 * Whisper fails. Does not time out; Send never waits on it — the transcript
 * follows the note as an annotation.
 */
export async function transcribeVoiceNote(
  chunks: Float32Array[],
  sampleRate: number,
  opts?: { conversationId?: string },
): Promise<string | null> {
  if (chunks.length === 0 || sampleRate <= 0) return null;
  const samples = chunks.length === 1 ? chunks[0] : concatPcm(chunks);
  if (samples.length < sampleRate * 0.3) return null;
  const audioSeconds = samples.length / sampleRate;
  const peerId = opts?.conversationId ?? null;

  try {
    await transcriptionSession.prepare();
    // The pin, else one decode in the language Whisper detects, weighed with the
    // device's languages and this chat's history. A note is never decoded again in
    // a language Whisper did not hear: forced, it translates.
    const out = await transcriptionSession.transcribe(samples, sampleRate, {
      language: override(),
      candidates: detectionCandidates(deviceLanguages()),
      history: history(peerId),
    });
    const text = cleanedTranscript(out.text);
    if (text && out.language && out.languageProbability != null) {
      const weight = learningWeight(audioSeconds, out.languageProbability);
      if (weight > 0) record(out.language, peerId, weight);
    }
    return text || null;
  } catch (err) {
    console.warn("Whisper transcription failed:", err);
    return null;
  }
}

/**
 * Transcribe a recorded note from its WAV (16-bit mono, as `encodeWav` writes). The samples are
 * unpacked only once the model is loaded, so a note waiting on the model's download is held as
 * its WAV and nothing more.
 */
export async function transcribeVoiceWav(
  wav: Uint8Array,
  opts?: { conversationId?: string },
): Promise<string | null> {
  try {
    await transcriptionSession.prepare();
  } catch (err) {
    console.warn("Whisper prepare failed:", err);
    return null;
  }
  const decoded = pcmFromWav(wav);
  return decoded ? transcribeVoiceNote([decoded.samples], decoded.sampleRate, opts) : null;
}
