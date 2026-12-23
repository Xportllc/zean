// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0

pub const panic = @import("std").debug.no_panic;

const Span = union(enum(u8)) {
    valid: u64,
    out_of_bounds: u64,
};

noinline fn span(fits: bool, end: u64) Span {
    return if (fits) .{ .valid = end } else .{ .out_of_bounds = end };
}

noinline fn optionalSpan(active: bool, fits: bool, end: u64) ?Span {
    return if (active) span(fits, end) else null;
}

export fn selectSpan(active: bool, fits: bool, end: u64) u64 {
    const checked = optionalSpan(active, fits, end) orelse return 0;
    return switch (checked) {
        .valid => |value| value,
        .out_of_bounds => 1,
    };
}

noinline fn optionalCount(active: bool, count: u64) ?u64 {
    return if (active) count else null;
}

export fn selectCount(active: bool, count: u64) u64 {
    return optionalCount(active, count) orelse 0;
}

export fn selectWord(a: u64, b: u64, c: u64, d: u64, selected: usize) u64 {
    for ([_]u64{ a, b, c, d }, 0..) |word, index| {
        if (selected == index) return word;
    }
    return 0;
}

test "present tagged payload keeps its active alternative" {
    const expect = @import("std").testing.expectEqual;
    try expect(23, selectSpan(true, true, 23));
    try expect(1, selectSpan(true, false, 23));
    try expect(0, selectSpan(false, true, 23));
}

test "u64 optional distinguishes null from a full-width payload" {
    const expect = @import("std").testing.expectEqual;
    try expect(0xffffffffffffffff, selectCount(true, 0xffffffffffffffff));
    try expect(0, selectCount(false, 0xffffffffffffffff));
}

test "runtime array selection preserves the word order" {
    const expect = @import("std").testing.expectEqual;
    try expect(23, selectWord(11, 17, 23, 31, 2));
    try expect(0, selectWord(11, 17, 23, 31, 4));
}
