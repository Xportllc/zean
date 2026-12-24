/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregatePrimitives

namespace Compiler.ZigAir.ContextSlot
open Memory AggregateAir

abbrev byte := Ty.scalar (.int false 8)
abbrev word := Scalar.Ty.int false 32

def isSlot : Ty → Bool
  | .aggregate _ layout fields =>
    layout == ⟨16, 16⟩ && fields == [(0, .object (.array 16 byte))]
  | _ => false

def isImage : Ty → Bool
  | .aggregate _ layout fields =>
    layout == ⟨16, 4⟩ &&
      fields == [(0, .scalar word), (4, .scalar (.int false 8)),
        (5, .object (.array 3 byte)), (8, .scalar word), (12, .scalar word)]
  | _ => false

/-- The view retains the slot's permission and uses its byte leaves. The
cast establishes geometry without reading any bytes. -/
def cast (state : State) (image : Ty) (source : Value) : Except Fault Register := do
  let .pointer (.pointer writable false slot) address := source | .error .malformed
  if !isSlot slot || !isImage image then throw .unsupported
  let backing ← Memory.access state address ⟨16, 16⟩ writable
  if !acceptsView backing.type address.offset slot then throw .unsupported
  pure (.value (.pointer (.pointer writable false image) address))

def fieldPointer (state : State) (source : Value) (offset : Nat) : Except Fault Value := do
  let .pointer (.pointer writable false image) address := source | .error .malformed
  if !isImage image then throw .unsupported
  let some child := fieldType image offset | .error .unsupported
  let backing ← Memory.access state address ⟨16, 16⟩ writable
  if !(List.range 16).all (fun i => leafType backing.type (address.offset + i) == some byte) then
    throw .unsupported
  pure (.pointer (.pointer writable false child) { address with offset := address.offset + offset })

/-- A scalar read must use the checked projection of the original image
pointer. A short-circuited read never touches the unselected bytes. -/
def load (state : State) (source field : Value) (offset : Nat) : Except Fault Register := do
  let expected ← fieldPointer state source offset
  if field != expected then throw .malformed
  let .pointer (.pointer _ false (.scalar (.int false width))) address := field
    | .error .unsupported
  let data ← ByteRange.read state address (width / 8)
  match width, data with
  | 8, [value] => pure (.value (.scalar (.int false 8 value.toNat)))
  | 32, _ => AggregatePrimitives.bytesToU32 data
  | _, _ => .error .unsupported

def littleEndian (width number : Nat) : List (BitVec 8) :=
  (List.range (width / 8)).map fun lane => BitVec.ofNat 8 (number / 256 ^ lane)

def writeBytes (address : Address) : List (BitVec 8) → Nat → State → Except Fault State
  | [], _, state => .ok state
  | head :: tail, offset, state => do
    let next ← Memory.store state (.pointer (.pointer true false byte)
      { address with offset := address.offset + offset }) (.scalar (.int false 8 head.toNat))
    writeBytes address tail (offset + 1) next

/-- One AIR field store encodes a scalar or the three reserved bytes in the
existing byte leaves. The caller retains prior AIR effects on a fault. -/
def store (state : State) (source field : Value) (offset : Nat) (value : Register) :
    Except Fault State := do
  let expected ← fieldPointer state source offset
  if field != expected then throw .malformed
  let .pointer (.pointer true false child) address := field | .error .readOnly
  let contents ← match child, value with
    | .scalar (.int false bits), .value (.scalar (.int false width number)) => do
      if bits != width || ![8, 32].contains width || !(Scalar.Ty.int false width).contains number then
        throw .malformed
      pure (littleEndian width number.toNat)
    | .array 3 element, .bytes data => do
      if element != byte || data.length != 3 then throw .malformed
      pure data
    | _, _ => .error .unsupported
  writeBytes address contents 0 state

end Compiler.ZigAir.ContextSlot
