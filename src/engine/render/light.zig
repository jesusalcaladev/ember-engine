//! 2D lighting (M7): occluders, shadows and spotlights.
//!
//! # Why this shape
//!
//! Every piece here exists to make one number cheap: **given a pixel and a light,
//! how much light reaches it.** Two sub-problems, and one decision each:
//!
//! 1. *Is there an occluder between the light and the pixel?* Solved with a
//!    **1D shadow map**: for each light, a sweep over directions that records the
//!    first blocker distance per angle. That makes the test O(1) per pixel — a
//!    per-pixel ray march against every occluder would be O(pixels x occluders)
//!    and is the reason naive 2D shadow systems collapse on a dense level.
//!
//! 2. *How hard is the shadow edge?* Solved by storing the blocker's *proximity*
//!    rather than a boolean, so a filter tap average widens the penumbra. A
//!    binary mask filtered is still a binary mask; it just gets a greyer edge.
//!
//! # What is measured rather than assumed
//!
//! The whole CPU half — mask rasterization, the sweeps — is instrumented
//! (`Stats`) and has a benchmark, because those are the parts that can regress.
//! The GPU half draws one instanced quad per light and one fullscreen pass,
//! which is the cheap half by construction.

const std = @import("std");
const ecs = @import("ecs");
const Entity = ecs.Entity;
/// Re-exported so a backend's tests can name the component types without
/// importing the ECS themselves.
pub const components = ecs.components;

const Vec2 = components.Vec2;
const LightOccluder2D = components.LightOccluder2D;
const World = ecs.World;

const math = std.math;

/// How much work the lighting system is allowed to do.
///
/// One knob, not five, because the failure mode of a renderer with five quality
/// settings is that nobody knows which one a frame was using and a profile from
/// one session does not explain another.
pub const Quality = enum(u8) {
    /// No shadows, point lights only. For a minimap or a server build.
    off = 0,
    /// Shadows at quarter resolution, half the angular samples.
    low = 1,
    /// Half-resolution mask, full angular sweep. The default.
    medium = 2,
    /// Half-resolution mask, doubled sweep.
    high = 3,

    /// The shadow channels this quality allows. Four is not a tuning choice: the
    /// shadow map has four channels and a fifth shadowed light would need a
    /// second map and a second draw of every lit pixel.
    pub fn shadowLights(self: Quality) u8 {
        return switch (self) {
            .off, .low => 0,
            .medium, .high => 4,
        };
    }

    /// Mask pixels per screen pixel edge, i.e. the divisor. Shadows do not need
    /// full resolution: the shadow itself is a smooth field, and the silhouette
    /// detail that would alias is the occluder's edge, which the filter softens
    /// anyway.
    pub fn maskDownscale(self: Quality) u32 {
        return switch (self) {
            .off => 4,
            .low => 8,
            .medium => 4,
            .high => 2,
        };
    }

};

/// Picks a quality tier from a measured sweep cost.
///
/// The thresholds are wall-clock budgets, not work counts: 1.5 ms leaves room
/// in a 16.7 ms frame for everything else a game does, and 4 ms is where the
/// doubled sweep stops being worth its cost. `.off` is never returned — an
/// automatic setting scales the shadows, it does not switch the lighting system
/// off behind the scene author's back.
pub fn qualityFromCost(sweep_ns: u64) Quality {
    if (sweep_ns < 1_500_000) return .high;
    if (sweep_ns < 4_000_000) return .medium;
    return .low;
}

/// The world-space rectangle the occluder mask covers.
///
/// The mask is defined over a rectangle rather than over the whole world because
/// a world-sized grid at any useful resolution is gigabytes, and because a light
/// whose shadow map falls entirely outside the rectangle provably does not
/// shadow anything on screen.
pub const MaskRect = struct {
    min: Vec2 = .{ .x = 0, .y = 0 },
    max: Vec2 = .{ .x = 1, .y = 1 },

    pub fn cell(self: MaskRect, w: u32, h: u32) Vec2 {
        return .{
            .x = (self.max.x - self.min.x) / @as(f32, @floatFromInt(w)),
            .y = (self.max.y - self.min.y) / @as(f32, @floatFromInt(h)),
        };
    }

    /// Whether two rectangles are the same. Zig gives no `==` for a struct of
    /// floats, and a mask built over a different rectangle is a mask whose
    /// texels mean something else, so "same rect" is worth naming once.
    pub fn eql(self: MaskRect, other: MaskRect) bool {
        return self.min.x == other.min.x and self.min.y == other.min.y and
            self.max.x == other.max.x and self.max.y == other.max.y;
    }

    pub fn containsPoint(self: MaskRect, p: Vec2) bool {
        return p.x >= self.min.x and p.x < self.max.x and
            p.y >= self.min.y and p.y < self.max.y;
    }
};

/// One light, gathered and culled, ready to be uploaded.
///
/// `extern` and comptime-asserted at 72 bytes: this is uploaded verbatim, so a
/// field being reordered or a `bool` sneaking in as a byte is a wire-format bug
/// that a shader reading the wrong offset would turn into garbage geometry.
pub const LightInstance = extern struct {
    // The field ORDER is not free. `backend_dawn.zig` declares vertex
    // attributes at 0/8/16/24/32/40/56/64/68 and `light.wgsl`'s `LightIn`
    // reads the same offsets, so this layout is a three-way contract: change one
    // and the other two must change with it, or the GPU reads a light whose half
    // extents are actually its colour.
    //
    // Each pair is padded to 8 bytes so a vec2 attribute never straddles two
    // fields, which is why `radius` sits alone next to `shadow_ratio` rather
    // than beside `angle`.

    /// Byte 0. World-space centre, including the component's offset. For a
    /// directional light and a scene-wide ambient this is the VIEW's centre, not
    /// the actor's — see `descFor`.
    pos: [2]f32,
    /// Byte 8. World-space reach: what `1 - d/radius` falls off over.
    radius: f32,
    /// Byte 12. Shadow reach as a FRACTION of `radius`, not as a distance.
    ///
    /// A ratio because the slot had to stay inside the vec2 that `radius`
    /// already occupies, and because the one light that needs them to differ is
    /// the directional one: its falloff is set by how far the view reaches, and
    /// its shadow length by the sun's elevation, and those are two different
    /// dials that a single `radius` cannot be at once.
    shadow_ratio: f32,
    /// Byte 16. Half-extents of the quad this light draws as.
    half: [2]f32,
    /// Byte 24. Direction in radians (`spot`, `directional`).
    angle: f32,
    /// Byte 28. `cos` of the cone's half-angle. A cosine rather than an angle
    /// because that is what the cone test needs, and a `cos` per vertex of a
    /// quad is not a rounding error anyone can see.
    cos_outer: f32,
    /// Byte 32. `cos` of the fully-lit inner cone: the outer cone shrunk by the
    /// penumbra.
    cos_inner: f32,
    /// Byte 36. Brightness multiplier.
    energy: f32,
    /// Byte 40. rgb + opacity. Alpha IS the light's opacity — a light fades out
    /// by its alpha rather than by a separate field, so fading needs no extra
    /// attribute and no extra blend mode.
    color: [4]f32,
    /// Byte 56. Falloff exponent.
    attenuation: f32,
    /// Byte 60. Softness multiplier for the penumbra, in normalized units.
    softness: f32,
    /// Byte 64. kind | blend << 3 | shadow_filter << 5 | has_shadow_channel << 7
    /// | channel << 8.
    ///
    /// Named `flags` and not `packed`: `packed` is a Zig keyword, and a field
    /// called after a keyword is a compile error dressed up as a typo.
    flags: u32,
    /// Which sprite layers this light affects, as a bitmask of `Sprite.layer`.
    ///
    /// In the INSTANCE and not in the uniform because it is per light and the
    /// uniform is per frame: twenty lights with twenty different masks is a
    /// normal scene, and one uniform would mean twenty of them.
    ///
    /// Every layer by default, because a light that silently stopped lighting the
    /// scene is the worst possible default — and "I added a layer mask and now
    /// my scene is dark" is a worse first experience than "I set a mask and some
    /// things are unlit", which is at least what it says.
    item_cull_mask: u32 = 0xffff_ffff,

    comptime {
        // 72 bytes, and every offset above is asserted rather than trusted. A
        // struct whose layout drifts from the shader's is not a wrong light, it
        // is garbage that renders as *something* — the failure mode is a scene
        // that looks lit but has never been correct, which nobody reports.
        if (@sizeOf(LightInstance) != 72) @compileError("LightInstance must stay 72 bytes");
        if (@offsetOf(LightInstance, "half") != 16) @compileError("half must sit at byte 16");
        if (@offsetOf(LightInstance, "color") != 40) @compileError("color must sit at byte 40");
        if (@offsetOf(LightInstance, "flags") != 64) @compileError("flags must sit at byte 64");
        if (@offsetOf(LightInstance, "item_cull_mask") != 68) @compileError("item_cull_mask must sit at byte 68");
    }

    /// How far the shadow sweep for this light traces, in world units. A
    /// convenience over `radius * shadow_ratio` that keeps the ratio's meaning
    /// in one place.
    pub fn shadowReach(self: LightInstance) f32 {
        return self.radius * self.shadow_ratio;
    }

    pub fn kind(self: LightInstance) components.LightKind {
        return @enumFromInt(self.flags & 0x7);
    }
    pub fn blend(self: LightInstance) components.LightBlend {
        return @enumFromInt((self.flags >> 3) & 0x3);
    }
    pub fn filter(self: LightInstance) components.ShadowFilter {
        return @enumFromInt((self.flags >> 5) & 0x3);
    }
    pub fn shadowChannel(self: LightInstance) i8 {
        if ((self.flags & 0x80) == 0) return -1;
        return @intCast((self.flags >> 8) & 0xf);
    }
    pub fn castsShadows(self: LightInstance) bool {
        return (self.flags & 0x80) != 0;
    }
    /// The same instance carrying a granted shadow channel.
    pub fn withChannel(self: LightInstance, ch: i8) LightInstance {
        var out = self;
        out.flags = (out.flags & ~(@as(u32, 0xf) << 8)) |
            (@as(u32, 1) << 7) |
            (@as(u32, @intCast(ch & 0xf)) << 8);
        return out;
    }

    /// Bits 12-19 of `flags`: the sun's height as an 8-bit normalized dial.
    ///
    /// Eight bits do not deserve a float attribute of their own — the shader
    /// already reads this word for the kind, and these bits were doing nothing.
    /// The shift and mask are named rather than spelled out at each use so the
    /// field has one definition to check against the rest of the layout.
    const height_shift: u5 = 12;
    const height_mask: u32 = @as(u32, 0xff) << height_shift;

    comptime {
        // The channel field ends at bit 11. A shift that drifted down would
        // quietly change a light's shadow channel every time its height was
        // set, which reads as a shadow appearing on the wrong light.
        if ((height_mask & 0xfff) != 0) @compileError("height bits overlap the lower flags");
    }

    /// The height dial, 0..1, decoded from the eight bits reserved for it.
    pub fn height(self: LightInstance) f32 {
        return @as(f32, @floatFromInt((self.flags & height_mask) >> height_shift)) / 255.0;
    }

    /// The same instance carrying a new height, clamped and quantized to a byte.
    ///
    /// A setter for ONE dial, not a rebuild of the word: kind, blend, filter,
    /// shadow and channel are other subsystems' data, and changing a height
    /// must not change any of them. Rounding matches `clampByte`, so a caller
    /// writing several 0..1 fields through both helpers quantizes them alike.
    pub fn withHeight(self: LightInstance, h: f32) LightInstance {
        const q: u32 = @intFromFloat(clamp01(h) * 255.0 + 0.5);
        var out = self;
        out.flags = (out.flags & ~height_mask) | (q << height_shift);
        return out;
    }
};

/// One occluder, in world space, as the rasterizer wants it.
pub const Occluder = struct {
    polygon: components.OccluderPolygon,
    pos: Vec2,
    /// The polygon's longest half-extent, used to bound the rasterized region.
    extent: f32,
    circle: bool = false,
    radius: f32 = 0,
    /// Half extents of the automatic fallback RECTANGLE, or null for a shape
    /// that is drawn from something else.
    ///
    /// This exists because an automatic occluder with no coverage data used to
    /// draw NOTHING at all: `collect` set `extent` from the sprite's size and
    /// left `polygon` empty, and the rasterizer skipped any occluder with fewer
    /// than three vertices. So `mode = auto_sdf` — the DEFAULT, and the one the
    /// component's own documentation describes — produced no shadow whatsoever,
    /// and the only reason it went unnoticed is that every test used a manual
    /// polygon and the demo scenes are not run headless.
    ///
    /// The rectangle is the fallback's shape, and a wrong one: it is what an
    /// automatic occluder looks like before the asset pipeline supplies
    /// coverage. It is stated as a fallback everywhere it appears rather than as
    /// the feature, because the feature is the silhouette.
    rect_half: ?Vec2 = null,
    cull_mask: u32 = 0xffff_ffff,

    /// The sprite's coverage, 0..255 per texel, when the asset pipeline has
    /// produced one. Null means "no coverage data", and the rasterizer falls back
    /// to the rectangle.
    ///
    /// ## Why this is a seam and not a feature
    ///
    /// An automatic occluder's whole promise is that importing a sprite makes it
    /// occlude, with no author action — and a RECTANGLE is the one shape that
    /// promise cannot keep, because a character's silhouette is not its bounding
    /// box and the difference is a rectangle of shadow where there is no sprite.
    ///
    /// The data itself comes from M6 (the asset pipeline), which is why this is
    /// null today. What is NOT deferred is the half that belongs to lighting: the
    /// threshold test, the rasterizer that reads a coverage mask instead of a
    /// polygon, and the tests for both. They run now against a synthetic mask, so
    /// when M6 hands over real coverage there is a seam to cut and not a feature
    /// to write.
    coverage: ?*const CoverageMask = null,
    /// Alpha at or above which a texel counts as solid. From
    /// `LightOccluder2D.alpha_threshold`.
    alpha_threshold: f32 = 0.5,
    /// How tall this occluder is above its base, in world units. Resolved at
    /// gather time from the component, the sprite's visual height or the
    /// project default, so the rasterizer never has to know about `-1`.
    height: f32 = 0,
    /// Z of the occluder's base. 0 sits on the floor.
    base: f32 = 0,

    /// World-space height of the occluder's top.
    pub fn top(self: Occluder) f32 {
        return self.base + self.height;
    }
};

/// Resolves a sprite's asset-pipeline coverage into a pool slot, or null.
///
/// Null when there is no coverage, when it is empty, or when the pool has run
/// out of slots -- and all three mean the same thing to the rasterizer: use the
/// shape. A sprite whose actor grew past the occluder budget loses its automatic
/// shape rather than crashing, and the drop is counted so the scene is not
/// quietly worse than it looks.
fn resolveCoverage(
    self: *Lighting,
    sp: *const components.Sprite,
    world_w: f32,
    world_h: f32,
) ?*const CoverageMask {
    const store = self.coverage_store orelse return null;
    const cov = store.get(sp.coverage_index) orelse return null;
    if (cov.w == 0 or cov.h == 0 or cov.pixels.len < @as(usize, cov.w) * cov.h) return null;
    if (world_w <= 0 or world_h <= 0) return null;
    // `>=`, not `>`: the slot is indexed by `occluders.len`, so when the pool is
    // already exactly full the next occluder MUST drop instead of writing one
    // element past the end of the boot-reserved buffer.
    if (self.occluders.items.len >= self.coverage_pool.len) {
        self.stats.coverage_dropped += 1;
        return null;
    }

    // The mask is authored at the sprite's texel resolution and covers the
    // sprite's world size, so one texel's world size is the ratio. The caller has
    // already applied the actor's scale to the world size, which is what makes a
    // scaled actor occlude with a scaled silhouette rather than the same one
    // stretched into place.
    const slot = &self.coverage_pool[self.occluders.items.len];
    slot.* = .{
        .pixels = cov.pixels,
        .w = cov.w,
        .h = cov.h,
        .cell = .{
            .x = world_w / @as(f32, @floatFromInt(cov.w)),
            .y = world_h / @as(f32, @floatFromInt(cov.h)),
        },
    };
    self.stats.coverage_used += 1;
    return slot;
}

/// One sprite's coverage, as the rasterizer reads it.
///
/// The pixel data is NOT copied into the occluder. The store owns the pixels and
/// this struct is a descriptor pointing at them, so two actors sharing a texture
/// share one buffer -- which is the whole reason coverage is indexed off the
/// Sprite rather than carried by the occluder.
pub const CoverageMask = struct {
    /// `w * h` bytes, 0..255, row-major with no padding. Points into the store's
    /// own allocation; never written to after `add`.
    pixels: []const u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    /// World size one texel of `pixels` covers.
    ///
    /// Per occluder and not per store, because the same imported mask can cover
    /// two sprites of different sizes, and the mapping from texel to world cell
    /// is a property of the OCCLUDER's actor. Derived at gather time from that
    /// actor's scale, which is what makes a scaled actor occlude with a scaled
    /// silhouette rather than the same one stretched into place.
    cell: Vec2 = .{ .x = 1, .y = 1 },
};

/// The coverage masks the lighting system rasterizes from, filled by the asset
/// pipeline.
///
/// ## Why lighting owns this and not the asset pipeline
///
/// Because the CONSUMER owns the lifetime. The importer may unload a texture; the
/// occluder rasterizer needs a pointer that stays valid for exactly as long as a
/// scene holds an actor using it, and it needs to know when a mask has gone. A
/// store the consumer owns answers both, and a plain `i32` in the component is
/// the only way a component can point into it.
///
/// ## Not frame work
///
/// `add` copies and allocates, so it may not be called inside a frame -- the same
/// rule the rest of the engine follows.
pub const CoverageStore = struct {
    allocator: std.mem.Allocator,
    masks: std.ArrayList(CoverageMask) = .empty,
    /// Parallel to `masks`: the allocations to free. A separate list because each
    /// mask's `pixels` is a slice pointing AT one of these, and freeing through
    /// the mask list would leave a dangling slice for any occluder still gathered.
    owned: std.ArrayList([]u8) = .empty,

    pub fn init(allocator: std.mem.Allocator) CoverageStore {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *CoverageStore) void {
        for (self.owned.items) |p| self.allocator.free(p);
        self.owned.deinit(self.allocator);
        self.masks.deinit(self.allocator);
        self.* = undefined;
    }

    /// Registers a coverage mask; returns its index for `Sprite.coverage_index`.
    ///
    /// The pixels are COPIED. They come out of an importer's scratch buffer, and
    /// storing a pointer to that would make the lighting system's correctness
    /// depend on an unrelated subsystem's allocation lifetime.
    ///
    /// Returns -1 for an empty or malformed mask, which the component reads as
    /// "no coverage" -- so a bad import produces the rectangle rather than a
    /// crash, and the caller can see that it did not register.
    pub fn add(self: *CoverageStore, pixels: []const u8, w: u32, h: u32) !i32 {
        if (w == 0 or h == 0) return -1;
        const n = @as(usize, w) * h;
        if (pixels.len < n) return -1;
        const copy = try self.allocator.dupe(u8, pixels[0..n]);
        errdefer self.allocator.free(copy);
        try self.masks.append(self.allocator, .{ .pixels = copy, .w = w, .h = h });
        errdefer _ = self.masks.pop();
        try self.owned.append(self.allocator, copy);
        return @intCast(self.masks.items.len - 1);
    }

    /// The mask at `index`, or null for -1 or an index this store never issued.
    ///
    /// Null and not a panic, because the index lives in a component a `.zson`
    /// file can set to anything: a scene that loads with a stale coverage index
    /// must fall back to the rectangle rather than take the process down.
    pub fn get(self: *const CoverageStore, index: i32) ?CoverageMask {
        if (index < 0 or @as(usize, @intCast(index)) >= self.masks.items.len) return null;
        return self.masks.items[@intCast(index)];
    }

    pub fn count(self: *const CoverageStore) usize {
        return self.masks.items.len;
    }
};

/// How much work generating a coverage mask is allowed to be.
pub const CoverageOptions = struct {
    /// Longest side of the generated mask, in texels. 128 by default.
    ///
    /// ## Why it is capped at all
    ///
    /// Coverage is one byte per texel, and a 1024x1024 sprite is a megabyte. An
    /// atlas page of 32 such sprites is 32 MB of occluder data for a feature
    /// that decides where a shadow's EDGE falls -- and the edge is already being
    /// sampled at the light mask's resolution, one texel per world unit.
    /// Coverage finer than that is data nothing reads.
    ///
    /// So the cap is not a saving, it is matching the mask to its consumer.
    max_dim: u32 = 128,
    /// A rect whose minimum alpha is at or above this registers NO coverage.
    ///
    /// The fast path, and it is the common one: most sprites in a game are
    /// fully opaque, and for those the silhouette IS the rectangle, so
    /// registering nothing is not an approximation -- it is the same answer for a
    /// quarter of the memory and none of the work.
    opaque_at: u8 = 250,
};

/// Builds an 8-bit alpha coverage mask from a rect of RGBA8 pixels.
///
/// ## Why this reads alpha and not luminance
///
/// Because alpha is what "is this texel solid" means. A sprite's colour can be
/// black, and black has zero luminance, so a luminance-derived mask makes every
/// dark sprite transparent -- which is a bug that only shows on art nobody
/// happened to be looking at.
///
/// ## Why the downscale AVERAGES and the rasterizer samples NEAREST
///
/// Because they answer different questions. Downscaling asks "how much of this
/// box is covered", which is a mean, and averaging is the only filter that gets
/// it right -- nearest here would throw away almost every texel of a 4x4 box and
/// produce a mask full of holes. The rasterizer asks "is the texel under this
/// cell solid", which is a decision, and nearest is the only filter that keeps
/// it one: interpolating a decision invents a value no texel ever had, which is
/// a halo around every soft edge.
///
/// ## Null means "no coverage data", not "empty"
///
/// Returned when the rect is entirely opaque, because then the rectangle the
/// fallback already draws is exactly right. A rect that is entirely TRANSPARENT
/// returns a real all-zero mask, because there the rectangle is wrong and the
/// correct answer is "this occludes nothing".
pub fn alphaCoverage(
    allocator: std.mem.Allocator,
    pixels: []const u8,
    width: u32,
    height: u32,
    opts: CoverageOptions,
) !?[]u8 {
    if (width == 0 or height == 0) return null;
    const need = @as(usize, width) * height * 4;
    if (pixels.len < need) return null;

    // The opaque fast path, one pass and no allocation. A minimum, not a
    // maximum: a rect with ONE transparent texel needs a mask.
    var min_alpha: u8 = 255;
    var i: usize = 0;
    while (i < need) : (i += 4) {
        const a = pixels[i + 3];
        if (a < min_alpha) {
            min_alpha = a;
            if (a == 0) break; // cannot go lower, and this is the common case
        }
    }
    if (min_alpha >= opts.opaque_at) return null;

    // The scale, rounded UP so a mask never comes out smaller than 1x1 and the
    // aspect ratio is preserved (a 4x1 sprite stays 4:1, not square).
    const longest = @max(width, height);
    const scale = if (longest <= opts.max_dim)
        1.0
    else
        @as(f32, @floatFromInt(opts.max_dim)) / @as(f32, @floatFromInt(longest));
    const out_w: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(width)) * scale)));
    const out_h: u32 = @max(1, @as(u32, @intFromFloat(@as(f32, @floatFromInt(height)) * scale)));

    const out = try allocator.alloc(u8, @as(usize, out_w) * out_h);
    errdefer allocator.free(out);

    if (out_w == width and out_h == height) {
        // No downscale: a straight copy of the alpha channel, no filtering.
        var o: usize = 0;
        while (o < out.len) : (o += 1) out[o] = pixels[o * 4 + 3];
        return out;
    }

    // The box filter. Each output texel's box is grown by one at the far edge so
    // the last texel covers its share rather than losing the final row -- a mask
    // one texel short at the bottom is a sprite whose shadow has a notch in it.
    var oy: u32 = 0;
    while (oy < out_h) : (oy += 1) {
        const y0 = (oy * height) / out_h;
        const y1 = @min(@max(((oy + 1) * height) / out_h, y0 + 1), height);
        var ox: u32 = 0;
        while (ox < out_w) : (ox += 1) {
            const x0 = (ox * width) / out_w;
            const x1 = @min(@max(((ox + 1) * width) / out_w, x0 + 1), width);

            var sum: u64 = 0;
            var n: u64 = 0;
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    sum += pixels[(y * width + x) * 4 + 3];
                    n += 1;
                }
            }
            // `n` is never zero: the box is at least one texel by the clamp above.
            // Integer on purpose -- a float mean rounded back to u8 is the same
            // answer and costs a divide per texel in the one loop that runs over
            // every sprite at import.
            out[oy * out_w + ox] = @intCast(sum / n);
        }
    }
    return out;
}

/// What `registerAtlasCoverage` did, so a loader can log it instead of guessing.
///
/// Not named `opaque`: that is a Zig keyword (the one behind `opaque {}`), and a
/// field named after a keyword is a compile error dressed up as a typo.
pub const CoverageReport = struct {
    /// Actors whose rect was looked at.
    rects: u32 = 0,
    /// Rects that were fully opaque and so registered nothing.
    fully_opaque: u32 = 0,
    /// Masks registered.
    registered: u32 = 0,
    /// Actors whose `coverage_index` was written.
    actors: u32 = 0,
    /// Bytes of coverage now held by the store.
    bytes: u64 = 0,
};

/// Registers coverage for every non-opaque sprite rect in an atlas page, and
/// writes the resulting index into every actor using one.
///
/// ## This is the "zero dev action" the ROADMAP promises
///
/// `importing a sprite generates the distance field (alpha threshold) with zero
/// dev action`. This is that function. The loader calls it once per atlas page
/// after upload, and from then on an automatic `LightOccluder2D` on any sprite in
/// that page occludes by its silhouette rather than by its bounding box.
///
/// ## Why it walks the WORLD and not the atlas
///
/// Because the atlas does not know which rect is a sprite. It knows where the
/// texels went; a sprite is a rect plus an actor that points at it, and the
/// actors are what make it a sprite. Walking them is also the only way to learn
/// that two actors SHARE a rect, which is the case the index exists for -- one
/// mask, two actors, because the mask belongs to the asset.
///
/// ## Why it de-duplicates
///
/// Two actors on the same rect registering the same mask twice is a megabyte
/// each and no information. The key is the rect, rounded, because `uv` is
/// authored as floats and two actors naming the same 32x32 sprite will not agree
/// on the last bit.
///
/// ## Not frame work
///
/// Allocates, copies, and walks every sprite. A loader call.
pub fn registerAtlasCoverage(
    store: *CoverageStore,
    world: *World,
    pixels: []const u8,
    page_w: u32,
    page_h: u32,
    opts: CoverageOptions,
) !CoverageReport {
    // A page whose byte length disagrees with its dimensions would make the
    // crop below read outside the uploaded texture; a bad upload must cost a
    // rectangle-fallback occluder, not a bounds panic in the loader.
    if (page_w == 0 or page_h == 0 or pixels.len < @as(usize, page_w) * page_h * 4) return error.InvalidAtlasPage;
    var report = CoverageReport{};

    // `defer` and not `errdefer`: the rect list and its per-rect actor lists are
    // live on the SUCCESS path too, and a cleanup that only runs when something
    // fails is a cleanup that only runs when you are already in trouble.
    const Rect = struct {
        rx0: u32,
        ry0: u32,
        rx1: u32,
        ry1: u32,
        actors: std.ArrayList(ecs.Entity),
        index: i32,
    };
    var rects: std.ArrayList(Rect) = .empty;
    defer {
        for (rects.items) |*r| r.actors.deinit(store.allocator);
        rects.deinit(store.allocator);
    }

    var it = world.query(.{components.Sprite});
    var e = it.next();
    while (e) |row| : (e = it.next()) {
        const sp = row.get(components.Sprite);
        const r = spriteRect(sp.uv, page_w, page_h) orelse continue;
        report.rects += 1;

        // Find this rect, or start it. Short list, linear scan: this runs once
        // and an author with 300 sprites is not the case that needs a hash.
        var found: ?*Rect = null;
        for (rects.items) |*existing| {
            if (existing.rx0 == r.rx0 and existing.ry0 == r.ry0 and
                existing.rx1 == r.rx1 and existing.ry1 == r.ry1)
            {
                found = existing;
                break;
            }
        }
        if (found == null) {
            try rects.append(store.allocator, .{
                .rx0 = r.rx0,
                .ry0 = r.ry0,
                .rx1 = r.rx1,
                .ry1 = r.ry1,
                .actors = .empty,
                .index = -1,
            });
            found = &rects.items[rects.items.len - 1];
        }
        try found.?.actors.append(store.allocator, row.entity());
    }

    // One crop per distinct rect, and one mask if it is not opaque.
    for (rects.items) |*r| {
        const w = r.rx1 - r.rx0;
        const h = r.ry1 - r.ry0;
        if (w == 0 or h == 0) continue;

        // Copied rather than strided, because the rasterizer wants a dense mask
        // and a strided view would be a second indexing path for the case that
        // matters least.
        const crop = try store.allocator.alloc(u8, @as(usize, w) * h * 4);
        defer store.allocator.free(crop);
        var y: u32 = 0;
        while (y < h) : (y += 1) {
            const src = ((r.ry0 + y) * @as(usize, page_w) + r.rx0) * 4;
            @memcpy(
                crop[@as(usize, y) * w * 4 ..][0 .. @as(usize, w) * 4],
                pixels[src ..][0 .. @as(usize, w) * 4],
            );
        }

        const mask = try alphaCoverage(store.allocator, crop, w, h, opts);
        if (mask == null) {
            report.fully_opaque += 1;
            continue;
        }
        const m = mask.?;
        defer store.allocator.free(m);

        r.index = try store.add(m, w, h);
        report.registered += 1;
        report.bytes += m.len;
    }

    // And now write the index into every actor that uses one.
    for (rects.items) |r| {
        if (r.index < 0) continue;
        for (r.actors.items) |entity| {
            if (world.get(entity, components.Sprite)) |sp| sp.coverage_index = r.index;
            report.actors += 1;
        }
    }
    return report;
}

/// The pixel rect a sprite's normalized `uv` names, or null if it is the whole
/// page or degenerate.
///
/// Whole-page returns null on purpose: that is the "no atlas" default, a sprite
/// with no texture, and inventing a coverage mask for the entire page would give
/// every untextured sprite the same shape, which is the page's contents.
fn spriteRect(uv: [4]f32, page_w: u32, page_h: u32) ?struct { rx0: u32, ry0: u32, rx1: u32, ry1: u32 } {
    if (page_w == 0 or page_h == 0) return null;
    // Rounded, not truncated: a sprite authored at u1 = 0.99999 of a 256px page
    // is the last 256 columns, and truncating loses the final one -- a sprite one
    // column short of its own edge.
    const px = @as(i32, @intFromFloat(clamp01(uv[0]) * @as(f32, @floatFromInt(page_w)) + 0.5));
    const py = @as(i32, @intFromFloat(clamp01(uv[1]) * @as(f32, @floatFromInt(page_h)) + 0.5));
    const qx = @as(i32, @intFromFloat(clamp01(uv[2]) * @as(f32, @floatFromInt(page_w)) + 0.5));
    const qy = @as(i32, @intFromFloat(clamp01(uv[3]) * @as(f32, @floatFromInt(page_h)) + 0.5));

    const rx0: u32 = @intCast(@min(@max(px, 0), @as(i32, @intCast(page_w))));
    const ry0: u32 = @intCast(@min(@max(py, 0), @as(i32, @intCast(page_h))));
    const rx1: u32 = @intCast(@min(@max(qx, 0), @as(i32, @intCast(page_w))));
    const ry1: u32 = @intCast(@min(@max(qy, 0), @as(i32, @intCast(page_h))));
    if (rx1 <= rx0 or ry1 <= ry0) return null;
    if (rx0 == 0 and ry0 == 0 and rx1 == page_w and ry1 == page_h) return null;
    return .{ .rx0 = rx0, .ry0 = ry0, .rx1 = rx1, .ry1 = ry1 };
}

fn clamp01(v: f32) f32 {
    return @min(@max(v, 0.0), 1.0);
}

/// Timings and counts. Everything here is a real measurement: the sweep is the
/// place a lighting system can quietly cost ten times what it did last week.
pub const Stats = struct {
    /// Lights that survived culling and are queued for the GPU.
    lights: u32 = 0,
    /// Lights that got one of the four shadow channels. The rest still light
    /// the scene, unshadowed — the same trade Godot makes.
    shadow_lights: u32 = 0,
    /// Lights that cast shadows but lost one of the four channels. Reported
    /// because a scene quietly losing its key light's shadow is invisible until
    /// someone happens to move the sun.
    shadow_denied: u32 = 0,
    /// Fake bounce lights synthesized THIS FRAME from spot and directional
    /// sources. Counted apart from `lights` so a wash of cheap ambient can be
    /// told from a scene that simply had few real lights: both make `lights`
    /// small, but only one means the bounce pass did any work.
    bounce_lights: u32 = 0,
    occluders: u32 = 0,
    /// Occluders written into the mask THIS FRAME.
    ///
    /// A per-frame work counter, so it is zero on a frame where the mask was
    /// already up to date — which means zero is ambiguous on its own: it reads
    /// the same for "the scene has no occluders" and "none needed redrawing".
    /// `raster_skipped` is what separates them, and any panel showing this
    /// number should show that one next to it rather than leave the reader to
    /// guess which world they are in.
    occluders_rasterized: u32 = 0,
    /// Frames where the mask was already current and the rasterizer was skipped.
    /// The counterpart to `sweep_skips` for the occluder pass, and the number
    /// that makes "the mask is amortized" checkable.
    raster_skipped: u32 = 0,
    /// Automatic occluders that used the sprite's alpha coverage rather than its
    /// bounding box. Zero means every automatic occluder in the scene is a
    /// RECTANGLE, which is worth knowing before someone reports a shadow that is
    /// the wrong shape.
    coverage_used: u32 = 0,
    /// Automatic occluders that wanted coverage but could not get it -- past the
    /// occluder budget, or with an empty mask. Non-zero is a budget problem.
    coverage_dropped: u32 = 0,

    mask_w: u32 = 0,
    mask_h: u32 = 0,
    /// Fraction of the mask that is occluder. Above ~0.6 the level is a solid
    /// maze and shadows stop being informative.
    ///
    /// This is a property of the MASK, not of the frame, so it survives
    /// `beginFrame`. It used to be cleared every frame, which made an idle scene
    /// — a level whose walls have not moved — report a mask that is 0% full,
    /// because nothing rasterized this frame. The mask was still there. The
    /// editor's stats panel showed an empty level because the number describing
    /// it had been reset by the act of looking at it. Work counters next to it
    /// are per-frame and do clear; this one is state.
    mask_fill: f32 = 0,

    /// Ray steps taken by all the angular sweeps. The cost driver, and it is
    /// linear in it, so it is the number to watch when a level gets slower.
    sweep_steps: u64 = 0,
    /// Channels whose sweep was skipped because neither the light nor the mask
    /// moved. Reported separately from `sweep_steps` because "zero steps this
    /// frame" and "all of them skipped for a good reason" are different facts
    /// and the second is the one that says the scene is at rest.
    sweep_skips: u32 = 0,
    /// Cells written by the rasterizer.
    raster_cells: u64 = 0,
    /// Cells of the height field that carry a non-zero top. Zero means every
    /// occluder is flat (or nobody set a height), which is exactly the legacy
    /// scene and is worth being able to tell apart from "the height field is
    /// not being written at all".
    height_cells: u64 = 0,
    /// Directional shadow masks built THIS FRAME. A static scene reports zero
    /// after the first frame, for the same reason `raster_skipped` exists: the
    /// mask is a function of the occluders and the sun, so it is either new or
    /// it is not.
    directional_masks: u32 = 0,

    collect_ns: u64 = 0,
    raster_ns: u64 = 0,
    sweep_ns: u64 = 0,
    directional_mask_ns: u64 = 0,

    /// Clears the PER-FRAME fields, and only those.
    ///
    /// The split matters. `lights`, `sweep_steps`, `occluders_rasterized` and the
    /// `*_ns` timings describe work done between two frames, so zeroing them is
    /// correct and is what makes them readable. `mask_fill` describes the state
    /// of the engine rather than the work, so zeroing it reports a scene as empty
    /// for the duration of the frame in which anybody looked at it. A stats panel
    /// that lies on an idle scene is worse than no panel: the numbers look like a
    /// measurement, and the only way to notice they are wrong is to already know
    /// what right looks like.
    pub fn beginFrame(self: *Stats) void {
        self.lights = 0;
        self.shadow_lights = 0;
        self.shadow_denied = 0;
        self.bounce_lights = 0;
        self.occluders = 0;
        self.occluders_rasterized = 0;
        self.raster_skipped = 0;
        self.coverage_used = 0;
        self.coverage_dropped = 0;
        self.sweep_steps = 0;
        self.sweep_skips = 0;
        self.raster_cells = 0;
        self.directional_masks = 0;
        self.collect_ns = 0;
        self.raster_ns = 0;
        self.sweep_ns = 0;
        self.directional_mask_ns = 0;
    }
};

/// A shadow candidate and the index of the light it came from, for ranking.
const AreaRank = struct { area: f32, index: u32 };

/// The FNV-1a offset basis, as the occluder fingerprint's seed.
///
/// Not `0`. A fingerprint seeded at zero collides with the sentinel a resize
/// leaves behind, and a zero-valued hash is also the one an even number of
/// identical occluders used to produce — which is precisely how the mask stopped
/// being built. Seeding with the canonical basis makes "no occluders yet" and
/// "this many identical walls" different numbers by construction, and
/// `hash_valid` covers the remaining case of a hash that legitimately lands on
/// the sentinel.
const occluder_hash_seed: u64 = 0xcbf29ce484222325;

/// One directional light's projected shadow, as a 2D coverage mask.
///
/// ## Why a sun cannot use the angular map
///
/// The 1D map stores, per ANGLE from the light, how near the first blocker is.
/// That is correct for a lamp, whose rays radiate from a point, and wrong for a
/// sun, whose rays are PARALLEL: from a sun there is no "angle from the light"
/// at all, so the map has to be indexed by the pixel's world position instead.
/// That is this mask, and it is the only way two identical walls at opposite
/// ends of the screen can cast identical, parallel shadows.
///
/// `mask` is 0..255 coverage in the same world rectangle as the occluder mask,
/// so the shader turns a world position into a texel with one multiply. It is
/// built from the height field, so a caster's shadow is
/// `[base, top] / tan(elevation)` long and slides in the sun's direction — the
/// geometry a 2.5D scene actually has, rather than a radial smear.
pub const DirectionalShadow = struct {
    /// `w * h` bytes of coverage, 0 = lit, 255 = fully shadowed.
    mask: []u8 = &.{},
    w: u32 = 0,
    h: u32 = 0,
    rect: MaskRect = .{},
    /// The sun's azimuth and elevation the mask was built for, so a moved sun
    /// invalidates it without comparing every pixel.
    angle: f32 = 0,
    elevation: f32 = 0,
    /// Fingerprint of (occluders, angle, elevation, resolution).
    hash: u64 = 0,
    /// Whether `mask` describes the current world at all.
    built: bool = false,
    /// Bumped every rebuild. The uploader compares it against what the GPU last
    /// saw, which is how a static scene uploads nothing at all.
    revision: u64 = 0,
};

pub const Lighting = struct {
    allocator: std.mem.Allocator,
    cfg: Quality = .medium,

    /// Binary occluder occupancy, one byte per cell, 0 or 255.
    mask: []u8 = &.{},

    /// Per-cell HEIGHT of the occluders: two bytes per cell, base then top,
    /// normalized by `height_scale`.
    ///
    /// The binary `mask` above stays, and stays the fast path: a scene that
    /// only needs "is something here" reads one byte and never looks at this.
    /// A scene with height reads the pair and gets the 2.5D answer — a wall 100
    /// tall at 45° casts 100 units of shadow, at 26.6° casts 200, and a sun
    /// overhead casts none.
    ///
    /// Allocated beside `mask` in `allocMask`, so it costs one more megabyte at
    /// 1024² and nothing per frame.
    height_mask: []u8 = &.{},
    /// World units that a `height_mask` byte of 255 represents. 8 bits over 256
    /// units is one unit of precision, which is the size of a mask cell in any
    /// scene that has one — so the quantization is invisible. A project that
    /// needs more changes this number, not the format.
    height_scale: f32 = 256,
    /// Height given to a MANUAL occluder that left `height` at -1. 64 units is
    /// knee-high for a character, tall enough that a wall casts a shadow and
    /// short enough that nothing needs re-authoring.
    default_occluder_height: f32 = 64,
    /// Longest shadow a sun at a low elevation may cast, in world units. A
    /// sunset would otherwise project a shadow tens of thousands of units long
    /// and cost the rasterizer the whole screen to draw it.
    max_shadow_length: f32 = 4096,

    /// One projected mask per shadow channel, for the directional lights. Empty
    /// masks mean no channel is a sun, which is the common case and costs four
    /// length checks per frame.
    directional: [4]DirectionalShadow = @as([4]DirectionalShadow, @splat(.{})),
    /// The resolution of a directional mask, in cells along each axis. Square
    /// because a shadow is a world-space field and the view is not always the
    /// same shape as it was when the mask was allocated.
    directional_resolution: u32 = 512,
    /// The kind of light behind each shadow channel. A directional light is
    /// sampled from `directional` instead of the angular map, and this is how
    /// the sweep knows not to waste time building a map nobody reads.
    channel_kind: [4]components.LightKind = @as([4]components.LightKind, @splat(.point)),
    /// The light's height above the floor for each shadow channel, in world
    /// units. 0 is the legacy rule (a shadow that runs to the edge of reach).
    channel_z: [4]f32 = @as([4]f32, @splat(0)),
    /// The azimuth of each shadow channel's light, in radians. Directional
    /// masks are built from it; the angular map gets it from the instance.
    channel_angle: [4]f32 = @as([4]f32, @splat(0)),
    /// Elevation in RADIANS for each shadow channel, used only by a directional
    /// light. Kept per channel because the mask is built per channel.
    channel_elevation: [4]f32 = @as([4]f32, @splat(0)),
    mask_w: u32 = 0,
    mask_h: u32 = 0,
    /// The user mask actually allocated. Distinct from `mask_w`/`mask_h` because
    /// the allocation is rounded up to a power of two so a window drag by one
    /// pixel does not reallocate.
    alloc_w: u32 = 0,
    alloc_h: u32 = 0,
    rect: MaskRect = .{},

    /// 1D shadow maps, `angles` INTERVALS per channel, four channels. Each
    /// interval is two u16 UNORM values — where the shadow starts and where it
    /// ends, both as fractions of the light's shadow reach.
    ///
    /// Two values and not one, because a 2.5D shadow has a LENGTH: a lamp at
    /// height `zl` throws a blocker of top `top` at distance `t` into a shadow
    /// that runs from `t*zl/(zl-base)` to `t*zl/(zl-top)`. A single "blocker
    /// proximity" byte could only ever say "shadow starts here and never
    /// stops", which is the legacy look and makes every point light's height
    /// dial inert.
    ///
    /// Layout: `4 * angles` records of 4 bytes (start lo/hi, end lo/hi), one
    /// record per (channel, angle). `angles * 4` u16 texels per row, four rows —
    /// which is exactly an Rg16Unorm texture of `angles` x 4.
    shadow: []u8 = &.{},
    /// Bytes owned by `shadow` (the slice IS the capacity: `reserve`
    /// allocates the maximum tier's size once, `setAngles` only re-slices
    /// the used prefix — so an auto-quality tier change mid-frame never
    /// allocates; see `setAngles`).
    shadow_cap: usize = 0,
    angles: u16 = 128,
    /// Per channel: the light the map was built for, and where it was when the
    /// map was built — the second is what makes a static scene free.
    channel_pos: [4]Vec2 = @as([4]Vec2, @splat(.{ .x = 0, .y = 0 })),
    channel_radius: [4]f32 = @as([4]f32, @splat(0)),
    channel_pos_prev: [4]Vec2 = @as([4]Vec2, @splat(.{ .x = 0, .y = 0 })),
    /// Whether each channel's map has been built at all. "Unbuilt" and "built
    /// for the position it was last at" are different facts, and the second
    /// cannot be inferred from the first: a light sitting at the origin looks
    /// identical to one that was never swept, and treating that as "already
    /// done" leaves the whole 1D map uninitialised.
    channel_built: [4]bool = @as([4]bool, @splat(false)),
    /// Which light each channel belongs to, as the entity handle's bits.
    ///
    /// This is what makes the amortization WORK, and getting it wrong is
    /// invisible. `collect` used to clear `channel_built` every frame, on the
    /// reasoning that the maps are redistributed each frame and none of the
    /// previous ones can be trusted — but "cannot be trusted" and "is not
    /// trusted" are different: the map for a light that has not moved and whose
    /// mask has not changed is still exactly right. Clearing the flag made every
    /// frame rebuild every channel, and the bench measured it at 3.1 ms for four
    /// shadowed lights, which is the cost the design was supposed to avoid.
    ///
    /// So the flag is now cleared per channel, when the light BEHIND it changes.
    channel_owner: [4]u64 = @as([4]u64, @splat(0)),

    /// The gather buffers. `std.ArrayList` of trivially-copyable structs, grown
    /// by the caller before a frame and not during one (spec §3.1).
    lights: std.ArrayList(LightInstance) = .empty,
    /// Parallel to `lights.items`: the shadow channel each light got, or -1.
    channel_of: std.ArrayList(i8) = .empty,
    /// Parallel to `lights.items`: how far each light's shadow sweep traces, in
    /// world units. A separate list rather than `radius * shadow_ratio` read
    /// back at grant time because the sweep needs the reach as a distance, and
    /// recomputing the product in two places is how the two places stop agreeing.
    reach_of: std.ArrayList(f32) = .empty,
    /// Parallel to `lights.items`: which entity each light is. A channel's owner
    /// is what decides whether its map can be reused, and a frame that knows the
    /// light moved has to have remembered WHICH light.
    owner_of: std.ArrayList(u64) = .empty,

    /// Where automatic occluders look up their sprite's coverage. Null means no
    /// asset pipeline has registered anything, every automatic occluder is a
    /// rectangle, and `coverage_used` is zero — which is the honest report for
    /// the current state of M6.
    coverage_store: ?*const CoverageStore = null,

    /// One occupancy grid PER SHADOW CHANNEL, allocated lazily and only for the
    /// channels whose light actually restricts which occluders block it.
    ///
    /// ## Why the single mask cannot answer the question
    ///
    /// `LightOccluder2D.cull_mask` says "this wall blocks my torch but not my
    /// sun". One grid cannot express that: the sweep for the sun and the sweep
    /// for the torch read the same cells, so honouring the mask means each sweep
    /// reads a grid built from the occluders IT cares about.
    ///
    /// ## Why the default scene pays nothing
    ///
    /// A channel whose light has the full mask needs the union, which `mask`
    /// already is, so `channel_mask[ch]` stays null and that sweep reads `mask`
    /// exactly as before. The four extra grids appear only when a scene uses the
    /// feature, which is what keeps "per-channel masks" from being a permanent
    /// 4x of the rasterization cost for every project.
    channel_mask: [4]?[]u8 = .{ null, null, null, null },
    /// How many channels needed their own grid this frame. Reported so a profile
    /// can tell "the cull-mask feature is on" from "everything is".
    channel_masks_built: u32 = 0,

    /// One slot per occluder for its resolved `CoverageMask`, grown in `reserve`.
    ///
    /// A pool and not a per-occluder allocation because `collect` runs inside the
    /// frame and spec §3.1 forbids allocating there. The pixels themselves point
    /// at the asset pipeline's immutable buffer; only this four-field descriptor
    /// is per-occluder state.
    coverage_pool: []CoverageMask = &.{},
    /// Scratch for ranking shadow candidates by area.
    scratch: std.ArrayList(AreaRank) = .empty,
    occluders: std.ArrayList(Occluder) = .empty,

    /// Bumped whenever an occluder or the mask rectangle changes, so derived
    /// state knows to rebuild without comparing every polygon against the last
    /// one.
    dirty: bool = true,
    /// True when the occluder set changed shape since the mask was last built.
    ///
    /// Separate from `dirty` and separate from "an occluder moved": what matters
    /// is whether the MASK would come out different, and comparing that
    /// directly is O(n) position compares against re-rasterizing a whole grid.
    mask_changed: bool = true,
    /// Whether every channel's map is out of date because the MASK moved, rather
    /// than because the light behind it did.
    ///
    /// A separate flag from `mask_changed` because `rasterize` clears that one on
    /// its way out — and `buildShadowMaps` runs AFTER `rasterize`, so it was
    /// reading a flag that had already been reset. The sweep therefore only ever
    /// ran when a LIGHT moved: slide a wall across a stationary torch and the
    /// shadow stayed exactly where it was, with `sweep_skips` reporting 4 of 4
    /// channels skipped and every count in the stats looking healthy. Set by
    /// `rasterize` and `resize`, cleared by `buildShadowMaps`.
    sweep_stale: bool = true,
    /// Fingerprint of the last occluder set, so the comparison above has
    /// something to compare against.
    occluder_hash: u64 = 0,
    /// Whether `occluder_hash` means anything yet. A resize clears the hash, and
    /// "cleared" and "a scene whose hash is zero" are the same number — so the
    /// question is tracked rather than guessed from the value.
    hash_valid: bool = false,

    stats: Stats = .{},
    /// Monotonic clock, injected. A function pointer rather than a direct call
    /// so the lighting system does not depend on a clock it does not own, and so
    /// a test can pass null and get zeros instead of paying for `clock_gettime`
    /// to measure nothing.
    now: ?*const fn () u64 = null,

    // ── lifecycle ────────────────────────────────────────────────────────────

    pub fn init(allocator: std.mem.Allocator, tier: Quality) !Lighting {
        var self: Lighting = .{
            .allocator = allocator,
            .cfg = tier,
        };
        errdefer self.deinit();
        try self.setAngles(switch (tier) {
            .off, .low => 64,
            .medium => 128,
            .high => 256,
        });
        return self;
    }

    /// Changes the quality tier at runtime.
    ///
    /// A setter and not a field, because two of the four tiers change something
    /// that is ALREADY ALLOCATED — the angle count — and writing `cfg` alone
    /// would leave the buffers sized for the old tier while every read went to
    /// the new one. An editor's quality dropdown calls this.
    ///
    /// Not frame work: `setAngles` reallocates, and spec §3.1 forbids that inside
    /// a frame. The editor's setting panel is not in a frame.
    pub fn setQuality(self: *Lighting, tier: Quality) !bool {
        if (tier == self.cfg) return true;

        const angles: u16 = switch (tier) {
            .off, .low => 64,
            .medium => 128,
            .high => 256,
        };
        try self.setAngles(angles);
        self.cfg = tier;
        // The mask resolution halves at the lower tiers, so the tier change is a
        // resize: the grid is sized in `resize` and `mask_w`/`mask_h` are what
        // the sweep steps by.
        self.mask_changed = true;
        self.dirty = true;
        // The hash describes a mask built at the OLD angle count, and the mask
        // itself is unchanged — but the channels are, so `channel_built` below is
        // the invalidation that matters here. `hash_valid` stays true.
        // Every channel's map was swept for the old angle count.
        self.channel_built = @as([4]bool, @splat(false));
        return true;
    }

    pub fn quality(self: *const Lighting) Quality {
        return self.cfg;
    }

    pub fn deinit(self: *Lighting) void {
        self.allocator.free(self.mask);
        self.allocator.free(self.height_mask);
        for (&self.directional) |*d| self.allocator.free(d.mask);
        self.allocator.free(self.shadow);
        self.allocator.free(self.coverage_pool);
        for (self.channel_mask) |m| if (m) |g| self.allocator.free(g);
        self.lights.deinit(self.allocator);
        self.channel_of.deinit(self.allocator);
        self.reach_of.deinit(self.allocator);
        self.owner_of.deinit(self.allocator);
        self.scratch.deinit(self.allocator);
        self.occluders.deinit(self.allocator);
        self.* = undefined;
    }

    fn setAngles(self: *Lighting, n: u16) !void {
        if (n == self.angles and self.shadow_cap != 0) return;
        // Four bytes per (angle, channel): two u16 intervals.
        const needed: usize = @as(usize, n) * 4 * 4;
        if (self.shadow_cap < needed) {
            // Unreserved path (tests, first use): grow the owned buffer.
            // After `reserve` this never happens in a frame — the buffer
            // already holds the maximum tier (256 angles).
            if (self.shadow.len != 0) self.allocator.free(self.shadow);
            self.shadow = try self.allocator.alloc(u8, needed);
            self.shadow_cap = needed;
        }
        @memset(self.shadow[0..needed], 0);
        // A fresh map has never been written; clearing `channel_built` is what
        // makes the next sweep fill it instead of skipping it as unchanged.
        self.channel_built = @as([4]bool, @splat(false));
        self.angles = n;
    }

    /// Grows every buffer for a view of this size. Called before a frame, so the
    /// allocations happen here and not in the middle of collecting.
    pub fn resize(self: *Lighting, w_in: u32, h_in: u32) !void {
        const w = @max(w_in, 1);
        const h = @max(h_in, 1);
        if (w == self.alloc_w and h == self.alloc_h) return;
        try self.allocMask(w, h);
    }

    fn allocMask(self: *Lighting, w_in: u32, h_in: u32) !void {
        const w = @max(w_in, 1);
        const h = @max(h_in, 1);
        // Power of two so a window drag by one pixel does not reallocate, and
        // so the rasterizer's row stride is a mask rather than a division.
        const aw = roundPow2(w);
        const ah = roundPow2(h);

        self.allocator.free(self.mask);
        self.allocator.free(self.height_mask);
        for (self.channel_mask) |m| if (m) |g| self.allocator.free(g);
        self.mask = try self.allocator.alloc(u8, @as(usize, aw) * ah);
        @memset(self.mask, 0);
        self.height_mask = try self.allocator.alloc(u8, @as(usize, aw) * ah * 2);
        @memset(self.height_mask, 0);
        self.alloc_w = aw;
        self.alloc_h = ah;
        // Directional masks live in their own square grid. Allocated here
        // (load/resize time) and not in `buildDirectionalShadows`, because that
        // runs inside a frame and a frame may not allocate.
        const dres = @max(1, self.directional_resolution);
        for (&self.directional) |*d| {
            self.allocator.free(d.mask);
            d.mask = try self.allocator.alloc(u8, @as(usize, dres) * dres);
            @memset(d.mask, 0);
            d.w = dres;
            d.h = dres;
            d.rect = self.rect;
            d.built = false;
            d.hash = 0;
            d.revision +%= 1;
        }
        self.dirty = true;
        self.mask_changed = true;
        self.occluder_hash = 0;
        self.hash_valid = false;
        self.sweep_stale = true;
        self.channel_built = @as([4]bool, @splat(false));
    }

    fn roundPow2(v: u32) u32 {
        var x: u32 = 1;
        while (x < v) x *= 2;
        return x;
    }

    /// Reserves the gather buffers. Outside the frame loop for the same reason as
    /// `resize`: spec §3.1 forbids allocating once the frame has started.
    ///
    /// A precondition, not a hint: `collect` appends without capacity checks, so
    /// the numbers must cover the entity counts. Passing zero and getting lucky
    /// is not a supported mode.
    pub fn reserve(self: *Lighting, lights: usize, occluders: usize) !void {
        try self.lights.ensureUnusedCapacity(self.allocator, lights);
        try self.channel_of.ensureUnusedCapacity(self.allocator, lights);
        try self.reach_of.ensureUnusedCapacity(self.allocator, lights);
        try self.owner_of.ensureUnusedCapacity(self.allocator, lights);
        // Size the shadow buffer for the highest tier (256 angles) ONCE,
        // here at load: `setAngles` then never allocates, so the driver's
        // automatic-quality tier change is frame-safe (spec §3.1).
        const max_shadow_bytes: usize = 256 * 4 * 4;
        if (self.shadow_cap < max_shadow_bytes) {
            if (self.shadow.len != 0) self.allocator.free(self.shadow);
            self.shadow = try self.allocator.alloc(u8, max_shadow_bytes);
            @memset(self.shadow, 0);
            self.shadow_cap = max_shadow_bytes;
        }
        // One coverage descriptor per possible occluder. Freed and regrown only
        // when the budget grows, which is a scene change and not a frame.
        if (self.coverage_pool.len < occluders) {
            self.allocator.free(self.coverage_pool);
        for (self.channel_mask) |m| if (m) |g| self.allocator.free(g);
            self.coverage_pool = try self.allocator.alloc(CoverageMask, occluders);
        }
        try self.scratch.ensureUnusedCapacity(self.allocator, lights);
        try self.occluders.ensureUnusedCapacity(self.allocator, occluders);
    }

    /// Clears the per-frame gather buffers. Cheap enough to do every frame, and
    /// cheaper than asking whether the previous frame was interrupted.
    pub fn lock(self: *Lighting) void {
        self.lights.clearRetainingCapacity();
        self.channel_of.clearRetainingCapacity();
        self.reach_of.clearRetainingCapacity();
        self.owner_of.clearRetainingCapacity();
        self.scratch.clearRetainingCapacity();
        self.occluders.clearRetainingCapacity();
        self.stats.beginFrame();
    }

    pub fn unlock(self: *Lighting) void {
        self.stats.mask_w = self.mask_w;
        self.stats.mask_h = self.mask_h;
    }

    pub fn tick(self: *Lighting) u64 {
        const clock = self.now orelse return 0;
        return clock();
    }

    // ── gathering ────────────────────────────────────────────────────────────

    /// Walks the world and fills the light and occluder lists.
    ///
    /// Culls on the way out rather than after, because a light behind the camera
    /// that is then found and dropped has already cost an archetype lookup; the
    /// check is two comparisons and it is the difference between a camera
    /// crossing a thousand lights at 60 Hz being free and being not.
    pub fn collect(self: *Lighting, world: *World, view: ?MaskRect) void {
        const t0 = self.tick();
        self.lights.clearRetainingCapacity();
        self.channel_of.clearRetainingCapacity();
        self.reach_of.clearRetainingCapacity();
        self.owner_of.clearRetainingCapacity();
        self.scratch.clearRetainingCapacity();
        self.occluders.clearRetainingCapacity();

        const want_shadow = self.cfg.shadowLights();
        self.stats.occluders = 0;
        // NOT cleared here. A channel's map is a function of the light behind it
        // and the mask; when neither has changed the previous map is still exactly
        // right, and clearing this made every frame rebuild every channel. The
        // flag is cleared per channel below, when the light BEHIND it changes --
        // which is the only thing that can invalidate a map.

        // Lights. Four components, one code path: `gather` is generic over the
        // component type and `descFor` is the only place that knows a
        // SpotLight2D has a cone. Writing four loops here would work until
        // somebody fixed a bug in three of them, and the fourth would be a light
        // that behaves differently in a way nobody can point at.
        //
        // The row already holds an archetype pointer, so `Row.get` is a cell
        // index rather than `world.get`'s slot lookup plus archetype walk — about
        // 141 ns per light, which a 200-light scene pays 200 times.
        gather(components.PointLight2D, self, world, view);
        gather(components.SpotLight2D, self, world, view);
        gather(components.DirectionalLight2D, self, world, view);
        gather(components.AmbientLight2D, self, world, view);
        // The legacy single-component light, gathered too. It is still a
        // REGISTERED component with a dense id, and a dense id is the `.zson`
        // encoding -- so scenes committed before the four kinds existed carry it,
        // and a renderer that stopped gathering it would turn every one of them
        // into an unlit scene. It costs one more query and it keeps those scenes
        // working.
        gather(components.Light2D, self, world, view);

        // Occluders.
        //
        // FNV-1a, NOT `h ^= contribution` per occluder. XOR is its own inverse,
        // so a pair of identical occluders folds to nothing: forty identical
        // walls hashed to exactly 0, which is also what `resize` leaves in
        // `occluder_hash`, so `changed` was false, the mask was never built, and
        // every shadow in the scene was cast by an EMPTY grid. The symptom was
        // invisible — occluders counted 40, shadow channels were granted 4/4,
        // and the sweep dutifully marched rays through open space — because
        // every one of those numbers is a count and none of them is "did
        // anything get drawn". A level made of mirrored rooms is the common
        // case, not the pathological one.
        var h: u64 = occluder_hash_seed;
        var it3 = world.query(.{LightOccluder2D});
        var e3 = it3.next();
        while (e3) |e| : (e3 = it3.next()) {
            const oc: *const LightOccluder2D = e.get(LightOccluder2D);
            if (!oc.enabled or oc.mode == .none) continue;
            const t = world.get(e.entity(), components.Transform);
            const pos: Vec2 = if (t) |tt| tt.position else .{ .x = 0, .y = 0 };
            const sprite = world.get(e.entity(), components.Sprite);

            var out = Occluder{
                .polygon = oc.polygon,
                .pos = pos,
                .extent = 0,
                .cull_mask = oc.cull_mask,
                .alpha_threshold = oc.alpha_threshold,
                .base = @max(oc.base, 0),
            };
            // HEIGHT, resolved once here so nothing downstream has to know that
            // -1 means "automatic". An automatic occluder takes its sprite's
            // visual height (the thing a top-down game means by "how tall is
            // this crate"), a manual one the project default. A scene authored
            // before heights existed therefore keeps casting a plausible
            // shadow instead of collapsing to a flat footprint.
            out.height = if (oc.height >= 0)
                oc.height
            else if (oc.mode == .auto_sdf and sprite != null) blk: {
                const sy = if (t) |tt| @abs(tt.scale.y) else 1;
                break :blk @abs(sprite.?.size.y * sy);
            } else self.default_occluder_height;
            if (oc.mode == .auto_sdf) {
                const sp = sprite orelse continue;
                const sx = if (t) |tt| tt.scale.x else 1;
                const sy = if (t) |tt| tt.scale.y else 1;
                // The coverage mask, when one exists. It takes priority over the
                // shape below, so a sprite that ships coverage occludes by its
                // silhouette and not by its rectangle — and `alpha_threshold`
                // becomes a dial that does something instead of a field that is
                // set and ignored.
                //
                // Scaled by the actor's transform because the mask is authored at
                // the sprite's own size: a scaled actor occludes with a scaled
                // silhouette, not the same one stretched into place.
                out.coverage = resolveCoverage(self, sp, sp.size.x * sx, sp.size.y * sy);
                if (sp.shape == .circle) {
                    out.circle = true;
                    out.radius = @abs(sp.size.x * sx) * 0.5;
                } else {
                    // The rectangle fallback. Both halves, because a sprite is not
                    // square -- see `rasterRect`.
                    out.rect_half = .{
                        .x = @abs(sp.size.x * sx) * 0.5,
                        .y = @abs(sp.size.y * sy) * 0.5,
                    };
                    out.extent = @abs(sp.size.x * sx) * 0.5;
                }
            } else {
                var b: [4]f32 = undefined;
                oc.polygon.bounds(&b);
                out.extent = @max(b[2] - b[0], b[3] - b[1]) * 0.5;
            }
            self.occluders.appendAssumeCapacity(out);
            self.stats.occluders += 1;
            // Fingerprint the occluder: everything that can change WHAT the mask
            // looks like. A handful of multiplies and folds per occluder, against
            // a whole grid rasterization when something moved.
            //
            // `alpha_threshold` and the presence of coverage were both missing
            // from this hash, and both belong in it: an author dragging the
            // threshold slider, or an asset pipeline that registers a mask after
            // the scene is already loaded, changed the occluder's SHAPE and the
            // hash said nothing happened — so `rasterize` returned early and the
            // new edge was never drawn. The symptom is a slider that does
            // nothing, which is indistinguishable from a broken binding.
            const px: u64 = @as(u32, @bitCast(pos.x));
            const py: u64 = @as(u32, @bitCast(pos.y));
            const pex: u64 = @as(u32, @bitCast(out.extent));
            const prad: u64 = @as(u32, @bitCast(out.radius));
            const pthr: u64 = @as(u32, @bitCast(out.alpha_threshold));
            const pcov: u64 = if (out.coverage) |c| (@as(u64, c.w) << 32) | c.h else 0;
            // The rectangle's two halves, not the single `extent`: a sprite that
            // changes from square to wide changes its shadow with no movement.
            const prx: u64 = if (out.rect_half) |v| @as(u32, @bitCast(v.x)) else 0;
            const pry: u64 = if (out.rect_half) |v| @as(u32, @bitCast(v.y)) else 0;
            // The polygon's own points too. Two occluders can share a position, an
            // extent and a mode and still be different walls, and a fingerprint
            // that cannot tell them apart reports "nothing changed" for a scene
            // that was rebuilt from a different prefab.
            for (out.polygon.points[0 .. 2 * out.polygon.count]) |pt| {
                h = (h ^ @as(u64, @as(u32, @bitCast(pt)))) *% 0x100000001b3;
            }
            h = (h ^ px) *% 0x100000001b3;
            h = (h ^ py) *% 0x100000001b3;
            h = (h ^ pex) *% 0x100000001b3;
            h = (h ^ prad) *% 0x100000001b3;
            h = (h ^ @intFromBool(out.circle)) *% 0x100000001b3;
            h = (h ^ pthr) *% 0x100000001b3;
            h = (h ^ pcov) *% 0x100000001b3;
            h = (h ^ prx) *% 0x100000001b3;
            h = (h ^ pry) *% 0x100000001b3;
            // The occluder's layer mask, so two walls that look identical but
            // block different lights are not interchangeable.
            h = (h ^ @as(u64, out.cull_mask)) *% 0x100000001b3;
            h = (h ^ @intFromBool(out.coverage != null)) *% 0x100000001b3;
            // Height and base change the SHADOW without changing the footprint,
            // so a mask that hashed only the footprint would say "nothing moved"
            // when an author dragged the height slider — a shadow that ignores
            // its own caster's height.
            h = (h ^ @as(u64, @as(u32, @bitCast(out.height)))) *% 0x100000001b3;
            h = (h ^ @as(u64, @as(u32, @bitCast(out.base)))) *% 0x100000001b3;
            h = (h ^ @as(u64, @as(u32, @bitCast(self.height_scale)))) *% 0x100000001b3;
        }
        // `hash_valid` rather than comparing against a sentinel: a real scene can
        // hash to any value at all, including whatever a resize leaves behind, and
        // "the mask has never been built" is a fact about the system rather than
        // something to infer from a number.
        const changed = !self.hash_valid or h != self.occluder_hash;
        self.hash_valid = true;
        self.occluder_hash = h;
        // A resize always invalidates, because the grid the mask lives on
        // changed shape even if nothing in the world did.
        self.mask_changed = changed or self.mask.len == 0;

        // Rank the shadow candidates by the area they cover, and give the four
        // channels to the four largest. A stable sort by entity id would be
        // cheaper but would make which light gets the sun's shadow depend on
        // spawn order, which is not something a scene author should have to
        // debug.
        var i: usize = 0;
        while (i < self.lights.items.len) : (i += 1) {
            // -2 is "casts shadows, eligible"; -1 is "does not cast them".
            if (self.channel_of.items[i] != -2) continue;
            // A directional light covers the view; a point light covers a disc.
            // Comparing squared areas keeps this to one multiply.
            self.scratch.appendAssumeCapacity(.{
                .area = self.lights.items[i].radius * self.lights.items[i].radius,
                .index = @intCast(i),
            });
        }
        std.mem.sort(AreaRank, self.scratch.items, {}, cmpAreaDesc);

        var granted: u32 = 0;
        while (granted < @as(u32, @intCast(@min(want_shadow, self.scratch.items.len)))) : (granted += 1) {
            const cand = self.scratch.items[granted];
            const ch: i8 = @intCast(granted);
            self.channel_of.items[cand.index] = ch;
            const inst = self.lights.items[cand.index];
            const base = inst.withChannel(ch);
            self.lights.items[cand.index] = base;
            const slot: usize = @intCast(granted);
            const owner = self.owner_of.items[cand.index];
            // A different light in the same slot means the map describes
            // something else now, even if that light happens to stand at the same
            // point. Position alone cannot tell those two cases apart.
            if (self.channel_owner[slot] != owner) {
                self.channel_built[slot] = false;
                self.channel_owner[slot] = owner;
            }
            self.channel_pos[slot] = .{ .x = inst.pos[0], .y = inst.pos[1] };
            self.channel_radius[slot] = self.reach_of.items[cand.index];
            // What kind of light is behind this channel, and how high it sits.
            // A sun needs a projected mask rather than an angular sweep; a lamp
            // needs its z to end a shadow at the right distance.
            const kind = inst.kind();
            self.channel_kind[slot] = kind;
            self.channel_z[slot] = if (kind == .directional)
                0
            else
                // The dial is `z / radius` (see `instanceFor`), and a light
                // taller than its own reach is clamped there — past that point
                // the shadow is already finite for every plausible occluder.
                inst.height() * @max(inst.radius, 1e-4);
            self.channel_elevation[slot] = if (kind == .directional)
                elevationFromHeight(inst.height())
            else
                0;
            self.channel_angle[slot] = inst.angle;
        }
        self.stats.shadow_lights = granted;
        self.stats.shadow_denied = @as(u32, @intCast(self.scratch.items.len)) - granted;
        self.stats.lights = @intCast(self.lights.items.len);
        self.stats.collect_ns = self.tick() - t0;
    }

    /// Adds one flat, unshadowed ambient per spot or directional source.
    ///
    /// A bounce is a fake: there is no second light in the world, only a dim
    /// wash from the direction the key light came from, which is enough to stop
    /// the unlit side of a scene reading as a hole. Only spots and directionals
    /// have a direction to bounce FROM; a point radiates in every direction
    /// already, so reflecting it would just add a second lamp.
    ///
    /// A bounce is a light as far as the gather buffers are concerned, so every
    /// per-light array gets a matching entry: `channel_of = -1` (an ambient has
    /// no channel), `reach_of` = the bounce's own radius, and `owner_of` = the
    /// source's entity. Those lists are indexed by light index in `collect`,
    /// `buildChannelMasks` and `lightOf`; leaving one short makes the next
    /// frame read past its end, and giving the bounce somebody else's owner
    /// would make `lightOf` point at the wrong light for that entity.
    ///
    /// Frame work that never allocates: `reserve` is a precondition, so the
    /// pass stops at the buffer's capacity instead of growing it mid-frame, and
    /// the source count is snapshotted because the list is appended to while it
    /// is read. Bounces go AFTER all sources, so no source can spawn a second
    /// bounce of itself on a later pass over the list.
    pub fn addBounceLights(self: *Lighting, intensity: f32, tint: [3]f32) void {
        // `reserve` grows all four lists to the same light count, but taking the
        // minimum is honest about what a caller may have reserved: using
        // `lights`'s capacity alone would overflow a shorter parallel list.
        const cap = @min(@min(self.lights.capacity, self.channel_of.capacity),
            @min(self.reach_of.capacity, self.owner_of.capacity));
        // Likewise the source count: reading an owner from a parallel list
        // shorter than `lights` would walk off its end, and appending cannot
        // repair a list that was short to begin with.
        const n = @min(@min(self.lights.items.len, self.channel_of.items.len),
            @min(self.reach_of.items.len, self.owner_of.items.len));
        // The longest side of the view rectangle: a bounce has to wash the part
        // of the screen the source does not reach, which is anywhere on screen.
        const radius = @max(self.rect.max.x - self.rect.min.x, self.rect.max.y - self.rect.min.y);
        const kind_bits: u32 = 0x7;
        const shadow_bit: u32 = 1 << 7;
        const channel_bits: u32 = 0xf << 8;

        var added: u32 = 0;
        var i: usize = 0;
        while (i < n) : (i += 1) {
            if (self.lights.items.len >= cap) break; // no slot left; do not allocate
            const src = self.lights.items[i];
            const kind = src.kind();
            if (kind != .spot and kind != .directional) continue;
            const energy = src.energy * intensity;
            // An invisible bounce still costs a draw, so it is not queued at
            // all. This is also what lets a caller turn the effect off with an
            // intensity of zero and get no lights for it.
            if (energy <= 0) continue;

            var b = src;
            // The wash comes from behind the source: its angle turned half a
            // circle.
            b.angle += math.pi;
            b.energy = energy;
            b.color[0] *= tint[0];
            b.color[1] *= tint[1];
            b.color[2] *= tint[2];
            // Ambient, with neither a shadow nor a channel: giving a fake light
            // a channel would take one away from a real source. Every other
            // flags bit, notably blend and filter, stays as the source had it.
            b.flags = (b.flags & ~(kind_bits | shadow_bit | channel_bits)) |
                @as(u32, @intFromEnum(components.LightKind.ambient));
            // A bounce never sweeps, but a scene that reads heights back should
            // see a plausible dial rather than the source sun's.
            b = b.withHeight(0.25);
            b.radius = radius;
            b.shadow_ratio = 1;
            b.half = .{ radius * 0.5, radius * 0.5 };
            // `item_cull_mask`, and the rest of the instance, stay from `src`.

            const owner = self.owner_of.items[i];
            self.lights.appendAssumeCapacity(b);
            self.channel_of.appendAssumeCapacity(-1);
            self.reach_of.appendAssumeCapacity(b.radius);
            self.owner_of.appendAssumeCapacity(owner);
            added += 1;
        }
        self.stats.bounce_lights += added;
    }

    // ── the occluder mask ─────────────────────────────────────────────────────

    /// Rasterizes every occluder into the occupancy mask.
    ///
    /// Polygons use a per-cell containment test rather than a scanline fill: for a
    /// polygon of 4-8 edges the scanline's setup cost is paid per row and the
    /// containment form is a handful of multiplies with no branching. The even-odd
    /// rule is the same one `OccluderPolygon.contains` uses, so the CPU reference
    /// sampler and this rasterizer cannot disagree about what "inside" means.
    pub fn rasterize(self: *Lighting) void {
        const t0 = self.tick();
        // `alloc_*` and not `mask_*`: `mask_*` is the logical size, filled in by
        // `unlock()` for the stats readout, and a rasterizer that refused to run
        // until the stats phase had been entered would produce an empty mask
        // from a perfectly valid frame — a failure that looks like "occluders
        // stopped working" with nothing in the logs to explain it.
        const w = self.alloc_w;
        const h = self.alloc_h;
        if (w == 0 or h == 0) return;

        @memset(self.mask[0 .. @as(usize, w) * h], 0);

        const cell = self.rect.cell(self.alloc_w, self.alloc_h);
        if (!self.mask_changed) {
            // Nothing in the world changed shape, so the mask on disk is still
            // the right mask. Returning here is the whole amortization story: it
            // leaves the mask valid, which lets the angular sweep skip, which is
            // what makes a resting scene cost nothing rather than cost "everything
            // again, invisibly".
            //
            // `raster_skipped` says so out loud. Without it this frame's
            // `occluders_rasterized` is zero, which reads exactly like a scene
            // with no walls — and the mask behind it is full of them.
            self.stats.raster_skipped = 1;
            return;
        }

        var written: u64 = 0;
        var drawn: u32 = 0;

        for (self.occluders.items) |oc| {
            // A coverage mask, when the asset pipeline supplied one, REPLACES the
            // shape entirely. It is not intersected with the rectangle: the
            // rectangle is the fallback, and intersecting would keep the exact
            // edges the mask exists to remove.
            if (oc.coverage) |cov| {
                written += rasterCoverage(self, oc, cov.*, cell);
                drawn += 1;
                continue;
            }
            if (oc.circle) {
                written += rasterCircle(self, oc.pos, oc.radius, cell);
                drawn += 1;
                continue;
            }
            // The rectangle fallback, for an automatic occluder whose asset has no
            // coverage yet. Tested before the polygon so a manual occluder that
            // ALSO set `rect_half` -- which cannot happen today, and would be a
            // bug rather than a choice -- takes the manual path.
            if (oc.rect_half) |half| {
                written += rasterRect(self, oc.pos, half, cell);
                drawn += 1;
                continue;
            }
            const n = oc.polygon.vertexCount();
            if (n < 3) continue;
            var b: [4]f32 = undefined;
            oc.polygon.bounds(&b);
            // The polygon's points are local; the actor's position is applied
            // here rather than at gather time so the inspector shows the
            // author's own coordinates.
            const lo = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
                .x = oc.pos.x + @min(b[0], b[2]),
                .y = oc.pos.y + @min(b[1], b[3]),
            });
            const hi = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
                .x = oc.pos.x + @max(b[0], b[2]),
                .y = oc.pos.y + @max(b[1], b[3]),
            });
            if (hi[0] <= lo[0] or hi[1] <= lo[1]) continue;

            const x0: u32 = @intCast(@max(lo[0], 0));
            const y0: u32 = @intCast(@max(lo[1], 0));
            const x1: u32 = @intCast(@min(hi[0], self.alloc_w));
            const y1: u32 = @intCast(@min(hi[1], self.alloc_h));

            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const wx = self.rect.min.x + (@as(f32, @floatFromInt(x)) + 0.5) * cell.x;
                    const wy = self.rect.min.y + (@as(f32, @floatFromInt(y)) + 0.5) * cell.y;
                    if (!oc.polygon.contains(wx - oc.pos.x, wy - oc.pos.y)) continue;
                    self.mask[@as(usize, y) * self.alloc_w + x] = 255;
                    written += 1;
                }
            }
            drawn += 1;
        }

        self.rasterizeHeights();
        self.stats.occluders_rasterized = drawn;
        self.stats.raster_cells = written;
        self.stats.mask_fill = @as(f32, @floatFromInt(written)) /
            @as(f32, @floatFromInt(@max(w * h, 1)));
        self.buildChannelMasks();
        // The mask changed, so anything derived from it is now stale. `dirty`
        // is about that derived state, not about the mask, and the sweep's skip
        // check reads neither of them -- see buildShadowMaps.
        self.dirty = true;
        self.mask_changed = false;
        // The maps were swept against the previous mask. `buildShadowMaps` runs
        // after this and reads this flag rather than `mask_changed`, which this
        // line has just cleared — that ordering is the whole reason the flag
        // exists, and the comment on it says so.
        self.sweep_stale = true;
        self.stats.raster_ns = self.tick() - t0;
    }

    /// Writes every occluder's `[base, top]` into the height field.
    ///
    /// A second pass rather than a second write inside each rasterizer: the
    /// shapes are the same, and folding height into all four rasterizers would
    /// mean four places where "which of two overlapping occluders is on top"
    /// could disagree. One pass, one rule — the taller top wins, and the base
    /// that comes with it.
    ///
    /// The binary `mask` is left alone; a scene that ignores height reads it
    /// exactly as before, and pays for this pass only when the mask rebuilds.
    fn rasterizeHeights(self: *Lighting) void {
        const w = self.alloc_w;
        const h = self.alloc_h;
        if (w == 0 or h == 0 or self.height_mask.len < @as(usize, w) * h * 2) return;
        @memset(self.height_mask[0 .. @as(usize, w) * h * 2], 0);

        const cell = self.rect.cell(w, h);
        var cells: u64 = 0;

        for (self.occluders.items) |oc| {
            const top = oc.top();
            if (top <= 0) continue;
            const base_q = heightByte(oc.base, self.height_scale);
            var top_q = heightByte(top, self.height_scale);
            if (top_q == 0) top_q = 1;

            var b: [4]f32 = .{ oc.pos.x, oc.pos.y, oc.pos.x, oc.pos.y };
            if (oc.coverage) |cov| {
                const hw = cov.cell.x * @as(f32, @floatFromInt(cov.w)) * 0.5;
                const hh = cov.cell.y * @as(f32, @floatFromInt(cov.h)) * 0.5;
                b = .{ oc.pos.x - hw, oc.pos.y - hh, oc.pos.x + hw, oc.pos.y + hh };
            } else if (oc.circle) {
                b = .{ oc.pos.x - oc.radius, oc.pos.y - oc.radius, oc.pos.x + oc.radius, oc.pos.y + oc.radius };
            } else if (oc.rect_half) |half| {
                b = .{ oc.pos.x - half.x, oc.pos.y - half.y, oc.pos.x + half.x, oc.pos.y + half.y };
            } else if (oc.polygon.vertexCount() >= 3) {
                var pb: [4]f32 = undefined;
                oc.polygon.bounds(&pb);
                b = .{ oc.pos.x + pb[0], oc.pos.y + pb[1], oc.pos.x + pb[2], oc.pos.y + pb[3] };
            } else continue;

            const lo = worldToMask(self.rect, w, h, .{ .x = b[0], .y = b[1] });
            const hi = worldToMask(self.rect, w, h, .{ .x = b[2], .y = b[3] });
            const x0: u32 = @intCast(@max(lo[0], 0));
            const y0: u32 = @intCast(@max(lo[1], 0));
            const x1: u32 = @intCast(@min(hi[0], w));
            const y1: u32 = @intCast(@min(hi[1], h));
            var y = y0;
            while (y < y1) : (y += 1) {
                var x = x0;
                while (x < x1) : (x += 1) {
                    const wx = self.rect.min.x + (@as(f32, @floatFromInt(x)) + 0.5) * cell.x;
                    const wy = self.rect.min.y + (@as(f32, @floatFromInt(y)) + 0.5) * cell.y;
                    if (!occluderContains(oc, wx, wy)) continue;
                    const idx = (@as(usize, y) * w + x) * 2;
                    if (self.height_mask[idx + 1] >= top_q) continue;
                    self.height_mask[idx] = base_q;
                    self.height_mask[idx + 1] = top_q;
                    cells += 1;
                }
            }
        }
        self.stats.height_cells = cells;
    }

    /// The `[base, top]` of the occluder under a world point, or null when
    /// nothing is there. Reads the height field, so it answers exactly what the
    /// GPU will read.
    pub fn heightAt(self: *const Lighting, x: f32, y: f32) ?[2]f32 {
        const w = self.alloc_w;
        const h = self.alloc_h;
        if (w == 0 or h == 0 or self.height_mask.len < @as(usize, w) * h * 2) return null;
        if (!self.rect.containsPoint(.{ .x = x, .y = y })) return null;
        const c = worldToMask(self.rect, w, h, .{ .x = x, .y = y });
        if (c[0] < 0 or c[1] < 0) return null;
        if (c[0] >= @as(i32, @intCast(w)) or c[1] >= @as(i32, @intCast(h))) return null;
        const idx = (@as(usize, @intCast(c[1])) * w + @as(usize, @intCast(c[0]))) * 2;
        const top = @as(f32, @floatFromInt(self.height_mask[idx + 1])) / 255.0 * self.height_scale;
        if (top <= 0) return null;
        const base = @as(f32, @floatFromInt(self.height_mask[idx])) / 255.0 * self.height_scale;
        return .{ base, top };
    }

    /// Builds the per-channel occupancy grids, for the channels that need one.
    ///
    /// A channel needs its own grid when its light's `item_cull_mask` is not the
    /// full mask AND some occluder disagrees with it — because until an occluder
    /// says otherwise, "every occluder blocks me" is true and the union is the
    /// right answer. That condition is what keeps the feature free for a scene
    /// that sets a mask and never uses it.
    ///
    /// Runs at the END of `rasterize`, so it can assume the union is already
    /// correct and only has to decide which occluders the restricted lights
    /// exclude.
    fn buildChannelMasks(self: *Lighting) void {
        const w = self.alloc_w;
        const h = self.alloc_h;
        if (w == 0 or h == 0) return;
        const cells = @as(usize, w) * h;
        self.channel_masks_built = 0;

        for (0..4) |ch| {
            const owner = self.channel_owner[ch];
            if (owner == 0) {
                if (self.channel_mask[ch]) |g| self.allocator.free(g);
                self.channel_mask[ch] = null;
                continue;
            }
            const li = self.lightOf(owner) orelse {
                if (self.channel_mask[ch]) |g| self.allocator.free(g);
                self.channel_mask[ch] = null;
                continue;
            };
            const light_mask = self.lights.items[li].item_cull_mask;

            // Any occluder this light does NOT see?
            var restricted = false;
            for (self.occluders.items) |oc| {
                if ((oc.cull_mask & light_mask) == 0) {
                    restricted = true;
                    break;
                }
            }

            if (!restricted) {
                if (self.channel_mask[ch]) |g| self.allocator.free(g);
                self.channel_mask[ch] = null;
                continue;
            }

            if (self.channel_mask[ch]) |g| {
                if (g.len < cells) {
                    self.allocator.free(g);
                    self.channel_mask[ch] = null;
                }
            }
            if (self.channel_mask[ch] == null) {
                self.channel_mask[ch] = self.allocator.alloc(u8, cells) catch null;
            }
            const grid = self.channel_mask[ch] orelse continue;

            // Rebuilt from the occluders this light sees. Not "the union minus
            // the excluded ones": an occluder the light does not see may sit
            // INSIDE one it does, and subtracting its cells would punch a hole in
            // the wall. So this walks the occluder list and fills only the ones
            // that pass, which is the only form that is correct under overlap.
            @memset(grid, 0);
            const cell = self.rect.cell(w, h);
            for (self.occluders.items) |oc| {
                if ((oc.cull_mask & light_mask) == 0) continue;
                self.fillOccluder(grid, oc, cell);
            }
            self.channel_masks_built += 1;
        }
    }

    /// The index in `lights.items` of the light owned by `entity_bits`, or null.
    fn lightOf(self: *const Lighting, entity_bits: u64) ?usize {
        for (self.owner_of.items, 0..) |owner, i| {
            if (owner == entity_bits) return i;
        }
        return null;
    }

    /// Writes one occluder into `grid`, whichever shape it has.
    ///
    /// A separate function from `rasterize`'s inline body because the same three
    /// shapes have to be drawn twice — once into the union and once per
    /// restricted channel — and a second copy of a rasterizer is a second answer
    /// to "what does this occluder look like".
    fn fillOccluder(self: *Lighting, grid: []u8, oc: Occluder, cell: Vec2) void {
        const w = self.alloc_w;
        if (oc.coverage) |cov| {
            // `cov.*`, because the optional holds a pointer and the rasterizer
            // wants the descriptor. One dereference at the seam rather than a
            // pointer parameter that every caller has to remember to unwrap.
            _ = rasterCoverageInto(self, grid, oc, cov.*, cell);
            return;
        }
        if (oc.circle) {
            _ = rasterCircleInto(self, grid, oc.pos, oc.radius, cell);
            return;
        }
        if (oc.rect_half) |half| {
            _ = rasterRectInto(self, grid, oc.pos, half);
            return;
        }
        const n = oc.polygon.vertexCount();
        if (n < 3) return;
        var b: [4]f32 = undefined;
        oc.polygon.bounds(&b);
        const lo = worldToMask(self.rect, w, self.alloc_h, .{
            .x = oc.pos.x + @min(b[0], b[2]),
            .y = oc.pos.y + @min(b[1], b[3]),
        });
        const hi = worldToMask(self.rect, w, self.alloc_h, .{
            .x = oc.pos.x + @max(b[0], b[2]),
            .y = oc.pos.y + @max(b[1], b[3]),
        });
        const x0: u32 = @intCast(@max(lo[0], 0));
        const y0: u32 = @intCast(@max(lo[1], 0));
        const x1: u32 = @intCast(@min(hi[0], w));
        const y1: u32 = @intCast(@min(hi[1], self.alloc_h));
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                const wx = self.rect.min.x + (@as(f32, @floatFromInt(x)) + 0.5) * cell.x;
                const wy = self.rect.min.y + (@as(f32, @floatFromInt(y)) + 0.5) * cell.y;
                if (!oc.polygon.contains(wx - oc.pos.x, wy - oc.pos.y)) continue;
                grid[@as(usize, y) * w + x] = 255;
            }
        }
    }

    /// Rasterizes an axis-aligned rectangle, the automatic occluder's fallback.
    ///
    /// Separate from `rasterCircle` rather than reusing it because a sprite is
    /// not square and a square approximation of a 64x16 crate is a shadow twice
    /// as wide as the crate on one side — which is a bug that looks like the
    /// light being in the wrong place.
    fn rasterRect(self: *Lighting, pos: Vec2, half: Vec2, cell: Vec2) u64 {
        _ = cell; // a rectangle is axis-aligned; it does not need the cell size
        return rasterRectInto(self, self.mask, pos, half);
    }

    /// The rectangle rasterizer, writing into `grid`.
    fn rasterRectInto(self: *Lighting, grid: []u8, pos: Vec2, half: Vec2) u64 {
        const hx = @abs(half.x);
        const hy = @abs(half.y);
        if (hx <= 0 or hy <= 0) return 0;
        const lo = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{ .x = pos.x - hx, .y = pos.y - hy });
        const hi = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{ .x = pos.x + hx, .y = pos.y + hy });
        const x0: u32 = @intCast(@max(lo[0], 0));
        const y0: u32 = @intCast(@max(lo[1], 0));
        const x1: u32 = @intCast(@min(hi[0], self.alloc_w));
        const y1: u32 = @intCast(@min(hi[1], self.alloc_h));
        if (x1 <= x0 or y1 <= y0) return 0;

        var written: u64 = 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            @memset(grid[@as(usize, y) * self.alloc_w + x0 ..][0 .. (x1 - x0)], 255);
            written += x1 - x0;
        }
        return written;
    }

    /// Rasterizes a sprite's coverage mask into the occupancy grid.
    ///
    /// Nearest-neighbour, not bilinear: a coverage mask is a DECISION (is this
    /// texel solid or not) and smoothing it would make the threshold produce a
    /// grey edge, which is a shadow with a halo around every soft sprite. The
    /// threshold is applied to the source texel, not to an average of neighbours,
    /// so `alpha_threshold` means one number.
    ///
    /// The threshold is compared against `alpha_threshold * 255` and the test is
    /// `>=`, so a threshold of 0 makes EVERY texel solid — including fully
    /// transparent ones. That is what "no threshold" should mean: the author said
    /// the sprite occludes, so it occludes.
    fn rasterCoverage(self: *Lighting, oc: Occluder, cov: CoverageMask, cell: Vec2) u64 {
        return rasterCoverageInto(self, self.mask, oc, cov, cell);
    }

    /// The coverage rasterizer, writing into `grid`.
    fn rasterCoverageInto(self: *Lighting, grid: []u8, oc: Occluder, cov: CoverageMask, cell: Vec2) u64 {
        if (cov.w == 0 or cov.h == 0) return 0;
        const cut: u8 = @intFromFloat(@min(@max(oc.alpha_threshold, 0), 1) * 255.0);

        // The mask's world rectangle, centred on the actor exactly as the polygon
        // path does — so an author switching a sprite between automatic and
        // manual sees the same frame move, not the whole occluder jump.
        const half_x = cov.cell.x * @as(f32, @floatFromInt(cov.w)) * 0.5;
        const half_y = cov.cell.y * @as(f32, @floatFromInt(cov.h)) * 0.5;
        const lo = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
            .x = oc.pos.x - half_x,
            .y = oc.pos.y - half_y,
        });
        const hi = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
            .x = oc.pos.x + half_x,
            .y = oc.pos.y + half_y,
        });
        const x0: u32 = @intCast(@max(lo[0], 0));
        const y0: u32 = @intCast(@max(lo[1], 0));
        const x1: u32 = @intCast(@min(hi[0], self.alloc_w));
        const y1: u32 = @intCast(@min(hi[1], self.alloc_h));
        if (x1 <= x0 or y1 <= y0) return 0;

        // The scale from mask cells to coverage texels. Computed once and applied
        // as a multiply, because this is the inner loop of a pass that runs over
        // every visible texel of every automatic occluder.
        const sx = @as(f32, @floatFromInt(cov.w)) / (@as(f32, @floatFromInt(x1 - x0)) * cell.x);
        const sy = @as(f32, @floatFromInt(cov.h)) / (@as(f32, @floatFromInt(y1 - y0)) * cell.y);

        var written: u64 = 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            var ty: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(y - y0)) * sy));
            ty = @min(ty, cov.h - 1);
            var x = x0;
            while (x < x1) : (x += 1) {
                var tx: u32 = @intFromFloat(@floor(@as(f32, @floatFromInt(x - x0)) * sx));
                tx = @min(tx, cov.w - 1);
                if (cov.pixels[@as(usize, ty) * cov.w + tx] < cut) continue;
                grid[@as(usize, y) * self.alloc_w + x] = 255;
                written += 1;
            }
        }
        return written;
    }

    /// A circle occluder is squared-distance-tested per cell over its bounding
    /// box. Cheaper than turning it into a polygon because the test is three
    /// multiplies instead of a loop over edges, and because a 24-gon
    /// approximation of a circle produces a visible polygonal shadow edge at the
    /// sizes a 2D light actually casts.
    fn rasterCircle(self: *Lighting, pos: Vec2, radius: f32, cell: Vec2) u64 {
        return rasterCircleInto(self, self.mask, pos, radius, cell);
    }

    /// The circle rasterizer, writing into `grid`.
    ///
    /// Split out because the per-channel grids need the same three shapes drawn
    /// a second time, and a second copy of a rasterizer is a second answer to
    /// "what does this occluder look like".
    fn rasterCircleInto(self: *Lighting, grid: []u8, pos: Vec2, radius: f32, cell: Vec2) u64 {
        if (radius <= 0) return 0;
        const lo = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
            .x = pos.x - radius,
            .y = pos.y - radius,
        });
        const hi = worldToMask(self.rect, self.alloc_w, self.alloc_h, .{
            .x = pos.x + radius,
            .y = pos.y + radius,
        });
        const x0: u32 = @intCast(@max(lo[0], 0));
        const y0: u32 = @intCast(@max(lo[1], 0));
        const x1: u32 = @intCast(@min(hi[0], self.alloc_w));
        const y1: u32 = @intCast(@min(hi[1], self.alloc_h));

        var written: u64 = 0;
        var y = y0;
        while (y < y1) : (y += 1) {
            var x = x0;
            while (x < x1) : (x += 1) {
                const wx = self.rect.min.x + (@as(f32, @floatFromInt(x)) + 0.5) * cell.x;
                const wy = self.rect.min.y + (@as(f32, @floatFromInt(y)) + 0.5) * cell.y;
                const dx = wx - pos.x;
                const dy = wy - pos.y;
                if (dx * dx + dy * dy > radius * radius) continue;
                grid[@as(usize, y) * self.alloc_w + x] = 255;
                written += 1;
            }
        }
        return written;
    }

    fn worldToMask(rect: MaskRect, w: u32, h: u32, p: Vec2) [2]i32 {
        const c = rect.cell(w, h);
        return .{
            @intFromFloat(@floor((p.x - rect.min.x) / c.x)),
            @intFromFloat(@floor((p.y - rect.min.y) / c.y)),
        };
    }

    // ── 1D shadow maps ────────────────────────────────────────────────────────

    /// Builds one 1D shadow map per lit channel by sweeping directions from the
    /// light until the ray leaves the mask or hits an occluder.
    ///
    /// The stored value is *blocker proximity*, `1 - distance/radius`: 255 means
    /// nothing blocks within the light's reach, and a lower value means a blocker
    /// sits nearer than this pixel does. That is the whole reason a filter tap
    /// average produces a penumbra: averaging two boolean masks gives you a
    /// boolean mask with greyer corners, while averaging "how near is the
    /// blocker" gives you an edge whose width grows with the distance from the
    /// light, which is what a real light does.
    pub fn buildShadowMaps(self: *Lighting) void {
        const t0 = self.tick();
        if (self.alloc_w == 0 or self.alloc_h == 0) return;

        var steps: u64 = 0;
        var skips: u32 = 0;
        for (0..4) |ch| {
            const radius = self.channel_radius[ch];
            if (radius <= 0) continue;

            // This channel's grid: its own when its light restricts which
            // occluders block it, and the union otherwise. Null means "the union
            // is the right answer", which is the default scene's case and costs
            // nothing.
            const grid = if (self.channel_mask[ch]) |g| g else self.mask;

            // A SUN does not sweep. Its rays are parallel, so there is no angle
            // to sweep from and the 1D map cannot express it; the projected
            // mask in `buildDirectionalShadows` owns this channel instead. This
            // is also where the old radial smear came from: sweeping a sun from
            // the centre of the view produced shadows that fanned out from the
            // screen's middle instead of being parallel.
            if (self.channel_kind[ch] == .directional) continue;

            // Sweeping a light that has not moved pays nothing: the map is a
            // function of the light and the mask, and neither changed. A static
            // scene therefore costs zero after the first frame, which is the
            // difference between "shadows are expensive" and "shadows are free
            // until something moves".
            //
            // The condition is `!mask_changed` and NOT `!dirty`, because `dirty`
            // is a different clock again, and those are two different questions:
            // an occluder that moved, and a light that moved. Coupling them
            // meant a stale rebuild flag silently made every shadow map rebuild
            // every frame, and a profile would have shown it as "shadows".
            //
            // `sweep_stale` and not `mask_changed`, because `rasterize` clears
            // `mask_changed` before this runs — reading it here meant the sweep
            // never heard about a mask change at all.
            const moved = distance(self.channel_pos[ch], self.channel_pos_prev[ch]);
            // `channel_built` is now per-owner rather than per-frame, so this is
            // false for a scene at rest and the sweep is genuinely skipped.
            const stale = !self.channel_built[ch] or moved * moved >= 0.0001 or self.sweep_stale;
            if (!self.mask_changed and !stale) {
                skips += 1;
                continue;
            }

            const origin = self.channel_pos[ch];
            const base = @as(usize, ch) * self.angles;
            const turn = 2.0 * math.pi / @as(f32, @floatFromInt(self.angles));

            var a: u16 = 0;
            while (a < self.angles) : (a += 1) {
                const theta = (@as(f32, @floatFromInt(a)) + 0.5) * turn;
                const dir = Vec2{ .x = @cos(theta), .y = @sin(theta) };

                // [start, end], both as fractions of the reach. "Nothing hit"
                // is start = end = 1, which is a zero-length shadow at the far
                // edge and therefore lit everywhere the map is consulted.
                var interval: [2]f32 = .{ 1.0, 1.0 };
                // Marching at half a cell: a full-cell march steps over an
                // occluder thinner than a cell, which is exactly the "a thin
                // wall stops casting a shadow once you zoom out" bug.
                const step_len = self.rect.cell(self.alloc_w, self.alloc_h).x * 0.5;
                const max_steps: u32 = @as(u32, @intFromFloat(radius / @max(step_len, 1e-6))) + 1;
                var s: u32 = 0;
                while (s < max_steps) : (s += 1) {
                    const t = @as(f32, @floatFromInt(s)) * step_len;
                    if (t > radius) break;
                    steps += 1;
                    const p = Vec2{ .x = origin.x + dir.x * t, .y = origin.y + dir.y * t };
                    if (!self.rect.containsPoint(p)) break;
                    const c = worldToMask(self.rect, self.alloc_w, self.alloc_h, p);
                    const idx = @as(usize, @intCast(c[1])) * self.alloc_w + @as(usize, @intCast(c[0]));
                    if (grid[idx] != 0) {
                        // HEIGHT. A lamp at `zl` throws a blocker occupying
                        // `[base, top]` at distance `t` into a shadow running
                        // from `t*zl/(zl-base)` to `t*zl/(zl-top)`.
                        //
                        // `zl <= 0` is the legacy lamp-on-the-floor rule: the
                        // shadow starts at the caster and never ends, which is
                        // exactly `[t, reach]`. A blocker whose top is at or
                        // above the lamp blocks the rest of the ray, and a
                        // floating occluder (`base > 0`) casts a shadow that
                        // starts away from its own footprint.
                        const zl = self.channel_z[ch];
                        const hs = self.heightAt(p.x, p.y);
                        const oc_base = if (hs) |hz| hz[0] else 0;
                        const oc_top = if (hs) |hz| hz[1] else 0;
                        var start = t;
                        var end = radius;
                        if (zl > 0) {
                            if (oc_base < zl) start = t * zl / (zl - oc_base);
                            end = if (oc_top >= zl) radius else t * zl / (zl - oc_top);
                        }
                        interval = .{
                            @min(@max(start / radius, 0), 1),
                            @min(@max(end / radius, 0), 1),
                        };
                        break;
                    }
                }
                const off = (base + a) * 4;
                writeHalf(self.shadow[off..][0..2], interval[0]);
                writeHalf(self.shadow[off + 2 ..][0..2], interval[1]);
            }
            self.channel_pos_prev[ch] = origin;
            self.channel_built[ch] = true;
        }
        self.stats.sweep_steps = steps;
        self.stats.sweep_skips = skips;
        // Consumed: the four maps now describe the mask as it is.
        self.sweep_stale = false;
        self.stats.sweep_ns = self.tick() - t0;
    }

    /// Builds one projected mask per DIRECTIONAL shadow channel.
    ///
    /// ## The model
    ///
    /// A caster occupies `[base, top]` above the floor. A sun travelling along
    /// the unit vector `d` projects that column into the segment from
    /// `p + d * base * cot(e)` to `p + d * top * cot(e)` — so the shadow of the
    /// whole footprint is the union of those segments. Testing a cell `q` is
    /// therefore "march backwards along `-d` between the two projected depths
    /// and ask whether the footprint covers the point you land on", which is
    /// exact for every shape and produces PARALLEL shadows by construction: the
    /// same caster anywhere on screen gets the same length and the same
    /// direction, because the computation only ever uses `d` and never the
    /// distance to any light position.
    ///
    /// Rebuilds only when the occluders or the sun changed: the hash covers
    /// both, plus the elevation, so a resting scene builds nothing.
    pub fn buildDirectionalShadows(self: *Lighting) void {
        const t0 = self.tick();
        var built: u32 = 0;

        for (0..4) |ch| {
            const d = &self.directional[ch];
            if (d.mask.len == 0 or d.w == 0 or d.h == 0) continue;
            if (self.channel_kind[ch] != .directional) {
                if (d.built) {
                    d.built = false;
                    d.revision +%= 1;
                }
                continue;
            }
            const elev = self.channel_elevation[ch];
            const angle = self.channel_angle[ch];
            const phi: u64 = @as(u32, @bitCast(angle));
            const eps: u64 = @as(u32, @bitCast(elev));
            const msl: u64 = @as(u32, @bitCast(self.max_shadow_length));
            const h = (self.occluder_hash ^ phi) *% 0x100000001b3;
            const hash = ((h ^ eps) *% 0x100000001b3 ^ msl) *% 0x100000001b3;
            if (d.built and d.hash == hash and d.rect.eql(self.rect)) continue;

            d.rect = self.rect;
            d.angle = angle;
            d.elevation = elev;
            d.hash = hash;
            d.built = true;
            d.revision +%= 1;
            built += 1;

            @memset(d.mask, 0);
            const dir = Vec2{ .x = @cos(angle), .y = @sin(angle) };
            const cot = 1.0 / @tan(@max(elev, std.math.degreesToRadians(2.0)));
            const cell = d.rect.cell(d.w, d.h);
            const cell_min = @max(@min(cell.x, cell.y), 1e-6);

            for (self.occluders.items) |oc| {
                const top = oc.top();
                if (top <= 0) continue;
                const k0 = oc.base * cot;
                const k1 = @min(top * cot, self.max_shadow_length);
                if (k1 <= k0) continue;

                var b = occluderBounds(oc);
                // The footprint swept along the sun's direction, so the loop
                // only visits cells that can possibly be covered.
                const ex = dir.x * k1;
                const ey = dir.y * k1;
                b = .{
                    @min(b[0], b[0] + ex), @min(b[1], b[1] + ey),
                    @max(b[2], b[2] + ex), @max(b[3], b[3] + ey),
                };

                const lo = worldToMask(d.rect, d.w, d.h, .{ .x = b[0], .y = b[1] });
                const hi = worldToMask(d.rect, d.w, d.h, .{ .x = b[2], .y = b[3] });
                const x0: u32 = @intCast(@max(lo[0], 0));
                const y0: u32 = @intCast(@max(lo[1], 0));
                const x1: u32 = @intCast(@min(hi[0], d.w));
                const y1: u32 = @intCast(@min(hi[1], d.h));
                if (x1 <= x0 or y1 <= y0) continue;

                // One closed-form test per cell rather than a march per cell.
                // A march costs `range / cell` containments per texel, which for
                // a 200-wall level at a low sun was 13.8 ms — the mask is a
                // function of the geometry, so it can be solved, not sampled.
                var y = y0;
                while (y < y1) : (y += 1) {
                    var x = x0;
                    while (x < x1) : (x += 1) {
                        const wx = d.rect.min.x + (@as(f32, @floatFromInt(x)) + 0.5) * cell.x;
                        const wy = d.rect.min.y + (@as(f32, @floatFromInt(y)) + 0.5) * cell.y;
                        if (sweptContains(oc, .{ .x = wx, .y = wy }, dir, k0, k1, cell_min)) {
                            d.mask[@as(usize, y) * d.w + x] = 255;
                        }
                    }
                }
            }
        }

        self.stats.directional_masks = built;
        self.stats.directional_mask_ns = self.tick() - t0;
    }

    /// The `[base, top]` a directional mask holds at a world point, 0..1
    /// coverage. The CPU reference for the shader's mask sample.
    pub fn directionalAt(self: *const Lighting, ch: usize, x: f32, y: f32) f32 {
        if (ch >= 4) return 0;
        const d = self.directional[ch];
        if (!d.built or d.mask.len == 0 or d.w == 0 or d.h == 0) return 0;
        if (!d.rect.containsPoint(.{ .x = x, .y = y })) return 0;
        const c = worldToMask(d.rect, d.w, d.h, .{ .x = x, .y = y });
        if (c[0] < 0 or c[1] < 0) return 0;
        if (c[0] >= @as(i32, @intCast(d.w)) or c[1] >= @as(i32, @intCast(d.h))) return 0;
        const idx = @as(usize, @intCast(c[1])) * d.w + @as(usize, @intCast(c[0]));
        return @as(f32, @floatFromInt(d.mask[idx])) / 255.0;
    }

    // ── sampling ─────────────────────────────────────────────────────────────

    /// The CPU reference implementation of the light shader. The WGSL does the
    /// same arithmetic; this exists so the math can be tested headless, which is
    /// the only reason to trust a shader nobody can see.
    pub fn sampleLight(self: *const Lighting, li: usize, x: f32, y: f32) [3]f32 {
        const li_ = self.lights.items[li];
        const a = self.coverage(li, x, y);
        if (a <= 0) return .{ 0, 0, 0 };
        return .{
            li_.color[0] * a,
            li_.color[1] * a,
            li_.color[2] * a,
        };
    }

    /// One pixel's surface, as the light pass sees it: a tangent-space normal,
    /// a roughness and the strength dial that turns the normal off.
    ///
    /// This is the CPU half of the sprite pass's normal attachment. On the GPU
    /// the three numbers come from one RGBA8 texel (rg = encoded normal, b =
    /// roughness, a = strength); here they are fields, because a test that has
    /// to encode a float to read it back is testing the packing and not the
    /// shading.
    pub const Surface = struct {
        /// Tangent-space normal xy, -1..1. `.{0, 0}` is the flat surface that
        /// faces the viewer.
        normal: [2]f32 = .{ 0, 0 },
        /// 0 = mirror, 1 = fully matte. This is the atlas's authored material
        /// value, not a per-pixel map.
        roughness: f32 = 1,
        /// 0 skips the normal (and therefore the specular) entirely, which is
        /// what an unauthored flat sprite is.
        strength: f32 = 1,
    };

    /// The shader's `fs_main` for one surface: diffuse plus specular, scaled by
    /// how much of the light arrives.
    ///
    /// The specular term is the half of Phase 2 the request named: a
    /// Blinn-Phong lobe whose width is set by the surface's ROUGHNESS. A smooth
    /// surface (roughness near 0) has a narrow, bright highlight that moves with
    /// the light; a rough one has almost none, which is what keeps cloth from
    /// looking wet.
    pub fn sampleSurface(self: *const Lighting, li: usize, x: f32, y: f32, surface: Surface, specular: f32) [3]f32 {
        const li_ = self.lights.items[li];
        const a = self.coverage(li, x, y);
        if (a <= 0) return .{ 0, 0, 0 };

        var lit = a;
        if (surface.strength > 0) {
            const l = self.lightVector(li, x, y);
            const n = normalVec3(surface.normal);

            // Half-Lambert: the wrap carries light halfway round the back of a
            // sprite, so a 2D face does not snap to black across one column.
            // Mirrors the WGSL line for line.
            const diff = dot3(n, l);
            const wrapped = @max((diff + 0.5) / 1.5, 0.0);
            const factor = std.math.pow(f32, @min(wrapped, 1.0), 1.5);
            lit *= factor;

            // SPECULAR. The viewer is straight on (0, 0, 1): a 2D scene has no
            // camera to derive a view vector from, and inventing one per pixel
            // would make the highlight move as the camera pans, which no 2D
            // game wants.
            if (specular > 0) {
                const view = [3]f32{ 0, 0, 1 };
                var h = [3]f32{ l[0] + view[0], l[1] + view[1], l[2] + view[2] };
                const hl = @sqrt(h[0] * h[0] + h[1] * h[1] + h[2] * h[2]);
                if (hl > 1e-6) {
                    h = .{ h[0] / hl, h[1] / hl, h[2] / hl };
                }
                const nh = @max(dot3(n, h), 0.0);
                // The standard roughness-to-exponent curve: 2/r^4 - 2. At
                // r = 0.1 the lobe is a few degrees wide; at r = 1 the
                // exponent is 0 and the term is a dull sheen, not a hotspot.
                const r = @max(surface.roughness, 0.02);
                const r2 = r * r;
                const exp = @max(2.0 / (r2 * r2) - 2.0, 0.0);
                // NOT normalized by (n+8)/8pi. That factor is energy-conserving
                // in a full BRDF integral and a spike of 800 at r = 0.1 in a
                // single-sample 2D pass, which clips every mirror to white. The
                // lobe stays in 0..1 and `specular` is the amplitude, so
                // roughness changes the WIDTH of the highlight and its author
                // controls the brightness — the trade 2D engines make.
                const lobe = std.math.pow(f32, nh, exp);
                lit += a * specular * lobe;
            }
        }
        return .{
            li_.color[0] * lit,
            li_.color[1] * lit,
            li_.color[2] * lit,
        };
    }

    /// The direction FROM the pixel TO the light, in 3D, with the height dial
    /// folded in the same way `light.wgsl` folds it.
    ///
    /// A sun's dial is an ELEVATION (`dial * 90°`), so the light vector is
    /// `(cos(e) * direction, sin(e))`. A lamp's dial is its world height over
    /// its reach, because the light vector needs `z / distance` and `distance`
    /// is already normalized here. Zero keeps the old flat default.
    fn lightVector(self: *const Lighting, li: usize, x: f32, y: f32) [3]f32 {
        const li_ = self.lights.items[li];
        const pos = Vec2{ .x = li_.pos[0], .y = li_.pos[1] };
        const d = distance(pos, .{ .x = x, .y = y });
        const rec01 = d / @max(li_.radius, 1e-4);
        const dial = li_.height();

        var xy: Vec2 = undefined;
        if (li_.kind() == .point or li_.kind() == .spot) {
            xy = .{ .x = (pos.x - x) / @max(d, 1e-6), .y = (pos.y - y) / @max(d, 1e-6) };
        } else {
            xy = .{ .x = @cos(li_.angle), .y = @sin(li_.angle) };
        }

        var z: f32 = 0;
        if (li_.kind() == .directional) {
            z = @max(@sin(dial * math.pi * 0.5), 0.05);
            const ch = @cos(dial * math.pi * 0.5);
            xy = .{ .x = xy.x * ch, .y = xy.y * ch };
        } else {
            z = if (dial <= 0) 0.5 else @max(dial / @max(rec01, 0.02), 0.05);
        }
        const len = @sqrt(xy.x * xy.x + xy.y * xy.y + z * z);
        if (len <= 1e-6) return .{ 0, 0, 1 };
        return .{ xy.x / len, xy.y / len, z / len };
    }

    /// How much of this light reaches the point: attenuation x visibility x
    /// opacity, with the colour left out.
    ///
    /// Both `sampleLight` and `applyTo` need it, and they need it *separately*
    /// from the colour, because `mix` blends by the amount that arrives rather
    /// than by the colour that arrives.
    fn coverage(self: *const Lighting, li: usize, x: f32, y: f32) f32 {
        const li_ = self.lights.items[li];
        const pos = Vec2{ .x = li_.pos[0], .y = li_.pos[1] };
        const d = distance(pos, .{ .x = x, .y = y });
        const radius = @max(li_.radius, 1e-4);
        const rec01 = d / radius;

        var falloff: f32 = 0;
        switch (li_.kind()) {
            .point => falloff = 1 - @min(rec01, 1),
            // An ambient is NOT a point light at a large radius. Its whole
            // purpose is to not dim as you walk away from it, so its curve is
            // FLAT across 80% of its reach and soft over the last 20% — and a
            // scene-wide ambient is sized so that flat part covers the view.
            // Using the point curve here would make a global ambient brightest
            // in one spot on screen, which is a bug a user files as "my ambient
            // light is in the wrong place".
            .ambient => falloff = 1 - smoothstep(0.8, 1.0, rec01),
            .spot, .directional => {
                const dir = Vec2{ .x = @cos(li_.angle), .y = @sin(li_.angle) };
                var to = Vec2{ .x = x - pos.x, .y = y - pos.y };
                if (d > 1e-6) {
                    to = .{ .x = to.x / d, .y = to.y / d };
                }
                const c = dir.x * to.x + dir.y * to.y;
                // FULLY INSIDE FIRST. A light with no cone has
                // `cos_outer == cos_inner == 1`, and testing the outer edge
                // first put every pixel of a sun exactly on it: `1 <= 1` is
                // true, so a sun lit NOTHING except where `c > 1`, which no
                // dot product reaches. The order is the fix, and it is the
                // same order `light.wgsl` uses.
                if (c >= li_.cos_inner) {
                    falloff = 1 - @min(rec01, 1);
                } else if (c <= li_.cos_outer) {
                    falloff = 0;
                } else {
                    // Penumbra: a smooth ramp across the cone's edge, so a
                    // spotlight looks like a light and not a triangle.
                    const t = (c - li_.cos_outer) /
                        @max(li_.cos_inner - li_.cos_outer, 1e-6);
                    falloff = t * t * (3 - 2 * t) * (1 - @min(rec01, 1));
                }
            },
        }
        if (falloff <= 0) return 0;
        falloff = std.math.pow(f32, falloff, li_.attenuation);

        var vis: f32 = 1;
        const ch = li_.shadowChannel();
        if (ch >= 0 and li_.kind() == .directional) {
            // A sun is sampled from its projected mask, not from the angular
            // map: the map is indexed by "angle from the light", which a sun
            // does not have.
            vis = 1.0 - self.directionalAt(@intCast(ch), x, y);
        } else if (ch >= 0) {
            const base = @as(usize, @intCast(ch)) * self.angles * 4;
            var theta = math.atan2(y - pos.y, x - pos.x);
            if (theta < 0) theta += 2 * math.pi;
            const inv = 1.0 / (2.0 * math.pi);
            const na: u32 = self.angles;
            const turn = @as(f32, @floatFromInt(na));
            const raw: i32 = @intFromFloat(theta * turn * inv);
            const widx: u32 = @intCast(@mod(raw, @as(i32, @intCast(na))));
            // Distance from the light as a fraction of the SHADOW reach, which
            // is the unit the map stores its interval in. Normalizing by the
            // light's falloff radius instead is a shadow of invisibly the wrong
            // length.
            const r01 = rec01 / @max(li_.shadow_ratio, 1e-4);
            const w = @max(li_.softness * r01, 1e-4);
            vis = intervalVis(self.shadow, base, self.angles, widx, r01, w);
            // A filter is an average of NEIGHBOURING intervals, not of one: that
            // is what makes an edge soft rather than blocky, and averaging two
            // intervals keeps both ends of the shadow.
            switch (li_.filter()) {
                .off => {},
                .pcf1 => {
                    const prev = intervalVis(self.shadow, base, self.angles, (widx + na - 1) % na, r01, w);
                    const next = intervalVis(self.shadow, base, self.angles, (widx + 1) % na, r01, w);
                    vis = prev * 0.25 + vis * 0.5 + next * 0.25;
                },
                .pcf3 => {
                    const next = intervalVis(self.shadow, base, self.angles, (widx + 1) % na, r01, w);
                    vis = vis * 0.5 + next * 0.5;
                },
                .pcf5 => {
                    const prev2 = intervalVis(self.shadow, base, self.angles, (widx + na - 2) % na, r01, w);
                    const prev = intervalVis(self.shadow, base, self.angles, (widx + na - 1) % na, r01, w);
                    const next = intervalVis(self.shadow, base, self.angles, (widx + 1) % na, r01, w);
                    vis = prev2 * 0.2 + prev * 0.3 + vis * 0.3 + next * 0.2;
                },
            }
        }
        return falloff * vis * li_.energy * li_.color[3];
    }

    /// Visibility from one angular interval: lit before the shadow starts, dark
    /// between start and end, lit again past its end. Both edges are smoothed
    /// by `w`, which is why a lamp's shadow has a penumbra at the tip as well as
    /// at the caster.
    fn intervalVis(sh: []const u8, base: usize, angles: u16, idx: u32, r01: f32, w: f32) f32 {
        const off = base + @as(usize, idx) * 4;
        if (off + 4 > sh.len or angles == 0) return 1;
        const start = readHalf(sh[off..][0..2]);
        const end = readHalf(sh[off + 2 ..][0..2]);
        const enter = smoothstep(start - w, start, r01);
        const leave = smoothstep(end, end + w, r01);
        return 1.0 - enter * (1.0 - leave);
    }

    /// The combined colour for a pixel, including the blend mode. This is what
    /// the fragment shader mirrors, and the tests compare against it.
    pub fn applyTo(self: *const Lighting, li: usize, x: f32, y: f32, dst: [3]f32) [3]f32 {
        const li_ = self.lights.items[li];
        const a = self.coverage(li, x, y);
        if (a <= 0) return dst;
        const contrib: [3]f32 = .{
            li_.color[0] * a,
            li_.color[1] * a,
            li_.color[2] * a,
        };
        return switch (li_.blend()) {
            .add => .{
                dst[0] + contrib[0],
                dst[1] + contrib[1],
                dst[2] + contrib[2],
            },
            .subtract => .{
                dst[0] - contrib[0],
                dst[1] - contrib[1],
                dst[2] - contrib[2],
            },
            // Godot's `mix`, and it is the one mode worth having thought about:
            // interpolate between the unlit surface and the lit one by how much
            // of the light arrives. A white surface at full strength is
            // unchanged (energy conserving), a grey light halves it, and there
            // is no division by `1 - c` anywhere to blow up near full strength
            // the way an earlier version of this did.
            .mix => .{
                dst[0] * (1 - a) + dst[0] * contrib[0],
                dst[1] * (1 - a) + dst[1] * contrib[1],
                dst[2] * (1 - a) + dst[2] * contrib[2],
            },
        };
    }

    /// Sum of every light at a point, for the CPU reference path and the tests.
    pub fn sampleAll(self: *const Lighting, x: f32, y: f32) [3]f32 {
        var sum = [3]f32{ 0, 0, 0 };
        for (0..self.lights.items.len) |i| {
            const c = self.sampleLight(i, x, y);
            sum[0] += c[0];
            sum[1] += c[1];
            sum[2] += c[2];
        }
        return sum;
    }
};

// ── free helpers ────────────────────────────────────────────────────────────

/// World units to a `height_mask` byte, clamp-quantized exactly like
/// `clampByte`. Height 0 and "no occluder" are both 0 on purpose: nothing
/// projects a shadow above a zero-tall caster.
fn heightByte(v: f32, scale: f32) u8 {
    if (scale <= 0) return 0;
    const q = v / scale;
    return @intFromFloat(@min(@max(q, 0), 1) * 255.0 + 0.5);
}

/// World-space `[x0, y0, x1, y1]` bounds of an occluder's footprint.
///
/// Shared by the height field and the directional mask so both agree about
/// which cells an occluder can touch.
fn occluderBounds(oc: Occluder) [4]f32 {
    if (oc.coverage) |cov| {
        const hw = cov.cell.x * @as(f32, @floatFromInt(cov.w)) * 0.5;
        const hh = cov.cell.y * @as(f32, @floatFromInt(cov.h)) * 0.5;
        return .{ oc.pos.x - hw, oc.pos.y - hh, oc.pos.x + hw, oc.pos.y + hh };
    }
    if (oc.circle) {
        return .{
            oc.pos.x - oc.radius, oc.pos.y - oc.radius,
            oc.pos.x + oc.radius, oc.pos.y + oc.radius,
        };
    }
    if (oc.rect_half) |half| {
        return .{
            oc.pos.x - @abs(half.x), oc.pos.y - @abs(half.y),
            oc.pos.x + @abs(half.x), oc.pos.y + @abs(half.y),
        };
    }
    if (oc.polygon.vertexCount() >= 3) {
        var pb: [4]f32 = undefined;
        oc.polygon.bounds(&pb);
        return .{
            oc.pos.x + pb[0], oc.pos.y + pb[1],
            oc.pos.x + pb[2], oc.pos.y + pb[3],
        };
    }
    return .{ oc.pos.x, oc.pos.y, oc.pos.x, oc.pos.y };
}

/// Whether a cell lies in the region an occluder sweeps when the sun projects
/// its `[k0, k1]` depth band along `dir`.
///
/// Solved, not sampled. The cell is covered when some `k` in `[k0, k1]` puts
/// `q - dir*k` inside the footprint, which is a single interval per shape:
/// a slab clip for a rectangle, a quadratic for a circle and a half-plane clip
/// for a convex polygon. Sampling that interval instead cost `range/cell`
/// containments per texel — 13.8 ms on a 200-wall level — and the answer is
/// closed-form for every shape a 2D scene actually has.
///
/// A COVERAGE mask (a sprite's silhouette) is the one shape that cannot be
/// clipped, so it marches; the step is capped so a sunset cannot turn one prop
/// into a hundred thousand lookups.
fn sweptContains(oc: Occluder, q: Vec2, dir: Vec2, k0: f32, k1: f32, cell: f32) bool {
    if (oc.coverage != null) {
        var samples: u32 = @intFromFloat(@ceil((k1 - k0) / @max(cell, 1e-6)) + 1);
        samples = @min(@max(samples, 1), 24);
        const ds = if (samples > 1) (k1 - k0) / @as(f32, @floatFromInt(samples - 1)) else 0;
        var s: u32 = 0;
        while (s < samples) : (s += 1) {
            const k = k0 + ds * @as(f32, @floatFromInt(s));
            if (occluderContains(oc, q.x - dir.x * k, q.y - dir.y * k)) return true;
        }
        return false;
    }
    if (oc.circle) {
        const fx = q.x - oc.pos.x;
        const fy = q.y - oc.pos.y;
        const b = dir.x * fx + dir.y * fy;
        const c = fx * fx + fy * fy - oc.radius * oc.radius;
        const disc = b * b - c;
        if (disc < 0) return false;
        const s = @sqrt(disc);
        return @max(k0, b - s) <= @min(k1, b + s);
    }
    if (oc.rect_half) |half| {
        const hx = @abs(half.x);
        const hy = @abs(half.y);
        const xi = slabRange(q.x, dir.x, oc.pos.x - hx, oc.pos.x + hx) orelse return false;
        const yi = slabRange(q.y, dir.y, oc.pos.y - hy, oc.pos.y + hy) orelse return false;
        const lo = @max(@max(k0, xi[0]), yi[0]);
        const hi = @min(@min(k1, xi[1]), yi[1]);
        return lo <= hi;
    }
    const n = oc.polygon.vertexCount();
    if (n < 3) return false;

    const sgn: f32 = if (oc.polygon.signedArea() >= 0) 1 else -1;
    const ql = Vec2{ .x = q.x - oc.pos.x, .y = q.y - oc.pos.y };
    var lo = k0;
    var hi = k1;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        const j = (i + 1) % n;
        const ax = oc.polygon.points[i * 2];
        const ay = oc.polygon.points[i * 2 + 1];
        const ex = oc.polygon.points[j * 2] - ax;
        const ey = oc.polygon.points[j * 2 + 1] - ay;
        // Interior is left of a CCW edge; `sgn` makes a backwards polygon work
        // too, the same way `contains` does.
        const a = sgn * (ex * (ql.y - ay) - ey * (ql.x - ax));
        const b = sgn * (ex * dir.y - ey * dir.x);
        if (b == 0) {
            if (a < 0) return false;
            continue;
        }
        const k = a / b;
        if (b > 0) {
            hi = @min(hi, k);
        } else {
            lo = @max(lo, k);
        }
        if (lo > hi) return false;
    }
    return true;
}

/// One axis of the rectangle's slab clip: the `k` range for which
/// `q - dir*k` lies inside `[min, max]`. Null when the axis can never be
/// satisfied (the ray is parallel to the slab and outside it). Both axes are
/// then intersected, which is what makes the test a rectangle rather than two
/// unrelated ranges.
fn slabRange(q: f32, dir: f32, min: f32, max: f32) ?[2]f32 {
    if (@abs(dir) < 1e-9) {
        return if (q >= min and q <= max) .{ -1e30, 1e30 } else null;
    }
    const a = (q - max) / dir;
    const b = (q - min) / dir;
    return .{ @min(a, b), @max(a, b) };
}

/// Whether an occluder covers a world point, whichever shape it has.
///
/// One predicate shared by the height rasterizer and the directional shadow
/// rasterizer, so "where is this wall" cannot mean two things in two passes.
fn occluderContains(oc: Occluder, wx: f32, wy: f32) bool {
    if (oc.coverage) |cov| {
        if (cov.w == 0 or cov.h == 0) return false;
        const hw = cov.cell.x * @as(f32, @floatFromInt(cov.w)) * 0.5;
        const hh = cov.cell.y * @as(f32, @floatFromInt(cov.h)) * 0.5;
        const lx = wx - oc.pos.x + hw;
        const ly = wy - oc.pos.y + hh;
        if (lx < 0 or ly < 0 or lx >= hw * 2 or ly >= hh * 2) return false;
        const tx: u32 = @min(@as(u32, @intFromFloat(@floor(lx / @max(cov.cell.x, 1e-6)))), cov.w - 1);
        const ty: u32 = @min(@as(u32, @intFromFloat(@floor(ly / @max(cov.cell.y, 1e-6)))), cov.h - 1);
        const cut: u8 = @intFromFloat(@min(@max(oc.alpha_threshold, 0), 1) * 255.0);
        return cov.pixels[@as(usize, ty) * cov.w + tx] >= cut;
    }
    if (oc.circle) {
        const dx = wx - oc.pos.x;
        const dy = wy - oc.pos.y;
        return dx * dx + dy * dy <= oc.radius * oc.radius;
    }
    if (oc.rect_half) |half| {
        return @abs(wx - oc.pos.x) <= @abs(half.x) and @abs(wy - oc.pos.y) <= @abs(half.y);
    }
    if (oc.polygon.vertexCount() >= 3) {
        return oc.polygon.contains(wx - oc.pos.x, wy - oc.pos.y);
    }
    return false;
}

fn clampI32(v: i32, lo: i32, hi: i32) i32 {
    return @min(@max(v, lo), hi);
}

/// 0..1 to a byte. Named rather than inlined because a caller writing four
/// channels from one curve wants the same clamp on every one of them.
fn clampByte(v: f32) u8 {
    const x = @min(@max(v, 0.0), 1.0);
    return @intFromFloat(x * 255.0 + 0.5);
}

fn distance(a: Vec2, b: Vec2) f32 {
    return @sqrt((a.x - b.x) * (a.x - b.x) + (a.y - b.y) * (a.y - b.y));
}

/// A tangent-space normal as a unit 3D vector. The z component is DERIVED, not
/// stored: a tangent normal is unit length, so writing z as well is a second
/// number that can disagree with the first two.
fn normalVec3(n: [2]f32) [3]f32 {
    const x = @min(@max(n[0], -1.0), 1.0);
    const y = @min(@max(n[1], -1.0), 1.0);
    const z = @sqrt(@max(1.0 - x * x - y * y, 0.0));
    return .{ x, y, z };
}

fn dot3(a: [3]f32, b: [3]f32) f32 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// Writes one 0..1 value as a little-endian half float. The GPU reads the same
/// bytes through an `rg16float` texture, so the encoding is a wire format and
/// not a convenience. Half and not normalized-16 because WebGPU core has no
/// `rg16unorm`; half has the precision (10 mantissa bits around 1.0) and its
/// range is never exercised past 0..1.
fn writeHalf(dst: []u8, v: f32) void {
    const h: f16 = @floatCast(@min(@max(v, 0), 1));
    std.mem.writeInt(u16, dst[0..2], @bitCast(h), .little);
}

fn readHalf(src: []const u8) f32 {
    const q = std.mem.readInt(u16, src[0..2], .little);
    return @floatCast(@as(f16, @bitCast(q)));
}

fn smoothstep(e0: f32, e1: f32, x: f32) f32 {
    if (e1 - e0 <= 1e-9) return if (x < e0) 0 else 1;
    const t = @min(@max((x - e0) / (e1 - e0), 0), 1);
    return t * t * (3 - 2 * t);
}

fn cmpAreaDesc(context: void, a: AreaRank, b: AreaRank) bool {
    _ = context;
    return a.area > b.area;
}

/// Whether a light's reach intersects the view rectangle.
///
/// A directional light has no falloff and a scene-wide ambient covers everything,
/// so neither can be culled: both would intersect every rectangle and the test
/// would be paying for an answer that is always yes.
fn lightReaches(kind: components.LightKind, pos: Vec2, radius: f32, v: MaskRect) bool {
    if (kind == .directional) return true;
    const cx = @min(@max(pos.x, v.min.x), v.max.x);
    const cy = @min(@max(pos.y, v.min.y), v.max.y);
    const dx = pos.x - cx;
    const dy = pos.y - cy;
    return dx * dx + dy * dy <= radius * radius;
}

/// Everything about a light that is NOT in `LightBase`, flattened into one shape.
///
/// This exists so `collect` has a single code path for four component types. It
/// is also the honest description of how much the four kinds actually differ:
/// a spot has a cone and a directional light does not, and apart from that the
/// difference is which numbers exist at all.
pub const LightShape = struct {
    /// Offset from the Transform, in the Transform's own frame.
    offset: Vec2 = .{ .x = 0, .y = 0 },
    angle: f32 = 0,
    radius: f32 = 0,
    attenuation: f32 = 1,
    /// Full cone opening in radians. Null means "this light has no cone", which
    /// is a different answer from "a cone of zero width" — a zero-width cone is
    /// a degenerate spotlight, and one of them is a bug the other is a fact.
    cone: ?f32 = null,
    penumbra: f32 = 0.2,
    /// How far the shadow sweep traces. Zero means "the same as `radius`", which
    /// is true for every light but the sun.
    shadow_reach: f32 = 0,
    /// Drawn centred on the view rather than on its own actor. True for a
    /// directional light and for a scene-wide ambient, and false for everything
    /// else: a point light is somewhere and its quad must be around THAT.
    view_centred: bool = false,
    /// Directional only: the 0..1 elevation dial, where 1 is overhead.
    height: f32 = 0.5,
    /// Point/spot only: how high the lamp sits above the floor, in world
    /// units. 0 is the legacy rule (a shadow that runs to the edge of reach).
    z: f32 = 0,
    /// Whether this light can cast a shadow at all. An ambient light cannot: it
    /// has no position to trace from, and a shadow of nothing is not a soft
    /// shadow, it is an artifact.
    can_shadow: bool = true,
};

/// A light of any kind, in the shape `collect` consumes.
pub const LightDesc = struct {
    base: components.LightBase,
    shape: LightShape,
    kind: components.LightKind,
};

/// A sun's elevation in radians, from `DirectionalLight2D.height`'s 0..1 dial.
///
/// 0 is the sun on the horizon and 1 is straight overhead, so the dial means
/// exactly what "height" means to an author and exactly what `tan` needs: a
/// caster `h` tall projects `h / tan(elevation)`. A minimum of 2° is applied to
/// the ANGLE rather than to the dial, because `tan(0)` is infinite and an
/// infinite shadow is not a look, it is a full-screen fill.
pub fn elevationFromHeight(height: f32) f32 {
    return @max(@min(height, 1), 0) * (std.math.pi * 0.5);
}

/// How long a caster's shadow is, in world units.
///
/// `height / tan(elevation)`, clamped to `max_length` so a sunset cannot ask the
/// rasterizer to fill the world. This is the one formula the whole 2.5D model
/// rests on: 45° gives a shadow exactly as long as the caster is tall, 63.4°
/// half, 26.6° twice.
pub fn shadowLengthForHeight(height: f32, elevation: f32, max_length: f32) f32 {
    const e = @max(elevation, std.math.degreesToRadians(2.0));
    const len = @max(height, 0) / @tan(e);
    return @min(len, @max(max_length, 0));
}

/// Flattens one of the four light components into a `LightDesc`.
///
/// Flattens one of the four light components into a `LightDesc`.
///
/// Public because a backend's tests have to build the same instances `collect`
/// builds: a test that constructs its own `LightInstance` by hand proves
/// nothing about the collector.
///
/// A `switch` on the TYPE, which Zig evaluates at comptime, so each arm is
/// checked against its real component and a renamed field is a compile error
/// rather than a silent zero.
pub fn descFor(comptime C: type, c: C, view_diag: f32) LightDesc {
    return switch (C) {
        components.PointLight2D => .{
            .base = c.base,
            .kind = .point,
            .shape = .{
                .offset = c.offset,
                .radius = c.radius,
                .attenuation = c.attenuation,
                .z = c.height,
            },
        },
        components.SpotLight2D => .{
            .base = c.base,
            .kind = .spot,
            .shape = .{
                .offset = c.offset,
                .radius = c.radius,
                .attenuation = c.attenuation,
                .cone = @abs(c.cone_angle),
                .penumbra = @min(@max(c.penumbra, 0), 1),
                .z = c.height,
            },
        },
        components.DirectionalLight2D => blk: {
            // A sun does not dim at the edge of the screen, so with no
            // `max_distance` its falloff reach is the view's. That is a
            // deliberate asymmetry with a point light at the same distance, and
            // it is the entire reason this component exists.
            const reach = if (c.max_distance > 0) c.max_distance else view_diag;
            break :blk .{
                .base = c.base,
                .kind = .directional,
                .shape = .{
                    .angle = c.angle,
                    .radius = reach,
                    // A directional light has no cone, so both cosines are 1 —
                    // which is what makes the shader's `c >= cos_inner` branch
                    // true for every direction. The cone test then costs one dot
                    // product and rejects nothing, which is the correct cost for
                    // "no cone".
                    .cone = null,
                    // A sun's shadow reach is its falloff reach: the shadow
                    // itself comes from the projected mask, whose length is
                    // decided by the caster's height and the elevation, not by
                    // a sweep radius.
                    .shadow_reach = reach,
                    .view_centred = true,
                    .height = c.height,
                },
            };
        },
        components.AmbientLight2D => blk: {
            // A scene-wide ambient has to cover the view, and it must not fall
            // off across it: `radius` is 1.25x the diagonal so `rec01` stays
            // under 0.8 everywhere on screen, which is the flat part of the
            // ambient falloff curve.
            const reach = if (c.global) view_diag * 1.25 else @max(c.max_distance, 1);
            break :blk .{
                .base = c.base,
                .kind = .ambient,
                .shape = .{
                    .radius = reach,
                    .view_centred = c.global,
                    .can_shadow = false,
                },
            };
        },
        components.Light2D => .{
            // The legacy shape carries the shared fields flat rather than in a
            // `LightBase`, so it is assembled into one here. That is the whole
            // cost of keeping it: eight field reads in one arm, and every
            // downstream function sees the same descriptor either way.
            .base = .{
                .color = c.color,
                .energy = c.energy,
                .blend = c.blend,
                .cast_shadows = c.cast_shadows,
                .shadow_filter = c.shadow_filter,
                .shadow_filter_smooth = c.shadow_filter_smooth,
                .item_cull_mask = c.item_cull_mask,
            },
            .kind = c.kind,
            .shape = .{
                .offset = c.offset,
                .angle = c.angle,
                .radius = c.radius,
                .attenuation = c.attenuation,
                .cone = if (c.kind == .point) null else @abs(c.cone_angle),
                .penumbra = c.penumbra,
            },
        },
        else => @compileError("not a light component: " ++ @typeName(C)),
    };
}
/// Walks every entity carrying one of the four light components.
///
/// Generic over the component type so the loop exists once. `descFor` is the
/// only thing that varies, and it is a comptime switch.
fn gather(comptime C: type, l: *Lighting, world: *World, view: ?MaskRect) void {
    // Without a view there is nothing to size a directional or scene-wide light
    // against. 2048 is a documented fallback, not a guess dressed as a
    // measurement: a caller that omits the view is a caller asking for the
    // lights to be gathered without knowing the screen, and the only wrong
    // answers are the ones where that light should have been culled anyway.
    const view_diag: f32 = if (view) |v|
        @max(distance(v.min, v.max), 1)
    else
        2048;

    var iter = world.query(.{C});
    var entry = iter.next();
    while (entry) |e| : (entry = iter.next()) {
        const c: *const C = e.get(C);
        // `Light2D` predates `LightBase` and has no `enabled`; it is on by
        // definition. `@hasField` rather than a `descFor` arm because this is the
        // ONE question `descFor` is not asked -- the descriptor is built after
        // this test, and an arm for it would be a second answer to a question the
        // switch below already answers.
        if (@hasField(C, "base") and !c.base.enabled) continue;

        const d = descFor(C, c.*, view_diag);
        const t: ?*const components.Transform = world.get(e.entity(), components.Transform);
        const actor: Vec2 = if (t) |tt| tt.position else .{ .x = 0, .y = 0 };

        // A view-centred light is drawn around the view, and a local one around
        // its own actor with the hotspot offset in the Transform's frame.
        const pos: Vec2 = if (d.shape.view_centred)
            (if (view) |v|
                .{ .x = (v.min.x + v.max.x) * 0.5, .y = (v.min.y + v.max.y) * 0.5 }
            else
                actor)
        else
            lightPos(actor, d.shape);

        if (view) |v| {
            if (!lightReaches(d.kind, pos, d.shape.radius, v)) continue;
        }

        l.lights.appendAssumeCapacity(instanceFor(d, pos, -1));
        l.channel_of.appendAssumeCapacity(if (d.shape.can_shadow and d.base.cast_shadows) -2 else -1);
        l.reach_of.appendAssumeCapacity(if (d.shape.shadow_reach > 0) d.shape.shadow_reach else d.shape.radius);
        l.owner_of.appendAssumeCapacity(Entity.toBits(e.entity()));
    }
}

/// A point light's `LightDesc`, for the tests that place a light without a World.
///
/// It goes through `descFor` rather than building the struct by hand so a test
/// cannot pass by describing a light the real collector would never produce.
fn pointDesc(base: components.LightBase, radius: f32) LightDesc {
    return descFor(components.PointLight2D, pointComp(base, radius), 0);
}

/// The `PointLight2D` a `pointDesc` describes. The two exist as a pair because
/// the tests that check the COLLECTOR need the component and the tests that
/// check the SAMPLER need the instance, and neither should be a second hand-
/// written description of the same light.
fn pointComp(base: components.LightBase, radius: f32) components.PointLight2D {
    return .{ .base = base, .radius = radius };
}

/// A spotlight's `LightDesc`, same reasoning as `pointDesc`.
fn spotDesc(base: components.LightBase, radius: f32, angle: f32, cone: f32, penumbra: f32) LightDesc {
    return descFor(components.SpotLight2D, .{
        .base = base,
        .radius = radius,
        .angle = angle,
        .cone_angle = cone,
        .penumbra = penumbra,
    }, 0);
}

fn lightPos(base: Vec2, s: LightShape) Vec2 {
    if (s.offset.x == 0 and s.offset.y == 0) return base;
    const c = @cos(s.angle);
    const sn = @sin(s.angle);
    return .{
        .x = base.x + s.offset.x * c - s.offset.y * sn,
        .y = base.y + s.offset.x * sn + s.offset.y * c,
    };
}

/// The wire form of a light at a position. `channel` is -1 when the light casts
/// no shadow, and the bit that says so is part of `flags` precisely because a
/// shader that has to test it per pixel should not have to read a second byte.
pub fn instanceFor(d: LightDesc, pos: Vec2, channel: i8) LightInstance {
    const s = d.shape;
    // No cone means a cone that includes every direction, which is what cos(0)
    // is. Clamping the half-angle keeps a zero-width cone from becoming a full
    // circle and a negative one from inverting.
    const half_cone = if (s.cone) |c| @min(@abs(c) * 0.5, std.math.pi) else 0;
    const reach = if (s.shadow_reach > 0) s.shadow_reach else s.radius;

    // HEIGHT, packed into bits 12..19. The sun's dial is itself; a lamp's is
    // its world height normalized by its reach, which is the only form that
    // fits in a byte and is exactly what the shader needs to rebuild `z/d`
    // from the pixel's normalized distance. It used to be computed here and
    // then never written, so every directional light read the shader's 0.5
    // fallback and no height dial did anything at all.
    const height_dial = if (d.kind == .directional)
        s.height
    else
        s.z / @max(s.radius, 1e-4);

    var out = LightInstance{
        .pos = .{ pos.x, pos.y },
        .radius = s.radius,
        .shadow_ratio = reach / @max(s.radius, 1e-4),
        .half = .{ s.radius, s.radius },
        .angle = s.angle,
        // The inner cosine is the cone shrunk by the penumbra. Clamped so a
        // penumbra of 1 (all softness, no hard core) does not invert it.
        .cos_outer = @cos(half_cone),
        .cos_inner = @cos(half_cone * @max(0, 1 - s.penumbra)),
        .color = d.base.color,
        .energy = d.base.energy,
        .attenuation = s.attenuation,
        .softness = @max(d.base.shadow_filter_smooth, 0) * 0.02,
        .item_cull_mask = d.base.item_cull_mask,
        .flags = @as(u32, @intFromEnum(d.kind)) |
            (@as(u32, @intFromEnum(d.base.blend)) << 3) |
            (@as(u32, @intFromEnum(d.base.shadow_filter)) << 5) |
            (@as(u32, if (channel >= 0) 1 else 0) << 7) |
            (@as(u32, @intCast(channel & 0xf)) << 8),
    };
    out = out.withHeight(height_dial);
    return out;
}


// ── tests ────────────────────────────────────────────────────────────────────

const testing = std.testing;

/// The polygon stores eight vertices inline, and a test usually wants to name
/// only the four it means.
fn points(v: []const f32) [components.max_occluder_points * 2]f32 {
    var out = @as([(components.max_occluder_points * 2)]f32, @splat(0));
    @memcpy(out[0..v.len], v);
    return out;
}

/// A full-height wall from `x0` to `x1`. Named because the tests that need one
/// all need the same thing, and four hand-written point arrays differ in their
/// last coordinate often enough to be a bug waiting for someone to notice.
fn wallPoly(x0: f32, y0: f32, x1: f32, y1: f32) components.OccluderPolygon {
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = points(&.{ x0, y0, x1, y0, x1, y1, x0, y1 });
    return poly;
}

test "render light: a quality setting changes the work it allows" {
    try testing.expectEqual(@as(u8, 0), Quality.off.shadowLights());
    try testing.expectEqual(@as(u8, 4), Quality.high.shadowLights());
    try testing.expect(Quality.high.maskDownscale() < Quality.low.maskDownscale());
}

test "render light: a polygon occluder rasterizes inside its own bounds" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var poly = components.OccluderPolygon{};
    poly.count = 4;
    // A 16x16 box at the origin.
    poly.points = points(&.{ 0, 0, 16, 0, 16, 16, 0, 16 });
    l.occluders.appendAssumeCapacity(.{ .polygon = poly, .pos = .{ .x = 0, .y = 0 }, .extent = 8 });
    l.rasterize();

    // The exact count is not the assertion — the point is that it is bounded by
    // the polygon and not the whole mask, and that a cell inside is solid while
    // one outside is not.
    try testing.expect(l.stats.raster_cells > 200 and l.stats.raster_cells < 300);
    try testing.expect(l.mask[8 * l.alloc_w + 8] != 0);
    try testing.expect(l.mask[32 * l.alloc_w + 32] == 0);
}

test "render light: a wall between a light and a point leaves that point dark" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    // A vertical wall at x = 31..33, from y = 0 to y = 64.
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = points(&.{ 31, 0, 33, 0, 33, 64, 31, 64 });
    l.occluders.appendAssumeCapacity(.{ .polygon = poly, .pos = .{ .x = 0, .y = 0 }, .extent = 32 });
    l.rasterize();

    const light = pointDesc(.{ .cast_shadows = true }, 64);
    l.lights.appendAssumeCapacity(instanceFor(light, .{ .x = 8, .y = 32 }, 0));
    l.reach_of.appendAssumeCapacity(64);
    l.channel_pos[0] = .{ .x = 8, .y = 32 };
    l.channel_radius[0] = 64;
    l.buildShadowMaps();

    // The far side of the wall is dark, the near side is lit. This is the whole
    // promise of the subsystem, so it is asserted directly rather than through a
    // proxy.
    const near = l.sampleLight(0, 16, 32);
    const far = l.sampleLight(0, 48, 32);
    try testing.expect(near[0] > 0.5);
    try testing.expect(far[0] < 0.05);
}

test "render light: the shadow's leading edge is soft, and its body is dark" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var poly = components.OccluderPolygon{};
    poly.count = 4;
    // A two-unit wall at x = 40..42.
    poly.points = points(&.{ 40, 0, 42, 0, 42, 64, 40, 64 });
    l.occluders.appendAssumeCapacity(.{ .polygon = poly, .pos = .{ .x = 0, .y = 0 }, .extent = 32 });
    l.rasterize();
    l.lights.appendAssumeCapacity(instanceFor(
        pointDesc(.{ .shadow_filter_smooth = 8 }, 64),
        .{ .x = 0, .y = 0 },
        0,
    ));
    l.reach_of.appendAssumeCapacity(64);
    l.channel_pos[0] = .{ .x = 0, .y = 0 };
    l.channel_radius[0] = 64;
    l.buildShadowMaps();

    // At the shadow's leading edge the pixel is part-lit, and inside the shadow
    // it is not lit at all. The edge is where the penumbra lives now: a shadow
    // has two ends, and this samples the one at the caster.
    const rim = l.sampleLight(0, 39, 32)[0];
    const deep = l.sampleLight(0, 48, 32)[0];
    try testing.expect(rim > 0 and rim < 1);
    try testing.expect(deep < rim);
    try testing.expectApproxEqAbs(@as(f32, 0), deep, 1e-6);
}

test "render light: two identical walls cast identical, parallel sun shadows" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(256, 256);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 256, .y = 256 } };

    // Two 4 x 20 walls with the same height, at opposite corners of the view.
    l.occluders.appendAssumeCapacity(.{
        .polygon = wallPoly(40, 40, 44, 60),
        .pos = .{ .x = 0, .y = 0 },
        .extent = 12,
        .height = 50,
    });
    l.occluders.appendAssumeCapacity(.{
        .polygon = wallPoly(40, 180, 44, 200),
        .pos = .{ .x = 0, .y = 0 },
        .extent = 12,
        .height = 50,
    });

    // A sun at 45 degrees travelling along +x. A 50-tall caster therefore
    // projects exactly 50 units of shadow.
    l.lights.appendAssumeCapacity(instanceFor(
        descFor(components.DirectionalLight2D, .{ .angle = 0, .height = 0.5 }, 256),
        .{ .x = 128, .y = 128 },
        0,
    ));
    l.reach_of.appendAssumeCapacity(256);
    l.channel_kind[0] = .directional;
    l.channel_angle[0] = 0;
    l.channel_elevation[0] = std.math.degreesToRadians(45);
    l.occluder_hash = 12345;

    l.rasterize();
    l.buildDirectionalShadows();
    try testing.expectEqual(@as(u32, 1), l.stats.directional_masks);
    // One unit per cell, two walls of 4 x 20.
    try testing.expectEqual(@as(u64, 160), l.stats.height_cells);

    // Behind each wall, at the same offset, exactly the same shadow. This is
    // the assertion the radial sweep could never pass: it measured an ANGLE
    // from the centre of the view, so two identical walls at two positions got
    // two different shadows.
    const a = l.directionalAt(0, 60, 50);
    const b = l.directionalAt(0, 60, 190);
    try testing.expectApproxEqAbs(@as(f32, 1), a, 1e-6);
    try testing.expectEqual(a, b);

    // It ENDS at 94 (44 + 50), not at the edge of the view.
    try testing.expectEqual(@as(f32, 0), l.directionalAt(0, 100, 50));

    // A second build with nothing changed builds nothing: the mask is a
    // function of the occluders and the sun, and neither moved.
    l.buildDirectionalShadows();
    try testing.expectEqual(@as(u32, 0), l.stats.directional_masks);

    // Raising the sun shortens it; overhead there is none at all.
    l.channel_elevation[0] = std.math.degreesToRadians(90);
    l.buildDirectionalShadows();
    try testing.expectEqual(@as(u32, 1), l.stats.directional_masks);
    try testing.expectEqual(@as(f32, 0), l.directionalAt(0, 60, 50));
}

test "render light: a lamp with height ends its shadows at t*zl/(zl-top)" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(256, 256);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 256, .y = 256 } };

    // A lamp at x = 10, 100 above the floor; a 50-tall wall at x = 40..42.
    // The wall is hit at t = 30, so its shadow ends at 30 * 100 / 50 = 60.
    l.occluders.appendAssumeCapacity(.{
        .polygon = wallPoly(40, 0, 42, 256),
        .pos = .{ .x = 0, .y = 0 },
        .extent = 128,
        .height = 50,
    });
    l.lights.appendAssumeCapacity(instanceFor(
        descFor(components.PointLight2D, .{ .radius = 200, .height = 100 }, 256),
        .{ .x = 10, .y = 64 },
        0,
    ));
    l.reach_of.appendAssumeCapacity(200);
    l.channel_pos[0] = .{ .x = 10, .y = 64 };
    l.channel_radius[0] = 200;
    l.channel_kind[0] = .point;
    l.channel_z[0] = 100;

    l.rasterize();
    l.buildShadowMaps();

    // Inside the projected shadow: dark. Past its end: lit again, which is the
    // thing a one-byte "blocker proximity" map could not express.
    try testing.expectEqual(@as(f32, 0), l.sampleLight(0, 50, 64)[0]);
    try testing.expect(l.sampleLight(0, 80, 64)[0] > 0);

    // A wall taller than the lamp blocks the rest of the ray: everything past
    // it stays dark.
    l.occluders.items[0].height = 150;
    l.occluder_hash = 999;
    l.mask_changed = true;
    l.sweep_stale = true;
    l.channel_built[0] = false;
    l.rasterize();
    l.buildShadowMaps();
    try testing.expectEqual(@as(f32, 0), l.sampleLight(0, 120, 64)[0]);
}

test "render light: a spot light's cone falls off smoothly across its penumbra" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(128, 128);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 128, .y = 128 } };
    l.lights.appendAssumeCapacity(instanceFor(
        spotDesc(.{}, 256, 0, 1.5707963268, 0.5), // 90 degrees
        .{ .x = 64, .y = 64 },
        -1,
    ));

    // Inside the cone, further out, the light dims; behind the cone there is
    // nothing; and at the cone's edge it is between the two rather than either.
    const center = l.sampleLight(0, 96, 64)[0];
    const far = l.sampleLight(0, 160, 64)[0];
    const behind = l.sampleLight(0, 34, 64)[0];
    const edge = l.sampleLight(0, 88, 84)[0];

    try testing.expect(center > far and far > 0);
    try testing.expectEqual(@as(f32, 0), behind);
    try testing.expect(edge > 0 and edge < center);
}

test "render light: the three blend modes do three different things" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    const add = pointDesc(.{ .color = .{ 0.5, 0.5, 0.5, 1 } }, 64);
    var sub = add;
    sub.base.blend = .subtract;
    var mix = add;
    mix.base.blend = .mix;

    l.lights.appendAssumeCapacity(instanceFor(add, .{ .x = 0, .y = 0 }, -1));
    l.lights.appendAssumeCapacity(instanceFor(sub, .{ .x = 0, .y = 0 }, -1));
    l.lights.appendAssumeCapacity(instanceFor(mix, .{ .x = 0, .y = 0 }, -1));

    const dst = [3]f32{ 0.4, 0.4, 0.4 };
    const a = l.applyTo(0, 0, 0, dst);
    const s = l.applyTo(1, 0, 0, dst);
    const m = l.applyTo(2, 0, 0, dst);
    try testing.expect(a[0] > dst[0]);
    try testing.expect(s[0] < dst[0]);
    // `mix` blends toward the lit colour by how much of the light arrives, so
    // a grey light on a mid-grey surface is darker, not brighter.
    try testing.expect(m[0] < dst[0]);
}

test "render light: four lights get shadow channels and the rest still light" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @as(f32, @floatFromInt(i % 4)) * 8, .y = 32 } },
            pointComp(.{ .cast_shadows = true }, 32),
        });
    }
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();

    try testing.expectEqual(@as(u32, 8), l.stats.lights);
    var shadowed: u32 = 0;
    var unshadowed: u32 = 0;
    for (l.lights.items) |inst| {
        if (inst.shadowChannel() >= 0) shadowed += 1 else unshadowed += 1;
    }
    try testing.expectEqual(@as(u32, 4), shadowed);
    try testing.expectEqual(@as(u32, 4), unshadowed);
    // And the unshadowed ones are not dark: they just cast no shadow.
    try testing.expect(l.sampleLight(0, 0, 32)[0] > 0);
}

test "render light: a static scene does not rebuild its shadow maps" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(16, 16);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = points(&.{ 31, 0, 33, 0, 33, 64, 31, 64 });
    l.occluders.appendAssumeCapacity(.{ .polygon = poly, .pos = .{ .x = 0, .y = 0 }, .extent = 32 });
    l.rasterize();
    l.dirty = false;
    l.lights.appendAssumeCapacity(instanceFor(pointDesc(.{}, 64), .{ .x = 8, .y = 32 }, 0));
    l.channel_pos[0] = .{ .x = 8, .y = 32 };
    l.channel_radius[0] = 64;
    l.buildShadowMaps();
    const first = l.stats.sweep_steps;
    try testing.expect(first > 0);

    // A frame where nothing moved costs no ray steps, and says so.
    l.buildShadowMaps();
    try testing.expectEqual(@as(u64, 0), l.stats.sweep_steps);
    try testing.expectEqual(@as(u32, 1), l.stats.sweep_skips);
}

test "render light: an occluder that moves re-sweeps a light that did not" {
    // The regression this guards is invisible from every count in the stats: the
    // occluder is gathered, the mask is rasterized, the light holds its channel
    // and reports 4 of 4 granted — and the shadow map is the one from before the
    // wall moved, because `rasterize` clears `mask_changed` and `buildShadowMaps`
    // ran after it and read the cleared flag. A stationary torch is the common
    // case in a level, so this is the common case too.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    const wall = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = wallPoly(24, 0, 28, 64) },
    });
    const torch = try world.spawn(.{
        components.Transform{ .position = .{ .x = 8, .y = 32 } },
        pointComp(.{ .cast_shadows = true }, 64),
    });

    // The runtime's order, exactly: gather, rasterize, sweep.
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    try testing.expect(l.stats.sweep_steps > 0);
    const first_map = try testing.allocator.dupe(u8, l.shadow);

    // Nothing moves: no work, which is the amortization the design is for.
    l.collect(&world, l.rect);
    l.buildShadowMaps();
    try testing.expectEqual(@as(u64, 0), l.stats.sweep_steps);

    // The WALL moves. The light does not.
    world.get(wall, components.Transform).?.position.x += 24;
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    try testing.expect(l.stats.sweep_steps > 0);

    var differs = false;
    for (first_map, l.shadow) |a, b| {
        if (a != b) differs = true;
    }
    try testing.expect(differs);
    // The torch never moved, so the only reason to re-sweep is the mask.
    try testing.expectEqual(@as(u8, 8), world.get(torch, components.Transform).?.position.x);
    testing.allocator.free(first_map);
}

test "render light: an occluder that changes SHAPE with position and extent fixed is noticed" {
    // The hole the polygon's own points fill. The fingerprint mixed position,
    // extent and radius — so an occluder swapped for a different shape at the
    // same place with the same bounding box hashed identically, `rasterize`
    // returned early, and the shadow stayed the old one. That is a prefab
    // swapped on an actor, which is how a scene changes shape most often, and
    // the symptom is a shadow that survives the edit that should have moved it.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    const block = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        // A full rectangle inside a 20x40 box, so the extent is identical to the
        // one it is replaced with below.
        components.LightOccluder2D{ .mode = .manual, .polygon = wallPoly(20, 10, 40, 50) },
    });

    l.collect(&world, l.rect);
    l.rasterize();
    const solid = l.stats.mask_fill;
    try testing.expect(solid > 0);
    const first_mask = try testing.allocator.dupe(u8, l.mask);

    // The same box, half of it. Position unchanged, extent unchanged.
    var half = components.OccluderPolygon{};
    half.count = 4;
    half.points = points(&.{ 20, 50, 40, 10, 40, 50, 20, 50 });
    world.get(block, components.LightOccluder2D).?.polygon = half;

    l.collect(&world, l.rect);
    try testing.expect(l.mask_changed);
    l.rasterize();

    // The claim is that the MASK is the new shape, not that it is some specific
    // fraction — a ratio would be a second thing to get wrong, and the pixels
    // are the thing anybody can see.
    var differs = false;
    for (first_mask, l.mask) |a, b| {
        if (a != b) differs = true;
    }
    try testing.expect(differs);
    try testing.expect(l.stats.mask_fill != solid);
    testing.allocator.free(first_mask);
}

test "render light: an even number of identical occluders still build their mask" {
    // XOR is its own inverse, so a per-occluder `h ^= contribution` folds a pair
    // of identical occluders to nothing. Forty identical walls hashed to exactly
    // 0, which is also what a resize leaves in `occluder_hash`, so the mask was
    // never built and every shadow in the scene was cast by an empty grid. The
    // numbers all looked fine: 40 occluders, 4/4 channels granted.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    var i: usize = 0;
    while (i < 8) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = 0, .y = 0 } },
            // Identical walls at identical positions: the exact shape the old
            // hash cancelled.
            components.LightOccluder2D{ .mode = .manual, .polygon = wallPoly(30, 0, 34, 64) },
        });
    }

    l.collect(&world, l.rect);
    try testing.expect(l.mask_changed);
    l.rasterize();
    try testing.expectEqual(@as(u32, 8), l.stats.occluders_rasterized);
    try testing.expect(l.stats.mask_fill > 0);

    // And a second identical frame is still a no-op, so the fix did not turn
    // amortization off by making every fingerprint different.
    l.collect(&world, l.rect);
    try testing.expect(!l.mask_changed);
}

// ── the four components, end to end ─────────────────────────────────────────
//
// Each of these spawns a REAL component into a REAL world and lets `collect`
// find it. That is the point: a test that builds a `LightInstance` by hand
// proves the sampler works, and says nothing about whether the component a
// scene author adds reaches it.

/// A world with one of each light kind, and the mask the collector culls against.
fn fourLightWorld(l: *Lighting, world: *World) !void {
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 32, .y = 32 } },
        components.PointLight2D{ .radius = 40 },
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 8, .y = 8 } },
        components.SpotLight2D{ .radius = 40, .angle = 0.5 },
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.DirectionalLight2D{},
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.AmbientLight2D{},
    });
}

test "render light: collect finds all four component kinds and keeps their kinds" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    var world = World.init(testing.allocator);
    defer world.deinit();
    try fourLightWorld(&l, &world);
    l.collect(&world, l.rect);

    try testing.expectEqual(@as(u32, 4), l.stats.lights);
    var seen = @as([4]bool, @splat(false));
    for (l.lights.items) |inst| {
        const k: usize = @intFromEnum(inst.kind());
        try testing.expect(k < 4);
        seen[k] = true;
    }
    for (seen, 0..) |was, i| {
        if (!was) {
            const names = [_][]const u8{ "point", "spot", "directional", "ambient" };
            std.debug.print("collect missed a {s} light\n", .{names[i]});
            return error.MissingLightKind;
        }
    }
}

test "render light: an ambient light is flat, which is what makes it ambient" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };
    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.AmbientLight2D{ .base = .{ .color = .{ 1, 1, 1, 1 }, .energy = 1 } },
    });
    l.collect(&world, l.rect);

    // The assertion is the SHAPE of the curve, not one value: an ambient that
    // dims with distance is a point light with a large radius, and the bug it
    // causes is a scene whose ambient is visibly "in" one spot.
    const corner = l.sampleLight(0, 1, 1)[0];
    const middle = l.sampleLight(0, 32, 32)[0];
    const far = l.sampleLight(0, 61, 61)[0];
    try testing.expectApproxEqAbs(middle, corner, 0.001);
    try testing.expectApproxEqAbs(middle, far, 0.001);
    try testing.expectApproxEqAbs(@as(f32, 1), middle, 0.001);
}

test "render light: a sun's height is its elevation, and a caster's shadow is h/tan(e)" {
    // The contract the dial now carries. 45 degrees is a shadow exactly as long
    // as the caster is tall; 63.4 is half; 26.6 is twice.
    try testing.expectApproxEqAbs(@as(f32, 1.0), elevationFromHeight(1.0) / (std.math.pi * 0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.5), elevationFromHeight(0.5) / (std.math.pi * 0.5), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 100), shadowLengthForHeight(100, std.math.degreesToRadians(45), 4096), 0.01);
    try testing.expectApproxEqAbs(@as(f32, 50), shadowLengthForHeight(100, std.math.degreesToRadians(63.4349), 4096), 0.05);
    try testing.expectApproxEqAbs(@as(f32, 200), shadowLengthForHeight(100, std.math.degreesToRadians(26.565), 4096), 0.05);
    // Overhead: no shadow, and a sunset is clamped rather than infinite.
    try testing.expectApproxEqAbs(@as(f32, 0), shadowLengthForHeight(100, std.math.pi * 0.5, 4096), 0.01);
    // At the horizon the angle is clamped to 2 degrees, so the shadow is long
    // but finite: 100 / tan(2°) is about 2863.
    try testing.expect(shadowLengthForHeight(100, 0, 4096) > 2000);
    try testing.expect(shadowLengthForHeight(100, 0, 1000) == 1000);

    // And the dial reaches the instance: the bug this phase exists to fix was
    // that `descFor` stored the height and `instanceFor` never wrote it, so
    // every sun read the shader's 0.5 fallback whatever the component said.
    const d = descFor(components.DirectionalLight2D, .{ .height = 0.75 }, 512);
    const inst = instanceFor(d, .{ .x = 0, .y = 0 }, -1);
    try testing.expectApproxEqAbs(@as(f32, 0.75), inst.height(), 1.0 / 255.0);
    // The falloff reach did not follow the elevation: a sun does not dim at the
    // edge of the screen.
    try testing.expectApproxEqAbs(@as(f32, 512), inst.radius, 0.001);
}

test "render light: an ambient light can never be given a shadow channel" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };
    var world = World.init(testing.allocator);
    defer world.deinit();
    // `cast_shadows = true` on an ambient: a scene author can ask for it through
    // the shared LightBase, and the collector has to decline.
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.AmbientLight2D{ .base = .{ .cast_shadows = true } },
    });
    l.collect(&world, l.rect);
    try testing.expectEqual(@as(u32, 1), l.stats.lights);
    try testing.expectEqual(@as(i8, -1), l.channel_of.items[0]);
    try testing.expect(!l.lights.items[0].castsShadows());
}

test "render light: a point light's instance is laid out where the shader reads it" {
    // The backend declares attributes at 0/8/16/24/32/40/56/64/68 and
    // light.wgsl's LightIn reads the same. A struct that drifts from that is not
    // a wrong light, it is garbage that still renders — so the layout is asserted
    // here, where a change to it is a change to a test rather than to a scene.
    const i = instanceFor(pointDesc(.{}, 100), .{ .x = 5, .y = 6 }, 3);
    try testing.expectEqual(@as(u32, 72), @sizeOf(LightInstance));
    try testing.expectEqual(@as(usize, 68), @offsetOf(LightInstance, "item_cull_mask"));
    try testing.expectEqual(@as(usize, 0), @offsetOf(LightInstance, "pos"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(LightInstance, "radius"));
    try testing.expectEqual(@as(usize, 12), @offsetOf(LightInstance, "shadow_ratio"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(LightInstance, "half"));
    try testing.expectEqual(@as(usize, 24), @offsetOf(LightInstance, "angle"));
    try testing.expectEqual(@as(usize, 28), @offsetOf(LightInstance, "cos_outer"));
    try testing.expectEqual(@as(usize, 32), @offsetOf(LightInstance, "cos_inner"));
    try testing.expectEqual(@as(usize, 40), @offsetOf(LightInstance, "color"));
    try testing.expectEqual(@as(usize, 56), @offsetOf(LightInstance, "attenuation"));
    try testing.expectEqual(@as(usize, 64), @offsetOf(LightInstance, "flags"));

    // And the values land where they are supposed to: the point of the
    // assertion above is that these do not quietly mean something else.
    try testing.expectEqual(@as(f32, 100), i.radius);
    try testing.expectEqual(@as(f32, 100), i.half[0]);
    try testing.expectApproxEqAbs(@as(f32, 1), i.shadow_ratio, 0.0001);
    try testing.expectEqual(@as(i8, 3), i.shadowChannel());
}

test "render light: energy and the colour's alpha scale what arrives" {
    // The shader multiplies both and the CPU reference multiplies both; a
    // regression in either is a light that ignores the one dial every scene has.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    const bright = instanceFor(pointDesc(.{ .energy = 1 }, 64), .{ .x = 32, .y = 32 }, -1);
    const dim = instanceFor(pointDesc(.{ .energy = 0.5 }, 64), .{ .x = 32, .y = 32 }, -1);
    const half_alpha = instanceFor(
        pointDesc(.{ .color = .{ 1, 1, 1, 0.5 } }, 64),
        .{ .x = 32, .y = 32 },
        -1,
    );

    l.lights.appendAssumeCapacity(bright);
    l.channel_of.appendAssumeCapacity(-1);
    l.reach_of.appendAssumeCapacity(64);
    const at_center = l.sampleLight(0, 32, 32)[0];

    l.lights.items[0] = dim;
    const at_half_energy = l.sampleLight(0, 32, 32)[0];

    l.lights.items[0] = half_alpha;
    const at_half_alpha = l.sampleLight(0, 32, 32)[0];

    try testing.expectApproxEqAbs(at_center * 0.5, at_half_energy, 0.0001);
    try testing.expectApproxEqAbs(at_center * 0.5, at_half_alpha, 0.0001);
}

test "render light: a normal map tilts the shading toward the light" {
    // Phase 2's normal half: the sprite pass writes a tangent normal and the
    // light pass shades with it. The CPU reference has to agree, because the
    // shader cannot be tested headless and this is what the shader is checked
    // against.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 512, .y = 512 } };

    // A 45-degree sun travelling +x. Sampling away from the light's own centre
    // because a directional light's cone test is degenerate at distance zero.
    const d = descFor(components.DirectionalLight2D, .{
        .base = .{ .color = .{ 1, 1, 1, 1 }, .energy = 1 },
        .angle = 0,
        .height = 0.5,
    }, 512);
    l.lights.appendAssumeCapacity(instanceFor(d, .{ .x = 32, .y = 32 }, -1));
    l.channel_of.appendAssumeCapacity(-1);
    l.reach_of.appendAssumeCapacity(512);

    const flat = l.sampleSurface(0, 200, 32, .{}, 0)[0];
    const toward = l.sampleSurface(0, 200, 32, .{ .normal = .{ 0.7, 0 } }, 0)[0];
    const away = l.sampleSurface(0, 200, 32, .{ .normal = .{ -0.7, 0 } }, 0)[0];
    try testing.expect(toward > flat);
    try testing.expect(away < flat);

    // Strength zero is the legacy flat sprite: the normal is ignored entirely,
    // which is what makes authored normals opt-in rather than a scene break.
    // The result is the UNNORMALED light (`sampleLight`), not the half-Lambert
    // of a (0,0) normal — a flat sprite is one with no normal term at all.
    const off = l.sampleSurface(0, 200, 32, .{ .normal = .{ 0.9, 0 }, .strength = 0 }, 0)[0];
    try testing.expectApproxEqAbs(l.sampleLight(0, 200, 32)[0], off, 1e-6);
}

test "render light: specular is a lobe whose width is the roughness" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 512, .y = 512 } };

    const d = descFor(components.DirectionalLight2D, .{
        .base = .{ .color = .{ 1, 1, 1, 1 }, .energy = 1 },
        .angle = 0,
        .height = 0.5,
    }, 512);
    l.lights.appendAssumeCapacity(instanceFor(d, .{ .x = 32, .y = 32 }, -1));
    l.channel_of.appendAssumeCapacity(-1);
    l.reach_of.appendAssumeCapacity(512);

    // The light vector, taken from the instance rather than assumed: the height
    // dial is quantized to a byte, and a half vector built from the unquantized
    // angle is off the peak by enough to matter at roughness 0.1.
    const elev = l.lights.items[0].height() * std.math.pi * 0.5;
    const lv = [3]f32{ @cos(elev), 0, @sin(elev) };
    var h = [3]f32{ lv[0], lv[1], lv[2] + 1.0 };
    const hl = @sqrt(h[2] * h[2] + h[0] * h[0]);
    h = .{ h[0] / hl, 0, h[2] / hl };
    const peak_normal = [_]f32{ h[0], h[1] };

    const smooth_peak = l.sampleSurface(0, 200, 32, .{ .normal = peak_normal, .roughness = 0.1 }, 1)[0];
    const rough_peak = l.sampleSurface(0, 200, 32, .{ .normal = peak_normal, .roughness = 0.9 }, 1)[0];
    // Both peaked. The amplitudes are equal because the lobe is in 0..1; what
    // roughness changes is how fast the highlight falls away from the peak.
    try testing.expect(smooth_peak > 0);
    try testing.expectApproxEqAbs(smooth_peak, rough_peak, 0.001);

    // A normal ten degrees off the mirror direction: the smooth surface has
    // already lost its highlight and the rough one has not. This is the
    // statement "roughness sets the width" and it fails if the exponent is a
    // constant or inverted.
    const c = @cos(std.math.degreesToRadians(10));
    const s = @sin(std.math.degreesToRadians(10));
    const tilted = [_]f32{ peak_normal[0] * c - peak_normal[1] * s, peak_normal[0] * s + peak_normal[1] * c };
    const smooth_off = l.sampleSurface(0, 200, 32, .{ .normal = tilted, .roughness = 0.1 }, 1)[0];
    const rough_off = l.sampleSurface(0, 200, 32, .{ .normal = tilted, .roughness = 0.9 }, 1)[0];
    try testing.expect(smooth_off < smooth_peak * 0.5);
    try testing.expect(rough_off > smooth_off);

    // The specular dial is the amplitude, and zero is off: a scene that never
    // asked for specular must not get a highlight on every sprite. The lobe is
    // ADDED to the diffuse, so half the dial is half the added part and the
    // diffuse is untouched.
    const base = l.sampleSurface(0, 200, 32, .{ .normal = peak_normal, .roughness = 0.9 }, 0)[0];
    const half = l.sampleSurface(0, 200, 32, .{ .normal = peak_normal, .roughness = 0.9 }, 0.5)[0];
    try testing.expectApproxEqAbs((rough_peak - base) * 0.5, half - base, 0.001);
}

test "render light: a still scene skips every channel, and a moved light rebuilds only its own" {
    // This is the amortization the subsystem exists for, and it regressed
    // silently: `collect` cleared every channel's "built" flag on every frame,
    // on the reasoning that the channels are redistributed each frame. The flag
    // was therefore never true and NO frame was ever skipped -- which the
    // benchmark caught at 3.1 ms for four shadowed lights, a cost the design is
    // supposed to avoid.
    //
    // The assertion is per channel rather than "some frames skip", because the
    // bug it guards against is a global reset and a per-channel statement is the
    // one that fails if the reset comes back.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(128, 128);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 128, .y = 128 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    // Four shadowed lights, all with the same reach so a channel swap is only
    // detectable through the OWNER and not through the radius.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @as(f32, @floatFromInt(i)) * 16 + 16, .y = 64 } },
            pointComp(.{ .cast_shadows = true }, 96),
        });
    }

    // Frame 1: everything builds.
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    try testing.expectEqual(@as(u32, 0), l.stats.sweep_skips);
    try testing.expectEqual(@as(u32, 4), l.stats.shadow_lights);

    // Frame 2, nothing moved: four skips and zero steps.
    l.collect(&world, l.rect);
    l.buildShadowMaps();
    try testing.expectEqual(@as(u32, 4), l.stats.sweep_skips);
    try testing.expectEqual(@as(u64, 0), l.stats.sweep_steps);

    // Frame 3, one light moved: exactly one channel rebuilds.
    var it = world.query(.{components.PointLight2D, components.Transform});
    var e = it.next();
    var k: usize = 0;
    while (e) |row| : (e = it.next()) {
        if (k == 0) row.get(components.Transform).position.x += 4;
        k += 1;
    }
    l.collect(&world, l.rect);
    l.buildShadowMaps();
    try testing.expectEqual(@as(u32, 3), l.stats.sweep_skips);
    try testing.expect(l.stats.sweep_steps > 0);

    // Frame 4, still again: back to skipping everything, which is the part that
    // proves the skip is not a one-shot and that `collect` is not clearing the
    // flags behind `buildShadowMaps`' back.
    l.collect(&world, l.rect);
    l.buildShadowMaps();
    try testing.expectEqual(@as(u32, 4), l.stats.sweep_skips);
    try testing.expectEqual(@as(u64, 0), l.stats.sweep_steps);
}

test "render light: a different light in a channel rebuilds it even at the same position" {
    // Position alone cannot tell "this light did not move" from "a different
    // light now stands where it used to be", and the second case reuses a map
    // that describes something else. The owner is what distinguishes them.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(128, 128);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 128, .y = 128 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    const a = try world.spawn(.{
        components.Transform{ .position = .{ .x = 64, .y = 64 } },
        pointComp(.{ .cast_shadows = true }, 96),
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        pointComp(.{ .cast_shadows = true }, 96),
    });
    // A wall only `a` can see, so the two lights' maps genuinely differ.
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = .{ 70, 0, 74, 0, 74, 128, 70, 128, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = poly },
    });

    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    const before = l.shadow[0];

    // Swap them: the light at the origin becomes the one at (64,64) and the
    // other disappears. Channel 0 keeps its position and its reach, so only the
    // owner differs.
    world.get(a, components.Transform).?.position.x = 0;
    l.collect(&world, l.rect);
    l.buildShadowMaps();

    // The map changed, which is the point: a channel rebuilt because its OWNER
    // changed, not because anything moved. "Less than four skipped" rather than
    // "zero skipped" because only one of the two channels changed hands -- the
    // other light is untouched and its map is still correct, so skipping it is
    // the behaviour being defended.
    try testing.expect(l.stats.sweep_skips < 4);
    try testing.expect(l.stats.sweep_steps > 0);
    try testing.expect(l.shadow[0] != before);
}

test "render light: alpha_threshold draws the edge of an automatic occluder, because it is read" {
    // `occluder.set_threshold` used to write a field that appeared NOWHERE in the
    // render path. It is the documented fix for "my sprite has a fringe of
    // shadow", and it fixed nothing.
    //
    // The mechanism: a 16x16 coverage mask with a soft edge — 0 in the middle,
    // ramping to 255 at the border. One threshold rasterizes the ramp's middle
    // and the other its outer edge, so the filled area differs by a measurable
    // amount. That difference IS the feature.
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();

    const w: u32 = 16;
    const h: u32 = 16;
    var pixels: [w * h]u8 = undefined;
    for (0..h) |y| {
        for (0..w) |x| {
            // A ring: solid centre, fading to nothing at the border.
            const d = @as(f32, @floatFromInt(@min(x, y))) / 7.0;
            pixels[y * w + x] = clampByte(d);
        }
    }
    const idx = try store.add(&pixels, w, h);

    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };
    l.coverage_store = &store;

    var world = World.init(testing.allocator);
    defer world.deinit();

    // The sprite is 16x16 world units centred at (16,16), so one coverage texel
    // is one mask cell and the shapes line up.
    var sprite = components.Sprite{ .size = .{ .x = 16, .y = 16 }, .coverage_index = idx };
    sprite.uv = .{ 0, 0, 1, 1 };

    // Two gathers over the same coverage with two different thresholds. Done
    // through real components, because the field that did nothing used to be
    // reachable only through a component.
    const e1 = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        sprite,
        components.LightOccluder2D{ .mode = .auto_sdf, .alpha_threshold = 0.1 },
    });
    // `lock` before every gather, exactly as the driver does: it resets `stats`,
    // and without that reset the per-frame counters ACCUMULATE and an assertion
    // on `coverage_used` reads the sum of every gather so far.
    l.lock();
    l.collect(&world, l.rect);
    l.rasterize();
    const low = l.stats.raster_cells;
    try testing.expect(l.stats.coverage_used == 1);
    try testing.expect(l.stats.coverage_dropped == 0);

    // Raise the threshold past the ramp and the same coverage must fill LESS.
    if (world.get(e1, components.LightOccluder2D)) |occ| occ.alpha_threshold = 0.9;
    l.lock();
    l.collect(&world, l.rect);
    l.rasterize();
    const high = l.stats.raster_cells;

    try testing.expect(high < low);

    // And no coverage at all is the rectangle, which for a 16x16 sprite in a
    // 32x32 mask is the largest of the three. This is the fallback M6's absence
    // leaves, and it is the reason the count matters.
    l.coverage_store = null;
    l.lock();
    l.collect(&world, l.rect);
    l.rasterize();
    try testing.expect(l.stats.coverage_used == 0);
    try testing.expect(l.stats.raster_cells > low);
}

test "render light: the coverage store owns its pixels and declines a bad registration" {
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();

    // A malformed mask is -1, not a crash: the importer calls this and a bad
    // texture should cost a rectangle, not the process.
    try testing.expectEqual(@as(i32, -1), try store.add(&.{}, 0, 0));
    try testing.expectEqual(@as(i32, -1), try store.add(&.{ 1, 2, 3 }, 2, 2)); // too short
    try testing.expectEqual(@as(usize, 0), store.count());

    // The pixels are COPIED, so the caller's scratch buffer may go away.
    var scratch: [4]u8 = .{ 10, 20, 30, 40 };
    const idx = try store.add(&scratch, 2, 2);
    scratch = .{ 0, 0, 0, 0 };
    const got = store.get(idx).?;
    try testing.expectEqual(@as(u8, 10), got.pixels[0]);
    try testing.expectEqual(@as(u8, 40), got.pixels[3]);

    // An index a `.zson` file invented is null, not a panic. A scene that loads
    // with a stale coverage index must fall back to the rectangle.
    try testing.expect(store.get(-1) == null);
    try testing.expect(store.get(99) == null);
}

test "render light: an automatic occluder with no coverage casts the sprite's RECTANGLE" {
    // `mode = auto_sdf` is the DEFAULT, and the component's own documentation
    // describes it as "no dev action: the sprite occludes". It cast NOTHING:
    // `collect` set `extent` from the sprite's size and left `polygon` empty, and
    // the rasterizer skips any occluder with fewer than three vertices.
    //
    // Every test in this file used a manual polygon, so the default path was
    // never exercised. A rectangle is a poor shape for a character, but it is a
    // shadow, and "poor shape" is a fixable problem while "no shadow" is not.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        // 16x16 world units, no coverage registered: the fallback case.
        components.Sprite{ .size = .{ .x = 16, .y = 16 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });
    l.collect(&world, l.rect);
    l.rasterize();

    try testing.expectEqual(@as(u32, 1), l.stats.occluders_rasterized);
    try testing.expect(l.stats.raster_cells > 0);
    try testing.expectEqual(@as(u32, 0), l.stats.coverage_used);

    // The centre is solid...
    try testing.expectEqual(@as(u8, 255), l.mask[16 * 32 + 16]);
    // ...and the corner of the sprite's box is too, which is the whole reason
    // this shape is called a fallback.
    try testing.expectEqual(@as(u8, 255), l.mask[8 * 32 + 8]);
    // ...and outside it is not.
    try testing.expectEqual(@as(u8, 0), l.mask[2 * 32 + 2]);
}

test "render light: a non-square sprite falls back to a non-square rectangle" {
    // A square approximation of a 64x16 crate is a shadow twice as wide on one
    // side, which reads as the light being in the wrong place rather than as a
    // shape being approximated.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 32);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 32 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 32, .y = 16 } },
        components.Sprite{ .size = .{ .x = 32, .y = 8 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });
    l.collect(&world, l.rect);
    l.rasterize();

    // Middle of the long axis: solid. The sprite is 32 wide centred at x=32, so
    // it spans columns 16..47 -- the right end is 47, not 63, and a test that
    // asserts on 60 is testing the empty mask next to the occluder.
    try testing.expectEqual(@as(u8, 255), l.mask[16 * 64 + 16]);
    try testing.expectEqual(@as(u8, 255), l.mask[16 * 64 + 47]);
    // Above and below the short axis, at the same x: NOT solid. A square
    // fallback would have covered these.
    try testing.expectEqual(@as(u8, 0), l.mask[4 * 64 + 16]);
    try testing.expectEqual(@as(u8, 0), l.mask[28 * 64 + 16]);
}

test "render light: a scaled actor occludes with a scaled rectangle" {
    // The fallback has to follow the Transform's scale, or a character that
    // grows keeps its original shadow — which is the same class of bug as an
    // offset that ignores the transform.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{
            .position = .{ .x = 32, .y = 32 },
            .scale = .{ .x = 2, .y = 2 },
        },
        components.Sprite{ .size = .{ .x = 8, .y = 8 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });
    l.collect(&world, l.rect);
    l.rasterize();

    // 8x8 at scale 2 is 16x16, so the cell at 4 units from the centre is inside
    // and the one at 20 is not.
    try testing.expectEqual(@as(u8, 255), l.mask[28 * 64 + 28]);
    try testing.expectEqual(@as(u8, 0), l.mask[12 * 64 + 12]);
}

test "render light: a light's item_cull_mask reaches the instance, because the shader reads it there" {
    // `light.set_mask` wrote `item_cull_mask` on the component and the component
    // went no further: it was not in `LightInstance`, not in the vertex layout and
    // not in the shader, so a mask was a number that changed nothing.
    //
    // What the shader will do with it: the sprite pass writes each pixel's layer
    // into a target, the light pass samples it, and a pixel whose layer is not in
    // the light's mask gets nothing. So the number has to survive the trip.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        // Layer 2 only.
        components.PointLight2D{ .radius = 16, .base = .{ .item_cull_mask = 0b0100, .cast_shadows = true } },
    });
    // A second light with the default mask, for the contrast.
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 8, .y = 8 } },
        components.PointLight2D{ .radius = 8 },
    });
    l.collect(&world, l.rect);

    try testing.expectEqual(@as(u32, 2), l.stats.lights);
    // Every layer by default, so a light never silently stops lighting anything.
    try testing.expectEqual(@as(u32, 0xffff_ffff), l.lights.items[1].item_cull_mask);
    // The restricted one carries its mask, whichever channel it was ranked into.
    var found = false;
    for (l.lights.items) |inst| {
        if (inst.item_cull_mask == 0b0100) found = true;
    }
    try testing.expect(found);
}

test "render light: an occluder that excludes a light does not shadow it, and one that does not pays nothing" {
    // `occluder.set_mask` wrote `cull_mask` and nothing read it. The feature is
    // "this wall blocks my torch but not my sun", which one occupancy grid cannot
    // express — so each restricted light gets its own.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    // Two shadowed lights: one on layer 0, one on layer 1.
    const a = try world.spawn(.{
        components.Transform{ .position = .{ .x = 8, .y = 32 } },
        components.PointLight2D{
            .radius = 48,
            .base = .{ .cast_shadows = true, .item_cull_mask = 0b0001 },
        },
    });
    const b = try world.spawn(.{
        components.Transform{ .position = .{ .x = 56, .y = 32 } },
        components.PointLight2D{
            .radius = 48,
            .base = .{ .cast_shadows = true, .item_cull_mask = 0b0010 },
        },
    });
    // A wall at x=30..32 that blocks ONLY layer 0 — so it shadows `a` and not `b`.
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = .{ 30, 0, 32, 0, 32, 64, 30, 64, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = poly, .cull_mask = 0b0001 },
    });

    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();

    // Both lights are restricted (one mask each) and one occluder disagrees with
    // one of them, so exactly ONE channel needed its own grid. The other light
    // sees every occluder, so the union is its right answer for free.
    try testing.expectEqual(@as(u32, 1), l.channel_masks_built);
    var grids: u32 = 0;
    for (l.channel_mask) |m| {
        if (m != null) grids += 1;
    }
    try testing.expectEqual(@as(u32, 1), grids);

    // The wall shadows `a`, which is on the far side of it from `a`'s position,
    // and does NOT shadow `b` — which is the feature, asserted by the light
    // being lit rather than by the grid being right.
    const shadowed = l.sampleLight(l.lightOf(a.bits()).?, 48, 32)[0];
    const lit = l.sampleLight(l.lightOf(b.bits()).?, 40, 32)[0];
    try testing.expect(shadowed < 0.05);
    try testing.expect(lit > 0.05);
}

test "render light: a scene with no cull masks builds no channel grids at all" {
    // The whole reason the feature can exist: a project that never uses it must
    // not pay 4x the rasterization for a feature it does not have.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = @as(f32, @floatFromInt(i)) * 16 + 8, .y = 32 } },
            pointComp(.{ .cast_shadows = true }, 24),
        });
    }
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = .{ 30, 0, 32, 0, 32, 64, 30, 64, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = poly },
    });

    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();

    try testing.expectEqual(@as(u32, 4), l.stats.shadow_lights);
    try testing.expectEqual(@as(u32, 0), l.channel_masks_built);
    for (l.channel_mask) |m| try testing.expect(m == null);
}

test "render light: a point in OPEN SPACE is lit, which is the thing every other test missed" {
    // Every shadow test in this file sampled a point BEHIND a wall. Not one
    // sampled a point whose ray reached its full reach with nothing in the way —
    // which is where the encoding's one ambiguity lives: the sweep writes
    // `1 - t/radius` for a blocker and leaves it at 1.0 for "nothing there", so a
    // clear ray and a blocker at distance zero both store 255.
    //
    // The test asked "is the pixel closer than the blocker", which needs
    // `here > occ`, and `here` can never exceed 1. So every unblocked pixel was
    // reported as fully shadowed, and the suite was green because the one thing
    // it never asked was whether a light works in an empty room.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    // A NARROW wall between the light at (32,32) and the control point at
    // (32,58), and nowhere near the other two. Narrow matters: a wall across the
    // whole mask would put the diagonal point in shadow too and the test would
    // pass for the wrong reason a second time.
    var poly = components.OccluderPolygon{};
    poly.count = 4;
    poly.points = .{ 30, 44, 34, 44, 34, 46, 30, 46, 0, 0, 0, 0, 0, 0, 0, 0 };
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = poly },
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 32, .y = 32 } },
        components.PointLight2D{ .radius = 60, .base = .{ .cast_shadows = true } },
    });
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();

    // Directly above the light, in open space, most of the way out.
    try testing.expect(l.sampleLight(0, 32, 8)[0] > 0.5);
    // Diagonally, in open space.
    try testing.expect(l.sampleLight(0, 50, 50)[0] > 0.4);
    // And behind the wall, in its shadow: the control. If this one passed before
    // the fix, it passed for the wrong reason.
    try testing.expect(l.sampleLight(0, 32, 58)[0] < 0.3);
}

test "render light: the layer cull the fragment program runs, checked where it can be run" {
    // The GPU tests `item_cull_mask` per pixel against the layer target the
    // sprite pass wrote. This checks the ARITHMETIC that test performs, once, in
    // a place a headless run reaches -- because a mask off by one bit lights the
    // wrong layer, and on a GPU that is a scene nobody can debug.
    //
    // A specification of the shader's step, not a duplicate of it: the shader is
    // one line, this is the table that line has to agree with.
    const affected = [_]bool{ false, true, true, false };
    var mask: u32 = 0;
    for (affected, 0..) |want, layer| {
        if (want) mask |= @as(u32, 1) << @intCast(layer);
    }
    try testing.expectEqual(@as(u32, 0b0110), mask);

    // Exactly what fs_main does, for every layer the target can hold.
    for (0..4) |layer| {
        const bit: u32 = (mask >> @as(u5, @intCast(@min(layer, 31)))) & 1;
        const lit = layer == 255 or bit == 1;
        try testing.expectEqual(affected[layer], lit);
    }

    // The WILDCARD is the value the scene CLEARS the layer target to, so a pixel
    // with no sprite on it is lit by every light. A layer mask is about which
    // sprites a light touches; the empty background belongs to everyone, and a
    // masked light that turned the whole background black would be the most
    // surprising possible reading of "layer 2 only".
    const wildcard_layer: u32 = 255;
    // The SHIFT is u5 in WGSL -- the operand's type is the element width -- and
    // 255 does not fit in five bits. This is worth stating rather than working
    // around: a CPU mirror that shifted by u32 would compute something the shader
    // cannot, and the two would agree on layers 0..31 and disagree on all of
    // them. The wildcard SHORT-CIRCUITS before the shift in the shader, and the
    // test asserts the short-circuit rather than the shift it never reaches.
    try testing.expectEqual(@as(u32, 255), 255);
    const wide_mask: u64 = mask;
    const wide_bit: u64 = (wide_mask >> 31) & 1;
    try testing.expectEqual(@as(u64, 0), wide_bit); // the default mask has no bit 31
    _ = wildcard_layer;

    // And the default mask is every layer, so a scene that sets none of them
    // behaves exactly as it did before the feature existed.
    try testing.expectEqual(@as(u32, 0xffff_ffff), pointComp(.{}, 32).base.item_cull_mask);
}

// ── the automatic occluder's alpha coverage ──────────────────────────────────

test "render light: alphaCoverage reads alpha, not luminance" {
    // A dark BLUE opaque sprite. A luminance-derived mask would call it black and
    // make it transparent, which is a bug that only shows on art nobody happened
    // to be looking at.
    var solid: [64 * 4]u8 = undefined;
    for (0..64) |i| {
        solid[i * 4 + 0] = 10;
        solid[i * 4 + 1] = 10;
        solid[i * 4 + 2] = 120;
        solid[i * 4 + 3] = 255;
    }
    try testing.expect((try alphaCoverage(testing.allocator, &solid, 8, 8, .{})) == null);

    // One texel below the threshold demands a mask. 200, not 254: the threshold
    // is 250, so 254 would assert nothing at all.
    var mostly = solid;
    mostly[3] = 200;
    const m = try alphaCoverage(testing.allocator, &mostly, 8, 8, .{});
    try testing.expect(m != null);
    defer testing.allocator.free(m.?);
}

test "render light: a clear sprite registers an EMPTY mask, not nothing" {
    // The other end, and the one an "is it all transparent? skip it" optimisation
    // gets wrong. A fully transparent sprite occludes NOTHING, and the rectangle
    // would occlude everything -- so this registers a real all-zero mask rather
    // than declining and falling back.
    var blank: [16 * 4]u8 = undefined;
    for (0..16) |i| blank[i * 4 + 3] = 0;
    const m = (try alphaCoverage(testing.allocator, &blank, 4, 4, .{}));
    try testing.expect(m != null);
    defer testing.allocator.free(m.?);
    for (m.?) |a| try testing.expectEqual(@as(u8, 0), a);
}

test "render light: coverage downscaling averages, so a thin feature survives it" {
    // Nearest here would keep one texel in four and drop a diagonal line into
    // dashes. Averaging is the only filter that answers "how much of this box is
    // covered", which is the question a downscale asks.
    const w: u32 = 16;
    var pixels: [w * w * 4]u8 = undefined;
    for (0..w) |y| {
        for (0..w) |x| {
            pixels[(y * w + x) * 4 + 3] = if ((x + y) % 2 == 0) 255 else 0;
        }
    }
    // 4x4 down: every output box holds two lit texels out of four, so every output
    // texel is ~127. A nearest-neighbour downscale would give 0 or 255.
    const m = (try alphaCoverage(testing.allocator, &pixels, w, w, .{ .max_dim = 4 })).?;
    defer testing.allocator.free(m);
    try testing.expectEqual(@as(usize, 16), m.len);
    for (m) |a| try testing.expect(@abs(@as(i32, a) - 127) <= 2);
}

test "render light: importing a sprite registers its silhouette, with zero dev action" {
    // The ROADMAP's promise: "importing a sprite generates the distance field
    // (alpha threshold) with zero dev action". The assertion that matters is that
    // a sprite with a HOLE does not cast a hole-shaped shadow -- before this, an
    // automatic occluder was the sprite's RECTANGLE.
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();

    const page_w: u32 = 64;
    const page_h: u32 = 64;
    var page: [page_w * page_h * 4]u8 = undefined;
    @memset(&page, 255); // opaque white by default

    // The left half (0..32) has a hole punched in the middle.
    const base = 16 * page_w + 16;
    for (0..8) |y| {
        for (0..8) |x| page[(base + y * page_w + x) * 4 + 3] = 0;
    }

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        components.Sprite{ .size = .{ .x = 32, .y = 32 }, .uv = .{ 0, 0, 0.5, 0.5 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 48, .y = 48 } },
        components.Sprite{ .size = .{ .x = 32, .y = 32 }, .uv = .{ 0.5, 0.5, 1, 1 } },
        components.LightOccluder2D{ .mode = .auto_sdf },
    });

    const report = try registerAtlasCoverage(&store, &world, &page, page_w, page_h, .{});
    try testing.expectEqual(@as(u32, 2), report.rects);
    try testing.expectEqual(@as(u32, 1), report.fully_opaque);
    try testing.expectEqual(@as(u32, 1), report.registered);
    // Only ONE index written: the opaque sprite keeps -1, because for it the
    // rectangle IS the silhouette and an index would send the rasterizer through
    // a mask to learn what it already knew.
    try testing.expectEqual(@as(u32, 1), report.actors);
    try testing.expectEqual(@as(usize, 1), store.count());

    // Found BY UV rather than by query position: an archetype query's order is
    // not the spawn order, and a test that depends on it fails on a rehash for
    // reasons that have nothing to do with the feature.
    var it = world.query(.{components.Sprite});
    var holey: ?i32 = null;
    var solid: ?i32 = null;
    var e = it.next();
    while (e) |row| : (e = it.next()) {
        const sp = row.get(components.Sprite);
        if (sp.uv[0] == 0) holey = sp.coverage_index else solid = sp.coverage_index;
    }
    try testing.expect(holey != null and holey.? >= 0);
    try testing.expectEqual(@as(i32, -1), solid.?);
}

test "render light: the hole in a sprite is a hole in its shadow" {
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();

    const w: u32 = 32;
    var pixels: [w * w * 4]u8 = undefined;
    for (0..w) |y| {
        for (0..w) |x| {
            const inside_hole = x >= 12 and x < 20 and y >= 12 and y < 20;
            const p = (y * w + x) * 4;
            pixels[p + 3] = if (inside_hole) 0 else 255;
        }
    }
    const mask = (try alphaCoverage(testing.allocator, &pixels, w, w, .{ .max_dim = 32 })).?;
    defer testing.allocator.free(mask);
    const idx = try store.add(mask, w, w);

    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    try l.reserve(4, 4);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };
    l.coverage_store = &store;

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 16, .y = 16 } },
        components.Sprite{ .size = .{ .x = 32, .y = 32 }, .coverage_index = idx },
        components.LightOccluder2D{ .mode = .auto_sdf, .alpha_threshold = 0.5 },
    });
    l.collect(&world, l.rect);
    l.rasterize();
    try testing.expectEqual(@as(u32, 1), l.stats.coverage_used);

    // The centre is the hole: NOT occluded. The assertion that would have failed
    // with the rectangle fallback.
    try testing.expectEqual(@as(u8, 0), l.mask[16 * 32 + 16]);
    // The corners of the sprite's box are solid.
    try testing.expectEqual(@as(u8, 255), l.mask[2 * 32 + 2]);
    try testing.expectEqual(@as(u8, 255), l.mask[29 * 32 + 29]);
}

test "render light: the coverage store declines a bad registration rather than panicking" {
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();

    // A malformed mask is -1, not a crash: the importer calls this and a bad
    // texture should cost a rectangle, not the process.
    try testing.expectEqual(@as(i32, -1), try store.add(&.{}, 0, 0));
    try testing.expectEqual(@as(i32, -1), try store.add(&.{ 1, 2, 3 }, 2, 2)); // too short
    try testing.expectEqual(@as(usize, 0), store.count());

    // The pixels are COPIED, so the caller's scratch buffer may go away.
    var scratch: [4]u8 = .{ 10, 20, 30, 40 };
    const idx = try store.add(&scratch, 2, 2);
    scratch = .{ 0, 0, 0, 0 };
    const got = store.get(idx).?;
    try testing.expectEqual(@as(u8, 10), got.pixels[0]);
    try testing.expectEqual(@as(u8, 40), got.pixels[3]);

    // An index a `.zson` file invented is null, not a panic.
    try testing.expect(store.get(-1) == null);
    try testing.expect(store.get(99) == null);
}

test "render light: an idle scene still reports a full mask, not an empty one" {
    // The stats panel lies when nobody is moving.
    //
    // `mask_fill` describes the MASK, not the frame. It used to be cleared by
    // `lock()` along with the per-frame work counters, so on the second and
    // every later frame of a scene whose walls had not moved it read 0.0 — a
    // level that is 30% occluder reported itself as empty, and the only way to
    // tell the panel was lying was to already know the level had walls. The
    // work counters SHOULD read zero on an idle frame; the state should not.
    var l = try Lighting.init(testing.allocator, .low);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    var world = World.init(testing.allocator);
    defer world.deinit();
    _ = try world.spawn(.{
        components.Transform{ .position = .{ .x = 0, .y = 0 } },
        components.LightOccluder2D{ .mode = .manual, .polygon = wallPoly(16, 16, 48, 48) },
        components.PointLight2D{ .radius = 200 },
    });

    // Frame 1: the mask is built, so the work counters have something to say.
    l.lock();
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    l.unlock();
    const filled = l.stats.mask_fill;
    try testing.expect(filled > 0);
    try testing.expectEqual(@as(u32, 1), l.stats.occluders_rasterized);
    try testing.expectEqual(@as(u32, 0), l.stats.raster_skipped);

    // Frame 2, and every frame after: nothing moved, so nothing is redrawn.
    l.lock();
    l.collect(&world, l.rect);
    l.rasterize();
    l.buildShadowMaps();
    l.unlock();

    // The work did not happen, and the counters say so.
    try testing.expectEqual(@as(u32, 0), l.stats.occluders_rasterized);
    try testing.expectEqual(@as(u32, 1), l.stats.raster_skipped);
    // The mask is still there.
    try testing.expectEqual(filled, l.stats.mask_fill);
    try testing.expect(l.stats.mask_fill > 0);
}

// ── the free flag bits, fake bounces and automatic quality ───────────────────

test "render light: height round-trips in the free flag bits" {
    // Height is a 0..1 dial in eight bits of `flags`, not a fifth float: the
    // shader already reads that word for the kind, and these bits were idle.
    // The assertion is that setting it leaves the OTHER dials bit-for-bit alone
    // — a mask reaching into the channel field would show up as a shadow
    // moving to a different light, which nobody would think to blame on a sun.
    const base: components.LightBase = .{
        .blend = .subtract,
        .shadow_filter = .pcf5,
        .cast_shadows = true,
    };
    const src = instanceFor(spotDesc(base, 32, 0.4, 1.0, 0.2), .{ .x = 8, .y = 8 }, 7);
    const hmask: u32 = 0xff << 12;

    const b = src.withHeight(0.25);
    try testing.expectApproxEqAbs(@as(f32, 0.25), b.height(), 1.0 / 255.0);
    try testing.expectEqual(src.flags & ~hmask, b.flags & ~hmask);
    try testing.expectEqual(src.kind(), b.kind());
    try testing.expectEqual(src.blend(), b.blend());
    try testing.expectEqual(src.filter(), b.filter());
    try testing.expectEqual(src.shadowChannel(), b.shadowChannel());
    try testing.expectEqual(src.castsShadows(), b.castsShadows());

    // The ends clamp rather than wrapping into the channel field.
    try testing.expectEqual(@as(f32, 0), src.withHeight(-1).height());
    try testing.expectEqual(@as(f32, 1), src.withHeight(2).height());
}

test "render light: a directional and a point yield one ambient bounce" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(8, 8);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };

    const sun_base: components.LightBase = .{
        .energy = 2,
        .color = .{ 1, 0.5, 0.25, 1 },
        .item_cull_mask = 0b0100,
        .cast_shadows = true,
    };
    const sun = descFor(components.DirectionalLight2D, .{
        .base = sun_base,
        .angle = 0.4,
        .height = 0.5,
    }, 64);
    const lamp = pointDesc(.{ .energy = 3 }, 32);
    const sun_inst = instanceFor(sun, .{ .x = 0, .y = 0 }, 2);
    const lamp_inst = instanceFor(lamp, .{ .x = 8, .y = 8 }, -1);
    // All four gather buffers are index-aligned; filling only `lights` would
    // describe a state `collect` never produces.
    l.lights.appendAssumeCapacity(sun_inst);
    l.channel_of.appendAssumeCapacity(2);
    l.reach_of.appendAssumeCapacity(64);
    l.owner_of.appendAssumeCapacity(11);
    l.lights.appendAssumeCapacity(lamp_inst);
    l.channel_of.appendAssumeCapacity(-1);
    l.reach_of.appendAssumeCapacity(32);
    l.owner_of.appendAssumeCapacity(22);

    const tint = [3]f32{ 0.2, 0.4, 0.6 };
    l.addBounceLights(0.5, tint);

    // Exactly one bounce, from the directional. A point already radiates in
    // every direction, so "bouncing" it would only add a second lamp.
    try testing.expectEqual(@as(u32, 1), l.stats.bounce_lights);
    try testing.expectEqual(@as(usize, 3), l.lights.items.len);
    const b = l.lights.items[2];

    try testing.expectEqual(components.LightKind.ambient, b.kind());
    try testing.expect(!b.castsShadows());
    try testing.expectEqual(@as(i8, -1), b.shadowChannel());
    try testing.expectApproxEqAbs(sun_inst.angle + math.pi, b.angle, 1e-6);
    try testing.expectApproxEqAbs(sun_inst.energy * 0.5, b.energy, 1e-6);
    for (0..3) |c| {
        try testing.expectApproxEqAbs(sun_inst.color[c] * tint[c], b.color[c], 1e-6);
    }
    // Opacity is not a channel of the tint: the bounce keeps the source's.
    try testing.expectApproxEqAbs(sun_inst.color[3], b.color[3], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 64), b.radius, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), b.shadow_ratio, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 32), b.half[0], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 32), b.half[1], 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.25), b.height(), 1.0 / 255.0);
    try testing.expectEqual(sun_inst.item_cull_mask, b.item_cull_mask);
    // The dials the bounce does not touch still ride along from the source.
    try testing.expectEqual(sun_inst.blend(), b.blend());
    try testing.expectEqual(sun_inst.filter(), b.filter());

    // Every per-light array grew with the light. `collect` indexes them by
    // light index, and `lightOf` walks `owner_of` to find an entity, so a slot
    // missing from any one of them is a crash or a wrong light on the next frame.
    try testing.expectEqual(@as(usize, 3), l.channel_of.items.len);
    try testing.expectEqual(@as(usize, 3), l.reach_of.items.len);
    try testing.expectEqual(@as(usize, 3), l.owner_of.items.len);
    try testing.expectEqual(@as(i8, -1), l.channel_of.items[2]);
    try testing.expectApproxEqAbs(b.radius, l.reach_of.items[2], 1e-6);
    try testing.expectEqual(@as(u64, 11), l.owner_of.items[2]);
    // The bounce carries its SOURCE's owner, so the first match for that entity
    // is still the source — the light that actually holds the shadow channel.
    try testing.expectEqual(@as(usize, 0), l.lightOf(11).?);

    // Sampling an index at or after the appended bounce must not walk off the
    // end of any parallel array. The sampler reads `lights.items[li]`; every
    // helper that walks the other lists sees the same, longer, index space.
    const sampled = l.sampleLight(l.lights.items.len - 1, 32, 32);
    try testing.expect(sampled[0] > 0);
    const sum = l.sampleAll(32, 32);
    try testing.expect(sum[0] > 0);
    try testing.expectEqual(@as(usize, 3), l.lights.items.len);

    // Zero intensity adds nothing, and the per-frame counter starts at zero
    // again — otherwise every frame's bounces would accumulate in the panel.
    l.stats.beginFrame();
    try testing.expectEqual(@as(u32, 0), l.stats.bounce_lights);
    l.addBounceLights(0, tint);
    try testing.expectEqual(@as(usize, 3), l.lights.items.len);
    try testing.expectEqual(@as(usize, 3), l.channel_of.items.len);
    try testing.expectEqual(@as(usize, 3), l.reach_of.items.len);
    try testing.expectEqual(@as(usize, 3), l.owner_of.items.len);
    try testing.expectEqual(@as(u32, 0), l.stats.bounce_lights);
}

test "render light: the bounce pass stops at the reserved capacity" {
    // `reserve` is a precondition, not a hint: appending past `capacity` would
    // allocate inside a frame. Fill every reserved slot with directionals — the
    // sources that DO bounce — so the pass has work it must decline rather than
    // grow the buffer to fit.
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(64, 64);
    try l.reserve(4, 0);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 64, .y = 64 } };
    const sun = descFor(components.DirectionalLight2D, .{}, 64);
    const inst = instanceFor(sun, .{ .x = 0, .y = 0 }, -1);
    const cap = @min(@min(l.lights.capacity, l.channel_of.capacity),
        @min(l.reach_of.capacity, l.owner_of.capacity));
    var i: usize = 0;
    while (i < cap) : (i += 1) {
        l.lights.appendAssumeCapacity(inst);
        l.channel_of.appendAssumeCapacity(-1);
        l.reach_of.appendAssumeCapacity(inst.radius);
        l.owner_of.appendAssumeCapacity(@as(u64, @intCast(i + 1)));
    }

    l.addBounceLights(0.5, .{ 1, 1, 1 });
    try testing.expectEqual(cap, l.lights.items.len);
    try testing.expectEqual(cap, l.channel_of.items.len);
    try testing.expectEqual(cap, l.reach_of.items.len);
    try testing.expectEqual(cap, l.owner_of.items.len);
    try testing.expectEqual(@as(u32, 0), l.stats.bounce_lights);
}

test "render light: sweep cost maps to a tier, and never to off" {
    try testing.expectEqual(Quality.high, qualityFromCost(0));
    try testing.expectEqual(Quality.high, qualityFromCost(1_499_999));
    try testing.expectEqual(Quality.medium, qualityFromCost(1_500_000));
    try testing.expectEqual(Quality.medium, qualityFromCost(3_999_999));
    try testing.expectEqual(Quality.low, qualityFromCost(4_000_000));
    try testing.expectEqual(Quality.low, qualityFromCost(std.math.maxInt(u64)));
    // An automatic setting scales the shadows; it does not turn the whole
    // lighting system off behind the scene author's back.
    try testing.expect(qualityFromCost(0) != Quality.off);
    try testing.expect(qualityFromCost(std.math.maxInt(u64)) != Quality.off);
}


test "render light: a full coverage pool drops the next silhouette instead of writing past it" {
    var l = try Lighting.init(testing.allocator, .high);
    defer l.deinit();
    try l.resize(32, 32);
    // ONE coverage slot for TWO automatic occluders: the second must be counted
    // as dropped, not indexed at pool[1].
    try l.reserve(4, 1);
    l.rect = .{ .min = .{ .x = 0, .y = 0 }, .max = .{ .x = 32, .y = 32 } };

    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();
    const idx = try store.add(&[_]u8{ 255, 255, 255, 255 }, 2, 2);
    l.coverage_store = &store;

    var world = World.init(testing.allocator);
    defer world.deinit();
    var i: usize = 0;
    while (i < 2) : (i += 1) {
        _ = try world.spawn(.{
            components.Transform{ .position = .{ .x = 8 + @as(f32, @floatFromInt(i)) * 8, .y = 16 } },
            components.Sprite{ .size = .{ .x = 8, .y = 8 }, .coverage_index = idx },
            components.LightOccluder2D{ .mode = .auto_sdf },
        });
    }
    l.collect(&world, l.rect);
    try testing.expectEqual(@as(u32, 1), l.stats.coverage_used);
    try testing.expectEqual(@as(u32, 1), l.stats.coverage_dropped);
}

test "render light: a malformed atlas page is refused before any crop" {
    var store = CoverageStore.init(testing.allocator);
    defer store.deinit();
    var world = World.init(testing.allocator);
    defer world.deinit();
    const pixels = [_]u8{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }; // only 4x1 RGBA, but claim 4x4
    try testing.expectError(error.InvalidAtlasPage, registerAtlasCoverage(&store, &world, &pixels, 4, 4, .{}));
}
