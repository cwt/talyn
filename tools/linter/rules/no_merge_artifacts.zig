const std = @import("std");
const Diagnostic = @import("../diagnostic.zig").Diagnostic;

/// BUG-452: three-way merge artifacts (*.orig / *.rej) must not live under
/// src/. They are never compiled, but recursive grep/AST audits pick them up
/// and report superseded code as live defects (or report it twice).
pub fn check(
    file_path: []const u8,
    gpa: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
) !void {
    if (!std.mem.startsWith(u8, file_path, "src/")) return;
    if (!std.mem.endsWith(u8, file_path, ".orig") and !std.mem.endsWith(u8, file_path, ".rej")) return;

    try diagnostics.append(gpa, .{
        .file_path = file_path,
        .line = 0,
        .column = 0,
        .rule_id = "TALYN-020/NO_MERGE_ARTIFACTS",
        .bug_ref = "BUG-452",
        .message = "Merge artifact under src/: a stale source copy that misleads audits and recursive tooling.",
        .risk = "Text-based audits can flag superseded code as live defects or duplicate findings.",
        .fix = "Move the artifact outside src/ (e.g. docs/historical/superseded-src/) or delete it.",
    });
}
