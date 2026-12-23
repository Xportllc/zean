// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
const std = @import("std");

const Pair = extern struct { first: u32, second: u32 };

noinline fn build(first: u32, second: u32) Pair {
    return .{ .first = first, .second = second };
}

noinline fn install(slot: *?Pair, first: u32, second: u32) void {
    slot.* = .{ .first = first, .second = second };
}

noinline fn increment(value: u32) u32 {
    return value +% 1;
}

noinline fn count(goal: u32) u32 {
    var current: u32 = 0;
    while (current < goal) {
        current = increment(current);
    }
    return current;
}

export fn exercise(slot: *?Pair, first: u32, second: u32) u32 {
    install(slot, first, second);
    const pair = build(first, count(second));
    return pair.second;
}

test "construction, optional initialization, and a loop through a helper" {
    var slot: ?Pair = null;
    try std.testing.expectEqual(@as(u32, 9), exercise(&slot, 77, 9));
    try std.testing.expectEqual(@as(u32, 77), slot.?.first);
    try std.testing.expectEqual(@as(u32, 9), slot.?.second);
    try std.testing.expectEqual(@as(u32, 0), count(0));
}
