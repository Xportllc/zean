// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
//! Synchronous capture of fresh AIR, before legalization or ownership transfer.
//! Unsupported payloads are explicit. This file does not assert preservation.
const codegen = @import("codegen.zig");
const std = @import("std");
const Air = @import("Air.zig");
const Type = @import("Type.zig");
const Value = @import("Value.zig");
const Zcu = @import("Zcu.zig");
const InternPool = @import("InternPool.zig");
const SemanticValidity = @import("SemanticValidity.zig");
const Writer = std.Io.Writer;

fn json(w: *Writer, value: anytype) Writer.Error!void {
    try std.json.Stringify.value(value, .{}, w);
}

fn writeType(w: *Writer, ty: Type, zcu: *Zcu) Writer.Error!void {
    var remaining: usize = 1024;
    return writeTypeDepth(w, ty, zcu, 0, &remaining);
}

// A pointer can be used before its extern struct's layout is needed. The
// intern index ties the deferred pointee to a resolved type in this capture.
fn deferredExternPointee(w: *Writer, ty: Type, zcu: *Zcu) Writer.Error!bool {
    const ip = &zcu.intern_pool;
    if (ip.indexToKey(ty.toIntern()) != .struct_type) return false;
    const loaded = ip.loadStructType(ty.toIntern());
    if (loaded.layout != .@"extern" or resolvedStruct(ty, zcu) != null) return false;
    try json(w, .{ .kind = "deferredExternStruct", .captureExternType = @backingInt(ty.toIntern()) });
    return true;
}

// Capturing must not trigger analysis or read unresolved container layout storage.
// Struct callers separately check whether field offsets are byte-addressable.
fn resolvedLayout(ty: Type, zcu: *Zcu) bool {
    const unit: InternPool.AnalUnit = .wrap(.{ .type_layout = ty.toIntern() });
    if (std.debug.runtime_safety) zcu.outdated_lock.lockSharedUncancelable(zcu.comp.io);
    defer if (std.debug.runtime_safety) zcu.outdated_lock.unlockShared(zcu.comp.io);
    if (zcu.outdated.contains(unit) or zcu.potentially_outdated.contains(unit) or
        zcu.analysis_in_progress.contains(unit) or zcu.failed_analysis.contains(unit) or
        zcu.transitive_failed_analysis.contains(unit)) return false;
    return true;
}

fn resolvedStruct(ty: Type, zcu: *Zcu) ?InternPool.LoadedStructType {
    const ip = &zcu.intern_pool;
    if (ip.indexToKey(ty.toIntern()) != .struct_type) return null;
    const loaded = ip.loadStructType(ty.toIntern());
    if (!resolvedLayout(ty, zcu)) return null;
    if (loaded.layout == .@"packed") {
        // A sole field identical to the backing integer occupies every bit.
        // Multi-field or sub-byte packed values require a different memory view.
        if (loaded.field_types.len != 1 or loaded.packed_backing_int_type == .none or
            loaded.field_types.get(ip)[0] != loaded.packed_backing_int_type or
            loaded.field_is_comptime_bits.get(ip, 0)) return null;
        const backing: Type = .fromInterned(loaded.packed_backing_int_type);
        if (backing.zigTypeTag(zcu) != .int) return null;
        switch (backing.intInfo(zcu).bits) {
            8, 16, 32, 64 => {},
            else => return null,
        }
        if (ty.abiSize(zcu) != backing.abiSize(zcu) or
            ty.abiAlignment(zcu) != backing.abiAlignment(zcu)) return null;
    } else if (!loaded.want_layout) return null;
    return loaded;
}

fn resolvedEnum(ty: Type, zcu: *Zcu) ?InternPool.LoadedEnumType {
    if (zcu.intern_pool.indexToKey(ty.toIntern()) != .enum_type) return null;
    const loaded = zcu.intern_pool.loadEnumType(ty.toIntern());
    if (!loaded.want_layout or !resolvedLayout(ty, zcu)) return null;
    return loaded;
}

fn resolvedTaggedUnion(ty: Type, zcu: *Zcu) ?InternPool.LoadedUnionType {
    const ip = &zcu.intern_pool;
    if (ip.indexToKey(ty.toIntern()) != .union_type or !resolvedLayout(ty, zcu)) return null;
    const loaded = ip.loadUnionType(ty.toIntern());
    if (!loaded.want_layout or loaded.is_reified or loaded.layout != .auto or
        loaded.tag_usage != .tagged or !loaded.has_runtime_tag) return null;
    return loaded;
}

fn runtimeEnum(loaded: InternPool.LoadedEnumType, backing: Type, zcu: *Zcu) bool {
    if (loaded.nonexhaustive or loaded.field_names.len == 0 or loaded.field_names.len > 128 or backing.zigTypeTag(zcu) != .int)
        return false;
    const info = backing.intInfo(zcu);
    return info.signedness == .unsigned and ((info.bits >= 1 and info.bits <= 8) or info.bits == 32);
}

fn optionalScalar(ty: Type, zcu: *Zcu) bool {
    const child = ty.optionalChild(zcu);
    if (child.zigTypeTag(zcu) == .@"enum") {
        const loaded = resolvedEnum(child, zcu) orelse return false;
        return runtimeEnum(loaded, .fromInterned(loaded.int_tag_type), zcu) and
            !ty.optionalReprIsPayload(zcu);
    }
    return switch (child.toIntern()) {
        .u8_type, .u16_type, .u32_type, .u64_type, .usize_type, .i64_type, .u256_type => true,
        else => false,
    };
}

fn optionalAggregate(ty: Type, zcu: *Zcu) bool {
    if (ty.zigTypeTag(zcu) != .optional) return false;
    const child = ty.optionalChild(zcu);
    const supported = switch (child.zigTypeTag(zcu)) {
        .@"struct" => resolvedStruct(child, zcu) != null,
        .@"union" => resolvedTaggedUnion(child, zcu) != null,
        else => false,
    };
    return supported and resolvedLayout(ty, zcu) and !ty.optionalReprIsPayload(zcu);
}

fn admittedErrorPayload(payload: Type, zcu: *Zcu) bool {
    if (payload.zigTypeTag(zcu) != .int) return false;
    const bits = payload.intInfo(zcu).bits;
    return bits > 0 and bits <= 64;
}

fn overflowTuple(ty: Type, zcu: *Zcu) ?Type {
    const ip = &zcu.intern_pool;
    const tuple = switch (ip.indexToKey(ty.toIntern())) {
        .tuple_type => |tuple| tuple,
        else => return null,
    };
    const fields = tuple.types.get(ip);
    if (fields.len != 2) return null;
    for (tuple.values.get(ip)) |value| if (value != .none) return null;
    const integer: Type = .fromInterned(fields[0]);
    if (integer.zigTypeTag(zcu) != .int or fields[1] != Type.u1.toIntern()) return null;
    return switch (integer.intInfo(zcu).bits) {
        8, 16, 32, 64 => integer,
        else => null,
    };
}

fn layoutKnown(ty: Type, zcu: *Zcu, depth: u8, remaining: *usize) bool {
    if (depth >= 16 or remaining.* == 0) return false;
    remaining.* -= 1;
    return switch (ty.zigTypeTag(zcu)) {
        .int, .bool, .void, .pointer => true,
        .optional => optionalScalar(ty, zcu) or (optionalAggregate(ty, zcu) and
            layoutKnown(ty.optionalChild(zcu), zcu, depth + 1, remaining)),
        .@"enum" => known: {
            const loaded = resolvedEnum(ty, zcu) orelse break :known false;
            break :known layoutKnown(.fromInterned(loaded.int_tag_type), zcu, depth + 1, remaining);
        },
        .error_union => resolvedStruct(ty.errorUnionPayload(zcu), zcu) != null and
            layoutKnown(ty.errorUnionPayload(zcu), zcu, depth + 1, remaining),
        .array => layoutKnown(ty.childType(zcu), zcu, depth + 1, remaining),
        .@"union" => resolvedTaggedUnion(ty, zcu) != null,
        .@"struct" => known: {
            if (overflowTuple(ty, zcu) != null) break :known true;
            const loaded = resolvedStruct(ty, zcu) orelse break :known false;
            if (loaded.field_types.len > 64) break :known false;
            for (loaded.field_types.get(&zcu.intern_pool)) |field_ty| {
                if (!layoutKnown(.fromInterned(field_ty), zcu, depth + 1, remaining)) break :known false;
            }
            break :known true;
        },
        else => false,
    };
}

fn writeLayout(w: *Writer, ty: Type, zcu: *Zcu) Writer.Error!void {
    var remaining: usize = 1024;
    if (!layoutKnown(ty, zcu, 0, &remaining))
        return json(w, .{ .kind = "unsupported", .reason = "non-scalar-layout" });
    try json(w, .{ .kind = "abi", .bytes = ty.abiSize(zcu), .alignment = ty.abiAlignment(zcu).toByteUnits().? });
}

fn writeTypeDepth(w: *Writer, ty: Type, zcu: *Zcu, depth: u8, remaining: *usize) Writer.Error!void {
    if (depth >= 16) return json(w, .{ .kind = "unsupported", .reason = "type-depth-limit" });
    if (remaining.* == 0) return json(w, .{ .kind = "unsupported", .reason = "type-node-limit" });
    remaining.* -= 1;
    switch (ty.zigTypeTag(zcu)) {
        .int => {
            const info = ty.intInfo(zcu);
            try json(w, .{ .kind = "int", .bits = info.bits, .signedness = @tagName(info.signedness) });
        },
        .bool => try json(w, .{ .kind = "bool" }),
        .void => try json(w, .{ .kind = "void" }),
        .noreturn => try json(w, .{ .kind = "noreturn" }),
        .optional => {
            if (optionalScalar(ty, zcu)) {
                try w.writeAll("{\"kind\":\"optionalScalar\",\"child\":");
            } else if (optionalAggregate(ty, zcu)) {
                try w.writeAll("{\"kind\":\"optionalRecord\",\"child\":");
            } else return json(w, .{ .kind = "unsupported", .zigTypeTag = "optional" });
            try writeTypeDepth(w, ty.optionalChild(zcu), zcu, depth + 1, remaining);
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.writeByte('}');
        },
        .error_set => {
            if (ty.toIntern() == .anyerror_type) return json(w, .{ .kind = "globalErrorSet" });
            const errors = switch (zcu.intern_pool.indexToKey(ty.toIntern())) {
                .error_set_type => |set| set.names,
                else => return json(w, .{ .kind = "unsupported", .reason = "nonconcrete-error-set" }),
            };
            if (errors.len > 64)
                return json(w, .{ .kind = "unsupported", .reason = "error-set-size" });
            try w.writeAll("{\"kind\":\"errorSet\",\"names\":[");
            for (errors.get(&zcu.intern_pool), 0..) |name, i| {
                if (i != 0) try w.writeByte(',');
                try json(w, name.toSlice(&zcu.intern_pool));
            }
            try w.writeAll("]}");
        },
        .error_union => {
            const payload = ty.errorUnionPayload(zcu);
            const scalar = admittedErrorPayload(payload, zcu);
            const object = resolvedStruct(payload, zcu) != null;
            if (payload.zigTypeTag(zcu) != .void and !scalar and !object)
                return json(w, .{ .kind = "unsupported", .reason = "nonvoid-error-union" });
            try w.writeAll(if (object)
                "{\"kind\":\"errorObject\",\"errors\":"
            else if (scalar)
                "{\"kind\":\"errorScalar\",\"errors\":"
            else
                "{\"kind\":\"errorStatus\",\"errors\":");
            try writeTypeDepth(w, ty.errorUnionSet(zcu), zcu, depth + 1, remaining);
            if (scalar or object) {
                try w.writeAll(",\"child\":");
                try writeTypeDepth(w, payload, zcu, depth + 1, remaining);
            }
            if (object) {
                var budget: usize = 1024;
                if (layoutKnown(payload, zcu, 0, &budget)) {
                    try w.writeAll(",\"layout\":");
                    try writeLayout(w, ty, zcu);
                    try w.print(",\"errorOffset\":{d},\"payloadOffset\":{d}", .{
                        codegen.errUnionErrorOffset(payload, zcu), codegen.errUnionPayloadOffset(payload, zcu),
                    });
                }
            }
            try w.writeByte('}');
        },
        .@"enum" => {
            const loaded = resolvedEnum(ty, zcu) orelse
                return json(w, .{ .kind = "unsupported", .reason = "unresolved-enum" });
            if (loaded.is_reified)
                return json(w, .{ .kind = "unsupported", .reason = "reified-enum" });
            const tag_type: Type = .fromInterned(loaded.int_tag_type);
            if (tag_type.zigTypeTag(zcu) != .int or tag_type.intInfo(zcu).bits > 512)
                return json(w, .{ .kind = "unsupported", .reason = "enum-backing-type" });
            if (loaded.field_names.len > 128 or loaded.field_names.len > remaining.*)
                return json(w, .{ .kind = "unsupported", .reason = "enum-field-limit" });
            remaining.* -= loaded.field_names.len;
            const ip = &zcu.intern_pool;
            const declaration = loaded.zir_index.unwrap() orelse declaration: {
                const owner = resolvedTaggedUnion(.fromInterned(loaded.owner_union), zcu) orelse
                    return json(w, .{ .kind = "unsupported", .reason = "generated-enum-owner" });
                if (owner.enum_tag_type != ty.toIntern() or !runtimeEnum(loaded, tag_type, zcu))
                    return json(w, .{ .kind = "unsupported", .reason = "generated-enum" });
                break :declaration owner.zir_index;
            };
            const file = zcu.fileByIndex(declaration.resolveFile(ip));
            const source = file.source orelse
                return json(w, .{ .kind = "unsupported", .reason = "missing-enum-source" });
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
            const hex = std.fmt.bytesToHex(hash, .lower);
            try w.writeAll(if (runtimeEnum(loaded, tag_type, zcu))
                "{\"kind\":\"finiteEnum\",\"identity\":"
            else
                "{\"kind\":\"enum\",\"identity\":");
            try json(w, .{ .name = loaded.fqn.toSlice(ip), .sourceFile = file.sub_file_path, .sourceSha256 = @as([]const u8, &hex) });
            try w.writeAll(",\"backingType\":");
            try writeTypeDepth(w, tag_type, zcu, depth + 1, remaining);
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.print(",\"nonexhaustive\":{},\"fields\":[", .{loaded.nonexhaustive});
            for (loaded.field_names.get(ip), 0..) |name, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"index\":{d},\"name\":", .{i});
                try json(w, name.toSlice(ip));
                try w.writeAll(",\"value\":");
                if (loaded.field_value_map.unwrap() != null) {
                    var space: Value.BigIntSpace = undefined;
                    const value: Value = .fromInterned(loaded.field_values.get(ip)[i]);
                    try w.print("{f}", .{value.toBigInt(&space, zcu)});
                } else try w.print("{d}", .{i});
                try w.writeByte('}');
            }
            try w.writeAll("]}");
        },
        .@"union" => {
            const loaded = resolvedTaggedUnion(ty, zcu) orelse
                return json(w, .{ .kind = "unsupported", .reason = "tagged-union-layout" });
            const ip = &zcu.intern_pool;
            const tag: Type = .fromInterned(loaded.enum_tag_type);
            const enum_decl = resolvedEnum(tag, zcu) orelse
                return json(w, .{ .kind = "unsupported", .reason = "tagged-union-enum" });
            const layout = ty.unionGetLayout(zcu);
            if (!runtimeEnum(enum_decl, .fromInterned(enum_decl.int_tag_type), zcu) or
                loaded.field_types.len != enum_decl.field_names.len or layout.tag_size != 1)
                return json(w, .{ .kind = "unsupported", .reason = "tagged-union-discriminant" });
            const file = zcu.fileByIndex(loaded.zir_index.resolveFile(ip));
            const source = file.source orelse
                return json(w, .{ .kind = "unsupported", .reason = "missing-union-source" });
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
            const hex = std.fmt.bytesToHex(hash, .lower);
            try w.writeAll("{\"kind\":\"taggedUnion\",\"containerLayout\":\"auto\",\"identity\":");
            try json(w, .{ .name = loaded.fqn.toSlice(ip), .sourceFile = file.sub_file_path, .sourceSha256 = @as([]const u8, &hex) });
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.print(",\"tagOffset\":{d},\"tagBytes\":{d},\"payloadOffset\":{d},\"payloadBytes\":{d},\"tagType\":", .{
                layout.tagOffset(), layout.tag_size, layout.payloadOffset(), layout.payload_size,
            });
            try writeTypeDepth(w, tag, zcu, depth + 1, remaining);
            try w.writeAll(",\"alternatives\":[");
            for (loaded.field_types.get(ip), enum_decl.field_names.get(ip), 0..) |field_ty, name, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"index\":{d},\"name\":", .{i});
                try json(w, name.toSlice(ip));
                try w.writeAll(",\"type\":");
                try writeTypeDepth(w, .fromInterned(field_ty), zcu, depth + 1, remaining);
                try w.writeByte('}');
            }
            try w.writeAll("]}");
        },
        .pointer => {
            const info = ty.ptrInfo(zcu);
            try w.writeAll("{\"kind\":\"pointer\",\"flags\":");
            try json(w, .{
                .size = @tagName(info.flags.size),
                .alignment = info.flags.alignment.toByteUnits(),
                .isConst = info.flags.is_const,
                .isVolatile = info.flags.is_volatile,
                .allowZero = info.flags.is_allowzero,
                .addressSpace = @tagName(info.flags.address_space),
                .vectorIndex = if (info.flags.vector_index == .none) null else @as(?u16, @backingInt(info.flags.vector_index)),
                .hostSizeBytes = info.packed_offset.host_size,
                .bitOffset = info.packed_offset.bit_offset,
            });
            try w.writeAll(",\"child\":");
            if (!try deferredExternPointee(w, ty.childType(zcu), zcu))
                try writeTypeDepth(w, ty.childType(zcu), zcu, depth + 1, remaining);
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.writeAll(",\"pointeeLayout\":");
            try writeLayout(w, ty.childType(zcu), zcu);
            try w.writeAll(",\"sentinel\":");
            if (ty.sentinel(zcu)) |sentinel| try writeRef(w, Air.internedToRef(sentinel.toIntern()), zcu) else try w.writeAll("null");
            try w.writeByte('}');
        },
        .vector => {
            const child = ty.childType(zcu);
            const len = ty.vectorLen(zcu);
            if (len == 0 or len > 64 or (child.toIntern() != Type.u8.toIntern() and child.toIntern() != Type.bool.toIntern()))
                return json(w, .{ .kind = "unsupported", .reason = "vector-lane-type-or-count" });
            try w.print("{{\"kind\":\"vector\",\"length\":{d},\"child\":", .{len});
            try writeTypeDepth(w, child, zcu, depth + 1, remaining);
            try w.writeByte('}');
        },
        .array => {
            try w.print("{{\"kind\":\"array\",\"length\":{d},\"child\":", .{ty.arrayLen(zcu)});
            try writeTypeDepth(w, ty.childType(zcu), zcu, depth + 1, remaining);
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.writeAll(",\"sentinel\":");
            if (ty.sentinel(zcu)) |sentinel| try writeRef(w, Air.internedToRef(sentinel.toIntern()), zcu) else try w.writeAll("null");
            try w.writeByte('}');
        },
        .@"struct" => {
            if (overflowTuple(ty, zcu)) |integer| {
                try w.writeAll("{\"kind\":\"overflowTuple\",\"layout\":");
                try writeLayout(w, ty, zcu);
                try w.writeAll(",\"fields\":[");
                for ([_]Type{ integer, Type.u1 }, 0..) |field, i| {
                    if (i != 0) try w.writeByte(',');
                    try w.print("{{\"index\":{d},\"offset\":{d},\"type\":", .{ i, ty.structFieldOffset(i, zcu) });
                    try writeTypeDepth(w, field, zcu, depth + 1, remaining);
                    try w.writeByte('}');
                }
                return w.writeAll("]}");
            }
            const loaded = resolvedStruct(ty, zcu) orelse
                return json(w, .{ .kind = "unsupported", .reason = "unresolved-or-packed-struct" });
            const ip = &zcu.intern_pool;
            if (loaded.field_types.len > 64)
                return json(w, .{ .kind = "unsupported", .reason = "struct-field-limit" });
            for (0..loaded.field_types.len) |i| {
                if (loaded.field_is_comptime_bits.get(ip, i))
                    return json(w, .{ .kind = "unsupported", .reason = "comptime-struct-field" });
            }
            const file = zcu.fileByIndex(loaded.zir_index.resolveFile(ip));
            const source = file.source orelse
                return json(w, .{ .kind = "unsupported", .reason = "missing-struct-source" });
            var hash: [32]u8 = undefined;
            std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
            const hex = std.fmt.bytesToHex(hash, .lower);
            try w.writeAll("{\"kind\":\"struct\",\"identity\":");
            try json(w, .{ .name = loaded.fqn.toSlice(ip), .sourceFile = file.sub_file_path, .sourceSha256 = @as([]const u8, &hex) });
            try w.writeAll(",\"containerLayout\":");
            try json(w, @tagName(loaded.layout));
            if (loaded.layout == .@"extern")
                try w.print(",\"captureExternType\":{d}", .{@backingInt(ty.toIntern())});
            try w.writeAll(",\"layout\":");
            try writeLayout(w, ty, zcu);
            try w.writeAll(",\"fields\":[");
            for (loaded.field_types.get(ip), 0..) |field_ty, i| {
                if (i != 0) try w.writeByte(',');
                try w.print("{{\"index\":{d},\"name\":", .{i});
                try json(w, loaded.field_names.get(ip)[i].toSlice(ip));
                if (loaded.layout == .@"packed") {
                    try w.writeAll(",\"offset\":0,\"explicitAlignment\":null");
                } else {
                    try w.print(",\"offset\":{d},\"explicitAlignment\":", .{ty.structFieldOffset(i, zcu)});
                    try json(w, ty.explicitFieldAlignment(i, zcu).toByteUnits());
                }
                try w.writeAll(",\"type\":");
                try writeTypeDepth(w, .fromInterned(field_ty), zcu, depth + 1, remaining);
                try w.writeByte('}');
            }
            try w.writeAll("]}");
        },
        else => try json(w, .{ .kind = "unsupported", .zigTypeTag = @tagName(ty.zigTypeTag(zcu)) }),
    }
}

fn writeRef(w: *Writer, ref: Air.Inst.Ref, zcu: *Zcu) Writer.Error!void {
    if (ref == .none) return json(w, .{ .kind = "unsupported", .reason = "none-reference" });
    if (ref.toIndex()) |index| return json(w, .{ .kind = "instruction", .index = @backingInt(index) });
    var remaining: usize = 1024;
    return writeValue(w, .fromInterned(ref.toInterned().?), zcu, 0, &remaining);
}

fn writeCopyLength(w: *Writer, length: Air.Inst.Ref, operand: Air.Inst.Ref, zcu: *Zcu) Writer.Error!void {
    if (length != .none) return writeRef(w, length, zcu);
    try w.writeAll("{\"kind\":\"manyPointer\",\"operand\":");
    try writeRef(w, operand, zcu);
    try w.writeByte('}');
}

// Preserve the actual anonymous zero-sized object behind an empty slice.
// A zero length alone does not admit null, undefined or arbitrary pointers.
fn emptySliceOrigin(value: Value, zcu: *Zcu) ?InternPool.Key.Ptr.BaseAddr.Uav {
    const slice = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
        .slice => |slice| slice,
        else => return null,
    };
    if (value.sliceLen(zcu) != 0) return null;
    const pointer = switch (zcu.intern_pool.indexToKey(slice.ptr)) {
        .ptr => |pointer| pointer,
        else => return null,
    };
    if (pointer.byte_offset != 0) return null;
    const origin = switch (pointer.base_addr) {
        .uav => |origin| origin,
        else => return null,
    };
    const object: Value = .fromInterned(origin.val);
    const ty = object.typeOf(zcu);
    if (object.isUndef(zcu) or ty.zigTypeTag(zcu) != .array or ty.arrayLenIncludingSentinel(zcu) != 0)
        return null;
    return origin;
}

fn staticByteArray(value: Value, ty: Type, zcu: *Zcu, buffer: []u8) ?[]const u8 {
    if (ty.zigTypeTag(zcu) != .array or ty.sentinel(zcu) != null or
        ty.childType(zcu).toIntern() != .u8_type or value.isUndef(zcu)) return null;
    const length = ty.arrayLen(zcu);
    if (length == 0 or length > buffer.len) return null;
    const ip = &zcu.intern_pool;
    const contents = switch (ip.indexToKey(value.toIntern())) {
        .aggregate => |aggregate| aggregate.storage,
        else => return null,
    };
    const bytes = buffer[0..@intCast(length)];
    for (bytes, 0..) |*byte, index| {
        byte.* = switch (contents) {
            .bytes => |data| data.at(index, ip),
            .elems => |elements| std.math.cast(u8, Value.fromInterned(elements[index]).getUnsignedInt(zcu) orelse return null) orelse return null,
            .repeated_elem => |element| std.math.cast(u8, Value.fromInterned(element).getUnsignedInt(zcu) orelse return null) orelse return null,
        };
    }
    return bytes;
}

fn writeByteValues(w: *Writer, bytes: []const u8) Writer.Error!void {
    try w.writeByte('[');
    for (bytes, 0..) |byte, index| {
        if (index != 0) try w.writeByte(',');
        try w.print("{d}", .{byte});
    }
    try w.writeByte(']');
}

fn writeByteArrayConstant(w: *Writer, value: Value, ty: Type, zcu: *Zcu, remaining: *usize) Writer.Error!bool {
    var buffer: [256]u8 = undefined;
    const bytes = staticByteArray(value, ty, zcu, &buffer) orelse return false;
    if (bytes.len > remaining.*) return false;
    remaining.* -= bytes.len;
    try w.writeAll("{\"kind\":\"byteArrayConstant\",\"type\":");
    try writeType(w, ty, zcu);
    try w.writeAll(",\"bytes\":");
    try writeByteValues(w, bytes);
    try w.writeByte('}');
    return true;
}

// Capture a complete, initialized anonymous byte array behind a const slice.
// In particular, do not infer the initializer from a call to an equality helper.
fn writeStaticByteSlice(w: *Writer, value: Value, ty: Type, zcu: *Zcu, remaining: *usize) Writer.Error!bool {
    const ip = &zcu.intern_pool;
    const info = ty.ptrInfo(zcu);
    if (!info.flags.is_const or info.flags.is_volatile or ty.childType(zcu).toIntern() != .u8_type)
        return false;
    const length = value.sliceLen(zcu);
    if (length == 0 or length > 256 or length > remaining.*) return false;
    const slice = switch (ip.indexToKey(value.toIntern())) {
        .slice => |s| s,
        else => return false,
    };
    const pointer = switch (ip.indexToKey(slice.ptr)) {
        .ptr => |p| p,
        else => return false,
    };
    if (pointer.byte_offset != 0) return false;
    const origin = switch (pointer.base_addr) {
        .uav => |uav| uav,
        else => return false,
    };
    const object: Value = .fromInterned(origin.val);
    const array = object.typeOf(zcu);
    var buffer: [256]u8 = undefined;
    const bytes = staticByteArray(object, array, zcu, &buffer) orelse return false;
    if (bytes.len != length) return false;
    remaining.* -= bytes.len;
    try w.writeAll("{\"kind\":\"staticByteSlice\",\"type\":");
    try writeType(w, ty, zcu);
    try w.print(",\"length\":{d},\"origin\":{{\"kind\":\"unnamedConstant\",\"byteOffset\":0,\"objectType\":", .{bytes.len});
    try writeType(w, array, zcu);
    try w.writeAll(",\"pointerType\":");
    try writeType(w, .fromInterned(origin.orig_ty), zcu);
    try w.writeAll("},\"bytes\":");
    try writeByteValues(w, bytes);
    try w.writeByte('}');
    return true;
}

fn writeStaticRecordTable(
    w: *Writer,
    value: Value,
    ty: Type,
    zcu: *Zcu,
    depth: u8,
    remaining: *usize,
) Writer.Error!bool {
    const ip = &zcu.intern_pool;
    const info = ty.ptrInfo(zcu);
    if (info.flags.size != .one or !info.flags.is_const or info.flags.is_volatile)
        return false;
    const pointer = switch (ip.indexToKey(value.toIntern())) {
        .ptr => |pointer| pointer,
        else => return false,
    };
    if (pointer.byte_offset != 0) return false;
    const nav = switch (pointer.base_addr) {
        .nav => |index| ip.getNav(index),
        else => return false,
    };
    const declaration = nav.analysis orelse return false;
    const resolved = nav.resolved orelse return false;
    if (!resolved.@"const" or resolved.@"threadlocal" or resolved.is_extern_decl or
        resolved.value == .none)
        return false;
    const array: Type = .fromInterned(resolved.type);
    if (array.zigTypeTag(zcu) != .array or array.sentinel(zcu) != null or
        array.toIntern() != ty.childType(zcu).toIntern())
        return false;
    const element = array.childType(zcu);
    const record = resolvedStruct(element, zcu) orelse return false;
    if (record.field_types.len == 0 or record.field_types.len > 16) return false;
    for (record.field_types.get(ip)) |field| {
        const field_type: Type = .fromInterned(field);
        switch (field_type.zigTypeTag(zcu)) {
            .int, .bool => {},
            .@"enum" => {
                const loaded = resolvedEnum(field_type, zcu) orelse return false;
                if (!runtimeEnum(loaded, .fromInterned(loaded.int_tag_type), zcu)) return false;
            },
            else => return false,
        }
    }
    const count = array.arrayLen(zcu);
    if (count == 0 or count > 64 or count * (record.field_types.len + 1) > remaining.*)
        return false;
    const elements = switch (ip.indexToKey(resolved.value)) {
        .aggregate => |aggregate| aggregate.storage,
        else => return false,
    };
    if (elements == .bytes) return false;
    const file = zcu.fileByIndex(declaration.zir_index.resolveFile(ip));
    const source = file.source orelse return false;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try w.writeAll("{\"kind\":\"staticRecordTable\",\"identity\":");
    try json(w, .{ .name = nav.fqn.toSlice(ip), .sourceFile = file.sub_file_path, .sourceSha256 = @as([]const u8, &hex) });
    try w.writeAll(",\"type\":");
    try writeType(w, ty, zcu);
    try w.writeAll(",\"arrayType\":");
    try writeType(w, array, zcu);
    try w.writeAll(",\"rows\":[");
    for (0..@as(usize, @intCast(count))) |index| {
        if (index != 0) try w.writeByte(',');
        const entry = switch (elements) {
            .elems => |entries| entries[index],
            .repeated_elem => |entry| entry,
            .bytes => unreachable,
        };
        try writeValue(w, .fromInterned(entry), zcu, depth + 1, remaining);
    }
    try w.writeAll("]}");
    return true;
}

fn writeValue(w: *Writer, value: Value, zcu: *Zcu, depth: u8, remaining: *usize) Writer.Error!void {
    if (depth >= 16 or remaining.* == 0)
        return json(w, .{ .kind = "unsupported", .reason = "constant-expansion-limit" });
    remaining.* -= 1;
    const ty = value.typeOf(zcu);
    if (value.isUndef(zcu)) {
        // Preserve undefinedness as data. A decoder must explicitly support
        // partial aggregate copies; this is never an initialized scalar value.
        try w.writeAll("{\"kind\":\"undefined\",\"type\":");
        try writeType(w, ty, zcu);
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .@"fn") {
        // Coerced/extern/indirect callees remain explicit unsupported values.
        // A local build name is only a join key; the source identity must agree
        // with the separately captured body before a consumer can use it.
        const func = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .func => |func| func,
            else => return json(w, .{ .kind = "unsupported", .reason = "non-body-function" }),
        };
        try w.writeAll("{\"kind\":\"function\",\"identity\":");
        try writeFunctionIdentity(w, func, zcu);
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .void) return json(w, .{ .kind = "unit" });
    if (ty.zigTypeTag(zcu) == .optional and (optionalScalar(ty, zcu) or optionalAggregate(ty, zcu))) {
        if (zcu.intern_pool.indexToKey(value.toIntern()) != .opt)
            return json(w, .{ .kind = "unsupported", .reason = "optional-constant-storage" });
        try w.writeAll("{\"kind\":\"optionalValue\",\"type\":");
        try writeType(w, ty, zcu);
        try w.writeAll(",\"payload\":");
        if (value.optionalValue(zcu)) |payload|
            try writeValue(w, payload, zcu, depth + 1, remaining)
        else
            try w.writeAll("null");
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .error_union and admittedErrorPayload(ty.errorUnionPayload(zcu), zcu)) {
        const result = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .error_union => |result| result.val,
            else => return json(w, .{ .kind = "unsupported", .reason = "error-constant-storage" }),
        };
        try w.writeAll("{\"kind\":\"errorScalar\",\"type\":");
        try writeType(w, ty, zcu);
        switch (result) {
            .err_name => |name| {
                try w.writeAll(",\"name\":");
                try json(w, name.toSlice(&zcu.intern_pool));
                try w.writeAll(",\"payload\":null");
            },
            .payload => |payload| {
                try w.writeAll(",\"name\":null,\"payload\":");
                try writeValue(w, .fromInterned(payload), zcu, depth + 1, remaining);
            },
        }
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .error_set or ty.zigTypeTag(zcu) == .error_union) {
        const kind: []const u8 = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .err => "errorValue",
            .error_union => "errorStatus",
            else => return json(w, .{ .kind = "unsupported", .reason = "error-constant-storage" }),
        };
        try w.writeAll("{\"kind\":");
        try json(w, kind);
        try w.writeAll(",\"type\":");
        try writeType(w, ty, zcu);
        try w.writeAll(",\"name\":");
        if (value.getErrorName(zcu).unwrap()) |name|
            try json(w, name.toSlice(&zcu.intern_pool))
        else
            try w.writeAll("null");
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .@"union") {
        if (resolvedTaggedUnion(ty, zcu) == null)
            return json(w, .{ .kind = "unsupported", .reason = "union-constant-layout" });
        const union_value = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .un => |union_value| union_value,
            else => return json(w, .{ .kind = "unsupported", .reason = "union-constant-storage" }),
        };
        const payload: Value = .fromInterned(union_value.val);
        if (union_value.tag == .none or payload.typeOf(zcu).zigTypeTag(zcu) != .void or payload.isUndef(zcu))
            return json(w, .{ .kind = "unsupported", .reason = "union-constant-payload" });
        const tag: Value = .fromInterned(union_value.tag);
        const number = tag.backingInt(zcu).getUnsignedInt(zcu) orelse
            return json(w, .{ .kind = "unsupported", .reason = "union-constant-tag" });
        try w.print("{{\"kind\":\"unitUnion\",\"tag\":{d},\"type\":", .{number});
        try writeType(w, ty, zcu);
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .@"enum") {
        const loaded = resolvedEnum(ty, zcu) orelse
            return json(w, .{ .kind = "unsupported", .reason = "constant-type" });
        const backing: Type = .fromInterned(loaded.int_tag_type);
        if (loaded.nonexhaustive or backing.zigTypeTag(zcu) != .int or
            zcu.intern_pool.indexToKey(value.toIntern()) != .enum_tag)
            return json(w, .{ .kind = "unsupported", .reason = "constant-type" });
        const info = backing.intInfo(zcu);
        const tag = value.backingInt(zcu).getUnsignedInt(zcu) orelse
            return json(w, .{ .kind = "unsupported", .reason = "enum-constant-value" });
        const singleton = info.bits == 0 and info.signedness == .unsigned and loaded.field_names.len == 1 and tag == 0;
        if (!singleton and !runtimeEnum(loaded, backing, zcu))
            return json(w, .{ .kind = "unsupported", .reason = "constant-type" });
        try w.print("{{\"kind\":\"enumTag\",\"value\":{d},\"type\":", .{tag});
        try writeType(w, ty, zcu);
        return w.writeByte('}');
    }
    if (ty.zigTypeTag(zcu) == .@"struct") {
        const loaded = resolvedStruct(ty, zcu) orelse
            return json(w, .{ .kind = "unsupported", .reason = "aggregate-type" });
        if (loaded.layout == .@"packed") {
            const backing = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
                .bitpack => |bitpack| bitpack.backing_int_val,
                else => return json(w, .{ .kind = "unsupported", .reason = "packed-wrapper-storage" }),
            };
            try w.writeAll("{\"kind\":\"aggregate\",\"type\":");
            try writeType(w, ty, zcu);
            try w.writeAll(",\"fields\":[");
            try writeValue(w, .fromInterned(backing), zcu, depth + 1, remaining);
            return w.writeAll("]}");
        }
        const aggregate = switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .aggregate => |aggregate| aggregate,
            else => return json(w, .{ .kind = "unsupported", .reason = "aggregate-storage" }),
        };
        if (loaded.field_types.len > 64 or aggregate.storage == .bytes)
            return json(w, .{ .kind = "unsupported", .reason = "aggregate-storage" });
        try w.writeAll("{\"kind\":\"aggregate\",\"type\":");
        try writeType(w, ty, zcu);
        try w.writeAll(",\"fields\":[");
        for (0..loaded.field_types.len) |i| {
            if (i != 0) try w.writeByte(',');
            const child = switch (aggregate.storage) {
                .elems => |elems| elems[i],
                .repeated_elem => |elem| elem,
                .bytes => unreachable,
            };
            try writeValue(w, .fromInterned(child), zcu, depth + 1, remaining);
        }
        return w.writeAll("]}");
    }
    if (ty.zigTypeTag(zcu) == .pointer and ty.ptrInfo(zcu).flags.size == .slice) {
        if (emptySliceOrigin(value, zcu)) |origin| {
            try w.writeAll("{\"kind\":\"emptySlice\",\"type\":");
            try writeType(w, ty, zcu);
            try w.writeAll(",\"length\":0,\"origin\":{\"kind\":\"unnamedConstant\",\"byteOffset\":0,\"objectType\":");
            try writeType(w, Value.fromInterned(origin.val).typeOf(zcu), zcu);
            try w.writeAll(",\"pointerType\":");
            try writeType(w, .fromInterned(origin.orig_ty), zcu);
            return w.writeAll("}}");
        }
        if (try writeStaticByteSlice(w, value, ty, zcu, remaining)) return;
    }
    if (ty.zigTypeTag(zcu) == .pointer) {
        if (try writeStaticRecordTable(w, value, ty, zcu, depth, remaining)) return;
        switch (zcu.intern_pool.indexToKey(value.toIntern())) {
            .ptr => |pointer| return json(w, .{
                .kind = "unsupported",
                .reason = "pointer-constant-storage",
                .baseKind = @tagName(pointer.base_addr),
                .pointerSize = @tagName(ty.ptrInfo(zcu).flags.size),
                .offset = pointer.byte_offset,
            }),
            else => {},
        }
    }
    if (ty.zigTypeTag(zcu) == .array and try writeByteArrayConstant(w, value, ty, zcu, remaining)) return;
    if (ty.zigTypeTag(zcu) != .int and ty.zigTypeTag(zcu) != .bool)
        return json(w, .{ .kind = "unsupported", .reason = "constant-type" });
    // BigInt.format is exact below its fixed scratch capacity (at least 2048
    // bits on supported hosts). Keep a smaller explicit bound; never accept its
    // fallback "(BigInt)" text as an integer or truncate to a machine word.
    if (ty.zigTypeTag(zcu) == .int and ty.intInfo(zcu).bits > 512)
        return json(w, .{ .kind = "unsupported", .reason = "constant-width-above-512" });
    var space: Value.BigIntSpace = undefined;
    const number = value.toBigInt(&space, zcu);
    try w.writeAll("{\"kind\":\"constant\",\"type\":");
    try writeType(w, ty, zcu);
    try w.print(",\"value\":{f}}}", .{number});
}

fn writeFunctionIdentity(w: *Writer, func: InternPool.Key.Func, zcu: *Zcu) Writer.Error!void {
    // indexToKey folds func_coerced into Key.Func; its original type is the
    // discriminator. Do not bind a coerced call to an uncoerced captured body.
    if (func.ty != func.uncoerced_ty)
        return json(w, .{ .kind = "unsupported", .reason = "coerced-function" });
    const ip = &zcu.intern_pool;
    const nav = ip.getNav(func.owner_nav);
    const declaration = if (func.generic_owner == .none) nav else ip.getNav(zcu.funcInfo(func.generic_owner).owner_nav);
    const analysis = declaration.analysis orelse
        return json(w, .{ .kind = "unsupported", .reason = "missing-function-source" });
    const file = zcu.fileByIndex(analysis.zir_index.resolveFile(ip));
    const source = file.source orelse
        return json(w, .{ .kind = "unsupported", .reason = "missing-function-source" });
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(source, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try json(w, .{ .name = nav.fqn.toSlice(ip), .sourceFile = file.sub_file_path, .sourceSha256 = @as([]const u8, &hex) });
}

fn writeSpecialization(w: *Writer, func: InternPool.Key.Func, zcu: *Zcu) !void {
    const ip = &zcu.intern_pool;
    const owner = zcu.funcInfo(func.generic_owner);
    const signature = zcu.typeToFunc(.fromInterned(owner.ty)).?;
    try w.writeAll("{\"schema\":\"oksolc.generic-instance.v1\",\"owner\":");
    try writeFunctionIdentity(w, owner, zcu);
    try w.print(",\"sourceNoaliasBits\":{d},\"sourceComptimeBits\":{d},\"sourceParameterCount\":{d},\"arguments\":[", .{
        signature.noalias_bits, signature.comptime_bits, signature.param_types.len,
    });
    var runtime_index: usize = 0;
    const origin = owner.zir_body_inst.resolveFull(ip) orelse return error.SourceUnavailable;
    const zir = zcu.fileByIndex(origin.file).zir orelse return error.SourceUnavailable;
    const args = func.comptime_args.get(ip);
    var index: usize = 0;
    for (zir.getParamBody(origin.inst)) |inst| {
        const tag = zir.instructions.items(.tag)[@backingInt(inst)];
        switch (tag) {
            .param, .param_comptime, .param_anytype, .param_anytype_comptime => {},
            else => continue,
        }
        if (index >= args.len) return error.InvalidParameterInventory;
        const arg = args[index];
        if (index != 0) try w.writeByte(',');
        index += 1;
        if (arg == .none) {
            const kind: []const u8 = if (tag == .param_anytype) "runtimeAnytype" else "runtime";
            try json(w, .{ .kind = kind, .runtimeIndex = runtime_index });
            runtime_index += 1;
        } else {
            const value: Value = .fromInterned(arg);
            if (value.typeOf(zcu).zigTypeTag(zcu) == .type) {
                const anytype_param = tag == .param_anytype or tag == .param_anytype_comptime;
                try w.writeAll(if (anytype_param) "{\"kind\":\"anytypeType\",\"value\":" else "{\"kind\":\"type\",\"value\":");
                try writeType(w, value.toType(), zcu);
                try w.writeByte('}');
            } else {
                try w.writeAll("{\"kind\":\"value\",\"value\":");
                try writeRef(w, Air.internedToRef(arg), zcu);
                try w.writeByte('}');
            }
        }
    }
    if (index != args.len) return error.InvalidParameterInventory;
    try w.writeAll("]}");
}

fn writeIndices(w: *Writer, indices: []const Air.Inst.Index) Writer.Error!void {
    try w.writeByte('[');
    for (indices, 0..) |index, i| {
        if (i != 0) try w.writeByte(',');
        try json(w, @backingInt(index));
    }
    try w.writeByte(']');
}

fn writeSliceValidity(w: *Writer, item: SemanticValidity.Slice, visited: std.bit_set.Dynamic, zcu: *Zcu) !void {
    if (item.src.offset == .unneeded) return error.MissingValiditySource;
    const source = item.src.upgradeOrLost(zcu) orelse return error.MissingValiditySource;
    const span = try source.span(zcu);
    const bytes = try source.file_scope.getSource(zcu);
    if (span.start > span.main or span.main > span.end or span.end > bytes.len)
        return error.InvalidValiditySourceSpan;
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try w.writeAll("{\"source\":");
    try json(w, .{ .file = source.file_scope.sub_file_path, .sha256 = @as([]const u8, &hex), .span = span });
    try w.writeAll(",\"anchor\":");
    if (item.anchor) |anchor| {
        const index = @backingInt(anchor);
        if (index >= visited.bit_length) return error.InvalidValidityAnchor;
        try json(w, .{ .kind = "beforeInstruction", .index = index, .inSupportedBody = visited.isSet(index) });
    } else {
        try json(w, .{ .kind = "unsupported", .reason = "result-has-no-unique-instruction" });
    }
    try w.writeAll(",\"start\":");
    try writeRef(w, item.start, zcu);
    try w.writeAll(",\"end\":");
    try writeRef(w, item.end, zcu);
    try w.writeAll(",\"upperBound\":");
    switch (item.bound) {
        .array => |length| try json(w, .{ .kind = "arrayLength", .value = length }),
        .slice => |original| {
            try w.writeAll("{\"kind\":\"sliceLength\",\"original\":");
            try writeRef(w, original, zcu);
            try w.writeByte('}');
        },
        .unbounded => try json(w, .{ .kind = "unboundedPointer", .requiresMemoryValidity = true }),
        .unsupported => try json(w, .{ .kind = "unsupported" }),
    }
    try w.writeAll(",\"unsupportedReason\":");
    if (item.unsupported) |reason| try json(w, @tagName(reason)) else try w.writeAll("null");
    try w.writeByte('}');
}

fn collectBodyEntries(air: *const Air, gpa: std.mem.Allocator) !std.bit_set.Dynamic {
    var visited = try std.bit_set.Dynamic.initEmpty(gpa, air.instructions.len);
    errdefer visited.deinit(gpa);
    var pending: std.ArrayList(Air.Inst.Index) = .empty;
    defer pending.deinit(gpa);
    try pending.appendSlice(gpa, air.getMainBody());
    while (pending.pop()) |index| {
        const i = @backingInt(index);
        if (i >= air.instructions.len) return error.InvalidBodyIndex;
        if (visited.isSet(i)) continue;
        visited.set(i);
        switch (air.instructions.items(.tag)[i]) {
            .block, .loop => try pending.appendSlice(gpa, air.unwrapBlock(index).body),
            .dbg_inline_block => try pending.appendSlice(gpa, air.unwrapDbgBlock(index).body),
            .@"try", .try_cold => try pending.appendSlice(gpa, air.unwrapTry(index).else_body),
            .cond_br => {
                const branch = air.unwrapCondBr(index);
                try pending.appendSlice(gpa, branch.then_body);
                try pending.appendSlice(gpa, branch.else_body);
            },
            .switch_br => {
                var cases = air.unwrapSwitch(index).iterateCases();
                while (cases.next()) |arm| try pending.appendSlice(gpa, arm.body);
                try pending.appendSlice(gpa, cases.elseBody());
            },
            // Other containers are unsupported. Their unvisited descendants
            // cannot be treated as unreachable by a semantic consumer.
            else => {},
        }
    }
    return visited;
}

fn writeInstruction(w: *Writer, air: *const Air, index: Air.Inst.Index, visited: bool, zcu: *Zcu) Writer.Error!void {
    const inst = air.instructions.get(@backingInt(index));
    try w.print("{{\"index\":{d},\"tag\":", .{@backingInt(index)});
    try json(w, @tagName(inst.tag));
    try w.print(",\"payloadVisited\":{}", .{visited});
    if (!visited) {
        // Sema can leave unused placeholders in the instruction table. Their
        // data union must not be decoded as a runtime instruction payload.
        return w.writeAll(",\"unsupportedPayload\":true,\"reason\":\"outside-decoded-body-closure\"}");
    }
    try w.writeAll(",\"type\":");
    try writeType(w, air.typeOfIndex(index, &zcu.intern_pool), zcu);
    switch (inst.tag) {
        .arg => try w.print(",\"zirParameterIndex\":{d}", .{inst.data.arg.zir_param_index}),
        .atomic_load => {
            const load = inst.data.atomic_load;
            try w.writeAll(",\"ordering\":");
            try json(w, @tagName(load.order));
            try w.writeAll(",\"operand\":");
            try writeRef(w, load.ptr, zcu);
        },
        .atomic_store_release => {
            try w.writeAll(",\"ordering\":\"release\",\"lhs\":");
            try writeRef(w, inst.data.bin_op.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, inst.data.bin_op.rhs, zcu);
        },
        .call, .call_always_tail, .call_never_tail, .call_never_inline => {
            const call = air.unwrapCall(index);
            try w.writeAll(",\"callee\":");
            try writeRef(w, call.callee, zcu);
            try w.writeAll(",\"arguments\":[");
            for (call.args, 0..) |arg, i| {
                if (i != 0) try w.writeByte(',');
                try writeRef(w, arg, zcu);
            }
            try w.writeByte(']');
        },
        .add,
        .add_safe,
        .add_wrap,
        .sub,
        .sub_safe,
        .sub_wrap,
        .mul,
        .mul_safe,
        .mul_wrap,
        .div_trunc,
        .rem,
        .min,
        .max,
        .bit_and,
        .bit_or,
        .xor,
        .shr,
        .shl,
        .cmp_eq,
        .cmp_neq,
        .cmp_lt,
        .cmp_lte,
        .cmp_gt,
        .cmp_gte,
        .store,
        .store_safe,
        .memset,
        .memset_safe,
        .slice_elem_val,
        .ptr_elem_val,
        => {
            try w.writeAll(",\"lhs\":");
            try writeRef(w, inst.data.bin_op.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, inst.data.bin_op.rhs, zcu);
        },
        .add_with_overflow, .sub_with_overflow, .mul_with_overflow => {
            const operands = air.extraData(Air.Bin, inst.data.ty_pl.payload).data;
            try w.writeAll(",\"lhs\":");
            try writeRef(w, operands.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, operands.rhs, zcu);
        },
        .cmp_vector => {
            const operands = air.extraData(Air.VectorCmp, inst.data.ty_pl.payload).data;
            try w.writeAll(",\"lhs\":");
            try writeRef(w, operands.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, operands.rhs, zcu);
            try w.writeAll(",\"operation\":");
            try json(w, @tagName(operands.compareOperator()));
        },
        .reduce => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.reduce.operand, zcu);
            try w.writeAll(",\"operation\":");
            try json(w, @tagName(inst.data.reduce.operation));
        },
        .memcpy, .memmove => {
            try w.writeAll(",\"lhs\":");
            try writeRef(w, inst.data.bin_op.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, inst.data.bin_op.rhs, zcu);
            for (air.semantic_export_copies.items) |item| {
                if (item.instruction != index) continue;
                try w.writeAll(",\"copyLengths\":{\"destination\":");
                try writeCopyLength(w, item.destination_length, item.destination, zcu);
                try w.writeAll(",\"source\":");
                try writeCopyLength(w, item.source_length, item.source, zcu);
                try w.writeByte('}');
                break;
            }
        },
        .ret, .ret_safe, .ret_load, .is_err, .is_non_err, .is_err_ptr, .is_non_err_ptr, .is_null, .is_non_null, .is_null_ptr, .is_non_null_ptr, .is_named_enum_value => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.un_op, zcu);
        },
        .int_cast, .int_cast_safe, .bit_cast, .ptr_cast, .array_to_slice, .trunc, .load, .slice_len, .slice_ptr, .ptr_slice_len_ptr, .ptr_slice_ptr_ptr, .not => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.ty_op.operand, zcu);
        },
        .unwrap_errunion_payload, .unwrap_errunion_payload_ptr, .errunion_payload_ptr_set, .unwrap_errunion_err, .wrap_errunion_payload, .wrap_errunion_err, .optional_payload, .optional_payload_ptr, .optional_payload_ptr_set, .wrap_optional => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.ty_op.operand, zcu);
        },
        .alloc => try w.writeAll(",\"allocationKind\":\"stack\""),
        .unreach, .ret_ptr, .trap => {},
        .array_elem_val => {
            try w.writeAll(",\"lhs\":");
            try writeRef(w, inst.data.bin_op.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, inst.data.bin_op.rhs, zcu);
        },
        .aggregate_init => aggregate: {
            const info = inst.data.ty_pl;
            const ty = info.ty.toType();
            const count = count: {
                if (ty.zigTypeTag(zcu) == .array and ty.sentinel(zcu) == null and
                    (ty.childType(zcu).toIntern() == .u64_type or
                        ty.childType(zcu).toIntern() == .usize_type))
                {
                    const length = ty.arrayLen(zcu);
                    if (length > 0 and length <= 64) break :count @as(usize, @intCast(length));
                }
                if (resolvedStruct(ty, zcu)) |record| break :count record.field_types.len;
                try w.writeAll(",\"unsupportedPayload\":true");
                break :aggregate;
            };
            if (count > 64 or info.payload > air.extra.items.len or
                count > air.extra.items.len - info.payload)
            {
                try w.writeAll(",\"unsupportedPayload\":true");
                break :aggregate;
            }
            const elements: []const Air.Inst.Ref = @ptrCast(air.extra.items[info.payload..][0..count]);
            try w.writeAll(",\"elements\":[");
            for (elements, 0..) |element, i| {
                if (i != 0) try w.writeByte(',');
                try writeRef(w, element, zcu);
            }
            try w.writeByte(']');
        },
        .get_union_tag => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.ty_op.operand, zcu);
        },
        .set_union_tag => {
            try w.writeAll(",\"lhs\":");
            try writeRef(w, inst.data.bin_op.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, inst.data.bin_op.rhs, zcu);
        },
        .union_init => {
            const init = air.extraData(Air.UnionInit, inst.data.ty_pl.payload).data;
            try w.print(",\"fieldIndex\":{d},\"operand\":", .{init.field_index});
            try writeRef(w, init.init, zcu);
        },
        .struct_field_ptr, .struct_field_val => {
            const field = air.extraData(Air.StructField, inst.data.ty_pl.payload).data;
            try w.writeAll(",\"operand\":");
            try writeRef(w, field.struct_operand, zcu);
            try w.print(",\"fieldIndex\":{d}", .{field.field_index});
        },
        .struct_field_ptr_index_0, .struct_field_ptr_index_1, .struct_field_ptr_index_2, .struct_field_ptr_index_3 => {
            try w.writeAll(",\"operand\":");
            try writeRef(w, inst.data.ty_op.operand, zcu);
            const field: u32 = switch (inst.tag) {
                .struct_field_ptr_index_0 => 0,
                .struct_field_ptr_index_1 => 1,
                .struct_field_ptr_index_2 => 2,
                .struct_field_ptr_index_3 => 3,
                else => unreachable,
            };
            try w.print(",\"fieldIndex\":{d}", .{field});
        },
        .ptr_add, .ptr_sub, .ptr_elem_ptr, .slice_elem_ptr, .slice => {
            const bin = air.extraData(Air.Bin, inst.data.ty_pl.payload).data;
            try w.writeAll(",\"lhs\":");
            try writeRef(w, bin.lhs, zcu);
            try w.writeAll(",\"rhs\":");
            try writeRef(w, bin.rhs, zcu);
        },
        .block, .loop => {
            try w.writeAll(",\"body\":");
            try writeIndices(w, air.unwrapBlock(index).body);
        },
        .dbg_inline_block => {
            try w.writeAll(",\"body\":");
            try writeIndices(w, air.unwrapDbgBlock(index).body);
        },
        .repeat => try w.print(",\"target\":{d}", .{@backingInt(inst.data.repeat.loop_inst)}),
        .br => {
            try w.print(",\"target\":{d},\"operand\":", .{@backingInt(inst.data.br.block_inst)});
            try writeRef(w, inst.data.br.operand, zcu);
        },
        .cond_br => {
            const branch = air.unwrapCondBr(index);
            try w.writeAll(",\"condition\":");
            try writeRef(w, branch.condition, zcu);
            try w.writeAll(",\"thenBody\":");
            try writeIndices(w, branch.then_body);
            try w.writeAll(",\"elseBody\":");
            try writeIndices(w, branch.else_body);
        },
        .@"try", .try_cold => {
            const branch = air.unwrapTry(index);
            try w.writeAll(",\"operand\":");
            try writeRef(w, branch.error_union, zcu);
            try w.writeAll(",\"errorBody\":");
            try writeIndices(w, branch.else_body);
        },
        .switch_br => {
            const branch = air.unwrapSwitch(index);
            try w.writeAll(",\"operand\":");
            try writeRef(w, branch.operand, zcu);
            try w.writeAll(",\"cases\":[");
            var cases = branch.iterateCases();
            while (cases.next()) |arm| {
                if (arm.idx != 0) try w.writeByte(',');
                try w.writeAll("{\"ranges\":[");
                for (arm.items, 0..) |item, i| {
                    if (i != 0) try w.writeByte(',');
                    try writeSwitchRange(w, item, item, zcu);
                }
                for (arm.ranges, 0..) |range, i| {
                    if (i != 0 or arm.items.len != 0) try w.writeByte(',');
                    try writeSwitchRange(w, range[0], range[1], zcu);
                }
                try w.writeAll("],\"body\":");
                try writeIndices(w, arm.body);
                try w.writeByte('}');
            }
            try w.writeAll("],\"elseBody\":");
            try writeIndices(w, cases.elseBody());
        },
        .dbg_stmt, .dbg_empty_stmt, .dbg_var_val, .dbg_var_ptr, .dbg_arg_inline => {
            try w.writeAll(",\"debugOnly\":true");
        },
        else => try w.writeAll(",\"unsupportedPayload\":true"),
    }
    try w.writeByte('}');
}

fn writeSwitchRange(w: *Writer, low: Air.Inst.Ref, high: Air.Inst.Ref, zcu: *Zcu) Writer.Error!void {
    try w.writeByte('[');
    try writeRef(w, low, zcu);
    try w.writeByte(',');
    try writeRef(w, high, zcu);
    try w.writeByte(']');
}

pub fn captureFunction(pt: Zcu.PerThread, func_index: InternPool.Index, air: *const Air) !void {
    const zcu = pt.zcu;
    const comp = zcu.comp;
    const ip = &zcu.intern_pool;
    const func = zcu.funcInfo(func_index);
    const nav = ip.getNav(func.owner_nav);
    const name = nav.fqn.toSlice(ip);
    const declaration = if (func.generic_owner == .none) nav else ip.getNav(zcu.funcInfo(func.generic_owner).owner_nav);
    const origin = declaration.srcInst(ip).resolveFull(ip) orelse return error.SourceUnavailable;
    const file = zcu.fileByIndex(origin.file);
    const declaration_node = (file.zir orelse return error.SourceUnavailable).getDeclaration(origin.inst).src_node;
    const mod = file.mod.?;
    const target = mod.resolved_target.result;
    const signature = zcu.typeToFunc(.fromInterned(func.ty)).?;
    var visited = try collectBodyEntries(air, comp.gpa);
    defer visited.deinit(comp.gpa);
    const dir = try std.Io.Dir.cwd().openDir(comp.io, comp.semantic_export_dir.?, .{});
    defer dir.close(comp.io);
    // Names are local to this build. Specialization/source metadata enables
    // checked joins; it does not prove specialization or parameter contracts.
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(name, &hash, .{});
    var path_buffer: [69]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{x}.json", .{&hash});
    const output = try dir.createFile(comp.io, path, .{ .exclusive = true });
    defer output.close(comp.io);
    var buffer: [4096]u8 = undefined;
    var file_writer = output.writer(comp.io, &buffer);
    const w = &file_writer.interface;
    try w.writeAll("{\"schema\":\"oksolc.fresh-air.v3\",\"capturePoint\":\"after-sema-before-legalize\",\"name\":");
    try json(w, name);
    try w.writeAll(",\"sourceFile\":");
    try json(w, file.sub_file_path);
    try w.writeAll(",\"sourceSha256\":");
    std.crypto.hash.sha2.Sha256.hash(file.source orelse return error.SourceUnavailable, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);
    try json(w, @as([]const u8, &hex));
    try w.print(",\"sourceDeclarationNode\":{d}", .{@backingInt(declaration_node)});
    try w.writeAll(",\"configuration\":");
    try json(w, .{
        .optimize = switch (mod.optimize_mode) {
            .debug => "Debug",
            .safe => "ReleaseSafe",
            .fast => "ReleaseFast",
            .small => "ReleaseSmall",
        },
        .useLlvm = comp.config.use_llvm,
        .isTest = comp.config.is_test,
        .arch = @tagName(target.cpu.arch),
        .pointerBits = target.ptrBitWidth(),
        .endianness = @tagName(target.cpu.arch.endian()),
        .cpu = target.cpu.model.name,
        .cpuFeatures = target.cpu.features.ints,
        .os = @tagName(target.os.tag),
        .osVersionRange = target.os.versionRange(),
        .abi = @tagName(target.abi),
        .objectFormat = @tagName(target.ofmt),
    });
    try w.writeAll(",\"signature\":{\"callingConvention\":");
    try json(w, signature.cc);
    try w.print(",\"genericInstance\":{},\"varArgs\":{},\"noaliasBits\":{d},\"parameters\":[", .{
        func.generic_owner != .none, signature.is_var_args, signature.noalias_bits,
    });
    for (signature.param_types.get(ip), 0..) |ty, i| {
        if (i != 0) try w.writeByte(',');
        try writeType(w, .fromInterned(ty), zcu);
    }
    try w.writeAll("],\"returnType\":");
    try writeType(w, .fromInterned(signature.return_type), zcu);
    try w.writeByte('}');
    // The v1 extension is emitted only for previously unsupported generic
    // instances. Existing strict decoders continue to reject these records.
    if (func.generic_owner != .none) {
        try w.writeAll(",\"specialization\":");
        try writeSpecialization(w, func, zcu);
    }
    try w.writeAll(",\"sourceOperationTags\":[");
    var tags = air.semantic_export_zir.iterator();
    var first = true;
    while (tags.next()) |tag| {
        if (!first) try w.writeByte(',');
        first = false;
        try json(w, @tagName(tag));
    }
    try w.writeAll("],\"sourceValidityConditionsPreserved\":false,\"sourceValidity\":{\"schema\":\"oksolc.source-validity.v1\",\"coverage\":\"runtime-slice-results\",\"complete\":false,\"slices\":[");
    for (air.semantic_export_slices.items, 0..) |item, i| {
        if (i != 0) try w.writeByte(',');
        try writeSliceValidity(w, item, visited, zcu);
    }
    try w.writeByte(']');
    if (air.semantic_export_zir.contains(.memcpy) or air.semantic_export_zir.contains(.memmove) or
        air.semantic_export_copies.items.len != 0)
    {
        var anchored = true;
        for (air.semantic_export_copies.items) |item| {
            const index = item.instruction orelse {
                anchored = false;
                break;
            };
            if (!visited.isSet(@backingInt(index))) {
                anchored = false;
                break;
            }
        }
        try w.print(",\"copyLengthsAnchored\":{}", .{anchored});
    }
    try w.writeAll("},\"body\":");
    try writeIndices(w, air.getMainBody());
    try w.writeAll(",\"bodyTraversal\":\"supported-structured-containers-only\",\"instructions\":[");
    for (0..air.instructions.len) |i| {
        if (i != 0) try w.writeByte(',');
        try writeInstruction(w, air, @fromBackingInt(@intCast(i)), visited.isSet(i), zcu);
    }
    try w.writeAll("]}\n");
    // Failure is a compilation error, including final buffered writes. Partial
    // files never form accepted exports: the owner must require process success.
    try w.flush();
}
