import {
  lazy,
  Suspense,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ClipboardEvent,
  type DragEvent,
  type FormEvent,
  type KeyboardEvent,
  type ReactNode,
} from "react";
import {
  ArrowDown,
  ChevronLeft,
  SmilePlus,
  Image,
  ImagePlus,
  Info,
  Mic,
  MoreHorizontal,
  Paperclip,
  Phone,
  Plus,
  Reply,
  Search,
  Send,
  ShieldCheck,
  Trash2,
  Video,
  X,
} from "lucide-react";
import type { CallModality } from "../api/client";
import { clockTime, dayLabel, fullTimestamp, sameDay, MINUTE } from "../format";
import {
  contentMismatchText,
  FILE_ACCEPT,
  fileTypeOf,
  MAX_FILES_PER_SEND,
  openModeOf,
  triageFiles,
  type FileType,
  type FileWarning,
} from "../files";
import { isUnsent, type ChatMessage } from "../messaging";
import { isNotes } from "../notes/identity";
import { policyFor } from "../notes/policy";
import { NOTES_EMPTY_LINE, NOTES_SUBTITLE } from "../notes/presentation";
import { ChatPolicyContext, useChatPolicy } from "./chatPolicy";
import { isAudioFileName } from "../audioFiles";
import {
  browserCanPlay,
  getAudioFileState,
  playAudioFile,
  playWhenLoaded,
  setAudioQueue,
  stopAudioFile,
  stopWaiting,
  toggleAudioFile,
  waitToPlay,
} from "../voice/audioFilePlayback";
import { rowBubble } from "../rowBubble";
import { ReactionPicker, ReactionStrip } from "./Reactions";
import { useSendMorph, type SendMorphRowState } from "./useSendMorph";

/** A message that reached the server and still exists can carry reactions. */
function canReact(message: ChatMessage): boolean {
  return !message.pending && !message.failed && !message.deleted && message.kind !== "annotation" && !isUnsent(message);
}
import { peekImage, type LoadedImage } from "../media/images";
import {
  clipboardImages,
  imageFiles,
  MAX_PHOTOS_PER_SEND,
  PHOTO_ACCEPT,
  type PreparedImage,
} from "../media/prepareImage";
import {
  clipboardVideos,
  VIDEO_ACCEPT,
  videoFiles,
  type VideoSendDraft,
} from "../media/prepareVideo";
import { splitFilePick } from "../media/filePick";
import { cancelVideoDownload, type LoadedVideo } from "../media/videos";
import {
  cancelFileDownload,
  fileOnDevice,
  isCancelled,
  isDamaged,
  openedFileUrl,
  peekOpenedFile,
  type OpenedFile,
} from "../media/fileTransfer";
import { Avatar } from "./Avatar";
import { ChunkBoundary, loadChunk } from "./ChunkBoundary";
import { AudioOrFileBubble } from "./AudioFileBubble";
import { FileBubble } from "./FileBubble";
import { NowPlayingBar } from "./NowPlayingBar";
import { FileWarningDialog } from "./FileWarningDialog";
import { Highlight } from "./Highlight";
import { ImageBubble } from "./ImageBubble";
import { LinkBar } from "./LinkBar";
import { LinkedText } from "./LinkedText";
import { LinkPreviewCard } from "./LinkPreviewCard";
import { detectLinks, isOpenableUrl } from "../links";
import type { LinkPreviewComposerApi } from "../linkPreview/useLinkPreviewComposer";
import { ContextMenu, type MenuAnchor } from "./ContextMenu";
import {
  DeleteAllNotesDialog,
  DeleteMessageDialog,
  MessageMenu,
  suppressClickAfterLongPress,
  type MessageMenuAction,
  type MessageMenuAnchor,
} from "./MessageMenu";
import { quoteOf, ReplyQuote, resolveQuote } from "./ReplyQuote";
import { useSwipeToReply } from "./useSwipeToReply";
import { Receipt } from "./Receipt";
import { ReplyPreview } from "./ReplyPreview";
import { TypingBubble, TypingLabel } from "./Typing";
import { VideoBubble } from "./VideoBubble";
import { VoiceBubble } from "./VoiceBubble";
import { VoiceDroplet, VoiceStrip } from "./VoiceRecorderBar";
import { useVoiceRecording } from "./useVoiceRecording";
import type { PeerActivity } from "../typing";
import type { RecordedNote } from "../voice/recorder";
import { clearTranscriptChoice, transcriptTail } from "../voice/transcriptView";

/*
 * Only needed once a photo or video is opened or picked: kept out of the first download. A chunk
 * that fails to download (offline, or a deploy replaced it under this tab) closes its view and
 * shows `VIEW_FAILED` (`LazyView`) instead of taking the app down.
 */
const ImageComposer = lazy(loadChunk(() => import("./ImageComposer").then((m) => ({ default: m.ImageComposer }))));
const ImageViewer = lazy(loadChunk(() => import("./ImageViewer").then((m) => ({ default: m.ImageViewer }))));
const VideoComposer = lazy(loadChunk(() => import("./VideoComposer").then((m) => ({ default: m.VideoComposer }))));
const VideoViewer = lazy(loadChunk(() => import("./VideoViewer").then((m) => ({ default: m.VideoViewer }))));
const FileComposer = lazy(loadChunk(() => import("./FileComposer").then((m) => ({ default: m.FileComposer }))));
const TextFileViewer = lazy(loadChunk(() => import("./TextFileViewer").then((m) => ({ default: m.TextFileViewer }))));
/* pdf.js comes with it: never part of the chat's first download. */
const PdfViewer = lazy(loadChunk(() => import("./PdfViewer").then((m) => ({ default: m.PdfViewer }))));

/** Shown when a lazy view's chunk didn't download: the browser keeps that failure until a reload. */
const VIEW_FAILED = "This view couldn’t load. Check your connection, then reload the page.";

/** A lazy view that closes itself (`onFailed`) if its chunk can't be downloaded. */
function LazyView({ onFailed, children }: { onFailed: () => void; children: ReactNode }) {
  return (
    <ChunkBoundary fallback={null} onError={onFailed}>
      {children}
    </ChunkBoundary>
  );
}

const MEDIA_ACCEPT = `${PHOTO_ACCEPT},${VIDEO_ACCEPT}`;
/** Shown when the new tab for a photo or video was blocked; the file is in memory by then. */
const TAB_BLOCKED = "The browser blocked the new tab — click the file again to open it.";
const FILE_DOWNLOAD_FAILED = "This file couldn’t be downloaded. Try again.";
/** A blob that failed a tag or its size: trying again fetches the same bytes. */
const FILE_DAMAGED = "This file is damaged, so Shroud won’t open it.";

/** Messages from the same sender inside this window render as one visual block. */
const GROUP_WINDOW = 5 * MINUTE;
/** How far off the bottom the reader can be before new messages stop auto-scrolling. */
const PIN_SLACK = 120;
/** The typing bubble's exit animation (index.css `typing-out`). */
const TYPING_OUT_MS = 180;
/** Newest messages in the DOM when a chat opens; the rest are added as the reader scrolls up. */
const RENDER_WINDOW = 60;
/** Messages added above the reader each time they near the top. */
const RENDER_STEP = 50;
/** How close to the top the reader gets before older messages are added (or fetched). */
const REVEAL_SLACK = 600;

type Row =
  | { kind: "day"; key: string; label: string }
  | { kind: "message"; key: string; message: ChatMessage; first: boolean; last: boolean };

function buildRows(messages: ChatMessage[]): Row[] {
  const rows: Row[] = [];
  for (let i = 0; i < messages.length; i++) {
    const message = messages[i];
    const prev = messages[i - 1];
    const next = messages[i + 1];
    const opensDay = !prev || !sameDay(prev.createdAt, message.createdAt);
    if (opensDay) {
      rows.push({ kind: "day", key: `day-${message.id}`, label: dayLabel(message.createdAt) });
    }
    const gapBefore = prev ? Date.parse(message.createdAt) - Date.parse(prev.createdAt) : Infinity;
    const gapAfter = next ? Date.parse(next.createdAt) - Date.parse(message.createdAt) : Infinity;
    rows.push({
      kind: "message",
      key: message.id,
      message,
      first: opensDay || !prev || prev.isMine !== message.isMine || gapBefore > GROUP_WINDOW,
      last:
        !next ||
        next.isMine !== message.isMine ||
        !sameDay(message.createdAt, next.createdAt) ||
        gapAfter > GROUP_WINDOW,
    });
  }
  return rows;
}

/**
 * One message row: the bubble, its reply header, the hover reply button and the swipe
 * gesture. A component of its own because the gesture needs hooks per row, and because a
 * drag then re-renders only this row.
 */
function MessageRow({
  row,
  query,
  inTail,
  peerName,
  myId,
  myName,
  quoted,
  flashing,
  onReply,
  onReact,
  onMenu,
  onJump,
  onOpenPhoto,
  onOpenVideo,
  onOpenFile,
  onPlayAudio,
  onRetryFile,
  onRetryVoice,
  onLoadImage,
  onLoadVideo,
  onLoadVoice,
  morph,
}: {
  row: Extract<Row, { kind: "message" }>;
  query: string;
  inTail: boolean;
  /** A sent draft flying in as this row (`useSendMorph`): laid out hidden, then shown in one frame. */
  morph: SendMorphRowState;
  peerName: string;
  myId: string;
  myName: string;
  quoted: Map<string, ChatMessage>;
  flashing: boolean;
  onReply: (message: ChatMessage) => void;
  onReact: (message: ChatMessage, emoji: string) => void;
  /**
   * Right-click, Shift+F10 / the Menu key, or a touch held still. `settle` is a held finger;
   * `link` is the link the pointer was on, if any.
   */
  onMenu: (
    message: ChatMessage,
    anchor: MessageMenuAnchor,
    row: HTMLElement | null,
    settle?: boolean,
    link?: string | null,
    trigger?: HTMLElement | null,
    returnFocus?: HTMLElement | null,
  ) => void;
  onJump: (id: string) => void;
  onOpenPhoto: (message: ChatMessage) => void;
  onOpenVideo: (message: ChatMessage) => void;
  onOpenFile: (message: ChatMessage) => void;
  /** An audio file's play / pause (downloads first when needed, docs/file-sharing.md §11.4). */
  onPlayAudio: (message: ChatMessage) => void;
  onRetryFile?: (message: ChatMessage) => void;
  onRetryVoice?: (message: ChatMessage) => void;
  onLoadImage: (message: ChatMessage) => Promise<LoadedImage | null>;
  onLoadVideo: (message: ChatMessage) => Promise<LoadedVideo | null>;
  onLoadVoice: (message: ChatMessage) => Promise<Uint8Array | null>;
}) {
  const { message } = row;
  const canReply = canQuote(message);
  const reactable = useChatPolicy().allowsReactions && canReact(message);
  const swipe = useSwipeToReply({
    enabled: canReply,
    isMine: message.isMine,
    onReply: () => onReply(message),
    onLongPress: (x, y) => {
      suppressClickAfterLongPress();
      onMenu(message, { x, y }, null, true, linkAt(document.elementFromPoint(x, y)));
    },
  });

  const face = rowBubble(message, Boolean(peekImage(message.id)));
  const voice = face === "voice";
  const photo = face === "photo";
  const video = face === "video";
  const file = face === "file";
  const reacted = !message.deleted && (message.reactions ?? []).some((r) => r.emojis.length > 0);
  /* What the message already wore when its row appeared (opening a chat isn't news); chips
     added after that pop in. */
  const settledReactions = useRef<ReadonlySet<string> | null>(null);
  settledReactions.current ??= new Set(
    (message.reactions ?? []).flatMap((r) => r.emojis.map((emoji) => `${r.userId}:${emoji}`)),
  );
  const strip = (meta: ReactNode = null) =>
    reacted ? (
      <ReactionStrip
        reactions={message.reactions}
        myId={myId}
        myName={myName}
        peerName={peerName}
        onToggle={(emoji) => onReact(message, emoji)}
        meta={meta}
        settled={settledReactions.current ?? undefined}
      />
    ) : null;
  const bubbleClass = [
    "bubble",
    message.isMine ? "out" : "in",
    row.first ? "first" : "",
    row.last ? "last" : "",
    message.deleted ? "deleted" : "",
    message.failed ? "failed" : "",
    message.pending ? "pending" : "",
    voice ? "voice-msg" : "",
    message.replyTo ? "has-reply" : "",
    reacted ? "has-reactions" : "",
  ]
    .filter(Boolean)
    .join(" ");

  const quote = message.replyTo && !message.deleted ? (
    <ReplyQuote
      quote={resolveQuote(
        message.replyTo,
        quoted.get(message.replyTo.id.toLowerCase()),
        peerName,
        myId,
      )}
      onClick={() => onJump(message.replyTo!.id.toLowerCase())}
    />
  ) : null;

  /* Time and ticks: the last thing in every bubble, wherever its last row is. */
  const meta = (
    <span className="bubble-meta" title={fullTimestamp(message.createdAt)}>
      <time dateTime={message.createdAt}>{clockTime(message.createdAt)}</time>
      {message.isMine && !message.deleted ? <Receipt message={message} /> : null}
    </span>
  );

  let bubble = null;
  if (photo) {
    bubble = (
      <ImageBubble
        className={bubbleClass}
        message={message}
        query={query}
        loadImage={onLoadImage}
        onOpen={onOpenPhoto}
        quote={quote}
        footer={strip()}
      />
    );
  } else if (video) {
    bubble = (
      <VideoBubble
        className={bubbleClass}
        message={message}
        query={query}
        onOpen={onOpenVideo}
        onDownload={(opened) => void onLoadVideo(opened)}
        onCancelDownload={cancelVideoDownload}
        quote={quote}
        footer={strip()}
      />
    );
  } else if (file && isAudioFileName(message.fileName)) {
    bubble = (
      <AudioOrFileBubble
        className={bubbleClass}
        message={message}
        query={query}
        quote={quote}
        meta={reacted ? null : meta}
        footer={strip(meta)}
        onOpen={onOpenFile}
        onPlay={onPlayAudio}
        onCancelDownload={cancelFileDownload}
        onRetry={onRetryFile}
      />
    );
  } else if (file) {
    bubble = (
      <FileBubble
        className={bubbleClass}
        message={message}
        query={query}
        quote={quote}
        meta={reacted ? null : meta}
        footer={strip(meta)}
        onOpen={onOpenFile}
        onCancelDownload={cancelFileDownload}
        onRetry={onRetryFile}
      />
    );
  } else if (voice) {
    /* The transcript folds away inside the bubble, behind the →A button. The time sits in
       the waveform footer, moves to the end of the unfolded transcript, and on a reacted
       note closes the chip row — always the bubble's last row (Telegram). */
    bubble = (
      <div className={bubbleClass}>
        <VoiceBubble
          message={message}
          loadVoice={onLoadVoice}
          query={query}
          inTail={inTail}
          quote={quote}
          meta={reacted ? null : meta}
          onRetry={onRetryVoice}
        />
        {strip(meta)}
      </div>
    );
  } else {
    /* A link preview sits under the text with the time on its own line beneath it (Telegram),
       or over the text when the sender picked "Show above text". */
    const preview = message.linkPreview && !message.deleted ? message.linkPreview : null;
    const above = preview?.showsAboveText ?? false;
    const card = preview ? (
      <LinkPreviewCard message={message} preview={preview} loadImage={onLoadImage} />
    ) : null;
    const previewClass = preview
      ? ` has-link-preview${message.mediaObjectId && message.mediaKey ? " has-link-media" : ""}`
      : "";
    bubble = (
      <div className={`${bubbleClass}${previewClass}`}>
        {quote}
        {above ? card : null}
        <div className="bubble-body">
          <p className="bubble-text">
            {message.deleted ? (
              <Highlight text={message.text} query={query} />
            ) : (
              <LinkedText text={message.text} query={query} />
            )}
          </p>
          {(preview && !above) || reacted ? null : meta}
        </div>
        {preview && !above ? card : null}
        {preview && !above && !reacted ? <div className="bubble-meta-row">{meta}</div> : null}
        {/* Reacted: the time moves to the end of the chip row (Telegram). */}
        {strip(meta)}
      </div>
    );
  }

  return (
    <div
      ref={swipe.rowRef}
      className={`msg-row${message.isMine ? " mine" : ""}${flashing ? " is-flashing" : ""}${
        morph ? ` morph-${morph}` : ""
      }`}
      data-message-id={message.id.toLowerCase()}
      {...swipe.handlers}
      tabIndex={canReply ? undefined : 0}
      onContextMenu={(event) => {
        swipe.cancelLongPress();
        // Android fires contextmenu while the finger is still down. Keep the menu
        // inert until that finger lifts, or the release taps the item it opened on.
        const holding = swipe.isHolding();
        if (holding) suppressClickAfterLongPress();
        event.preventDefault();
        onMenu(
          message,
          { x: event.clientX, y: event.clientY },
          event.currentTarget,
          holding,
          linkAt(event.target as Element | null),
        );
      }}
      onKeyDown={(event) => {
        // The keyboard's own way into a context menu, from any control inside the row.
        if (event.key !== "ContextMenu" && !(event.shiftKey && event.key === "F10")) return;
        event.preventDefault();
        const bubbleNode = event.currentTarget.querySelector(".bubble") ?? event.currentTarget;
        const rect = bubbleNode.getBoundingClientRect();
        const focused = document.activeElement instanceof HTMLElement ? document.activeElement : null;
        onMenu(message, { x: rect.left + 12, y: rect.bottom - 4 }, event.currentTarget, false, null, null, focused);
      }}
    >
      {bubble}
      {canReply || reactable ? (
        <span className="bubble-hover-actions">
          {reactable ? (
            <button
              className="bubble-reply-btn"
              type="button"
              aria-label="React to this message"
              title="React"
              onClick={(event) => {
                // The message menu, opened at the button: its first row is the reactions. A
                // second press closes it; focus comes back here either way.
                const rect = event.currentTarget.getBoundingClientRect();
                onMenu(
                  message,
                  { x: rect.left, y: rect.bottom + 4 },
                  event.currentTarget.closest(".msg-row"),
                  false,
                  null,
                  event.currentTarget,
                );
              }}
            >
              <SmilePlus size={15} aria-hidden="true" />
            </button>
          ) : null}
          {canReply ? (
            <button
              className="bubble-reply-btn"
              type="button"
              aria-label="Reply to this message"
              title="Reply"
              onClick={() => onReply(message)}
            >
              <Reply size={15} aria-hidden="true" />
            </button>
          ) : null}
        </span>
      ) : null}
      {swipe.swiping ? (
        <span className="swipe-reply" aria-hidden="true">
          <Reply size={16} />
        </span>
      ) : null}
    </div>
  );
}

/**
 * Copies text, falling back to the legacy selection copy where the async clipboard is missing
 * or refused — a plain-http origin (the client served over a LAN address) has no
 * `navigator.clipboard` at all. Both paths only work inside the click that asked for them.
 */
function copyWithCommand(text: string): boolean {
  const area = document.createElement("textarea");
  area.value = text;
  area.setAttribute("readonly", "");
  area.style.position = "fixed";
  area.style.top = "0";
  area.style.left = "0";
  area.style.opacity = "0";
  document.body.appendChild(area);
  area.focus();
  area.select();
  let copied = false;
  try {
    copied = document.execCommand("copy");
  } catch {
    copied = false;
  }
  area.remove();
  return copied;
}

async function writeClipboard(text: string): Promise<boolean> {
  // A plain-http origin (the client on a LAN address) has no async clipboard.
  // The fallback has to run inside the click, before any await.
  const clipboard = navigator.clipboard;
  if (!clipboard?.writeText || !window.isSecureContext) return copyWithCommand(text);
  try {
    await clipboard.writeText(text);
    return true;
  } catch {
    return copyWithCommand(text);
  }
}

/** Only a message that reached the server can be quoted — the peer could never resolve the rest. */
function canQuote(message: ChatMessage): boolean {
  return !message.deleted && !message.pending && !message.failed && !message.id.startsWith("pending:");
}

/** What "Copy text" copies: the words of a message, never a stand-in such as "Photo". */
function copyableText(message: ChatMessage): string {
  if (message.deleted || (message.failed && !message.isMine)) return "";
  switch (message.kind) {
    case "text":
      return message.text;
    case "image":
    case "video":
    case "file":
      return message.caption?.trim() ?? "";
    case "voice":
      return message.transcript?.trim() ?? "";
    default:
      return "";
  }
}

/** The link a pointer or finger is on, from the element it hit. */
function linkAt(element: Element | null): string | null {
  return element?.closest?.("[data-link]")?.getAttribute("data-link") ?? null;
}

/**
 * The link "Open link" / "Copy link" act on when the menu was not opened on one: the page the
 * preview shows, else the first link in the text (iOS picks the same one).
 */
function primaryLink(message: ChatMessage): string | null {
  if (message.kind !== "text" || message.deleted) return null;
  if (message.linkPreview) return message.linkPreview.url;
  return detectLinks(message.text)[0]?.url ?? null;
}

/** A photo we can draw: sealed with a key, or one this tab is sending right now. */
function isPhoto(message: ChatMessage): boolean {
  return rowBubble(message, Boolean(peekImage(message.id))) === "photo";
}

function hasFiles(event: DragEvent): boolean {
  return Array.from(event.dataTransfer?.types ?? []).includes("Files");
}

/** Every file on a paste: some browsers fill `items` and leave `files` empty. */
function clipboardFiles(data: DataTransfer | null): File[] {
  if (!data) return [];
  const fromFiles = Array.from(data.files ?? []);
  if (fromFiles.length) return fromFiles;
  return Array.from(data.items ?? []).flatMap((item) => {
    const file = item.kind === "file" ? item.getAsFile() : null;
    return file ? [file] : [];
  });
}

/** A file "Download" can save: a supported type whose bytes are in reach. */
function canDownloadFile(message: ChatMessage): boolean {
  if (message.kind !== "file" || message.deleted || !fileTypeOf(message.fileName ?? "")) return false;
  return fileOnDevice(message.id) || Boolean(message.mediaObjectId && message.mediaKey && message.mediaBytes != null);
}

export function Thread({
  peer,
  presence,
  online,
  activity = null,
  messages,
  loading,
  error,
  onAcceptIdentity,
  hasOlder = false,
  loadingOlder = false,
  onLoadOlder,
  canSend,
  sending,
  draft,
  onDraftChange,
  onSend,
  onSendVoice,
  onRecordingChange,
  onSendImages,
  onSendVideos,
  onSendFiles,
  onRetryFile,
  onRetryVoice,
  onBack,
  onShowInfo,
  onLoadVoice,
  onLoadImage,
  onLoadVideo,
  onLoadFile,
  replyTo,
  onReply,
  onCancelReply,
  onDelete,
  myId,
  myName,
  onReact,
  reactionNotice = null,
  linkPreview = null,
  onCall,
  callsDisabled = false,
  onDeleteAllNotes,
}: {
  peer: { id: string; username: string };
  presence: string;
  online: boolean;
  /** The peer is typing or recording a voice note to us right now. */
  activity?: PeerActivity | null;
  messages: ChatMessage[];
  loading: boolean;
  error: string | null;
  /** Shown with a changed identity key: trusts the new key after the safety number was compared. */
  onAcceptIdentity?: () => void;
  /** The server holds messages older than `messages`; `onLoadOlder` fetches the next page. */
  hasOlder?: boolean;
  loadingOlder?: boolean;
  onLoadOlder?: () => Promise<void>;
  canSend: boolean;
  sending: boolean;
  draft: string;
  onDraftChange: (value: string) => void;
  onSend: () => void;
  onSendVoice: (notes: RecordedNote[]) => void;
  /** True while this tab is capturing a voice note for `peer`. */
  onRecordingChange?: (recording: boolean) => void;
  /** Photos prepared in the send sheet; the caption belongs to the first. */
  onSendImages: (images: PreparedImage[], caption: string) => void;
  /** Clips from the send sheet; encoding starts after the bubbles land. */
  onSendVideos: (drafts: VideoSendDraft[], caption: string) => void;
  /** Files from the file sheet, sent as they are; the caption belongs to the first. */
  onSendFiles: (files: File[], caption: string) => void;
  /** Sends a file that failed again (the bubble's retry glyph). */
  onRetryFile?: (message: ChatMessage) => void;
  /** Sends a voice note that failed again (the bubble's "Send again"). */
  onRetryVoice?: (message: ChatMessage) => void;
  onBack: () => void;
  onLoadVoice: (message: ChatMessage) => Promise<Uint8Array | null>;
  onLoadImage: (message: ChatMessage) => Promise<LoadedImage | null>;
  onLoadVideo: (message: ChatMessage) => Promise<LoadedVideo | null>;
  /** Downloads (or reads our own original), decrypts and checks a file; rejects on failure. */
  onLoadFile: (message: ChatMessage) => Promise<OpenedFile>;
  onShowInfo: () => void;
  /** Message being answered; its quote sits above the composer until it is sent. */
  replyTo: ChatMessage | null;
  onReply: (message: ChatMessage) => void;
  onCancelReply: () => void;
  /** `everyone` is only offered for our own messages that reached the server. */
  onDelete: (message: ChatMessage, scope: "me" | "everyone") => void;
  /** Signed-in account, to tell "You" from the peer in a quote. */
  myId: string;
  /** Signed-in account's name, for its face on reaction chips. */
  myName: string;
  /** Picking an emoji on a message: sets it, or takes it back when it already is ours. */
  onReact: (message: ChatMessage, emoji: string) => void;
  /** A reaction that could not be saved (shown like the other notices). */
  reactionNotice?: { id: number; text: string } | null;
  /** The draft's link preview; its strip takes the reply bar's place while it is up. */
  linkPreview?: LinkPreviewComposerApi | null;
  /** Calls the peer (the header's phone and camera buttons). */
  onCall?: (modality: CallModality) => void;
  /** A call already rings or runs, or this browser cannot seal one. */
  callsDisabled?: boolean;
  /** Notes: the header menu's "Delete All Notes", once confirmed. */
  onDeleteAllNotes?: () => void;
}) {
  /* Notes: a bookmark instead of the peer, no presence, receipts, reactions or delete for everyone. */
  const notes = isNotes(peer.id);
  const policy = policyFor(peer.id);
  const threadRoot = useRef<HTMLElement>(null);
  const scroller = useRef<HTMLDivElement>(null);
  const foot = useRef<HTMLDivElement>(null);
  const composeGrow = useRef<HTMLDivElement>(null);
  const field = useRef<HTMLTextAreaElement>(null);
  const [pinned, setPinned] = useState(true);
  /** Mirrors `pinned` for the resize observer, which outlives renders. */
  const pinnedRef = useRef(true);
  const [unseen, setUnseen] = useState(0);
  const [searchOpen, setSearchOpen] = useState(false);
  const [searchQuery, setSearchQuery] = useState("");
  const searchField = useRef<HTMLInputElement>(null);
  const seenCount = useRef(0);
  /** Oldest message at the last render, to tell a page landing above from new ones below. */
  const seenFirst = useRef<string | null>(null);
  /** Oldest rendered message; moves up as the reader nears the top. Pinned to a message, not
      a count, so a page landing above or a message arriving below never adds or drops rows on
      its own (either would shift the thread under the reader, or under a send's scroll). */
  const [renderFrom, setRenderFrom] = useState<{ id: string; createdAt: string } | null>(null);
  /** Distance from the bottom to restore once rows added above the reader are laid out. */
  const holdFromBottom = useRef<number | null>(null);
  /** Quoted message to scroll to once the rows that hold it are rendered. */
  const pendingJump = useRef<string | null>(null);
  /** Rendered rows, for the resize observer to tell new messages from in-place growth. */
  const rowCount = useRef(0);
  const photoPicker = useRef<HTMLInputElement>(null);
  /** Files in the send sheet; null while it is closed. */
  const [attaching, setAttaching] = useState<File[] | null>(null);
  const [attachingVideos, setAttachingVideos] = useState<File[] | null>(null);
  /** Photos from a mixed pick, shown after the video sheet closes. */
  const [photosAfterVideos, setPhotosAfterVideos] = useState<File[] | null>(null);
  const filePicker = useRef<HTMLInputElement>(null);
  /** Files in the file sheet; null while it is closed. */
  const [attachingFiles, setAttachingFiles] = useState<File[] | null>(null);
  /** Files from a mixed drop or paste, shown once the photo and video sheets close. */
  const [filesAfterMedia, setFilesAfterMedia] = useState<File[] | null>(null);
  /** A received file's §6 question, and what Continue does. */
  const [fileWarning, setFileWarning] = useState<{ warning: FileWarning; run: () => void } | null>(null);
  /** A text file open in the in-app viewer. */
  const [textViewing, setTextViewing] = useState<{ message: ChatMessage; blob: Blob } | null>(null);
  /** A PDF open in Shroud's own viewer (docs/file-sharing.md §10.2). */
  const [pdfViewing, setPdfViewing] = useState<{ message: ChatMessage; blob: Blob } | null>(null);
  /** The phone layout's "+" menu: photos and videos, or a file (the paperclip is hidden there). */
  const [attachMenu, setAttachMenu] = useState<{ anchor: MenuAnchor; trigger: HTMLElement } | null>(null);
  const [viewing, setViewing] = useState<string | null>(null);
  /** Row flashing after a jump from a reply header. */
  const [flashing, setFlashing] = useState<string | null>(null);
  /** Open message menu: which message, where, and any text selected inside its bubble. */
  const [menu, setMenu] = useState<{
    message: ChatMessage;
    anchor: MessageMenuAnchor;
    selection: string;
    settle: boolean;
    /** The link the menu acts on: the one under the pointer, else the message's first. */
    link: string | null;
    /** The button that opened it (a second press closes it); focus returns there. */
    trigger: HTMLElement | null;
    /** Opened from the keyboard: the control focused then, where focus returns. */
    returnFocus: HTMLElement | null;
  } | null>(null);
  /** Message waiting on the delete confirmation (scope is picked there). */
  const [confirmDelete, setConfirmDelete] = useState<ChatMessage | null>(null);
  /** Notes' header menu ("Delete All Notes"), and its confirmation. */
  const [notesMenu, setNotesMenu] = useState<{ anchor: MenuAnchor; trigger: HTMLElement } | null>(null);
  const [confirmDeleteAll, setConfirmDeleteAll] = useState(false);
  /** Short-lived, neutral status line ("Copied"). */
  const [notice, setNotice] = useState<string | null>(null);
  /** A photo, video or file view whose chunk didn't download; stays while this chat is open. */
  const [viewFailed, setViewFailed] = useState(false);
  const flashTimer = useRef(0);
  const noticeTimer = useRef(0);
  const [watching, setWatching] = useState<string | null>(null);
  const [dropping, setDropping] = useState(false);
  const dragDepth = useRef(0);

  const toBottom = useCallback((behavior: ScrollBehavior = "auto") => {
    const node = scroller.current;
    if (!node) return;
    node.scrollTo({ top: node.scrollHeight, behavior });
    pinnedRef.current = true;
    setPinned(true);
    setUnseen(0);
  }, []);

  const onScroll = useCallback(() => {
    const node = scroller.current;
    if (!node) return;
    const distance = node.scrollHeight - node.scrollTop - node.clientHeight;
    const atBottom = distance <= PIN_SLACK;
    pinnedRef.current = atBottom;
    setPinned(atBottom);
    if (atBottom) setUnseen(0);
    revealOlder.current();
  }, []);

  const finePointer = () => window.matchMedia?.("(pointer: fine)").matches ?? false;

  const voice = useVoiceRecording({
    canSend,
    onSendVoice,
    onRecordingChange,
    resetKey: peer.id,
    onSettled: () => {
      if (finePointer()) field.current?.focus();
    },
  });

  /* The footer grows while recording (and as the field wraps), and a transcript
     unfolds in place; without this the newest messages would slide under the
     footer or out of view instead of staying pinned to the bottom. */
  useEffect(() => {
    const node = scroller.current;
    const inner = node?.firstElementChild;
    if (!node || typeof ResizeObserver === "undefined") return;
    let rowsAtLastResize = rowCount.current;
    const observer = new ResizeObserver((entries) => {
      let follow = false;
      for (const entry of entries) {
        if (entry.target !== inner) {
          follow = true;
          continue;
        }
        // Rows coming or going are scrolled by the effects below (smoothly, when that
        // is what they want); only an in-place resize is ours to follow.
        if (rowCount.current === rowsAtLastResize) follow = true;
        rowsAtLastResize = rowCount.current;
      }
      if (follow && pinnedRef.current) node.scrollTop = node.scrollHeight;
    });
    observer.observe(node);
    if (inner) observer.observe(inner);
    if (foot.current) observer.observe(foot.current);
    return () => observer.disconnect();
  }, []);

  useLayoutEffect(() => {
    seenCount.current = 0;
    seenFirst.current = null;
    holdFromBottom.current = null;
    pendingJump.current = null;
    setRenderFrom(null);
    setUnseen(0);
    setSearchOpen(false);
    setSearchQuery("");
    toBottom("auto");
    // Only on pointer devices: focusing here would raise the on-screen keyboard
    // every time a chat is opened on a phone.
    if (finePointer()) field.current?.focus();
  }, [peer.id, toBottom]);

  useLayoutEffect(() => {
    // An older page lands above the oldest message we had; only what's left came in below.
    const firstBefore = seenFirst.current;
    const prepended = firstBefore ? Math.max(0, messages.findIndex((m) => m.id === firstBefore)) : 0;
    const added = messages.length - seenCount.current - prepended;
    seenCount.current = messages.length;
    seenFirst.current = messages[0]?.id ?? null;
    if (added <= 0) return;
    const last = messages[messages.length - 1];
    // A send that flies in (`morph`) needs the row at rest right away: the copy aims at it.
    if (pinned || last?.isMine) toBottom(messages.length === added ? "auto" : (morph.sendScroll() ?? "smooth"));
    else setUnseen((count) => count + added);
  }, [messages, pinned, toBottom]);

  /* The sent draft's flight from the field to its bubble. Declared after the scroll above so its
     own layout effect measures the new row where it rests. */
  const morph = useSendMorph({ scroller, root: threadRoot, grow: composeGrow, field, messages, peerId: peer.id });

  useLayoutEffect(() => {
    if (searchOpen) searchField.current?.focus();
  }, [searchOpen]);

  const query = searchOpen ? searchQuery.trim() : "";
  /** Index of the oldest rendered message; everything before it waits for the reader. */
  const renderStart = useMemo(() => {
    const fallback = Math.max(0, messages.length - RENDER_WINDOW);
    if (!renderFrom) return fallback;
    for (let i = messages.length - 1; i >= 0; i--) if (messages[i].id === renderFrom.id) return i;
    // Gone (deleted just for us): start at whatever took its place in time.
    const later = messages.findIndex((m) => m.createdAt >= renderFrom.createdAt);
    return later >= 0 ? later : fallback;
  }, [messages, renderFrom]);
  const moveRenderStart = useCallback(
    (index: number) => {
      const message = messages[Math.max(0, Math.min(index, messages.length - 1))];
      if (message) setRenderFrom({ id: message.id, createdAt: message.createdAt });
    },
    [messages],
  );
  /* Freeze the window on the first messages shown (before paint); it only grows from here. */
  useLayoutEffect(() => {
    if (!renderFrom && messages.length > 0) moveRenderStart(renderStart);
  }, [renderFrom, messages.length, renderStart, moveRenderStart]);
  /** Older messages held back from the DOM (none while searching: a search covers them all). */
  const hidden = query ? 0 : renderStart;
  const visible = useMemo(() => {
    if (!query) return hidden > 0 ? messages.slice(hidden) : messages;
    const needle = query.toLowerCase();
    return messages.filter((m) => {
      if (m.deleted) return false;
      if (m.text.toLowerCase().includes(needle)) return true;
      return Boolean(m.transcript && m.transcript.toLowerCase().includes(needle));
    });
  }, [messages, query, hidden]);
  const rows = useMemo(() => buildRows(visible), [visible]);

  /* Near the top: add the next older rows that are already here, or fetch another page.
     Read through a ref so the scroll handler, bound once, always sees this render. */
  const revealOlder = useRef(() => {});
  revealOlder.current = () => {
    const node = scroller.current;
    if (!node || query || holdFromBottom.current !== null || node.scrollTop > REVEAL_SLACK) return;
    if (hidden > 0) {
      holdFromBottom.current = node.scrollHeight - node.scrollTop;
      moveRenderStart(hidden - RENDER_STEP);
    } else if (hasOlder && !loadingOlder) {
      void onLoadOlder?.();
    }
  };
  /* Keeps the reader on the message they were reading while rows are added above it,
     then checks again: a thread shorter than the screen keeps filling until it isn't. */
  useLayoutEffect(() => {
    const node = scroller.current;
    const hold = holdFromBottom.current;
    if (node && hold !== null) {
      node.scrollTop = node.scrollHeight - hold;
      holdFromBottom.current = null;
    }
    const jump = pendingJump.current;
    if (jump) {
      pendingJump.current = null;
      jumpTo(jump);
    }
  }, [visible]);
  useEffect(() => {
    revealOlder.current();
  }, [messages.length, renderStart, hasOlder, loadingOlder]);

  /* The activity bubble sinks away when the peer stops, but gives way at once when
     their message arrives, so the message lands where the bubble was. */
  const lastIncoming = useMemo(() => {
    for (let i = messages.length - 1; i >= 0; i--) if (!messages[i].isMine) return messages[i].id;
    return null;
  }, [messages]);
  /** Whether the bubble is still on screen, and the newest message from them while it was. */
  const [activitySeen, setActivitySeen] = useState({
    shown: Boolean(activity),
    arrival: lastIncoming,
    word: activity ?? ("typing" as PeerActivity),
  });
  useEffect(() => {
    if (activity) {
      setActivitySeen({ shown: true, arrival: lastIncoming, word: activity });
      return;
    }
    const timer = window.setTimeout(
      () => setActivitySeen((seen) => ({ ...seen, shown: false })),
      TYPING_OUT_MS,
    );
    return () => window.clearTimeout(timer);
  }, [activity, lastIncoming]);
  const showActivity = Boolean(activity) || (activitySeen.shown && activitySeen.arrival === lastIncoming);
  const activityWord = activity ?? activitySeen.word;
  useLayoutEffect(() => {
    rowCount.current = rows.length;
  }, [rows.length]);

  /* The newest voice notes show their transcript unasked. Worked out from the whole
     thread (a search filter doesn't change what is newest), and synchronously, so
     the server's copy of a sent note takes over its bubble without a flicker. */
  const tailKey = useMemo(() => transcriptTail(messages).join(","), [messages]);
  const tail = useMemo(() => new Set(tailKey ? tailKey.split(",") : []), [tailKey]);
  const lastTail = useRef({ peer: peer.id, ids: [] as string[] });
  useLayoutEffect(() => {
    const before = lastTail.current;
    const ids = [...tail];
    lastTail.current = { peer: peer.id, ids };
    if (before.peer !== peer.id) return;
    // Pushed off the bottom by something newer: forget the reader's choice and fold.
    for (const id of before.ids) if (!tail.has(id)) clearTranscriptChoice(id);
  }, [peer.id, tail]);

  /* Filtering shrinks the thread; if we were pinned, stay on the latest match
     (and jump back to the real bottom when the query is cleared). */
  useLayoutEffect(() => {
    if (pinned) toBottom("auto");
  }, [query, pinned, toBottom]);

  /* Clicking Send moves focus to the button, so hand it back to the field —
     otherwise the composer goes cold after every message. */
  function send() {
    // A plain text draft lifts off as its bubble; a reply keeps the ordinary entrance.
    if (!replyTo) morph.arm(draft);
    onSend();
    field.current?.focus();
  }

  function submit(event: FormEvent) {
    event.preventDefault();
    send();
  }

  function onKeyDown(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (event.key !== "Enter" || event.shiftKey || event.nativeEvent.isComposing) return;
    event.preventDefault();
    send();
  }

  /* The search bar unfolds from its button: the row grows into place, the bar reveals from the
     button's side, and the button's glyph travels into the bar's own glyph slot. Closing runs it
     backwards before the bar leaves. */
  const searchButton = useRef<HTMLButtonElement>(null);
  const searchWrap = useRef<HTMLDivElement>(null);
  const searchGlyph = useRef<HTMLSpanElement>(null);
  const searchClosing = useRef(false);
  function searchMorph(open: boolean): number {
    const wrap = searchWrap.current;
    const button = searchButton.current;
    const glyph = searchGlyph.current;
    const bar = wrap?.querySelector<HTMLElement>(".thread-search");
    const buttonIcon = button?.querySelector<HTMLElement>("svg");
    if (!wrap || !bar || !glyph || !buttonIcon || typeof wrap.animate !== "function") return 0;
    if (window.matchMedia("(prefers-reduced-motion: reduce)").matches) return 0;
    const ease = "cubic-bezier(0.16, 1, 0.3, 1)";
    const height = bar.offsetHeight;
    const from = buttonIcon.getBoundingClientRect();
    const to = glyph.getBoundingClientRect();
    const dx = Math.round(to.left - from.left);
    const dy = Math.round(to.top - from.top);
    const flying = glyph.cloneNode(true) as HTMLElement;
    flying.classList.add("fly-glyph");
    flying.setAttribute("aria-hidden", "true");
    const place = (r: DOMRect) => `left:${Math.round(r.left)}px;top:${Math.round(r.top)}px;width:${r.width}px;height:${r.height}px`;
    document.body.appendChild(flying);
    const parts = [...wrap.querySelectorAll<HTMLElement>("input, .thread-search-count, .icon-btn")];
    wrap.style.overflow = "hidden";
    if (open) {
      flying.style.cssText = `${place(from)};color:${getComputedStyle(buttonIcon).color}`;
      buttonIcon.style.opacity = "0";
      glyph.style.opacity = "0";
      wrap.animate([{ height: "0px" }, { height: `${height}px` }], { duration: 260, easing: ease, fill: "both" }).onfinish = () => {
        wrap.style.overflow = "";
      };
      bar.animate([{ clipPath: "inset(0 0 0 100% round 12px)" }, { clipPath: "inset(0 0 0 0 round 0)" }], { duration: 320, easing: ease, fill: "both" });
      parts.forEach((part) => part.animate([{ opacity: 0 }, { opacity: 1 }], { duration: 180, delay: 140, easing: "ease-out", fill: "backwards" }));
      const flight = flying.animate(
        [{ transform: "none" }, { transform: `translate(${dx}px, ${dy}px)`, color: getComputedStyle(glyph).color }],
        { duration: 320, easing: ease, fill: "forwards" },
      );
      flight.onfinish = flight.oncancel = () => {
        flying.remove();
        glyph.style.opacity = "";
        buttonIcon.style.opacity = "";
      };
      return 320;
    }
    flying.style.cssText = `${place(to)};color:${getComputedStyle(glyph).color}`;
    glyph.style.opacity = "0";
    buttonIcon.style.opacity = "0";
    parts.forEach((part) => part.animate([{ opacity: 1 }, { opacity: 0 }], { duration: 100, easing: "ease-out", fill: "forwards" }));
    bar.animate([{ clipPath: "inset(0 0 0 0 round 0)" }, { clipPath: "inset(0 0 0 100% round 12px)" }], { duration: 260, delay: 40, easing: ease, fill: "forwards" });
    wrap.animate([{ height: `${height}px` }, { height: "0px" }], { duration: 240, delay: 80, easing: ease, fill: "forwards" });
    const flight = flying.animate(
      [{ transform: "none" }, { transform: `translate(${-dx}px, ${-dy}px)`, color: getComputedStyle(buttonIcon).color }],
      { duration: 280, easing: ease, fill: "forwards" },
    );
    flight.onfinish = flight.oncancel = () => {
      flying.remove();
      buttonIcon.style.opacity = "";
    };
    return 320;
  }
  useLayoutEffect(() => {
    if (searchOpen) searchMorph(true);
  }, [searchOpen]);

  function closeSearch() {
    if (searchClosing.current) return;
    const wait = searchMorph(false);
    const finish = () => {
      searchClosing.current = false;
      setSearchOpen(false);
      setSearchQuery("");
      if (finePointer()) field.current?.focus();
    };
    if (wait === 0) {
      finish();
      return;
    }
    searchClosing.current = true;
    window.setTimeout(finish, wait);
  }

  /** The file sheet, once the photo and video sheets before it have closed. */
  function openQueuedFiles(): boolean {
    if (!filesAfterMedia?.length) return false;
    setAttachingFiles(filesAfterMedia);
    setFilesAfterMedia(null);
    return true;
  }

  function openQueuedPhotos(queued: File[] | null) {
    if (queued?.length) setAttaching(queued);
    else if (!openQueuedFiles() && finePointer()) field.current?.focus();
  }

  /**
   * Opens the file sheet with these files, or adds them to one already open; what can't be sent
   * (§2, §4) is refused with one notice for the pick. `afterMedia`: a photo or video sheet is
   * opening for the same pick, so the files wait for it.
   */
  function attachFiles(picked: File[], afterMedia = false) {
    if (!canSend || picked.length === 0) return;
    const waiting = afterMedia || attaching !== null || attachingVideos !== null;
    const already = (attachingFiles ?? (waiting ? filesAfterMedia : null) ?? []).length;
    const { accepted, refusal } = triageFiles(picked, MAX_FILES_PER_SEND - already);
    if (refusal) showNotice(refusal, 3200);
    if (accepted.length === 0) return;
    if (attachingFiles) setAttachingFiles((open) => [...(open ?? []), ...accepted]);
    else if (waiting) setFilesAfterMedia((queued) => [...(queued ?? []), ...accepted]);
    else setAttachingFiles(accepted);
  }

  /**
   * A drop, a paste or the photo picker: photos and videos keep their own sheets, any other
   * supported file goes to the file sheet, and the rest is refused (§7).
   */
  function attach(picked: File[]) {
    const videos = videoFiles(picked);
    const photos = imageFiles(picked);
    const others = picked.filter((file) => !videos.includes(file) && !photos.includes(file));
    attachSplit(videos, photos, others);
  }

  /** The paperclip's pick: the images and videos this browser can show still go as photos and videos. */
  async function attachPickedFiles(picked: File[]) {
    if (!canSend || picked.length === 0) return;
    const { videos, photos, files } = await splitFilePick(picked);
    attachSplit(videos, photos, files);
  }

  function attachSplit(videos: File[], photos: File[], others: File[]) {
    if (!canSend) return;
    attachFiles(others, videos.length > 0 || photos.length > 0);
    if (videos.length === 0 && photos.length === 0) return;

    if (attachingVideos) {
      if (videos.length) {
        setAttachingVideos((open) => [...(open ?? []), ...videos].slice(0, MAX_PHOTOS_PER_SEND));
      }
      if (photos.length) {
        setPhotosAfterVideos((queued) => [...(queued ?? []), ...photos].slice(0, MAX_PHOTOS_PER_SEND));
      }
      return;
    }
    if (attaching) {
      if (photos.length) setAttaching((open) => [...(open ?? []), ...photos].slice(0, MAX_PHOTOS_PER_SEND));
      return;
    }
    if (videos.length) {
      if (photos.length) setPhotosAfterVideos(photos.slice(0, MAX_PHOTOS_PER_SEND));
      setAttachingVideos(videos.slice(0, MAX_PHOTOS_PER_SEND));
      return;
    }
    setAttaching(photos.slice(0, MAX_PHOTOS_PER_SEND));
  }

  const closeAttach = useCallback(() => {
    setAttaching(null);
    if (!openQueuedFiles() && finePointer()) field.current?.focus();
  }, [filesAfterMedia]);

  const sendAttached = useCallback(
    (images: PreparedImage[], caption: string) => {
      setAttaching(null);
      onSendImages(images, caption);
      if (!openQueuedFiles() && finePointer()) field.current?.focus();
    },
    [onSendImages, filesAfterMedia],
  );

  const closeFileAttach = useCallback(() => {
    setAttachingFiles(null);
    if (finePointer()) field.current?.focus();
  }, []);

  const sendAttachedFiles = useCallback(
    (files: File[], caption: string) => {
      setAttachingFiles(null);
      onSendFiles(files, caption);
      if (finePointer()) field.current?.focus();
    },
    [onSendFiles],
  );

  const closeVideoAttach = useCallback(() => {
    setAttachingVideos(null);
    const queued = photosAfterVideos;
    setPhotosAfterVideos(null);
    openQueuedPhotos(queued);
  }, [photosAfterVideos]);

  const sendAttachedVideos = useCallback(
    (drafts: VideoSendDraft[], caption: string) => {
      setAttachingVideos(null);
      onSendVideos(drafts, caption);
      const queued = photosAfterVideos;
      setPhotosAfterVideos(null);
      openQueuedPhotos(queued);
    },
    [onSendVideos, photosAfterVideos],
  );

  function onPaste(event: ClipboardEvent<HTMLTextAreaElement>) {
    const photos = clipboardImages(event.clipboardData);
    const videos = clipboardVideos(event.clipboardData);
    const files = clipboardFiles(event.clipboardData).filter(
      (file) => !photos.includes(file) && !videos.includes(file),
    );
    if (photos.length === 0 && videos.length === 0 && files.length === 0) return;
    event.preventDefault();
    attach([...photos, ...videos, ...files]);
  }

  /* Photos dragged anywhere over the chat can be dropped to send. Enter and leave fire
     for every child the pointer crosses, so count depth rather than trust the last one. */
  function onDragEnter(event: DragEvent<HTMLElement>) {
    if (!canSend || !hasFiles(event)) return;
    event.preventDefault();
    dragDepth.current += 1;
    setDropping(true);
  }

  function onDragOver(event: DragEvent<HTMLElement>) {
    if (!canSend || !hasFiles(event)) return;
    event.preventDefault();
    event.dataTransfer.dropEffect = "copy";
  }

  function onDragLeave(event: DragEvent<HTMLElement>) {
    if (!hasFiles(event)) return;
    dragDepth.current = Math.max(0, dragDepth.current - 1);
    if (dragDepth.current === 0) setDropping(false);
  }

  function onDrop(event: DragEvent<HTMLElement>) {
    if (!hasFiles(event)) return;
    event.preventDefault();
    dragDepth.current = 0;
    setDropping(false);
    attach(Array.from(event.dataTransfer.files));
  }

  const photos = useMemo(() => messages.filter(isPhoto), [messages]);

  /** Quoted messages still in the thread, so every header resolves without a scan per row. */
  const quoted = useMemo(() => {
    const wanted = new Set(
      messages.map((m) => m.replyTo?.id.toLowerCase()).filter((id): id is string => Boolean(id)),
    );
    if (wanted.size === 0) return new Map<string, ChatMessage>();
    const byId = new Map<string, ChatMessage>();
    for (const m of messages) {
      const key = m.id.toLowerCase();
      if (wanted.has(key) && !byId.has(key)) byId.set(key, m);
    }
    return byId;
  }, [messages]);

  /* A short, neutral status line under the thread; the newest notice replaces the last. */
  /* A reaction that could not be saved. The thread remounts per chat: a notice from before
     this chat opened is not shown again. */
  const shownNotice = useRef(reactionNotice?.id);
  useEffect(() => {
    if (!reactionNotice || reactionNotice.id === shownNotice.current) return;
    shownNotice.current = reactionNotice.id;
    showNotice(reactionNotice.text, 2400);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- once per notice
  }, [reactionNotice?.id]);

  /*
   * A lazy view's chunk didn't download: close the view the way its own close button would (the
   * typed text and other queued picks stay) and keep `VIEW_FAILED` up while this chat is open.
   */
  const viewDidFail = useCallback((close: () => void) => {
    setViewFailed(true);
    close();
  }, []);

  const showNotice = useCallback((text: string, ms = 1800) => {
    setNotice(text);
    window.clearTimeout(noticeTimer.current);
    noticeTimer.current = window.setTimeout(() => setNotice(null), ms);
  }, []);

  /* Scrolls to the quoted message and flashes it; says so when it is no longer here. */
  const jumpTo = useCallback(
    (id: string) => {
      const key = id.toLowerCase();
      const node = scroller.current?.querySelector<HTMLElement>(
        `[data-message-id="${CSS.escape(key)}"]`,
      );
      // Still in the thread but above the rendered rows: render down to it, then jump.
      const index = node ? -1 : messages.findIndex((m) => m.id.toLowerCase() === key);
      if (index >= 0 && index < renderStart && !query) {
        pendingJump.current = key;
        moveRenderStart(index - 10);
        return;
      }
      if (!node) {
        showNotice("The original message isn’t in this chat any more.", 2400);
        return;
      }
      node.scrollIntoView({ behavior: "smooth", block: "center" });
      setFlashing(key);
      window.clearTimeout(flashTimer.current);
      flashTimer.current = window.setTimeout(() => setFlashing(null), 1400);
    },
    [showNotice, messages, query, renderStart, moveRenderStart],
  );

  useEffect(
    () => () => {
      window.clearTimeout(flashTimer.current);
      window.clearTimeout(noticeTimer.current);
    },
    [],
  );

  /* Opens the message menu, remembering any text the reader had selected in that bubble. */
  const openMenu = useCallback(
    (
      message: ChatMessage,
      anchor: MessageMenuAnchor,
      row: HTMLElement | null,
      settle = false,
      link: string | null = null,
      trigger: HTMLElement | null = null,
      returnFocus: HTMLElement | null = null,
    ) => {
      const selected = window.getSelection();
      let selection = "";
      if (selected && !selected.isCollapsed && row && selected.rangeCount > 0) {
        const node = selected.getRangeAt(0).commonAncestorContainer;
        if (row.contains(node)) selection = selected.toString().trim();
      }
      setMenu((open) =>
        // The button that opened this menu, pressed again, closes it.
        trigger && open?.trigger === trigger && open.message.id === message.id
          ? null
          : { message, anchor, selection, settle, link: link ?? primaryLink(message), trigger, returnFocus },
      );
    },
    [],
  );
  const closeMenu = useCallback(() => setMenu(null), []);

  function menuActions(message: ChatMessage, selection: string, link: string | null): MessageMenuAction[] {
    const actions: MessageMenuAction[] = [];
    if (link) actions.push("openLink", "copyLink");
    if (canQuote(message)) actions.push("reply");
    if (selection || copyableText(message)) actions.push("copy");
    if (canDownloadFile(message)) actions.push("download");
    actions.push("delete");
    return actions;
  }

  /** New tab without a referrer; `mailto:` hands over to the mail app. */
  function openLink(link: string) {
    if (!isOpenableUrl(link)) return;
    if (link.toLowerCase().startsWith("mailto:")) {
      window.location.href = link;
      return;
    }
    window.open(link, "_blank", "noopener,noreferrer");
  }

  async function copyLink(link: string) {
    const text = link.toLowerCase().startsWith("mailto:") ? link.slice("mailto:".length) : link;
    if (await writeClipboard(text)) showNotice("Link copied");
    else showNotice("The browser blocked the clipboard — select the link to copy it.", 2800);
  }

  async function copyToClipboard(text: string) {
    if (await writeClipboard(text)) showNotice("Copied to clipboard");
    else showNotice("The browser blocked the clipboard — select the text to copy it.", 2800);
  }

  function runMenuAction(action: MessageMenuAction) {
    if (!menu) return;
    const { message, selection, link } = menu;
    setMenu(null);
    if (action === "openLink" && link) openLink(link);
    else if (action === "copyLink" && link) void copyLink(link);
    else if (action === "reply") onReply(message);
    else if (action === "copy") void copyToClipboard(selection || copyableText(message));
    else if (action === "download") downloadFile(message);
    else setConfirmDelete(message);
  }

  /* ------------------------------------------------------------ files (docs/file-sharing.md) */

  /** A received file with a §6 warning waits for its dialog; anything else goes at once. */
  function afterWarning(message: ChatMessage, run: () => void) {
    const warning = fileTypeOf(message.fileName ?? "")?.warning;
    if (!message.isMine && warning) setFileWarning({ warning, run });
    else run();
  }

  /** Saves through the browser's download, under the cleaned name. */
  function saveFile(message: ChatMessage, blob: Blob) {
    // The opened file's URL lives until the next file opens or the chat locks; a file that
    // was replaced meanwhile gets a URL of its own for the download.
    const kept = openedFileUrl(message.id);
    const url = kept ?? URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = url;
    link.download = message.fileName || "file";
    link.rel = "noopener";
    document.body.append(link);
    link.click();
    link.remove();
    if (!kept) window.setTimeout(() => URL.revokeObjectURL(url), 60_000);
  }

  function fileFailed(err: unknown) {
    if (isCancelled(err)) return;
    showNotice(isDamaged(err) ? FILE_DAMAGED : FILE_DOWNLOAD_FAILED, 2800);
  }

  /** Hands an opened file to its viewer (§7), once its first bytes fit its type (§4). */
  function presentFile(message: ChatMessage, type: FileType, file: OpenedFile) {
    if (!file.matches) {
      showNotice(contentMismatchText(type.ext), 3600);
      return;
    }
    const mode = openModeOf(type);
    if (mode === "text") {
      setTextViewing({ message, blob: file.blob });
      return;
    }
    if (mode === "pdf") {
      setPdfViewing({ message, blob: file.blob });
      return;
    }
    if (mode === "download") {
      afterWarning(message, () => saveFile(message, file.blob));
      return;
    }
    // Photos and videos: a new tab on a blob typed by the table, never by the sender.
    const url = openedFileUrl(message.id);
    if (!url) return;
    const tab = window.open(url, "_blank");
    if (tab) tab.opener = null;
    else showNotice(TAB_BLOCKED, 3200);
  }

  /** The bubble's tap: download when needed, then open. */
  function openFile(message: ChatMessage) {
    const type = fileTypeOf(message.fileName ?? "");
    if (!type || message.deleted) return;
    // Already decrypted: open inside this click, so the new tab isn't blocked.
    const ready = peekOpenedFile(message.id);
    if (ready) {
      presentFile(message, type, ready);
      return;
    }
    onLoadFile(message).then((file) => presentFile(message, type, file), fileFailed);
  }

  /** The menu's Download: always the whole file to disk, after the warning (no content check). */
  function downloadFile(message: ChatMessage) {
    afterWarning(message, () => {
      const ready = peekOpenedFile(message.id);
      if (ready) saveFile(message, ready.blob);
      else onLoadFile(message).then((file) => saveFile(message, file.blob), fileFailed);
    });
  }

  /* ------------------------------------------------- audio files (docs/file-sharing.md §11) */

  /**
   * An audio bubble's click: play or pause the file in the player; else play it from memory, or
   * download it and play it when it lands — unless something else started meanwhile or the chat
   * closed. A file that fails §4's check says so and never reaches the player.
   */
  function playAudio(message: ChatMessage) {
    const type = fileTypeOf(message.fileName ?? "");
    if (!type || message.deleted) return;
    if (toggleAudioFile(message.id)) return;
    const ready = peekOpenedFile(message.id);
    if (ready) {
      if (ready.matches) playAudioFile(message.id, ready.blob);
      else showNotice(contentMismatchText(type.ext), 3600);
      return;
    }
    const ticket = waitToPlay(message.id);
    onLoadFile(message).then(
      (file) => {
        if (!file.matches) {
          stopWaiting(message.id);
          showNotice(contentMismatchText(type.ext), 3600);
          return;
        }
        playWhenLoaded(message.id, ticket, file.blob);
      },
      (err) => {
        stopWaiting(message.id);
        fileFailed(err);
      },
    );
  }

  /* Read by the player when a file ends: the messages as they are then, not as they were. */
  const messagesRef = useRef(messages);
  messagesRef.current = messages;
  const loadFileRef = useRef(onLoadFile);
  loadFileRef.current = onLoadFile;

  /* The end of a file plays the next audio file below it, when its bytes are already in memory
     (this tab sent it, or it is the file last opened) and it passes §4's check; nothing is
     downloaded unasked (docs/file-sharing.md §11.5). Leaving the chat stops playback. */
  useEffect(() => {
    setAudioQueue(async (afterId) => {
      const list = messagesRef.current;
      const at = list.findIndex((m) => m.id.toLowerCase() === afterId);
      if (at < 0) return null;
      const next = list.slice(at + 1).find((m) => m.kind === "file" && !m.deleted && isAudioFileName(m.fileName));
      if (!next || !fileOnDevice(next.id) || !browserCanPlay(next.fileName ?? "")) return null;
      if (getAudioFileState().unplayable.has(next.id.toLowerCase())) return null;
      try {
        const file = await loadFileRef.current(next);
        return file.matches ? { id: next.id, blob: file.blob } : null;
      } catch {
        return null;
      }
    });
    return () => {
      setAudioQueue(null);
      stopAudioFile();
    };
  }, []);

  /* Escape drops the reply, the way it closes search — but search, an open message menu or the
     delete dialog each take that Escape first. */
  const escapeTaken =
    searchOpen ||
    menu !== null ||
    confirmDelete !== null ||
    attachMenu !== null ||
    notesMenu !== null ||
    confirmDeleteAll ||
    fileWarning !== null ||
    textViewing !== null ||
    pdfViewing !== null;
  useEffect(() => {
    if (!replyTo) return;
    const onKey = (event: globalThis.KeyboardEvent) => {
      if (event.key !== "Escape") return;
      if (escapeTaken) return;
      onCancelReply();
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [replyTo, escapeTaken, onCancelReply]);

  /* Answering something puts the caret back in the composer, as Telegram does. */
  useEffect(() => {
    if (replyTo && finePointer()) field.current?.focus();
  }, [replyTo]);

  /* Delete-for-everyone keeps the row. Drop the full-screen photo or clip with it. */
  useEffect(() => {
    if (viewing && messages.some((m) => m.id === viewing && m.deleted)) setViewing(null);
    if (watching && messages.some((m) => m.id === watching && m.deleted)) setWatching(null);
    if (textViewing && messages.some((m) => m.id === textViewing.message.id && m.deleted)) setTextViewing(null);
    if (pdfViewing && messages.some((m) => m.id === pdfViewing.message.id && m.deleted)) setPdfViewing(null);
  }, [messages, viewing, watching, textViewing, pdfViewing]);

  return (
    <ChatPolicyContext.Provider value={policy}>
    <section
      ref={threadRoot}
      className="thread"
      onDragEnter={onDragEnter}
      onDragOver={onDragOver}
      onDragLeave={onDragLeave}
      onDrop={onDrop}
    >
      <header className="thread-head">
        <button className="icon-btn back-mobile" type="button" aria-label="Back to chats" onClick={onBack}>
          <ChevronLeft size={20} />
        </button>
        <Avatar name={peer.username} seed={peer.id} online={online} bookmark={notes} />
        <div className="thread-peer">
          <strong>
            <span>{peer.username}</span>
            <ShieldCheck size={14} className="peer-lock" aria-label="End-to-end encrypted" />
          </strong>
          {activity ? (
            <TypingLabel word={activity} />
          ) : (
            <span className={online ? "online" : undefined}>{(notes ? NOTES_SUBTITLE : presence) || " "}</span>
          )}
        </div>
        <button
          ref={searchButton}
          className="icon-btn search-in-chat"
          type="button"
          aria-label="Search in chat"
          title="Search in chat"
          aria-pressed={searchOpen}
          onClick={() => {
            if (searchOpen) closeSearch();
            else setSearchOpen(true);
          }}
        >
          <Search size={18} />
        </button>
        {onCall ? (
          <>
            <button
              className="icon-btn"
              type="button"
              aria-label="Voice call"
              title="Voice call"
              disabled={callsDisabled}
              onClick={() => onCall("voice")}
            >
              <Phone size={18} />
            </button>
            <button
              className="icon-btn"
              type="button"
              aria-label="Video call"
              title="Video call"
              disabled={callsDisabled}
              onClick={() => onCall("video")}
            >
              <Video size={19} />
            </button>
          </>
        ) : null}
        {notes ? (
          <button
            className="icon-btn"
            type="button"
            aria-label="More"
            title="More"
            aria-haspopup="menu"
            aria-expanded={notesMenu !== null}
            onClick={(event) => {
              const trigger = event.currentTarget;
              const box = trigger.getBoundingClientRect();
              setNotesMenu((open) => (open ? null : { anchor: { x: box.right - 12, y: box.bottom + 4 }, trigger }));
            }}
          >
            <MoreHorizontal size={18} />
          </button>
        ) : (
          <button className="icon-btn" type="button" aria-label="Contact info" title="Contact info" onClick={onShowInfo}>
            <Info size={18} />
          </button>
        )}
      </header>

      {searchOpen ? (
        <div className="search-wrap" ref={searchWrap}>
        <div className="thread-search">
          <span className="thread-search-glyph" ref={searchGlyph} aria-hidden="true">
            <Search size={15} />
          </span>
          <input
            ref={searchField}
            type="search"
            value={searchQuery}
            aria-label="Search in this conversation"
            placeholder={`Search in ${peer.username}`}
            autoComplete="off"
            autoCorrect="off"
            enterKeyHint="search"
            onChange={(event) => setSearchQuery(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Escape") closeSearch();
            }}
          />
          {query ? (
            <span className="thread-search-count" aria-live="polite">
              {visible.length === 0
                ? "No matches"
                : `${visible.length} message${visible.length > 1 ? "s" : ""}`}
            </span>
          ) : null}
          <button className="icon-btn" type="button" aria-label="Close search" onClick={closeSearch}>
            <X size={16} />
          </button>
        </div>
        </div>
      ) : null}

      {/* Over the top of the list, under the head (and the search field while it is open). */}
      <NowPlayingBar
        messages={messages}
        scroller={scroller}
        renderKey={`${renderStart}:${rows.length}:${query}`}
        onShow={jumpTo}
      />

      <div className="messages" ref={scroller} onScroll={onScroll}>
        <div className="messages-inner">
          {loading && messages.length === 0 ? (
            <p className="thread-note">Decrypting history…</p>
          ) : error && messages.length === 0 ? (
            <div className="thread-note thread-note-error" role="status">
              {error}
              {onAcceptIdentity ? (
                <button type="button" className="thread-banner-action" onClick={onAcceptIdentity}>
                  Trust new key
                </button>
              ) : null}
            </div>
          ) : query && visible.length === 0 ? (
            <p className="thread-note">No messages match “{query}”.</p>
          ) : messages.length === 0 ? (
            <div className="thread-empty">
              <Avatar name={peer.username} seed={peer.id} size="lg" bookmark={notes} />
              <strong>{peer.username}</strong>
              <p>
                {notes
                  ? NOTES_EMPTY_LINE
                  : "Messages here are end-to-end encrypted. Not even the Shroud server can read them."}
              </p>
            </div>
          ) : (
            <>
              {!query && (hidden > 0 || hasOlder) ? (
                <p className="thread-older" aria-live="polite">
                  {loadingOlder && hidden === 0 ? "Loading earlier messages…" : ""}
                </p>
              ) : null}
              {rows.map((row) => {
                if (row.kind === "day") {
                  return (
                    <div className="day-sep" key={row.key}>
                      <span>{row.label}</span>
                    </div>
                  );
                }
                return (
                  <MessageRow
                    key={row.key}
                    row={row}
                    query={query}
                    inTail={tail.has(row.message.id)}
                    peerName={peer.username}
                    myId={myId}
                    myName={myName}
                    quoted={quoted}
                    flashing={flashing === row.message.id.toLowerCase()}
                    onReply={onReply}
                    onReact={onReact}
                    onMenu={openMenu}
                    onJump={jumpTo}
                    onOpenPhoto={(opened) => setViewing(opened.id)}
                    onOpenVideo={(opened) => setWatching(opened.id)}
                    onOpenFile={openFile}
                    onPlayAudio={playAudio}
                    onRetryFile={onRetryFile}
                    onRetryVoice={onRetryVoice}
                    onLoadImage={onLoadImage}
                    onLoadVideo={onLoadVideo}
                    onLoadVoice={onLoadVoice}
                    morph={morph.rowState(row.message)}
                  />
                );
              })}
            </>
          )}
          {showActivity && !query ? (
            <TypingBubble name={peer.username} leaving={!activity} word={activityWord} />
          ) : null}
        </div>
      </div>

      <div className="thread-foot" ref={foot}>
        {!pinned && messages.length > 0 ? (
          <button className="jump-latest" type="button" onClick={() => toBottom("smooth")}>
            <ArrowDown size={15} aria-hidden="true" />
            {unseen > 0 ? `${unseen} new message${unseen > 1 ? "s" : ""}` : "Latest"}
          </button>
        ) : null}

        {error && messages.length > 0 ? (
          <div className="thread-banner" role="status">
            {error}
            {onAcceptIdentity ? (
              <button type="button" className="thread-banner-action" onClick={onAcceptIdentity}>
                Trust new key
              </button>
            ) : null}
          </div>
        ) : null}

        {voice.hint ? (
          <p className="thread-banner voice-hint" role="status">
            {voice.hint}
          </p>
        ) : null}

        {viewFailed ? (
          <div className="thread-banner" role="alert">
            {VIEW_FAILED}
            <button type="button" className="thread-banner-action" onClick={() => window.location.reload()}>
              Reload
            </button>
          </div>
        ) : null}

        {notice ? (
          <p className="thread-banner notice" role="status">
            {notice}
          </p>
        ) : null}

        {linkPreview?.bar ? (
          <LinkBar
            state={linkPreview.bar}
            showsAboveText={linkPreview.showsAboveText}
            canToggleImageSize={linkPreview.canToggleImageSize}
            usesLargeImage={linkPreview.usesLargeImage}
            onToggleAboveText={linkPreview.toggleShowsAboveText}
            onToggleImageSize={linkPreview.toggleImageSize}
            onRemove={linkPreview.dismiss}
          />
        ) : replyTo ? (
          <ReplyPreview
            quote={quoteOf(
              messages.find((m) => m.id.toLowerCase() === replyTo.id.toLowerCase()) ?? replyTo,
              peer.username,
            )}
            message={messages.find((m) => m.id.toLowerCase() === replyTo.id.toLowerCase()) ?? replyTo}
            peer={{ id: peer.id, name: peer.username }}
            me={{ id: myId, name: myName }}
            onJump={() => jumpTo(replyTo.id.toLowerCase())}
            onCancel={onCancelReply}
          />
        ) : null}

        <div className="compose-shell" ref={voice.shellRef}>
          <form
            className={`compose${draft.trim() ? " has-draft" : ""}${
              voice.phase === "opening" || voice.phase === "live" || voice.phase === "closing" ? " is-recording" : ""
            }`}
            onSubmit={submit}
            aria-busy={sending}
          >
            {/* Recording takes the field's place: bin, the capsule, send. */}
            <VoiceStrip voice={voice} />
            <button
              className="icon-btn compose-plus"
              type="button"
              aria-label="Attach"
              title="Attach"
              aria-haspopup="menu"
              aria-expanded={attachMenu !== null}
              disabled={!canSend}
              onClick={(event) => {
                const trigger = event.currentTarget;
                const box = trigger.getBoundingClientRect();
                setAttachMenu((open) => (open ? null : { anchor: { x: box.left, y: box.top }, trigger }));
              }}
            >
              <Plus size={20} />
            </button>
            <button
              className="icon-btn compose-wide"
              type="button"
              aria-label="Attach a file"
              title="Attach a file"
              disabled={!canSend}
              onClick={() => filePicker.current?.click()}
            >
              <Paperclip size={18} />
            </button>
            <button
              className="icon-btn compose-wide"
              type="button"
              aria-label="Send photos or videos"
              title="Send photos or videos — or paste or drop them here"
              disabled={!canSend}
              onClick={() => photoPicker.current?.click()}
            >
              <Image size={18} />
            </button>
            <div className="compose-grow" ref={composeGrow} data-value={`${draft} `}>
              <textarea
                ref={field}
                className="compose-field"
                rows={1}
                placeholder={
                  !canSend ? "Unlock your keys to send" : replyTo ? (notes ? "Reply" : `Reply to ${peer.username}`) : "Message"
                }
                aria-label="Message"
                value={draft}
                onChange={(event) => onDraftChange(event.target.value)}
                onKeyDown={onKeyDown}
                onPaste={onPaste}
                enterKeyHint="send"
                disabled={!canSend}
              />
            </div>
            {/* Stays enabled while a recording is open (aria-disabled only), so a
                held pointer keeps its capture until release. */}
            <button
              ref={voice.micRef}
              className="icon-btn compose-mic"
              type="button"
              aria-label="Record a voice message"
              title="Click or drag up to record"
              disabled={!canSend}
              aria-disabled={voice.phase !== "idle" || undefined}
              {...voice.micHandlers}
            >
              <Mic size={18} />
            </button>
            <button className="send" type="submit" aria-label="Send" disabled={!canSend || !draft.trim()}>
              <Send size={16} />
            </button>
          </form>
          <input
            ref={photoPicker}
            type="file"
            accept={MEDIA_ACCEPT}
            multiple
            hidden
            onChange={(event) => {
              attach(Array.from(event.target.files ?? []));
              event.target.value = "";
            }}
          />
          {/* Files go out as they are; photos and videos this browser can show go as photos and videos. */}
          <input
            ref={filePicker}
            type="file"
            accept={FILE_ACCEPT}
            multiple
            hidden
            onChange={(event) => {
              void attachPickedFiles(Array.from(event.target.files ?? []));
              event.target.value = "";
            }}
          />
          <VoiceDroplet voice={voice} />
        </div>
      </div>

      {dropping ? (
        <div className="drop-zone" aria-hidden="true">
          <div className="drop-card">
            <ImagePlus size={30} />
            <strong>Drop to send</strong>
            <span>Photos, videos and files are end-to-end encrypted</span>
          </div>
        </div>
      ) : null}

      {menu ? (
        <MessageMenu
          anchor={menu.anchor}
          actions={menuActions(menu.message, menu.selection, menu.link)}
          copyLabel={menu.selection ? "Copy selection" : undefined}
          settle={menu.settle}
          trigger={menu.trigger}
          returnFocus={menu.returnFocus}
          header={
            policy.allowsReactions && canReact(menu.message) ? (
              <ReactionPicker
                selected={
                  (messages.find((m) => m.id === menu.message.id) ?? menu.message).reactions?.find(
                    (r) => r.userId === myId.toLowerCase(),
                  )?.emojis ?? []
                }
                onPick={(emoji) => {
                  const target = messages.find((m) => m.id === menu.message.id) ?? menu.message;
                  // Out of the menu that is about to go: back to whatever opened it.
                  (menu.trigger ?? menu.returnFocus)?.focus({ preventScroll: true });
                  closeMenu();
                  onReact(target, emoji);
                }}
              />
            ) : undefined
          }
          onAction={runMenuAction}
          onClose={closeMenu}
        />
      ) : null}

      {attachMenu ? (
        <ContextMenu
          anchor={attachMenu.anchor}
          trigger={attachMenu.trigger}
          label="Attach"
          items={[
            { id: "media", label: "Photo or Video", Icon: Image },
            { id: "file", label: "File", Icon: Paperclip },
          ]}
          onSelect={(choice) => {
            setAttachMenu(null);
            if (choice === "file") filePicker.current?.click();
            else photoPicker.current?.click();
          }}
          onClose={() => setAttachMenu(null)}
        />
      ) : null}

      {notesMenu ? (
        <ContextMenu
          anchor={notesMenu.anchor}
          trigger={notesMenu.trigger}
          label={peer.username}
          items={[{ id: "deleteAll", label: "Delete All Notes", Icon: Trash2, danger: true }]}
          onSelect={() => {
            setNotesMenu(null);
            setConfirmDeleteAll(true);
          }}
          onClose={() => setNotesMenu(null)}
        />
      ) : null}

      {confirmDeleteAll ? (
        <DeleteAllNotesDialog
          onCancel={() => setConfirmDeleteAll(false)}
          onDelete={() => {
            setConfirmDeleteAll(false);
            onDeleteAllNotes?.();
          }}
        />
      ) : null}

      {fileWarning ? (
        <FileWarningDialog
          warning={fileWarning.warning}
          sender={peer.username}
          onCancel={() => setFileWarning(null)}
          onContinue={() => {
            const { run } = fileWarning;
            setFileWarning(null);
            run();
          }}
        />
      ) : null}

      {confirmDelete ? (
        <DeleteMessageDialog
          message={confirmDelete}
          peerName={peer.username}
          preview={copyableText(confirmDelete)}
          notes={!policy.allowsDeleteForEveryone}
          onCancel={() => setConfirmDelete(null)}
          onDelete={(scope) => {
            const message = confirmDelete;
            setConfirmDelete(null);
            onDelete(message, scope);
          }}
        />
      ) : null}

      <Suspense fallback={null}>
        {attaching ? (
          <LazyView onFailed={() => viewDidFail(closeAttach)}>
            <ImageComposer
              files={attaching}
              peerName={peer.username}
              onFilesChange={setAttaching}
              onClose={closeAttach}
              onSend={sendAttached}
            />
          </LazyView>
        ) : null}

        {attachingVideos ? (
          <LazyView onFailed={() => viewDidFail(closeVideoAttach)}>
            <VideoComposer
              files={attachingVideos}
              peerName={peer.username}
              onFilesChange={setAttachingVideos}
              onClose={closeVideoAttach}
              onSend={sendAttachedVideos}
            />
          </LazyView>
        ) : null}

        {attachingFiles ? (
          <LazyView onFailed={() => viewDidFail(closeFileAttach)}>
            <FileComposer
              files={attachingFiles}
              peerName={peer.username}
              onFilesChange={setAttachingFiles}
              onClose={closeFileAttach}
              onSend={sendAttachedFiles}
            />
          </LazyView>
        ) : null}

        {textViewing ? (
          <LazyView onFailed={() => viewDidFail(() => setTextViewing(null))}>
            <TextFileViewer
              name={textViewing.message.fileName || "file"}
              blob={textViewing.blob}
              onDownload={() => afterWarning(textViewing.message, () => saveFile(textViewing.message, textViewing.blob))}
              onClose={() => setTextViewing(null)}
            />
          </LazyView>
        ) : null}

        {pdfViewing ? (
          <LazyView onFailed={() => viewDidFail(() => setPdfViewing(null))}>
            <PdfViewer
              messageId={pdfViewing.message.id}
              name={pdfViewing.message.fileName || "file"}
              blob={pdfViewing.blob}
              onDownload={() => afterWarning(pdfViewing.message, () => saveFile(pdfViewing.message, pdfViewing.blob))}
              onOpenLink={openLink}
              onClose={() => setPdfViewing(null)}
            />
          </LazyView>
        ) : null}

        {viewing && !messages.some((m) => m.id === viewing && m.deleted) ? (
          <LazyView onFailed={() => viewDidFail(() => setViewing(null))}>
            <ImageViewer
              photos={photos}
              startId={viewing}
              peerName={peer.username}
              loadImage={onLoadImage}
              onClose={() => setViewing(null)}
            />
          </LazyView>
        ) : null}

        {watching && messages.some((m) => m.id === watching && !m.deleted) ? (
          <LazyView onFailed={() => viewDidFail(() => setWatching(null))}>
            <VideoViewer
              message={messages.find((m) => m.id === watching)!}
              peerName={peer.username}
              loadVideo={onLoadVideo}
              onClose={() => setWatching(null)}
            />
          </LazyView>
        ) : null}
      </Suspense>
    </section>
    </ChatPolicyContext.Provider>
  );
}
