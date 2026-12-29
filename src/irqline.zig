//! The interrupt line of a chip. It remembers when it was active the last time: the CPU looks at it in the last cycle but
//! one of an instruction, and the same instruction can release it then or in the last one.

pub const IrqLine = @This();

/// The cycle in which it became active, null when it is not.
since: ?u64 = null,
/// The last time it was active: from when to when.
before: [2]u64 = .{ 0, 0 },

pub fn raise(line: *IrqLine, cycle: u64) void {
    if (line.since == null) line.since = cycle;
}

pub fn release(line: *IrqLine, cycle: u64) void {
    if (line.since) |since| line.before = .{ since, cycle };
    line.since = null;
}

/// Since when it has been active for a CPU that looks in cycle `cycle`, null if it is not. (A line that is released in
/// this cycle still counts.)
pub fn activeIn(line: *const IrqLine, cycle: u64) ?u64 {
    if (line.since) |since| return since;
    return if (line.before[1] >= cycle) line.before[0] else null;
}
