import {
  useEffect,
  useId,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
  type PointerEvent,
  type ReactNode,
} from "react";
import { LoaderCircle, Pause, Play, RotateCw } from "lucide-react";
import type { ChatMessage } from "../messaging";
import {
  formatVoiceTime,
  normalizeWaveform,
  placeholderWaveform,
  resampleWaveform,
  waveformUsable,
} from "../crypto/mediaPayload";
import {
  cycleVoiceRate,
  getVoicePlayback,
  measureVoiceDuration,
  seekVoice,
  subscribeVoicePlayback,
  toggleVoice,
  voiceDisplayTime,
  voiceProgress,
} from "../voice/playback";
import {
  isTranscribing,
  opensUnasked,
  setTranscriptOpen,
  subscribeTranscriptView,
  transcriptChoice,
  transcriptViewVersion,
  wasHandedOff,
} from "../voice/transcriptView";
import { Highlight } from "./Highlight";
import { RollingText } from "./RollingText";


const MIN_TRUSTED_MS = 300;
/** Waveform width ramps with duration between these, like Telegram's voice bubbles. */
const SHORT_NOTE_S = 2;
const LONG_NOTE_S = 14;
/** Narrowest waveform: below it the footer crowds and a short transcript is a thin column. */
const MIN_WAVE_PX = 160;
/** Widest; the bubble's own max-width still clamps it on a narrow thread. */
const MAX_WAVE_PX = 260;
/** Drawer unfold; the glyph morph and text fade in index.css run on the same clock. */
const UNFOLD_MS = 320;
const UNFOLD_EASE = "cubic-bezier(0.16, 1, 0.3, 1)";
/** A note this new when its bubble mounts arrived while the reader was watching. */
const FRESH_MS = 15_000;
/** How long a new note's transcript waits for its bubble to land before unfolding. */
const LANDING_MS = 260;
/** Word-by-word reveal: gap between words, and the most a whole transcript may take. */
const WORD_STEP_MS = 45;
const WORD_SPREAD_MS = 900;

/**
 * Telegram's "→A". Open, the arrow slides off and the A's legs swing into a
 * chevron pointing back up — both states are drawn from the same strokes.
 */
function TranscriptGlyph() {
  return (
    <svg className="voice-tx-glyph" viewBox="0 0 24 24" aria-hidden="true">
      <path className="voice-tx-arrow" d="M3 12h6.4M6.9 9.3 9.6 12l-2.7 2.7" />
      <path className="voice-tx-leg voice-tx-leg-l" d="M0 0-4.5 12" />
      <path className="voice-tx-leg voice-tx-leg-r" d="M0 0 4.5 12" />
      <path className="voice-tx-bar" d="M14.3 14h5.4" />
    </svg>
  );
}

/**
 * The transcript as words that fade up out of a blur one after another, the way
 * AI-written text streams in. The gap between words shrinks for long transcripts
 * so the whole reveal stays under a second.
 */
function StreamedWords({ text }: { text: string }) {
  const parts = text.split(/(\s+)/);
  const words = parts.filter((part) => part.trim()).length;
  const step = Math.min(WORD_STEP_MS, WORD_SPREAD_MS / Math.max(1, words));
  let index = 0;
  return (
    <>
      {parts.map((part, key) =>
        part.trim() ? (
          <span
            key={key}
            className="voice-tx-word"
            style={{ animationDelay: `${Math.round(index++ * step)}ms` }}
          >
            {part}
          </span>
        ) : (
          part
        ),
      )}
    </>
  );
}

/**
 * Tweens the drawer between its old and new height whenever `key` changes:
 * folding, unfolding, and "Transcribing…" giving way to the text. Content is laid
 * out at its final width up front, so the text never re-wraps mid-animation.
 */
function useHeightTween(key: string) {
  const ref = useRef<HTMLDivElement>(null);
  /** Height measured when the user pressed the toggle, mid-tween included. */
  const pressedAt = useRef<number | null>(null);
  const settled = useRef<number | null>(null);

  useLayoutEffect(() => {
    const el = ref.current;
    if (!el) {
      settled.current = null;
      return;
    }
    const running = el.getAnimations().filter((a) => a.id === "voice-tx-height");
    const from = pressedAt.current ?? (running.length > 0 ? cssHeight(el) : settled.current);
    pressedAt.current = null;
    for (const animation of running) animation.cancel();
    const to = cssHeight(el);
    settled.current = to;
    if (from == null || Math.abs(from - to) < 1) return;
    if (window.matchMedia?.("(prefers-reduced-motion: reduce)").matches) return;
    const tween = el.animate([{ height: `${from}px` }, { height: `${to}px` }], {
      duration: UNFOLD_MS,
      easing: UNFOLD_EASE,
    });
    tween.id = "voice-tx-height";
    return () => tween.cancel();
  }, [key]);

  function markPress() {
    const el = ref.current;
    if (el) pressedAt.current = cssHeight(el);
  }

  return { ref, markPress };
}

/** Used height in CSS px (a running tween included), unaffected by transforms or zoom. */
function cssHeight(el: HTMLElement): number {
  return parseFloat(getComputedStyle(el).height) || 0;
}

export function VoiceBubble({
  message,
  loadVoice,
  query = "",
  inTail = false,
  quote,
  meta = null,
  onRetry,
}: {
  message: ChatMessage;
  /** Sends a note of ours that failed again; without it a failed note has no "Send again". */
  onRetry?: (message: ChatMessage) => void;
  loadVoice: (message: ChatMessage) => Promise<Uint8Array | null>;
  /** Active in-chat search; a transcript that matches unfolds to show the hit. */
  query?: string;
  /** One of the newest voice notes with nothing newer under it: unfolds by itself. */
  inTail?: boolean;
  /** Reply header drawn above the waveform row. */
  quote?: ReactNode;
  /**
   * The time and ticks. Drawn in the waveform footer while the transcript is folded, at the
   * end of the transcript once unfolded. Null on a reacted note, whose chip row takes them.
   */
  meta?: ReactNode;
}) {
  const playback = useSyncExternalStore(subscribeVoicePlayback, getVoicePlayback);
  useSyncExternalStore(subscribeTranscriptView, transcriptViewVersion);
  const [audio, setAudio] = useState<Uint8Array | null>(null);
  const [loading, setLoading] = useState(false);
  const [loadFailed, setLoadFailed] = useState(false);
  const [measuredMs, setMeasuredMs] = useState<number | null>(null);
  const [scrub, setScrub] = useState<number | null>(null);
  /** Search query the reader folded a matching transcript under, so it stays folded. */
  const [foldedFor, setFoldedFor] = useState<string | null>(null);
  const scrubbing = useRef(false);
  const waveRef = useRef<HTMLDivElement>(null);
  const drawerId = useId();

  const stated = message.voiceDurationMs ?? 0;
  const durationMs = stated >= MIN_TRUSTED_MS ? stated : (measuredMs ?? stated);
  const seconds = durationMs / 1000;
  /* Duration sizes the bubble, so a 2-second note is visibly shorter than a 40-second one;
     a long note runs wide enough for its transcript to read comfortably, never the whole
     thread. Whole 5px bars, so the waveform ends on one. */
  const ramp = Math.min(1, Math.max(0, (seconds - SHORT_NOTE_S) / (LONG_NOTE_S - SHORT_NOTE_S)));
  const waveWidth = Math.floor((MIN_WAVE_PX + (MAX_WAVE_PX - MIN_WAVE_PX) * ramp) / 5) * 5;
  const durationBars = waveWidth / 5;
  /* Pack as many real samples as the track can hold (min 3px per sample). Short
     notes show the envelope at higher resolution instead of a few fat bars. */
  const maxFit = Math.max(1, Math.floor(waveWidth / 3));
  const samples = useMemo(() => {
    if (waveformUsable(message.voiceWaveform)) {
      const source = normalizeWaveform(message.voiceWaveform!);
      return source.length > maxFit ? resampleWaveform(source, maxFit) : source;
    }
    return placeholderWaveform(message.id, Math.min(durationBars, maxFit));
  }, [message.id, message.voiceWaveform, durationBars, maxFit]);
  const slot = samples.length > 0 ? waveWidth / samples.length : 5;
  const barGap = samples.length > 1 ? Math.max(1, slot * 0.4) : 0;

  const transcript = message.transcript?.trim() || null;
  const busy = !transcript && isTranscribing(message.id);
  const hasTranscriptUi = Boolean(transcript) || busy;
  const needle = query.trim().toLowerCase();
  const matched = Boolean(needle && transcript?.toLowerCase().includes(needle));
  /* A note that arrives while the thread is open lands folded, then unfolds; one
     that was already there (history, or the server's copy of a sent bubble) is
     drawn as it is. */
  const [landing, setLanding] = useState(
    () => !wasHandedOff(message.id) && Date.now() - Date.parse(message.createdAt) < FRESH_MS,
  );
  const autoOpen = inTail && !landing && opensUnasked(transcript, durationMs, busy);
  const open =
    hasTranscriptUi &&
    ((transcriptChoice(message.id) ?? autoOpen) || (matched && foldedFor !== needle));
  /* The button only animates in when a transcript lands on a bubble already on
     screen; a thread opening with transcripts in it draws them in place. */
  const [toggleEnters] = useState(() => !hasTranscriptUi);
  const drawer = useHeightTween(`${open}|${transcript ? "text" : "wait"}`);
  /* Counts transcripts revealed in front of the reader — unfolded, or text taking
     over from "Transcribing…" — so each one streams in. Drawn in place otherwise. */
  const [streamRun, setStreamRun] = useState(0);
  const shown = useRef({ open, transcript });

  useEffect(() => {
    if (!landing) return;
    const delay = window.matchMedia?.("(prefers-reduced-motion: reduce)").matches ? 0 : LANDING_MS;
    const timer = window.setTimeout(() => setLanding(false), delay);
    return () => window.clearTimeout(timer);
  }, [landing]);

  useLayoutEffect(() => {
    const before = shown.current;
    shown.current = { open, transcript };
    if (open && transcript && (!before.open || !before.transcript)) setStreamRun((n) => n + 1);
  }, [open, transcript]);

  useEffect(() => {
    let cancelled = false;
    setLoading(true);
    setLoadFailed(false);
    void loadVoice(message).then((bytes) => {
      if (cancelled) return;
      setLoading(false);
      if (!bytes) {
        setLoadFailed(true);
        return;
      }
      setAudio(bytes);
    });
    return () => {
      cancelled = true;
    };
  }, [message.id, message.mediaObjectId, loadVoice]);

  useEffect(() => {
    if (!audio || stated >= MIN_TRUSTED_MS || measuredMs != null) return;
    void measureVoiceDuration(audio, message.mime || "audio/mp4").then((seconds) => {
      if (seconds) setMeasuredMs(Math.round(seconds * 1000));
    });
  }, [audio, stated, measuredMs, message.mime]);

  const active = playback.activeId === message.id;
  const playing = active && playback.playing;
  const progress = scrub ?? voiceProgress(message.id);
  const display = voiceDisplayTime(message.id, durationMs);
  const unplayed = !message.isMine && !playback.played.has(message.id);
  const mime = message.mime || "audio/mp4";

  function toggle() {
    if (audio) {
      toggleVoice(message.id, audio, mime);
      return;
    }
    setLoading(true);
    void loadVoice(message).then((bytes) => {
      setLoading(false);
      if (!bytes) {
        setLoadFailed(true);
        return;
      }
      setAudio(bytes);
      toggleVoice(message.id, bytes, mime);
    });
  }

  function toggleTranscript() {
    drawer.markPress();
    setTranscriptOpen(message.id, !open);
    if (open && matched) setFoldedFor(needle);
    else if (!open) setFoldedFor(null);
  }

  function onPointer(event: PointerEvent<HTMLDivElement>) {
    if (!audio || !waveRef.current) return;
    const rect = waveRef.current.getBoundingClientRect();
    if (rect.width <= 0) return;
    const fraction = Math.min(1, Math.max(0, (event.clientX - rect.left) / rect.width));
    if (event.type === "pointerdown") {
      waveRef.current.setPointerCapture(event.pointerId);
      scrubbing.current = true;
      setScrub(fraction);
    } else if (event.type === "pointermove" && scrubbing.current) {
      setScrub(fraction);
    } else if (event.type === "pointerup" || event.type === "pointercancel") {
      if (!scrubbing.current) return;
      scrubbing.current = false;
      setScrub(null);
      seekVoice(message.id, audio, mime, fraction);
    }
  }

  const rateLabel =
    playback.rate === Math.round(playback.rate)
      ? `${playback.rate}×`
      : `${playback.rate.toFixed(1)}×`;

  const toggleLabel = open
    ? "Hide transcript"
    : busy
      ? "Transcribing voice message"
      : "Show transcript";

  return (
    <>
      {quote}
      <div className="voice">
        <button
          type="button"
          className="voice-play"
          onClick={toggle}
          disabled={loading}
          aria-label={playing ? "Pause voice message" : "Play voice message"}
        >
          {loading && !audio ? (
            <LoaderCircle size={16} className="voice-spin" aria-hidden="true" />
          ) : playing ? (
            <Pause size={15} fill="currentColor" aria-hidden="true" />
          ) : (
            <Play size={15} fill="currentColor" aria-hidden="true" />
          )}
        </button>
        <div className="voice-body">
          <div className="voice-top">
            <div
              ref={waveRef}
              className="voice-wave"
              style={{ width: waveWidth, gap: barGap }}
              role="slider"
              aria-label="Voice waveform"
              aria-valuemin={0}
              aria-valuemax={100}
              aria-valuenow={Math.round(progress * 100)}
              tabIndex={audio ? 0 : -1}
              onPointerDown={onPointer}
              onPointerMove={onPointer}
              onPointerUp={onPointer}
              onPointerCancel={onPointer}
            >
              {samples.map((sample, index) => {
                const position = index / samples.length;
                const next = (index + 1) / samples.length;
                let fill = 0;
                if (progress >= next) fill = 1;
                else if (progress > position) fill = (progress - position) / Math.max(next - position, 0.0001);
                return (
                  <span
                    key={index}
                    className="voice-bar"
                    style={{ height: `${Math.max(12, sample * 100)}%`, ["--played" as string]: String(fill) }}
                  />
                );
              })}
            </div>
            {hasTranscriptUi ? (
              <button
                type="button"
                className={toggleEnters ? "voice-tx voice-tx-enter" : "voice-tx"}
                onClick={toggleTranscript}
                aria-expanded={open}
                aria-controls={drawerId}
                aria-label={toggleLabel}
                title={toggleLabel}
                data-busy={busy ? "" : undefined}
              >
                <TranscriptGlyph />
                <svg className="voice-tx-ring" viewBox="0 0 28 28" aria-hidden="true">
                  <rect x="0.75" y="0.75" width="26.5" height="26.5" rx="8.25" />
                </svg>
              </button>
            ) : null}
          </div>
          <div className="voice-footer">
            {/* Rolls each second while it plays, and to the new time when a scrub lets go (the
                player seeks then; the time stays put during the drag). */}
            <span className="voice-time">
              <RollingText text={formatVoiceTime(display)} />
            </span>
            {unplayed ? <span className="voice-dot" aria-label="Unplayed" /> : null}
            {active ? (
              <button
                type="button"
                className="voice-rate"
                onClick={() => cycleVoiceRate()}
                aria-label={`Playback speed ${rateLabel}`}
              >
                {rateLabel}
              </button>
            ) : null}
            {message.isMine && message.failed && onRetry ? (
              <button
                type="button"
                className="voice-retry"
                onClick={() => onRetry(message)}
                aria-label="Send voice message again"
                title="Send again"
              >
                <RotateCw size={12} aria-hidden="true" />
                Send again
              </button>
            ) : null}
            {open ? null : meta}
          </div>
        </div>
        {loadFailed && !audio ? <span className="sr-only">Could not load this voice message.</span> : null}
      </div>
      {hasTranscriptUi ? (
        <div
          ref={drawer.ref}
          id={drawerId}
          className="voice-tx-drawer"
          data-open={open ? "" : undefined}
        >
          {transcript ? (
            streamRun > 0 && !needle ? (
              <p key={streamRun} className="voice-tx-text voice-tx-stream">
                <StreamedWords text={transcript} />
              </p>
            ) : (
              <p className="voice-tx-text">
                <Highlight text={transcript} query={query} />
              </p>
            )
          ) : (
            <p className="voice-tx-wait">
              <span>Transcribing…</span>
            </p>
          )}
          {open ? meta : null}
        </div>
      ) : null}
    </>
  );
}
