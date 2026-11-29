# Unsaved-changes guard

Source: `src/tools/editor/editor_state.zig`, `src/tools/editor/shell.zig`.

Three editor commands replace or discard the whole document: **New Scene**
(Ctrl+N), **Open Scene** (Ctrl+O) and **Quit**. Before this guard they ran
straight from the click and a scene with unsaved edits was silently lost. The
editor already tracks `dirty` and already has a guarantee pattern for closing a
dirty document tab; this guard applies the same rule to document-wide commands.

## Behaviour

When the document is clean, the commands run exactly as before. When `dirty`
is true, `requestNewScene`, `requestOpen` and `requestQuit` hold the command as
a fixed `ConfirmAction` tag and open an **Unsaved Changes** modal with three
choices:

| Choice | Effect |
| --- | --- |
| **Save & Continue** | Queues `save`; the held command runs on a later frame, only after the write succeeds. If saving fails, the scene is not replaced and the choice reopens with an error in the console. |
| **Don't Save** | Dispatches the held command on the next frame, never from inside the click. |
| **Cancel** | Discards the held command. The scene and its `dirty` marker are untouched. |

## Invariants

- No allocation inside the frame: the modal owns no buffers, only editor flags.
- No command runs before the user chooses. The regression test asserts the
  world is still alive after an unconfirmed New Scene and that `dirty` survives
  Cancel.
- A clean document still quits immediately — no pointless dialog.
- Quit is reached through `requestQuit()` everywhere; `should_quit` remains the
  single flag the frame loop reads to end the process.

`zig build test` covers the regression; `zig build` covers the modal's rendering
path through the editor executable.
