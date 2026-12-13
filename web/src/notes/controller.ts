import { ApiError } from "../api/client";
import type { IdentityMaterial } from "../crypto/identity";
import { loadPreview, replacePreview } from "../crypto/plaintextCache";
import { isUnsent, rewritePreview, type ChatMessage } from "../messaging";
import { isNotes, NOTES_KEY, serverPeer } from "./identity";
import {
  deleteAllNotes,
  deleteNote,
  markDeletedWhileSending,
  markNoteDeleted,
  refreshNotesPreview,
  unmarkNoteDeleted,
  wasDeletedWhileSending,
} from "./sync";

/**
 * What the Notes flows need from the app shell: its session, the thread on screen and the few
 * React setters and refs they change. Every member reads the shell's current state when called.
 */
export type NotesShellHost = {
  me: string;
  token: string;
  /** This account's identity keys, or null while they cannot be read. */
  material(): IdentityMaterial | null;
  /** True while Notes is the open thread. */
  notesOpen(): boolean;
  /** The open thread as it is on screen now. */
  thread(): ChatMessage[];
  setThread(apply: (list: ChatMessage[]) => ChatMessage[]): void;
  /** The shell's merge of two lists of one thread (dedupe by id, sorted, transcripts folded in). */
  merge(primary: ChatMessage[], extra: ChatMessage[]): ChatMessage[];
  /** Ends the reply being written when it quotes a message `gone` matches. */
  clearReplyTo(gone: (id: string) => boolean): void;
  /** Shows (or, with null, clears) the open thread's error line. */
  showError(text: string | null): void;
  /** The chat list re-reads its preview lines. */
  bumpPreview(): void;
  /** False once the shell has unmounted. */
  alive(): boolean;
  /** Forgets everything this tab kept of a message (bodies, media, failed-send state). */
  discard(messageId: string): void;
  /** The server id an optimistic bubble's send was accepted under, if it was. */
  confirmedId(localId: string): string | undefined;
  /** Marks an optimistic bubble as removed, so its send does not put it back. */
  dropSend(localId: string): void;
  /** Takes that mark away; true when there was one. */
  undropSend(localId: string): boolean;
  /** The shell forgets the Notes chat: preview, epoch, history cursor (`forgetChat(NOTES_KEY)`). */
  forgetNotes(): void;
};

/** The Notes flows of the app shell, each given the host's current state when it runs. */
export type NotesShellController = ReturnType<typeof notesController>;

/** An API failure as the thread's error line. */
function errorText(err: unknown, fallback: string): string {
  return err instanceof ApiError ? err.message : fallback;
}

/**
 * The Notes paths the shell wires in: delete-while-sending, single and "Delete All" deletes,
 * deletes from another device, live notes and the Notes row's preview line. The shell keeps its
 * generic chat paths; for Notes it only calls these.
 */
export function notesController(host: NotesShellHost) {
  const notesPeer = serverPeer(NOTES_KEY, host.me);

  /**
   * A Notes page or poll dropped a note deleted here whose line it had just written
   * (`withoutDeletedNotes`): the line comes from the thread on screen instead. True when it did.
   */
  function healPreview(chatKey: string, thread: () => ChatMessage[]): boolean {
    if (!isNotes(chatKey) || loadPreview(host.me, notesPeer)) return false;
    const shown = thread();
    if (shown.length === 0) return false;
    rewritePreview(host.me, notesPeer, shown);
    return true;
  }

  /**
   * The Notes row's line quoted a note that is gone and Notes isn't open to say what is newest
   * now: read it from the server's newest note again.
   */
  function renewPreview(): void {
    replacePreview(host.me, notesPeer, null);
    host.bumpPreview();
    const material = host.material();
    if (!material) return;
    void refreshNotesPreview(host.token, host.me, material)
      .catch(() => undefined)
      .then(() => {
        if (host.alive()) host.bumpPreview();
      });
  }

  /** Takes notes off the open thread and rewrites the Notes line from what is left. */
  function dropFromThread(gone: (id: string) => boolean): void {
    const apply = (list: ChatMessage[]) => list.filter((m) => !gone(m.id));
    rewritePreview(host.me, notesPeer, apply(host.thread()));
    host.setThread(apply);
    host.clearReplyTo(gone);
    host.bumpPreview();
  }

  /**
   * A note deleted while it was sending has landed: its server copy is deleted for me (never for
   * everyone; Notes has no one else) and it is not shown. A failed delete puts it back. False
   * when the note was not deleted meanwhile, so the send shows it as usual.
   */
  async function consumeDeletedSend(localId: string, msg: ChatMessage): Promise<boolean> {
    if (!wasDeletedWhileSending(localId)) return false;
    host.undropSend(localId);
    host.discard(localId);
    // Before the request: a poll read before the delete commits must not bring it back.
    markNoteDeleted(msg.id);
    try {
      await deleteNote(host.token, msg.id, { pending: false });
    } catch (err) {
      unmarkNoteDeleted(msg.id);
      if (host.notesOpen()) {
        host.setThread((prev) => host.merge(prev.filter((m) => m.id !== localId), [msg]));
        host.showError(errorText(err, "Could not delete the message."));
      }
      host.bumpPreview();
      return true;
    }
    host.discard(msg.id);
    const key = msg.id.toLowerCase();
    if (host.notesOpen()) {
      dropFromThread((id) => id === localId || id.toLowerCase() === key);
    } else {
      renewPreview();
    }
    return true;
  }

  /**
   * A note deleted on another device of ours: it goes outright (no tombstone), with its local
   * copy. One this browser never held changes nothing: no tombstone, no refresh, no request.
   */
  function removeRemotely(messageId: string): void {
    const key = messageId.toLowerCase();
    const inThread = host.notesOpen() && host.thread().some((m) => m.id.toLowerCase() === key);
    const quoted = loadPreview(host.me, notesPeer)?.id?.toLowerCase() === key;
    // Idempotent: for an id never held there is nothing to forget.
    host.discard(messageId);
    if (inThread) {
      dropFromThread((id) => id.toLowerCase() === key);
    } else if (quoted) {
      renewPreview();
    }
  }

  /**
   * Deletes one note, on every device of ours. One still sending is marked, so the send deletes
   * its server copy when it lands (`consumeDeletedSend`); one already sent goes from the server
   * first, and a failed delete keeps it on screen with the error, as any failed delete does.
   */
  async function deleteOne(message: ChatMessage): Promise<void> {
    const serverId = host.confirmedId(message.id);
    const pending = !serverId && (message.pending === true || isUnsent(message));
    if (pending) {
      host.dropSend(message.id);
      markDeletedWhileSending(message.id);
    }
    if (!pending) markNoteDeleted(serverId ?? message.id);
    try {
      await deleteNote(host.token, serverId ?? message.id, { pending });
    } catch (err) {
      if (!pending) unmarkNoteDeleted(serverId ?? message.id);
      if (host.notesOpen()) host.showError(errorText(err, "Could not delete the message."));
      return;
    }
    host.discard(message.id);
    if (serverId) host.discard(serverId);
    const gone = new Set([message.id.toLowerCase(), serverId?.toLowerCase()]);
    if (host.notesOpen()) {
      host.showError(null);
      dropFromThread((id) => gone.has(id.toLowerCase()));
    } else {
      renewPreview();
    }
  }

  /**
   * "Delete All Notes": every note goes for me. Notes still sending count as deleted too, as on
   * iOS and Android: their send deletes its server copy when it lands. Bubbles that never reached
   * the server go with the rest.
   */
  async function deleteAll(): Promise<void> {
    try {
      await deleteAllNotes(host.token, host.me);
    } catch (err) {
      if (host.notesOpen()) host.showError(errorText(err, "Could not delete the notes."));
      return;
    }
    const unsent = host.notesOpen() ? host.thread().filter(isUnsent) : [];
    for (const m of unsent) {
      if (m.pending === true) {
        host.dropSend(m.id);
        // Accepted already, maybe after the delete above ran: its server copy is deleted on
        // its own (a note already gone answers 404, which changes nothing here).
        const serverId = host.confirmedId(m.id);
        if (serverId) {
          markNoteDeleted(serverId);
          void deleteNote(host.token, serverId, { pending: false }).catch(() => undefined);
        } else {
          markDeletedWhileSending(m.id);
        }
      }
      host.discard(m.id);
    }
    host.forgetNotes();
    if (host.notesOpen()) {
      host.setThread(() => []);
      host.clearReplyTo(() => true);
    }
    host.showError(null);
  }

  /**
   * A live note (another device of ours, or the echo of a send): merged into the open thread by
   * id, so one already there shows once. `droppedByClear` is the shell's check that Notes was
   * cleared while the event was loading; then nothing of it is shown.
   */
  function absorbLive(note: ChatMessage, droppedByClear: () => boolean): void {
    if (droppedByClear()) return;
    host.bumpPreview();
    if (host.notesOpen()) host.setThread((prev) => host.merge(prev, [note]));
  }

  return { healPreview, renewPreview, consumeDeletedSend, removeRemotely, deleteOne, deleteAll, absorbLive };
}
