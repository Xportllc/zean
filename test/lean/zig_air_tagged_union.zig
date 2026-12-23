// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
const std = @import("std");

const Kind = enum(u8) { narrow = 19, wide = 3, empty = 201 };
const Choice = union(Kind) {
    narrow: u16,
    wide: u32,
    empty: void,
};

const Generated = union(enum) { index: u32, empty: void };

noinline fn make(value: u32) Choice {
    return .{ .wide = value };
}

noinline fn read(choice: Choice) u32 {
    return switch (choice) {
        .narrow => |narrow| narrow,
        .wide => |wide| wide,
        .empty => 0,
    };
}

noinline fn replace_wide(choice: *Choice, value: u32) void {
    choice.* = .{ .wide = value };
}

export fn through_helpers(value: u32) u32 {
    var choice = make(value);
    replace_wide(&choice, value);
    return read(choice);
}

noinline fn read_generated(value: Generated) u32 {
    return switch (value) {
        .index => |index| index,
        .empty => 0,
    };
}

export fn through_generated(value: u32) u32 {
    return read_generated(.{ .index = value });
}

test "the active field supplies the value and the tag keeps its assigned number" {
    try std.testing.expectEqual(@as(u32, 0xfedcba98), through_helpers(0xfedcba98));
    const narrow: Choice = .{ .narrow = 567 };
    try std.testing.expectEqual(@as(u32, 567), read(narrow));
    const narrow_tag: Kind = narrow;
    const wide_tag: Kind = make(0);
    try std.testing.expectEqualSlices(u8, &.{19}, std.mem.asBytes(&narrow_tag));
    try std.testing.expectEqualSlices(u8, &.{3}, std.mem.asBytes(&wide_tag));
    try std.testing.expectEqual(@as(u32, 0), read(.empty));
    try std.testing.expectEqual(@as(u32, 99), through_generated(99));
    try std.testing.expectEqual(@as(u32, 0), read_generated(.empty));
}
