//! The editing document: the thing the UI drives, and the bridge between a click
//! and a change in the world.
//!
//! ## What this is for
//!
//! A UI has to ask for things: "put the selected actor here", "delete it", "give
//! it a collider". Each of those is an EDIT, and an edit that did not go through
//! the stack is an edit that cannot be undone. This module is where a request
//! becomes a command, the command becomes an act on the stack, and the act
//! becomes a change in the world — with the selection, the dirty flag and the
//! labels for the undo menu living with them, because a UI that reconstructs
//! those from a stack is a UI that has the rules in three places.
//!
//! ## The two families of world edit
//!
//! The ECS can encode a whole world canonically (`zson`) but not one entity, so
//! an edit either knows enough to reverse itself or it does not:
//!
//! - **By cell.** A spawn records the cells of the entity it created and reverses
//!   by removing it; a component write records the old bytes and reverses by
//!   putting them back; an add records which component to remove; a remove
//!   records the bytes a typed add will need. These carry a few dozen bytes and
//!   are the overwhelming majority of edits.
//! - **By snapshot.** A despawn reverses only from a whole-world document,
//!   because what it destroyed was a row and its columns, its place in a
//!   hierarchy, and a scene id something else may point at. That is the honest
//!   price of an ECS that has no single-entity encoder, and worth naming: it is
//!   why a delete costs more than a drag.
//!
//! ## Coalescing
//!
//! Dragging a slider is one act, not one per pixel. A value edit carries a key
//! (the entity and the component it touched) and the act sharing it keeps its
//! FIRST old value — what an undo returns to — and takes the LAST new value —
//! what a redo writes. Both halves matter: keeping the last old value would make
//! undo return to the previous frame instead of to before the drag.
//!
//! ## Ownership
//!
//! The model takes the world and gives out its address, which never changes: a
//! structural edit swaps what the address HOLDS, like `play.Session` does, because
//! a view that cached the pointer must not have to invalidate it. And every payload
//! the model owns is freed with it, which the allocation-failure tests assert.

const std = @import("std");
const ecs = @import("ecs");
const zson = ecs.zson;
const components = ecs.components;
const math3d = @import("core").math3d;
const undo_mod = @import("undo.zig");
const scene_validation = @import("scene_validation.zig");

const World = ecs.World;
const Entity = components.Entity;
const UndoStack = undo_mod.UndoStack(Model);

pub const Error = error{
    OutOfMemory,
    /// A second `beginTransaction` nested inside the first: nesting would make
    /// two labels claim the same single act and silently lose one of them.
    TransactionOpen,
    /// `commitTransaction`/`abortTransaction` without a matching `begin`.
    NoTransaction,
} || undo_mod.Error;

/// Acts past this and the history is reset wholesale. A simple bound, and a
/// documented one: 4096 is deeper than any editing session reads, and the cost
/// is that the oldest act is gone rather than trimmed byte by byte.
const max_acts = 4096;

const Kind = enum { spawn, despawn, set, add, remove, group };

/// One component's bytes, as they were.
const Cell = struct {
    id: components.ComponentId,
    bytes: []u8,
};

/// One act's reversibility data. `cells` are the cells of the entity as the act
/// left it; `old`/`new` are component bytes for a write; `snapshot` is a
/// whole-world document for a despawn. Each is owned by the model and freed with
/// the act.
const Edit = struct {
    kind: Kind,
    entity: Entity,
    component: components.ComponentId = 0,
    /// The archetype and scene id the entity was in, so a redo rebuilds the same
    /// row rather than a similar one.
    arch: u32 = 0,
    scene: components.SceneId = 0,
    cells: []Cell = &.{},
    old: []u8 = &.{},
    new: []u8 = &.{},
    snapshot: []u8 = &.{},
    /// The inverse of an `add` and the redo of a `remove` are typed, because the
    /// ECS has no untyped add or remove.
    remove_fn: ?*const fn (*World, Entity) bool = null,
    add_fn: ?*const fn (*World, Entity, []const u8) bool = null,
    label: []const u8 = "",
    /// Only group labels are owned (the caller supplies a runtime string);
    /// the built-in labels are static and must not be freed.
    label_owned: bool = false,
    /// A transaction's child edits, reversed/forwarded as one act. A slice of
    /// `Edit` is legal here: it is a POINTER to heap data, not a field stored
    /// in an ECS column — this payload never enters the archetype.
    children: []Edit = &.{},
    key_buf: [24]u8 = @as([24]u8, @splat(0)),
    key_len: u8 = 0,

    fn key(e: *const Edit) []const u8 {
        return e.key_buf[0..e.key_len];
    }
};

pub const Model = struct {
    allocator: std.mem.Allocator,
    /// False for a MODEL attached to a world owned by the runtime: deinit must
    /// free only the edit payloads, not the world somebody else owns.
    owns_world: bool = true,
    /// The one world the model, the UI and the runtime read. The address is
    /// stable for the session's life: a structural edit changes what it HOLDS,
    /// which is why nothing downstream may keep a component pointer across an
    /// edit.
    cell: *World,
    stack: UndoStack = .{},
    /// One entry per act, in the same order the stack holds them, so index `i`
    /// of one is index `i` of the other.
    history: std.ArrayListUnmanaged(Edit) = .empty,
    at: usize = 0,
    selection: std.ArrayListUnmanaged(Entity) = .empty,
    dirty: bool = false,
    /// Bookkeeping for a multi-edit act. Child edits are kept OUT of `history`
    /// until commit, so a transaction that is aborted never touches the undo
    /// stack at all — the world goes back without leaving a phantom act.
    transaction_open: bool = false,
    transaction_label: ?[]u8 = null,
    transaction_dirty_before: bool = false,
    transaction_children: std.ArrayListUnmanaged(Edit) = .empty,
    /// Monotonic counter of world-changing acts/undos/redos. `markSaved`
    /// snapshots it, which lets `validate` CHECK the dirty flag instead of
    /// trusting it: a flag that disagrees with the history is a save that
    /// either loses edits or lies about unsaved ones.
    generation: u64 = 0,
    saved_generation: u64 = 0,

    /// Takes ownership of the world. The caller must not deinit it afterwards.
    pub fn init(allocator: std.mem.Allocator, world_in: World) !Model {
        const cell = try allocator.create(World);
        cell.* = world_in;
        return Model{ .allocator = allocator, .cell = cell };
    }

    /// Attaches an edit history to an EXISTING world the caller owns. Used by
    /// the runtime when it wants editor-style undo on the live gameplay world.
    pub fn initBorrowed(allocator: std.mem.Allocator, world_ref: *World) Model {
        return .{ .allocator = allocator, .cell = world_ref, .owns_world = false };
    }

    pub fn deinit(self: *Model) void {
        for (self.transaction_children.items) |*edit| freeEdit(self.allocator, edit);
        self.transaction_children.deinit(self.allocator);
        if (self.transaction_label) |label| self.allocator.free(label);
        for (self.history.items) |*edit| freeEdit(self.allocator, edit);
        self.history.deinit(self.allocator);
        self.selection.deinit(self.allocator);
        self.stack.deinit(self.allocator);
        if (self.owns_world) {
            self.cell.deinit();
            self.allocator.destroy(self.cell);
        }
        self.* = undefined;
    }

    pub fn world(self: *const Model) *World {
        return self.cell;
    }

    pub fn entityCount(self: *const Model) usize {
        return self.cell.entityCount();
    }

    // ── Undo / redo ────────────────────────────────────────────────────────

    pub fn canUndo(self: *const Model) bool {
        return self.stack.canUndo();
    }

    pub fn canRedo(self: *const Model) bool {
        return self.stack.canRedo();
    }

    pub fn undoDepth(self: *const Model) usize {
        return self.stack.depth();
    }

    /// The label of the act undo would reverse, for the menu: "Undo set".
    pub fn undoLabel(self: *const Model) ?[]const u8 {
        return self.stack.undoLabel();
    }

    pub fn redoLabel(self: *const Model) ?[]const u8 {
        return self.stack.redoLabel();
    }

    /// The labels of recorded acts, for the editor's History panel. Index `i`
    /// is the state AFTER act `i` was applied; `undoDepth()` is the cursor.
    pub fn historyLen(self: *const Model) usize {
        return self.stack.acts.items.len;
    }

    pub fn historyLabel(self: *const Model, index: usize) []const u8 {
        if (index >= self.stack.acts.items.len) return "";
        return self.stack.acts.items[index].label;
    }

    /// Reverse acts until the cursor sits at `target`. Used by the History
    /// panel's "revert to here"; every intermediate act really runs.
    pub fn revertTo(self: *Model, target: usize) usize {
        // Going straight to `UndoStack.undoTo` skips Model's own bookkeeping:
        // `at`, `dirty` and selection pruning. The next Ctrl+Z would then read
        // a different payload than the row the History panel had highlighted.
        const t = @min(target, self.stack.acts.items.len);
        while (self.at > t) {
            if (self.undo() == null) break;
        }
        return self.at;
    }

    /// Move the undo cursor FORWARD to `target`, re-applying acts. The History
    /// panel uses this for rows that are currently undone.
    pub fn redoTo(self: *Model, target: usize) usize {
        const t = @min(target, self.stack.acts.items.len);
        while (self.at < t) {
            if (self.redo() == null) break;
        }
        return self.at;
    }

    pub fn undo(self: *Model) ?[]const u8 {
        if (!self.canUndo()) return null;
        // The index moves BEFORE the stack runs the revert, because the revert
        // reads the payload at the new index.
        self.at -= 1;
        const label = self.stack.undo() orelse {
            self.at += 1;
            return null;
        };
        self.dirty = true;
        self.generation += 1;
        // An undo can retire a handle (a despawned spawn is gone, and
        // the ECS never resurrects a generation), so the selection is
        // pruned to what is still alive rather than left holding a
        // handle that names nothing.
        self.pruneSelection();
        return label;
    }

    pub fn redo(self: *Model) ?[]const u8 {
        if (!self.canRedo()) return null;
        // Same, the other way round: the redo reads the payload at at - 1.
        self.at += 1;
        const label = self.stack.redo() orelse {
            self.at -= 1;
            return null;
        };
        self.dirty = true;
        self.generation += 1;
        self.pruneSelection();
        return label;
    }

    pub fn clearHistory(self: *Model) void {
        for (self.history.items) |*edit| freeEdit(self.allocator, edit);
        self.history.clearRetainingCapacity();
        self.at = 0;
        self.stack.clear(self.allocator);
    }

    // ── Transactions and dirty-state validation ───────────────────────────

    // ── Document I/O (editor tooling) ──────────────────────────────────────

    /// Writes the CURRENT world as a canonical `.zson` document. A successful
    /// save marks the document clean: the generation counter and `dirty` move
    /// together, so `validate()` still has something to check.
    pub fn saveDocument(self: *Model, allocator: std.mem.Allocator, path: []const u8) !void {
        const text = try ecs.zson.encodeToString(self.cell, allocator);
        defer allocator.free(text);
        const io = std.Io.Threaded.global_single_threaded.io();
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = text });
        self.markSaved();
    }

    /// Replaces the world's contents from a saved document IN PLACE (same cell
    /// address, same pointer cached by views) and forgets the edit history.
    /// Loading a scene is not an act: there is nothing to undo back to.
    pub fn loadDocument(self: *Model, allocator: std.mem.Allocator, path: []const u8) !void {
        const io = std.Io.Threaded.global_single_threaded.io();
        const text = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024));
        defer allocator.free(text);
        try ecs.zson.replace(self.cell, text);
        self.clearHistory();
        self.markSaved();
        self.pruneSelection();
    }

    /// Opens a multi-edit act: every `spawn`/`set`/`add`/`remove`/`despawn`
    /// until `commitTransaction` becomes ONE undo entry with this label. A
    /// prefab drop that creates six entities must cost one Ctrl+Z, not six.
    /// The label is copied, so a UI may pass a temporary string.
    pub fn beginTransaction(self: *Model, label: []const u8) !void {
        if (self.transaction_open) return error.TransactionOpen;
        const owned = try self.allocator.dupe(u8, label);
        errdefer self.allocator.free(owned);
        self.transaction_label = owned;
        self.transaction_dirty_before = self.dirty;
        self.transaction_children.clearRetainingCapacity();
        self.transaction_open = true;
    }

    /// Closes the transaction as one act. With no edits in between this is a
    /// no-op (an empty drag must not leave an empty row in the History panel).
    pub fn commitTransaction(self: *Model) !void {
        if (!self.transaction_open) return error.NoTransaction;
        self.transaction_open = false;
        const label = self.transaction_label orelse return error.NoTransaction;
        self.transaction_label = null;
        if (self.transaction_children.items.len == 0) {
            self.allocator.free(label);
            return;
        }
        const children = try self.transaction_children.toOwnedSlice(self.allocator);
        errdefer {
            for (children) |*child| freeEdit(self.allocator, child);
            self.allocator.free(children);
        }
        try self.push(.{
            .kind = .group,
            .entity = Entity.invalid,
            .label = label,
            .label_owned = true,
            .children = children,
        });
        // `push` owns the label now; on failure the errdefer frees it with
        // the children.
    }

    /// Rolls the transaction back WITHOUT recording an act. This is what an
    /// editor does when a validation fails halfway through a multi-step edit:
    /// the world must end where it started and the History panel must not
    /// claim anything happened. The dirty flag is restored to its old value
    /// as well — a reverted edit is not an unsaved edit.
    pub fn abortTransaction(self: *Model) void {
        if (!self.transaction_open) return;
        self.transaction_open = false;
        var i = self.transaction_children.items.len;
        while (i > 0) {
            i -= 1;
            self.runInverse(&self.transaction_children.items[i]) catch {};
        }
        for (self.transaction_children.items) |*edit| freeEdit(self.allocator, edit);
        self.transaction_children.deinit(self.allocator);
        self.transaction_children = .empty;
        if (self.transaction_label) |label| self.allocator.free(label);
        self.transaction_label = null;
        self.dirty = self.transaction_dirty_before;
        self.pruneSelection();
    }

    /// True when the world changed since the last `markSaved`.
    pub fn isDirty(self: *const Model) bool {
        return self.dirty;
    }

    /// Called after a successful save. The generation snapshot is what makes
    /// `validate` able to catch a stale dirty flag.
    pub fn markSaved(self: *Model) void {
        self.saved_generation = self.generation;
        self.dirty = false;
    }

    /// The result of `validate`, with the numbers a diagnostic needs.
    pub const Validation = struct {
        ok: bool,
        history_len: usize,
        stack_len: usize,
        cursor: usize,
        stack_cursor: usize,
        generation: u64,
        saved_generation: u64,
        dirty: bool,
    };

    /// Checks the invariants the History panel relies on: one payload per
    /// stack act, one cursor, and a dirty flag that agrees with the changes
    /// since the last save. Cheap enough to call after every command (and it
    /// is a test hook for the desync class of bugs this module exists to
    /// prevent). No UI involved — a caller can assert on `ok`.
    /// Scene-data validation: broken cameras, lights or 3D bodies are reported
    /// BEFORE Play/export instead of becoming an invisible frame. Static, no
    /// allocation, caller-owned output.
    pub fn validateScene(self: *const Model, out: []scene_validation.Problem) []scene_validation.Problem {
        return scene_validation.validate(self.cell, out);
    }

    pub fn validate(self: *const Model) Validation {
        var out = Validation{
            .ok = false,
            .history_len = self.history.items.len,
            .stack_len = self.stack.acts.items.len,
            .cursor = self.at,
            .stack_cursor = self.stack.depth(),
            .generation = self.generation,
            .saved_generation = self.saved_generation,
            .dirty = self.dirty,
        };
        out.ok = out.history_len == out.stack_len and out.cursor == out.stack_cursor and
            out.dirty == (out.generation != out.saved_generation);
        return out;
    }

    // ── Selection ──────────────────────────────────────────────────────────

    pub fn selected(self: *const Model) []const Entity {
        return self.selection.items;
    }

    pub fn select(self: *Model, entity: Entity) !void {
        self.selection.clearRetainingCapacity();
        try self.selection.append(self.allocator, entity);
    }

    pub fn addSelection(self: *Model, entity: Entity) !void {
        for (self.selection.items) |e| {
            // A despawn/respawn reuses the slot with a NEW generation. Matching
            // on index alone silently dropped a Ctrl+click on the new entity.
            if (e.index == entity.index and e.generation == entity.generation) return;
        }
        try self.selection.append(self.allocator, entity);
    }

    /// Replaces the whole selection with a list — the drag-select marquee.
    ///
    /// It REPLACES rather than merges, because a marquee is a statement about
    /// what is selected, not an addition to what was. The handles are checked
    /// for liveness first: a marquee that caught an entity which died in the
    /// same frame would leave a dead handle in the selection, and a dead
    /// handle in the selection is an entity nothing can act on.
    pub fn setSelection(self: *Model, entities: []const Entity) !void {
        self.selection.clearRetainingCapacity();
        for (entities) |e| {
            if (!self.cell.isAlive(e)) continue;
            var already = false;
            for (self.selection.items) |s| {
                if (s.index == e.index and s.generation == e.generation) {
                    already = true;
                    break;
                }
            }
            if (already) continue;
            try self.selection.append(self.allocator, e);
        }
    }

    /// Drops dead handles from the selection. Called after every undo
    /// and redo, because those are the only moments a handle can die
    /// without the editor asking for it.
    fn pruneSelection(self: *Model) void {
        var i: usize = 0;
        while (i < self.selection.items.len) {
            if (!self.cell.isAlive(self.selection.items[i])) {
                _ = self.selection.orderedRemove(i);
                continue;
            }
            i += 1;
        }
    }

    pub fn clearSelection(self: *Model) void {
        self.selection.clearRetainingCapacity();
    }

    // ── World edits, each one act ──────────────────────────────────────────

    /// Creates an entity from the values given, and returns its handle — which
    /// is why it is applied before the act is recorded: the caller wants the
    /// handle (to select it, to focus the viewport) and a command cannot hand one
    /// back from inside a push.
    pub fn spawn(self: *Model, values: anytype) !Entity {
        const e = try self.cell.spawn(values);
        try self.push(.{
            .kind = .spawn,
            .entity = e,
            .arch = self.cell.archIndexOf(e) orelse 0,
            .scene = self.cell.sceneIdOf(e),
            .cells = try self.captureCells(e),
            .label = "spawn",
        });
        return e;
    }

    /// Editor-core prefab hook: creates a 3D node through the SAME act path as
    /// every other edit. The component set is fixed, so a prefab drop is one
    /// undo entry and the `.zson` name is the registered `Transform3D`.
    pub fn spawn3D(self: *Model, position: math3d.Vec3, name: []const u8) !Entity {
        return self.spawn(.{
            components.Name.init(name),
            components.Transform3D{ .position = position },
            components.Motion3D{},
        });
    }

    /// The camera variant: a scene that declares a `Camera3D` component opts
    /// the runtime into its 3D scene path (see runtime's Camera3DDriver).
    pub fn spawnCamera3D(self: *Model, position: math3d.Vec3, name: []const u8, camera: components.Camera3D) !Entity {
        return self.spawn(.{
            components.Name.init(name),
            components.Transform3D{ .position = position },
            camera,
            components.Motion3D{},
        });
    }

    /// Journals a row an EDITOR made outside the model's typed API — a prefab
    /// instantiation lands rows through `zson.instantiate`, which creates
    /// archetypes the typed spawn cannot spell — as a spawn act. Undo despawns
    /// the row; redo rebuilds it from the captured cells, exactly like `spawn`'s
    /// own payload. The row must already exist and hold its final components:
    /// the cells are captured as they are NOW, so anything that changes them
    /// afterwards (a name uniquification, say) has to happen BEFORE the
    /// journaling, or the redo replays the older bytes.
    pub fn journalSpawn(self: *Model, entity: Entity, label: []const u8) !void {
        if (!self.cell.isAlive(entity)) return error.NoSuchEntity;
        try self.push(.{
            .kind = .spawn,
            .entity = entity,
            .arch = self.cell.archIndexOf(entity) orelse 0,
            .scene = self.cell.sceneIdOf(entity),
            .cells = try self.captureCells(entity),
            .label = label,
        });
    }

    /// Destroys an entity. One act, and the expensive kind: the payload is a
    /// whole-world document, because what is destroyed may be a row another
    /// entity's parent field points at.
    pub fn despawn(self: *Model, entity: Entity) !void {
        const snapshot = try zson.encodeToString(self.cell, self.allocator);
        if (!self.cell.despawn(entity)) return error.NoSuchEntity;
        try self.push(.{ .kind = .despawn, .entity = entity, .snapshot = snapshot, .label = "despawn" });
    }

    /// Writes a component. One act, coalescing on the pair (entity, component):
    /// a drag is one act, and undo returns to before the drag.
    pub fn set(self: *Model, comptime T: type, entity: Entity, value: T) !void {
        const ptr = self.cell.get(entity, T) orelse return error.NoSuchComponent;
        const old = try self.allocator.dupe(u8, std.mem.asBytes(ptr));
        errdefer self.allocator.free(old);
        const new = try self.allocator.dupe(u8, std.mem.asBytes(&value));
        errdefer self.allocator.free(new);

        var edit = Edit{
            .kind = .set,
            .entity = entity,
            .component = components.componentId(T),
            .old = old,
            .new = new,
            .label = "set",
        };
        edit.key_len = @intCast((std.fmt.bufPrint(&edit.key_buf, "s.{d}.{d}", .{ entity.index, edit.component }) catch return error.BadKey).len);
        ptr.* = value;
        try self.push(edit);
    }

    /// Adds a component. One act; undoing removes exactly that
    /// component, and redoing adds it back with the value it was
    /// given — so the act carries those bytes too.
    pub fn add(self: *Model, entity: Entity, value: anytype) !void {
        const T = @TypeOf(value);
        try self.cell.add(entity, value);
        const new = try self.allocator.dupe(u8, std.mem.asBytes(&value));
        errdefer self.allocator.free(new);
        try self.push(.{
            .kind = .add,
            .entity = entity,
            .component = components.componentId(T),
            .new = new,
            .remove_fn = removeByType(T),
            .add_fn = addBytesByType(T),
            .label = "add",
        });
    }

    /// Removes a component, remembering its bytes. One act; undoing adds it back
    /// with the value it had a moment ago.
    pub fn remove(self: *Model, comptime T: type, entity: Entity) !void {
        const ptr = self.cell.get(entity, T) orelse return error.NoSuchComponent;
        const old = try self.allocator.dupe(u8, std.mem.asBytes(ptr));
        errdefer self.allocator.free(old);
        if (!self.cell.remove(entity, T)) return error.NoSuchComponent;
        try self.push(.{
            .kind = .remove,
            .entity = entity,
            .component = components.componentId(T),
            .old = old,
            .add_fn = addBytesByType(T),
            .label = "remove",
        });
    }

    // ── The stack's entry points ───────────────────────────────────────────

    /// Applies the act at `at`, which `push` has already advanced past.
    fn applyForward(self: *Model) Error!void {
        if (self.at == 0 or self.at > self.history.items.len) return;
        const edit = &self.history.items[self.at - 1];
        self.runForward(edit) catch return;
    }

    /// Reverses the act at `at`, which `undo` has already moved below.
    fn applyInverse(self: *Model) Error!void {
        if (self.at >= self.history.items.len) return;
        const edit = &self.history.items[self.at];
        self.runInverse(edit) catch return;
    }

    fn runForward(self: *Model, edit: *Edit) Error!void {
        switch (edit.kind) {
            .group => for (edit.children) |*child| try self.runForward(child),
            .spawn => try self.rebuildEntity(edit),
            .despawn => {
                if (self.cell.despawn(edit.entity)) {}
            },
            .set => try self.writeComponent(edit.entity, edit.component, edit.new),
            // Redo of an add puts the component back; redo of a remove
            // takes it away again. The two directions are mirrored in
            // runInverse, and getting one backwards is an act that
            // "undoes" itself in one step.
            .add => if (edit.add_fn) |f| {
                _ = f(self.cell, edit.entity, edit.new);
            },
            .remove => if (edit.remove_fn) |f| {
                _ = f(self.cell, edit.entity);
            },
        }
    }

    fn runInverse(self: *Model, edit: *Edit) Error!void {
        switch (edit.kind) {
            .group => {
                // Reverse order: undoing a spawn-then-set must remove the SET
                // before the entity it touched disappears.
                var i = edit.children.len;
                while (i > 0) {
                    i -= 1;
                    try self.runInverse(&edit.children[i]);
                }
            },
            .spawn => _ = self.cell.despawn(edit.entity),
            .despawn => try self.restoreSnapshot(edit.snapshot),
            .set => try self.writeComponent(edit.entity, edit.component, edit.old),
            .add => if (edit.remove_fn) |f| {
                _ = f(self.cell, edit.entity);
            },
            .remove => if (edit.add_fn) |f| {
                _ = f(self.cell, edit.entity, edit.old);
            },
        }
    }

    fn writeComponent(self: *Model, entity: Entity, component: components.ComponentId, bytes: []u8) Error!void {
        const cell = self.cell.getById(entity, component) orelse return;
        if (cell.len < bytes.len) return;
        @memcpy(cell[0..bytes.len], bytes);
        self.dirty = true;
    }

    /// Rebuilds an entity the way the payload left it: the same archetype, the
    /// same scene id, the same cells. Recreating the ROW rather than the value
    /// is what makes a redo land in the same archetype and the same slot.
    fn rebuildEntity(self: *Model, edit: *Edit) Error!void {
        const row = try self.cell.createRow(edit.arch, edit.scene);
        // A redo creates a NEW handle (swap-remove/recycled slot). The payload
        // MUST follow it: keeping the original handle made the NEXT undo
        // despawn a corpse while the rebuilt actor stayed alive. Ten
        // undo/redo cycles then left ten copies in the world — visible on a
        // real device as 78 bodies where 2 were expected.
        edit.entity = row.entity;
        const arch = self.cell.archetypeAt(edit.arch);
        for (edit.cells) |cell| {
            const col = arch.findColumn(cell.id) orelse continue;
            const dst = arch.columnBytes(col, row.row);
            @memcpy(dst[0..@min(dst.len, cell.bytes.len)], cell.bytes);
        }
        self.dirty = true;
    }

    /// Rebuilds the world from a document, swapping the contents of the cell so
    /// the address — the one every view has cached — keeps its meaning.
    fn restoreSnapshot(self: *Model, text: []u8) Error!void {
        if (text.len == 0) return;
        const restored = try self.allocator.create(World);
        errdefer self.allocator.destroy(restored);
        restored.* = zson.decode(self.allocator, text) catch return error.OutOfMemory;
        var old: World = self.cell.*;
        self.cell.* = restored.*;
        old.deinit();
        self.allocator.destroy(restored);
        self.dirty = true;
        // The world's CONTENTS are new, so everything wired to the old ones
        // has to be re-established: the signal queue's capacity, the
        // subscriptions, the entity slots. The hooks are the mechanism, and
        // this is the call that runs them.
        self.cell.notifyReloaded();
    }

    /// The cells of an entity, captured as they are now: what a redo has to land
    /// on. Component bytes, not component types, because a payload cannot hold a
    /// type and this one has to survive an undo and a redo.
    fn captureCells(self: *Model, entity: Entity) ![]Cell {
        const arch_index = self.cell.archIndexOf(entity) orelse return &.{};
        const arch = self.cell.archetypeAt(arch_index);
        const row = self.cell.rowOf(entity);
        var cells: std.ArrayListUnmanaged(Cell) = .empty;
        errdefer cells.deinit(self.allocator);
        for (arch.ids) |id| {
            const col = arch.findColumn(id) orelse continue;
            const bytes = try self.allocator.dupe(u8, arch.columnBytes(col, row));
            try cells.append(self.allocator, .{ .id = id, .bytes = bytes });
        }
        return cells.toOwnedSlice(self.allocator);
    }

    // ── Recording ─────────────────────────────────────────────────────────

    /// Records an already-applied edit as one act, keeping the payload list and
    /// the stack in index lockstep.
    fn push(self: *Model, edit: Edit) Error!void {
        if (self.transaction_open) {
            // No stack act until commit: the transaction is one act, and a
            // `pushApplied` per child would make each child independently
            // undoable — exactly what a transaction exists to prevent.
            try self.transaction_children.append(self.allocator, edit);
            self.dirty = true;
            return;
        }
        if (self.history.items.len >= max_acts) self.clearHistory();

        // A new act discards the payloads of a redo that is about to stop
        // existing.
        for (self.history.items[self.at..]) |*stale| freeEdit(self.allocator, stale);
        self.history.shrinkRetainingCapacity(self.at);
        self.stack.dropRedo();

        try self.history.append(self.allocator, edit);
        self.at += 1;
        try self.stack.pushApplied(self.allocator, .{
            .label = edit.label,
            .ctx = self,
            .applyFn = modelApplyForward,
            .revertFn = modelApplyInverse,
            .coalesceFn = modelCoalesceKey,
        });

        // A recorded act is a change to the document. Before this, only undo
        // and redo set `dirty`, so a fresh spawn/set/add/remove NEVER lit the
        // save button — `validate` caught the desync immediately.
        self.dirty = true;
        self.generation += 1;
        // The stack merged this act into the previous one. The payload it
        // kept is the one BEFORE this entry — its `old` bytes are what an
        // undo returns to, so they stay; only `new` moves over, because a
        // redo writes what the run ENDED as.
        if (self.stack.depth() < self.history.items.len) {
            const extra_i = self.history.items.len - 1;
            const kept = extra_i - 1;
            var extra = self.history.items[extra_i];
            // The kept act's `new` is superseded: only the LAST
            // value of the run is worth keeping, and every value
            // before it is garbage the moment a newer one lands.
            self.allocator.free(self.history.items[kept].new);
            self.history.items[kept].new = extra.new;
            extra.new = &.{};
            freeEdit(self.allocator, &extra);
            self.history.shrinkRetainingCapacity(extra_i);
            // The act count moves with the payload: `at`, the payload
            // list and the stack all agree on how many acts exist,
            // and an undo reads the payload at the index the stack
            // is standing on.
            self.at -= 1;
        }
    }

    /// The coalescing key of the act last pushed — the key the next one merges
    /// with. Null for everything but a value edit.
    fn coalesceKey(self: *Model) ?[]const u8 {
        if (self.at == 0 or self.at > self.history.items.len) return null;
        const top = self.history.items[self.at - 1];
        if (top.key_len == 0) return null;
        return top.key();
    }
};

/// The stack's apply and revert are at file scope: the stack stores `*Model`,
/// and a pointer to a method on it would need a `**Model` to go through `self`.
fn modelApplyForward(self: *Model) undo_mod.Error!void {
    // `applyForward` can only fail on allocation (a world snapshot rebuild).
    // Transaction errors are raised by begin/commit, never by an act replay.
    Model.applyForward(self) catch return error.OutOfMemory;
}

fn modelApplyInverse(self: *Model) undo_mod.Error!void {
    Model.applyInverse(self) catch return error.OutOfMemory;
}

/// The stack's coalesce key, at file scope for the same reason as the two above.
fn modelCoalesceKey(self: *Model) ?[]const u8 {
    return Model.coalesceKey(self);
}

/// A monomorphised, untyped `World.remove`, so a payload can hold one without
/// holding a type.
fn removeByType(comptime T: type) *const fn (*World, Entity) bool {
    return &struct {
        fn f(w: *World, e: Entity) bool {
            return w.remove(e, T);
        }
    }.f;
}

/// A monomorphised untyped add: the bytes, plus the type to interpret them as.
fn addBytesByType(comptime T: type) *const fn (*World, Entity, []const u8) bool {
    return &struct {
        fn f(w: *World, e: Entity, bytes: []const u8) bool {
            if (bytes.len != @sizeOf(T)) return false;
            var value: T = undefined;
            @memcpy(std.mem.asBytes(&value), bytes);
            w.add(e, value) catch return false;
            return true;
        }
    }.f;
}

fn freeEdit(allocator: std.mem.Allocator, edit: *Edit) void {
    for (edit.children) |*child| freeEdit(allocator, child);
    allocator.free(edit.children);
    if (edit.label_owned) allocator.free(edit.label);
    allocator.free(edit.old);
    allocator.free(edit.new);
    allocator.free(edit.snapshot);
    for (edit.cells) |*cell| allocator.free(cell.bytes);
    allocator.free(edit.cells);
    edit.* = undefined;
}

// ─── Tests ───────────────────────────────────────────────────────────────────

const testing = std.testing;

fn testWorld(a: std.mem.Allocator) !World {
    var world = World.init(a);
    errdefer world.deinit();
    try world.enableHierarchy();
    _ = try world.spawn(.{components.Transform{ .position = .{ .x = 1.5, .y = -2.25 } }});
    // The player carries what the tests drag around: a Transform to
    // set, and a name to find it by after an undo rebuilt it.
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 1.5, .y = -2.25 } },
        components.Name.init("player"),
    });
    return world;
}

fn testModel() !Model {
    return Model.init(testing.allocator, try testWorld(testing.allocator));
}

test "a spawn is one act, and undo removes it" {
    var m = try testModel();
    defer m.deinit();
    const before = m.entityCount();
    const e = try m.spawn(.{components.Name.init("boss")});
    try testing.expectEqual(before + 1, m.entityCount());
    try testing.expectEqualStrings("spawn", m.undoLabel().?);
    _ = m.undo();
    try testing.expectEqual(before, m.entityCount());
    _ = m.redo();
    try testing.expectEqual(before + 1, m.entityCount());
    // The ECS bumps a slot's generation on every despawn and never
    // resurrects one, so a redone spawn is a NEW handle carrying the
    // same components: it is found by what it is, not by the handle
    // the caller held.
    try testing.expect(!m.world().isAlive(e));
    const boss = m.world().findByName("boss") orelse return error.NoBoss;
    try testing.expect(m.world().isAlive(boss));
}

test "a slider drag is one act, and undo returns to before it" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().entityAtSlot(1).?;

    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 2, .y = 0 } });
    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 3, .y = 0 } });
    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 4, .y = 0 } });

    try testing.expectEqual(@as(usize, 1), m.undoDepth());
    try testing.expectEqual(@as(f32, 4), m.world().get(player, components.Transform).?.position.x);

    // Undo returns to before the drag, not to the frame before the last pixel.
    _ = m.undo();
    try testing.expectEqual(@as(f32, 1.5), m.world().get(player, components.Transform).?.position.x);
    _ = m.redo();
    try testing.expectEqual(@as(f32, 4), m.world().get(player, components.Transform).?.position.x);
}

test "history jumps go through Model so the cursor and payload stay in sync" {
    var m = try testModel();
    defer m.deinit();
    const before = m.entityCount();

    // Spawns carry no coalesce key, so this is unambiguously three acts.
    _ = try m.spawn(.{components.Name.init("a")});
    _ = try m.spawn(.{components.Name.init("b")});
    _ = try m.spawn(.{components.Name.init("c")});
    try testing.expectEqual(@as(usize, 3), m.undoDepth());

    // Reverting to act 1 must really undo two acts through Model.undo(), the
    // only path that moves `at`, marks dirty and prunes the selection.
    _ = m.revertTo(1);
    try testing.expectEqual(@as(usize, 1), m.undoDepth());
    try testing.expect(m.dirty);
    try testing.expectEqual(before + 1, m.entityCount());

    _ = m.redoTo(3);
    try testing.expectEqual(@as(usize, 3), m.undoDepth());
    try testing.expectEqual(before + 3, m.entityCount());
}

test "a despawn restores the exact world, hierarchy included" {
    var m = try testModel();
    defer m.deinit();
    const block = m.world().entityAtSlot(0).?;
    _ = try m.spawn(.{
        components.Transform{ .position = .{ .x = 3, .y = 4 } },
        components.Parent{ .parent = block },
    });
    const before = zson.hash(m.world());

    try m.despawn(block);
    try testing.expect(m.world().entityCount() != 3);
    _ = m.undo();

    // The child's parent pointer and the destroyed row are both back: this is
    // the criterion, and the reason the payload is a whole document.
    try testing.expectEqual(before, zson.hash(m.world()));
}

test "add and remove are one act each, and reverse each other" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().entityAtSlot(1).?;

    try m.add(player, components.Velocity{ .linear = .{ .x = 5, .y = 6 } });
    try testing.expect(m.world().has(player, components.Velocity));
    try testing.expectEqual(@as(f32, 5), m.world().get(player, components.Velocity).?.linear.x);

    _ = m.undo();
    try testing.expect(!m.world().has(player, components.Velocity));
    _ = m.redo();
    try testing.expect(m.world().has(player, components.Velocity));
    try testing.expectEqual(@as(f32, 5), m.world().get(player, components.Velocity).?.linear.x);

    // Removing keeps the bytes, so an undo brings the same value back.
    try m.remove(components.Velocity, player);
    try testing.expect(!m.world().has(player, components.Velocity));
    _ = m.undo();
    try testing.expect(m.world().has(player, components.Velocity));
    try testing.expectEqual(@as(f32, 5), m.world().get(player, components.Velocity).?.linear.x);
}

test "the undo menu has a label, and the selection is the model's" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().entityAtSlot(1).?;
    try testing.expect(m.undoLabel() == null);

    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 9, .y = 9 } });
    try testing.expectEqualStrings("set", m.undoLabel().?);

    try m.select(player);
    try testing.expectEqual(@as(usize, 1), m.selected().len);
    try testing.expectEqual(@as(u32, 1), m.selected()[0].index);
    m.clearSelection();
    try testing.expectEqual(@as(usize, 0), m.selected().len);
}

test "a new act discards the redo" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().entityAtSlot(1).?;
    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 1, .y = 0 } });
    _ = m.undo();
    try testing.expect(m.canRedo());
    _ = try m.spawn(.{components.Name.init("late")});
    try testing.expect(!m.canRedo());
}

test "a spawn is undone and redone into the same archetype" {
    // The payload records the archetype and the scene id, so a redo rebuilds the
    // row rather than creating a similar-looking one: the same components, in the
    // same order, in the same archetype.
    var m = try testModel();
    defer m.deinit();
    const arch = try m.spawn(.{
        components.Name.init("runner"),
        components.Transform{ .position = .{ .x = 7, .y = 8 } },
        components.Velocity{ .linear = .{ .x = 1, .y = 2 } },
    });
    const where = m.world().archIndexOf(arch).?;
    _ = m.undo();
    try testing.expect(!m.world().isAlive(arch));
    _ = m.redo();
    const runner = m.world().findByName("runner") orelse return error.NoRunner;
    // Same archetype as the spawn left it, and the same values in it.
    try testing.expectEqual(where, m.world().archIndexOf(runner).?);
    try testing.expectEqual(@as(f32, 7), m.world().get(runner, components.Transform).?.position.x);
    try testing.expectEqual(@as(f32, 1), m.world().get(runner, components.Velocity).?.linear.x);
}

test "nothing leaks when history is cleared with payloads in it" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().entityAtSlot(1).?;
    try m.set(components.Transform, player, components.Transform{ .position = .{ .x = 1, .y = 1 } });
    _ = try m.spawn(.{components.Name.init("a")});
    _ = try m.spawn(.{components.Name.init("b")});
    try m.add(player, components.Velocity{ .linear = .{ .x = 0, .y = 0 } });
    // Bytes in cells, in writes, in snapshots: all of them are the model's, and
    // all of them go with it.
    m.clearHistory();
    try testing.expectEqual(@as(usize, 0), m.undoDepth());
}

// ── Transaction + validation tests (non-UI editor core) ─────────────────────

test "a transaction is one undo act, and undo/redo restore every child in order" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().findByName("player").?;

    try m.beginTransaction("drop prefab");
    try m.set(components.Transform, player, .{
        .position = .{ .x = 42, .y = 7 },
        .rotation = 0.25,
        .scale = .{ .x = 1, .y = 1 },
    });
    const crate = try m.spawn(.{
        components.Transform{ .position = .{ .x = 5, .y = 6 } },
        components.Name.init("crate"),
    });
    try m.commitTransaction();

    // Two world edits, ONE history row with the caller's label.
    try testing.expectEqual(@as(usize, 1), m.historyLen());
    try testing.expectEqualStrings("drop prefab", m.undoLabel().?);
    try testing.expect(m.validate().ok);

    try testing.expectEqualStrings("drop prefab", m.undo().?);
    try testing.expect(!m.world().isAlive(crate));
    const back = m.world().get(player, components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 1.5), back.position.x, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, -2.25), back.position.y, 0.0001);
    try testing.expect(m.validate().ok);

    _ = m.redo();
    // A spawn redo rebuilds the row, so its handle has a new generation —
    // the identity that survives is the Name in the captured cells.
    try testing.expect(m.world().findByName("crate") != null);
    const moved = m.world().get(player, components.Transform).?;
    try testing.expectApproxEqAbs(@as(f32, 42), moved.position.x, 0.0001);
    try testing.expectApproxEqAbs(@as(f32, 0.25), moved.rotation, 0.0001);
    try testing.expect(m.validate().ok);
}

test "an aborted transaction leaves no act and restores the dirty flag" {
    var m = try testModel();
    defer m.deinit();
    const player = m.world().findByName("player").?;
    m.markSaved();

    try m.beginTransaction("rejected drop");
    try m.set(components.Transform, player, .{ .position = .{ .x = 99, .y = 99 } });
    const ghost = try m.spawn(.{components.Transform{}});
    try testing.expect(m.isDirty());
    m.abortTransaction();

    try testing.expect(!m.world().isAlive(ghost));
    try testing.expectApproxEqAbs(@as(f32, 1.5), m.world().get(player, components.Transform).?.position.x, 0.0001);
    try testing.expectEqual(@as(usize, 0), m.historyLen());
    try testing.expect(!m.isDirty()); // a reverted edit is not an unsaved edit
    try testing.expect(m.validate().ok);
    // A second abort / commit without a begin must be inert, not destructive.
    m.abortTransaction();
    try testing.expectError(error.NoTransaction, m.commitTransaction());
}

test "empty and nested transactions are rejected without corrupting history" {
    var m = try testModel();
    defer m.deinit();

    try m.beginTransaction("nothing happened");
    try testing.expectError(error.TransactionOpen, m.beginTransaction("nested"));
    try m.commitTransaction();
    try testing.expectEqual(@as(usize, 0), m.historyLen());

    try m.beginTransaction("still nothing");
    m.abortTransaction();
    try testing.expect(m.validate().ok);
}

test "validate catches a payload/cursor desync instead of trusting the dirty flag" {
    var m = try testModel();
    defer m.deinit();
    try testing.expect(m.validate().ok);
    m.markSaved();
    try testing.expect(!m.isDirty());

    const player = m.world().findByName("player").?;
    try m.set(components.Transform, player, .{ .position = .{ .x = 3, .y = 4 } });
    try testing.expect(m.isDirty());
    try testing.expect(m.validate().ok); // dirty flag agrees with the counter

    // Simulate a UI that moved the cursor without running the payload — the
    // exact desync `revertTo` was written to prevent. `validate` must catch it.
    m.at += 1;
    const bad = m.validate();
    try testing.expect(!bad.ok);
    try testing.expectEqual(bad.history_len, bad.stack_len);
    try testing.expect(bad.cursor != bad.stack_cursor);
    m.at -= 1;
    try testing.expect(m.validate().ok);
}

test "a large editing session keeps payload, stack and dirty state in lockstep" {
    var m = try testModel();
    defer m.deinit();
    const a = m.world().findByName("player").?;
    const b = try m.spawn(.{components.Transform{ .position = .{ .x = -1, .y = -1 } }});

    // Alternate two keys: consecutive writes to the SAME (entity, component)
    // would coalesce into one act, which is correct but would not exercise the
    // history bound. Two entities give one act per write.
    var i: usize = 0;
    while (i < 4200) : (i += 1) {
        const target = if (i % 2 == 0) a else b;
        try m.set(components.Transform, target, .{ .position = .{ .x = @floatFromInt(i), .y = 0 } });
    }
    const after_edits = m.validate();
    try testing.expect(after_edits.ok);
    try testing.expect(after_edits.history_len <= max_acts);
    try testing.expectEqual(after_edits.history_len, after_edits.stack_len);
    try testing.expect(m.isDirty());

    var undone: usize = 0;
    while (m.canUndo()) {
        _ = m.undo();
        undone += 1;
    }
    try testing.expect(undone > 0);
    try testing.expect(m.validate().ok);
    try testing.expect(!m.canUndo());

    var redone: usize = 0;
    while (m.canRedo()) {
        _ = m.redo();
        redone += 1;
    }
    try testing.expectEqual(undone, redone);
    try testing.expect(m.validate().ok);
}


test "3D prefab spawns are undoable acts with canonical component names" {
    var m = try testModel();
    defer m.deinit();

    const node = try m.spawn3D(.{ .x = 1, .y = 2, .z = 3 }, "node3d");
    const cam_cfg = components.Camera3D{ .fov_y = 1.2, .near = 0.25, .far = 500 };
    const cam = try m.spawnCamera3D(.{ .x = 0, .y = 0, .z = 10 }, "camera3d", cam_cfg);
    try testing.expect(m.world().get(node, components.Transform3D) != null);
    try testing.expect(m.world().get(cam, components.Camera3D) != null);

    const text = try ecs.zson.encodeToString(m.world(), testing.allocator);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "Transform3D") != null);
    try testing.expect(std.mem.indexOf(u8, text, "Camera3D") != null);

    const labels_before = m.historyLen();
    try testing.expectEqual(@as(usize, 2), labels_before);
    _ = m.undo();
    _ = m.undo();
    try testing.expect(!m.world().isAlive(node));
    try testing.expect(!m.world().isAlive(cam));
    try testing.expect(m.validate().ok);
    _ = m.redo();
    _ = m.redo();
    const restored = m.world().findByName("camera3d") orelse return error.NoCamera;
    try testing.expectApproxEqAbs(@as(f32, 1.2), m.world().get(restored, components.Camera3D).?.fov_y, 0.0001);
    try testing.expect(m.validate().ok);
}


test "a borrowed Model frees its acts but leaves the runtime's world alive" {
    var world = try testWorld(testing.allocator);
    var m = Model.initBorrowed(testing.allocator, &world);
    const e = try m.spawn3D(.{ .x = 1, .y = 2, .z = 3 }, "borrowed");
    try testing.expect(m.world().isAlive(e));
    m.deinit(); // must NOT deinit `world`
    try testing.expect(world.isAlive(e));
    world.deinit();
}


var doc_seq: u32 = 0;

test "a 3D document saves and loads exactly, with a clean fresh history" {
    var m = try testModel();
    defer m.deinit();
    _ = try m.spawn3D(.{ .x = 3, .y = 4, .z = 5 }, "saved_node");
    _ = try m.spawnCamera3D(.{ .x = 0, .y = 0, .z = 12 }, "saved_camera", .{ .fov_y = 1.2 });
    const before = ecs.zson.hash(m.world());
    try testing.expect(m.isDirty());

    doc_seq += 1;
    var path_buf: [160]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "/tmp/opencode/ember-doc-{d}.zson", .{doc_seq});
    defer std.Io.Dir.cwd().deleteFile(std.Io.Threaded.global_single_threaded.io(), path) catch {};

    try m.saveDocument(testing.allocator, path);
    try testing.expect(!m.isDirty());
    // An edit after the save moves the derived dirty flag again.
    _ = try m.spawn3D(.{ .x = 9, .y = 9, .z = 9 }, "unsaved");
    try testing.expect(m.isDirty());
    try testing.expect(m.historyLen() > 0);

    try m.loadDocument(testing.allocator, path);
    try testing.expectEqual(before, ecs.zson.hash(m.world()));
    try testing.expect(!m.isDirty());
    try testing.expectEqual(@as(usize, 0), m.historyLen());
    try testing.expect(m.validate().ok);
    try testing.expect(m.world().findByName("saved_camera") != null);
    try testing.expect(m.world().findByName("unsaved") == null);
}


test "repeated undo/redo of a spawn never leaves duplicate actors" {
    var m = try testModel();
    defer m.deinit();
    const e = try m.spawn3D(.{ .x = 1, .y = 2, .z = 3 }, "repeat");
    const before = m.entityCount(); // model's world + the spawned actor
    var i: usize = 0;
    while (i < 12) : (i += 1) {
        _ = m.undo();
        _ = m.redo();
        try testing.expectEqual(before, m.entityCount());
        try testing.expect(m.validate().ok);
    }
    try testing.expect(m.world().isAlive(e) or m.world().findByName("repeat") != null);
}
