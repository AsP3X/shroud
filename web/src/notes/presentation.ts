export const NOTES_TITLE = "Notes to me";
export const NOTES_SUBTITLE = "Only you · end-to-end encrypted";
export const NOTES_EMPTY_LINE = "Personal notes, photos & files";

/** The Notes row's subtitle in the chat list: the last preview, or the empty-state line. */
export function notesListSubtitle(preview: string): string {
  return preview.trim() === "" ? NOTES_EMPTY_LINE : preview;
}
