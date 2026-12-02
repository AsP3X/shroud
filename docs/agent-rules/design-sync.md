# Keep the designs in sync with the UI

**Applies to:** any change that adds, changes or removes visible UI in `ios/`, `web/` or `android/`.

Every UI change — a new screen or component, a change to an existing one, or a removal — also
lands in the matching Quill file in the same piece of work:

| Code                 | Design file                |
| -------------------- | -------------------------- |
| `ios/`               | `design/iOS-App.quill`     |
| `ios/` (iPad layout) | `design/iPad-App.quill`    |
| `web/`               | `design/webclient.quill`   |
| `android/`           | `design/Android-App.quill` |

A change that touches both clients updates both files. Removed UI is removed from the design too,
not left behind as a stale frame.

- Use Quill for all design work, through its MCP tools; never read or write a design file
  directly. Pencil (Pen.app and the Pencil MCP tools) is prohibited.
- Open the file in Quill first, and read Quill's guide before the first edit.
- Where a platform has only a `.pen` file, open that in Quill and save: Quill writes a `.quill`
  file of the same name beside it. The `.pen` files are kept as they are and no longer updated.
- Reuse the file's existing components and variables, and match the code: same copy, spacing,
  colours and states (empty, loading, error) as the implementation.
- Edits live only in the running Quill app until they are saved. When the design work is done,
  confirm with Quill's state tool that the open document is the file you changed, then save it
  yourself with Quill's save tool. If saving fails, or Quill isn't available, say so and say
  plainly that the design change is not on disk; never claim it was saved, and don't fall back to
  Pencil.
- Before the first edit, check in Quill that the document has no unsaved changes: a save also
  writes other sessions' unsaved edits. After saving, check the changed frames with a Quill
  screenshot, since a `.quill` file has no readable diff.
- If a UI change deliberately skips the design (a pure bug fix with no visible difference, say),
  say so in the summary instead of silently leaving it out.
