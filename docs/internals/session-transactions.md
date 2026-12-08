# Editor-core transactions and dirty-state validation

**Source:** `src/engine/session/model.zig` (`Model`), `src/engine/session/undo.zig`
(`UndoStack.dropRedo`). Pure Zig, no UI, no window: the session layer owns the
rules between "a user clicked" and "the world changed" (`session/root.zig`).

## Why transactions exist

A prefab drop, a multi-actor paste or a retarget of a state machine is several
ECS edits but **one act**. Undoing them one at a time makes the user press
Ctrl+Z six times to get back to where they were. `Model` now has:

| API | Contract |
|---|---|
| `beginTransaction(label)` | Opens a multi-edit act; the label is copied, so a temporary UI string is safe. Nested calls fail with `TransactionOpen` rather than losing a label. |
| edit calls (`spawn`, `set`, `add`, `remove`, `despawn`) | Append a child edit to the transaction instead of the history/stack. Nothing is independently undoable yet. |
| `commitTransaction()` | Moves the children into ONE `.group` payload and records ONE stack act. An empty transaction records nothing. |
| `abortTransaction()` | Reverses children in reverse order, frees their payloads, and restores the previous dirty flag. No phantom act, no phantom "unsaved changes". |

Undo of a group forwards children in their original order on redo and in
**reverse order** on undo — removing a spawned entity before trying to set a
component on it would be a use-after-free of the edit, not a rollback.

## Dirty-state validation

`generation` counts world-changing acts, undos and redos. `markSaved()`
snapshots it. `validate()` returns a `Validation` with `history_len`,
`stack_len`, `cursor`, `stack_cursor`, `generation`, `saved_generation`,
`dirty` and `ok`, where `ok` requires all three invariants:

1. one payload per undo-stack act (`history_len == stack_len`);
2. one cursor (`cursor == stack_cursor`);
3. the dirty flag agrees with the changes since the last save
   (`dirty == (generation != saved_generation)`).

This is cheap enough for an editor to call after every command, and it is the
test hook for the desync class of bugs the module exists to prevent. It found
one immediately: before this change, forward edits (`spawn`/`set`/`add`/
`remove`) never set `dirty`, so a freshly edited scene never lit the save
button. `Model.push` now marks the document dirty for every recorded act.

`UndoStack.dropRedo()` is the named operation for the redo tail that `Model`
used to perform by reaching into the stack's act list; both halves of the
invariant now live where they belong.

## Verification

`zig build test` runs the transaction suite (one act for two edits, ordered
undo/redo, abort restores the world and the dirty flag, empty/nested
transactions rejected, desync detected) with no window or GPU.

## Graph reachability (session/graph.zig)

`Graph.reachable` used a fixed 512-entry stack and a LINEAR seen list, marking
nodes seen only when popped. A graph of 600 states — well within the 4096-node
ceiling — reported every state past 512 as unreachable, and a 600-edge fan-out
could overflow the walk stack and return `false` for a reachable target. The
walk now marks seen **on push**, uses a bitset and a 4096-entry stack, and two
regression tests cover the long chain and the wide fan-out. `Graph.validate`
no longer invents problems in a large but valid state machine.

## Measured at scale

`zig build bench` now measures a prefab-sized edit over a 2,000-actor scene:
a transaction with 2,000 component writes becomes ONE history act, and a full
undo+redo cycle (both directions really run) costs **p50 0.229 ms / p99 0.461 ms**
in ReleaseSafe against a 2 ms budget. The bench asserts `historyLen() == 1`
before and after the cycle, so a transaction that silently split into 2,000
acts fails the benchmark rather than reporting a fast but wrong number. The
other workflow — record the same batch and run `Model.validate()` on the
resulting document — is p50 **0.852 ms / p99 2.145 ms** against a 3 ms budget.
The benchmark uses a real freeing allocator for the model because the frame
arena cannot reclaim the per-edit payloads between samples.

