//! Compile-time instrumentation boundary. Normal roots have no recorder, storage or clock reads.
//! See tools/measure for an opt-in sink. No platform or renderer dependency.
const root = @import("root");

/// Whether the executable explicitly requested internal timing hooks.
pub const enabled = @hasDecl(root, "zui_metrics") and root.zui_metrics.enabled;

/// Mark the first completed row of a clear, an upper bound on the first pixel write.
pub inline fn firstRow() void {
    if (enabled) root.zui_metrics.firstRow();
}

/// Capture an opaque start tick for a matching finish or command call.
pub inline fn start() u64 {
    return if (enabled) root.zui_metrics.start() else 0;
}

/// Accumulate one inclusive phase duration in the active sample.
pub inline fn finish(comptime phase: @TypeOf(.enum_literal), since: u64) void {
    if (enabled) root.zui_metrics.finish(phase, since);
}

/// Accumulate a counter in the active sample.
pub inline fn count(comptime name: @TypeOf(.enum_literal), n: u64) void {
    if (enabled) root.zui_metrics.count(name, n);
}

/// Mark completion of the first clear or paint operation in a sample.
pub inline fn painted() void {
    if (enabled) root.zui_metrics.painted();
}

/// Accumulate drawing time by command kind after clipping and culling.
pub inline fn command(kind: anytype, since: u64) void {
    if (enabled) root.zui_metrics.command(kind, since);
}
