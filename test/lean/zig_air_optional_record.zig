// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
const std = @import("std");

const Failure = extern struct { row: u32, field: u32 };
const Retention = extern struct { count: u32, limit: u32 };

noinline fn remember(slot: *?Failure, failure: Failure) void {
    if (slot.* == null) slot.* = failure;
}

noinline fn retained_limit(value: ?Retention) u32 {
    return if (value) |payload| payload.limit else 0;
}

noinline fn update(slot: *?Retention, count: u32) bool {
    if (slot.* == null) return false;
    slot.*.?.count = count;
    return true;
}

export fn exercise(row: u32, count: u32) u64 {
    var failure: ?Failure = null;
    remember(&failure, .{ .row = row, .field = 9 });
    remember(&failure, .{ .row = 0, .field = 0 });
    var retention: ?Retention = .{ .count = 7, .limit = 31 };
    if (!update(&retention, count)) unreachable;
    return (@as(u64, failure.?.row) << 32) | retained_limit(retention);
}

test "first failure is retained and a payload write keeps other fields" {
    try std.testing.expectEqual(@as(u64, 0x000000120000001f), exercise(18, 23));
    var retention: ?Retention = null;
    try std.testing.expect(!update(&retention, 23));
    try std.testing.expectEqual(@as(u32, 0), retained_limit(retention));
    retention = .{ .count = 7, .limit = 31 };
    try std.testing.expect(update(&retention, 23));
    try std.testing.expectEqual(@as(u32, 23), retention.?.count);
    try std.testing.expectEqual(@as(u32, 31), retention.?.limit);
}
