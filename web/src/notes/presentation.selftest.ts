import { NOTES_EMPTY_LINE, notesListSubtitle } from "./presentation";

if (notesListSubtitle("") !== NOTES_EMPTY_LINE || NOTES_EMPTY_LINE !== "Personal notes, photos & files") {
  throw new Error("blank preview shows the empty line");
}
if (notesListSubtitle("Photo") !== "Photo") throw new Error("preview shown");
