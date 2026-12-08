# Play-in-editor rules

Play runs the game inside the editor viewport as a **transaction**: Begin
captures the world (a `.zson` snapshot and its hash), and Stop restores it in
place through the same `zson.replace` the Open path uses, then verifies the
hash.

## What survives Stop

- **The pre-Play world, bit-exactly** (`stop: world restored bit-exactly` in the
  console when the hashes match; a mismatch is reported, not asserted).
- **The selection** taken before Play.
- **The dirty flag** as it was when Play began: playing does not make the
  document dirty.

## What Stop throws away

- Every world edit made during Play: inspector edits, gizmo drags, spawns and
  deletes, and anything a Lua behavior did.
- **The undo journal.** Its acts name entities of the played world, which the
  restore destroys; undoing one afterwards would edit a world those entities no
  longer exist in. Play is a transaction, not document history.
- Behavior instances: the restore kills them, `on_destroy` is dispatched, and
  the next Play re-attaches and re-runs `start`.

## Allowed while playing (and discarded on Stop)

Editing is not locked: inspecting, selecting, moving actors and changing
components all work, and all of it is thrown away when Stop restores the
snapshot. The rule is the same one a debugger follows: you may poke the running
program, you may not commit its mutations.

## Blocked while playing (`Stop` first)

| Action | Why |
|---|---|
| Saving the scene | The world on screen is the PLAYED one; saving would write gameplay mutations into the document. |
| Autosave | A recovery file must describe the world the user can come back to, never a played one. |
| Creating a prefab | It encodes the world into a file, same reason. |
| Opening / creating a scene | A play transaction owns the world; loading another one underneath it would restore Play's snapshot over the wrong document. |

Paused and stepped count as *playing* for every rule above.

## Crash during Play

The last autosave (of the editable world) or the scene on disk is what the next
boot recovers: a crash while playing never persists the played state as a
recovery file. If a newer `<scene>.autosave` exists, the editor reports it and
**File → Recover Autosave** / **Discard Autosave** decide what happens to it.
