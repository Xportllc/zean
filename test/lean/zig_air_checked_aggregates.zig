// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0

const Pair = struct { first: u64, second: u64 };
const Rejected = error{Rejected};

noinline fn sum(left: u32, right: u32) @TypeOf(@addWithOverflow(left, right)) {
    return @addWithOverflow(left, right);
}

noinline fn subtract(left: u32, right: u32) @TypeOf(@subWithOverflow(left, right)) {
    return @subWithOverflow(left, right);
}

noinline fn multiply(left: i32, right: i32) @TypeOf(@mulWithOverflow(left, right)) {
    return @mulWithOverflow(left, right);
}

noinline fn byteEquality(left: [16]u8, right: [16]u8) bool {
    const a: @Vector(16, u8) = @bitCast(left);
    const b: @Vector(16, u8) = @bitCast(right);
    return @reduce(.And, a == b);
}

noinline fn checkedPair(first: u64, second: u64, accepted: bool) Rejected!Pair {
    if (!accepted) return error.Rejected;
    return .{ .first = first, .second = second };
}

noinline fn checkedFirst(first: u64, second: u64, accepted: bool) Rejected!u64 {
    const pair = try checkedPair(first, second, accepted);
    return pair.first;
}

export fn sampleOverflow(operation: u8, first: u32, second: u32) u32 {
    return switch (operation) {
        0 => sum(first, second)[0],
        1 => subtract(first, second)[0],
        else => @bitCast(multiply(@bitCast(first), @bitCast(second))[0]),
    };
}

export fn sampleVector(left: *const [16]u8, right: *const [16]u8) bool {
    return byteEquality(left.*, right.*);
}

export fn sampleError(first: u64, second: u64, accepted: bool) u64 {
    return checkedFirst(first, second, accepted) catch 0;
}

test "checked arithmetic returns both low bits and overflow" {
    const expectEqual = @import("std").testing.expectEqual;
    const added = sum(0xffffffff, 2);
    try expectEqual(1, added[0]);
    try expectEqual(1, added[1]);
    const subtracted = subtract(0, 1);
    try expectEqual(0xffffffff, subtracted[0]);
    try expectEqual(1, subtracted[1]);
    const multiplied = multiply(-2147483648, -1);
    try expectEqual(-2147483648, multiplied[0]);
    try expectEqual(1, multiplied[1]);
    try expectEqual(0, sum(7, 9)[1]);
}

test "the byte vector comparison checks every lane" {
    const expect = @import("std").testing.expect;
    const first = "ABCDEFGHIJKLMNOP".*;
    try expect(byteEquality(first, first));
    try expect(!byteEquality(first, "ABCDEFGHIJKLMNOQ".*));
}

test "a returned aggregate payload and an ordinary error select different paths" {
    const testing = @import("std").testing;
    try testing.expectEqual(17, try checkedFirst(17, 23, true));
    try testing.expectError(error.Rejected, checkedFirst(17, 23, false));
}
