# Using an external Lua editor

Ember's built-in code editor is the default, but the script workspace does not
own your files. Any editor can edit them: the engine treats the file on disk as
the source of truth and reloads clean documents when they change.

## Picking an editor

Set `EMBER_EDITOR` to the command you want, with arguments if needed:

```sh
export EMBER_EDITOR="code --wait"
# or
export EMBER_EDITOR="nvim"
```

The command is split into an explicit argv. It is **never** passed to a shell,
so paths with spaces and metacharacters stay literal.

## From the editor

Script workspace → **Open in External Editor** (or the File menu entry) launches
the configured command on the active document. When you save in that editor and
return to Ember:

- a **clean** tab reloads from disk automatically on the next frame;
- a **dirty** tab is never overwritten. Ember logs one warning and waits for you
  to save or revert inside Ember.

The tab's `*` marker is therefore the single source of truth about which copy
wins.

## The `ember-bridge` CLI

`zig build bridge` installs `zig-out/bin/ember-bridge`:

```sh
ember-bridge open scripts/player.lua           # same spawn path as the menu
ember-bridge diagnostics                        # print the exported diagnostics JSON
ember-bridge watch scripts/player.lua --command ./reload.sh
```

`diagnostics` reads `.ember/diagnostics.json`, which the in-engine editor writes
after each parse. A VS Code or Neovim integration can poll that file to show
Ember's Lua errors next to the source without running a second parser.

`watch` polls only the file's mtime and runs the given argv (no shell) when it
changes. It is a convenience for integrations that need a reload hook; the
editor itself does not need it — it already watches open documents.

## Why this is not an LSP server

The engine's editor module already ships a Lua parser, resolver, diagnostics,
completion, hover, outline, goto-definition and rename. Those are consumed
in-process by the ImGui editor. Exposing them over LSP is a separate milestone;
this bridge deliberately handles only the workflow that was missing — editing
the same file from outside and keeping both sides honest about who changed it.
