/-
Copyright (C) 2026 OKcontract Pte. Ltd.
SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.ContextSlot

namespace Compiler.ZigAir.FrameSlotRead
open Memory AggregateAir

private abbrev byte := ContextSlot.byte
private abbrev word := Scalar.Ty.int false 32

def isSlot : Ty → Bool
  | .aggregate _ layout fields =>
    layout == ⟨128, 16⟩ && fields == [(0, .object (.array 128 byte))]
  | _ => false

def isFrame : Ty → Bool
  | .aggregate _ layout ((0, .scalar (.enumeration kind)) ::
      (1, .scalar (.enumeration mode)) :: fields) =>
    layout == ⟨128, 4⟩ && kind.width == 8 && mode.width == 8 &&
      fields == [(2, .scalar (.int false 8)), (3, .scalar (.int false 8)),
        (4, .scalar word), (8, .scalar word), (12, .scalar word),
        (16, .scalar word), (20, .scalar word), (24, .scalar word),
        (28, .object (.array 100 byte))]
  | _ => false

/-- The frame overlay preserves the slot's permission and requires the
complete aligned backing. -/
def cast (state : State) (frame : Ty) (source : Value) : Except Fault Value := do
  let .pointer (.pointer writable false slot) address := source | .error .malformed
  if !isSlot slot || !isFrame frame then throw .unsupported
  let backing ← access state address ⟨128, 16⟩ writable
  if !acceptsView backing.type address.offset slot then throw .unsupported
  pure (.pointer (.pointer writable false frame) address)

def fieldPointer (state : State) (source : Value) (offset : Nat) : Except Fault Value := do
  match Memory.fieldPointer state source offset with
  | .error .unsupported =>
    let .pointer (.pointer writable false frame) base := source | .error .unsupported
    if !isFrame frame then throw .unsupported
    let some child := fieldType frame offset | .error .unsupported
    let allocation ← access state base ⟨128, 16⟩ writable
    let slot := match allocation.type with
      | .array _ element => element
      | other => other
    if !isSlot slot || !acceptsView allocation.type base.offset slot then throw .unsupported
    pure (.pointer (.pointer writable false child) { base with offset := base.offset + offset })
  | result => result

/-- A field store through a writable byte-backed frame. Recheck the complete
projection, including slot extent, before encoding any bytes. -/
def storeField (state : State) (source field : Value) (offset : Nat) (value : Register) :
    Except Fault State := do
  let .pointer (.pointer true false frame) base := source | .error .readOnly
  if !isFrame frame then throw .unsupported
  let backing ← access state base ⟨128, 16⟩ true
  let slot := match backing.type with
    | .array _ element => element
    | other => other
  if !isSlot slot || !acceptsView backing.type base.offset slot then throw .unsupported
  let expected ← fieldPointer state source offset
  if field != expected then throw .malformed
  let .pointer (.pointer true false child) address := field | .error .readOnly
  let data ← match child, value with
    | .scalar (.enumeration decl), .value (.scalar (.enumTag actual tag)) => do
      if actual != decl || !decl.hasTag tag || tag ≥ 256 then throw .memoryValidity
      pure [BitVec.ofNat 8 tag]
    | .scalar (.int false bits), .value (.scalar (.int false width number)) => do
      if bits != width || ![8, 32].contains width || !(Scalar.Ty.int false width).contains number then
        throw .malformed
      pure (ContextSlot.littleEndian width number.toNat)
    | .array 100 element, .bytes bytes => do
      if element != byte || bytes.length != 100 then throw .malformed
      pure bytes
    | _, _ => .error .unsupported
  ContextSlot.writeBytes address data 0 state

/-- Check the original projection before reading the scalar bytes.
Invalid enum tags and undefined bytes remain modeled faults. -/
def load (state : State) (source pointer : Value) (offset : Nat) : Except Fault Register := do
  let expected ← fieldPointer state source offset
  if pointer != expected then throw .malformed
  match Memory.load state pointer with
  | .error .unsupported =>
    let .pointer (.pointer false false (.scalar scalar)) address := pointer | .error .unsupported
    let some layout := (Ty.scalar scalar).layout | .error .unsupported
    let bytes ← ByteRange.read state address layout.bytes
    match scalar, bytes with
    | .int false 8, [value] => pure (.value (.scalar (.int false 8 value.toNat)))
    | .int false 32, _ => AggregatePrimitives.bytesToU32 bytes
    | .enumeration decl, [value] =>
      if decl.hasTag value.toNat then pure (.value (.scalar (.enumTag decl value.toNat)))
      else throw .memoryValidity
    | _, _ => throw .unsupported
  | result => result.map Register.value

/-- Frame copies retain the frame's typed leaves, including the reserved
tail, when a readonly frame pointer is backed by a byte slot. -/
def snapshot (state : State) (source : Value) : Except Fault Register := do
  match AggregateAir.load state source with
  | .error .unsupported =>
    let .pointer (.pointer false false frame@(.aggregate _ _ fields)) _ := source
      | .error .unsupported
    if !isFrame frame then throw .unsupported
    let leaves : Cells ← fields.flatMapM fun (offset, field) => do
      let selected ← fieldPointer state source offset
      match field.type, selected with
      | .array 100 child, .pointer _ address => do
        if child != byte then throw .unsupported
        let bytes ← ByteRange.read state address 100
        pure (ByteSlice.cellsFrom bytes offset)
      | .scalar _, _ =>
        let .value value ← load state source selected offset | .error .malformed
        pure [(offset, value)]
      | _, _ => throw .unsupported
    if !leaves.valid frame then throw .malformed
    pure (.aggregate frame leaves)
  | result => result

/-- The whole-frame store is one AIR operation. Validate the typed source and
complete slot before replacing the destination bytes. -/
def store (state : State) (destination : Register) (value : Register) : Except Fault State := do
  let .value (.pointer (.pointer true false frame@(.aggregate _ _ fields)) address) :=
    destination | .error .unsupported
  let .aggregate source cells := value | .error .unsupported
  if !isFrame frame || source != frame then throw .unsupported
  if !cells.valid frame then throw .malformed
  let backing ← access state address ⟨128, 16⟩ true
  let slot := match backing.type with
    | .array _ element => element
    | other => other
  if !isSlot slot || !acceptsView backing.type address.offset slot then throw .unsupported
  let bytes ← fields.flatMapM fun (offset, field) =>
    match field.type with
    | .scalar scalar => do
      let some (.scalar value) := cells.lookup offset | .error .uninitialized
      match scalar, value with
      | .int false width, .int false _ number => pure (ContextSlot.littleEndian width number.toNat)
      | .enumeration _, .enumTag _ tag => pure [BitVec.ofNat 8 tag]
      | _, _ => .error .malformed
    | .array 100 child => do
      if child != byte then throw .unsupported
      (List.range 100).mapM fun lane => do
        let some (.scalar (.int false 8 number)) := cells.lookup (offset + lane)
          | .error .uninitialized
        pure (BitVec.ofNat 8 number.toNat)
    | _ => .error .unsupported
  if bytes.length != 128 then throw .malformed
  let updated := replaceSubobjectCells backing.cells (ByteSlice.cellsFrom bytes 0) address.offset 128
  if !updated.valid backing.type then throw .malformed
  pure { state with heap := state.heap.replace address.allocation { backing with cells := updated } }

end Compiler.ZigAir.FrameSlotRead
