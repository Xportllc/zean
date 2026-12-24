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

/-- The readonly overlay keeps the slot's address and requires the complete
aligned backing, even when only one field will be read. -/
def cast (state : State) (frame : Ty) (source : Value) : Except Fault Value := do
  let .pointer (.pointer false false slot) address := source | .error .malformed
  if !isSlot slot || !isFrame frame then throw .unsupported
  let backing ← access state address ⟨128, 16⟩ false
  if !acceptsView backing.type address.offset slot then throw .unsupported
  pure (.pointer (.pointer false false frame) address)

def fieldPointer (state : State) (source : Value) (offset : Nat) : Except Fault Value := do
  match Memory.fieldPointer state source offset with
  | .error .unsupported =>
    let .pointer (.pointer false false frame) base := source | .error .unsupported
    if !isFrame frame then throw .unsupported
    let some child := fieldType frame offset | .error .unsupported
    let allocation ← access state base ⟨128, 16⟩ false
    let slot := match allocation.type with
      | .array _ element => element
      | other => other
    if !isSlot slot || !acceptsView allocation.type base.offset slot then throw .unsupported
    pure (.pointer (.pointer false false child) { base with offset := base.offset + offset })
  | result => result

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

end Compiler.ZigAir.FrameSlotRead
