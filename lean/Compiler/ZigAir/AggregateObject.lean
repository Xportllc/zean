/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateAir
import Compiler.ZigAir.MemoryEffects

/-! Convert between sparse aggregate registers and evaluated object payloads.
Missing leaf values stay uninitialized. An incomplete slice descriptor still
requires a representation that retains each half independently. -/
namespace Compiler.ZigAir.AggregateObject
open Memory AggregateAir

def readObject (owner : Ty) (cells : Cells) (allowMissing : Bool) : Nat → Ty → Nat → Except Fault ObjectValue
  | 0, _, _ => .error .unsupported
  | fuel + 1, type, offset => match type with
    | .aggregate _ _ fields => do
      let members ← fields.mapM fun (base, field) => do
        pure (base, ← readObject owner cells allowMissing fuel field.type (offset + base))
      pure (.fields members)
    | .array length (.scalar (.int false 8)) => do
      -- Snapshot only the initialized bytes, including when the source
      -- is a field within a larger record. No extent-sized traversal.
      if !acceptsView owner offset type then throw .unsupported
      let snapshot := subobjectCells cells offset length
      if !snapshot.valid type then throw .malformed
      if !allowMissing && snapshot.length != length then throw .uninitialized
      pure (.fields (snapshot.map fun (i,v) => (i,.leaf v)))
    | _ =>
      match cells.read owner offset type with
      | .error .uninitialized =>
        if allowMissing && (type.readOffsets offset).all (fun index => (cells.lookup index).isNone) then
          .ok .uninitialized
        else .error .uninitialized
      | .error fault => .error fault
      | .ok value => .ok (.leaf value)

mutual
def objectCells (value : ObjectValue) (offset : Nat) : Cells :=
  match value with
  | .leaf value => value.leaves offset
  | .fields fields => memberCells fields offset
  | .uninitialized => []
termination_by structural value

def memberCells (fields : List (Nat × ObjectValue)) (offset : Nat) : Cells :=
  match fields with
  | [] => []
  | (base, value) :: rest => objectCells value (offset + base) ++ memberCells rest offset
termination_by structural fields
end

def toObject (type : Ty) (register : Register) (allowMissing : Bool := false) : Except Fault ObjectValue := do
  if !register.hasType type then throw .malformed
  match register with
  | .value value => pure (.leaf value)
  | .aggregate owner cells => readObject owner cells allowMissing 32 owner 0
  | _ => .error .unsupported

def fromObject (type : Ty) (object : ObjectValue) : Register :=
  match object with
  | .leaf value => .value value
  | .fields _ | .uninitialized => .aggregate type (objectCells object 0)

def initRecord (type : Ty) (fields : List (Nat × Register)) : Except Fault Register := do
  if !aggregateType type then throw .malformed
  let cells : Cells ← fields.flatMapM fun (base, field) =>
    match field with
    | .value value => .ok (value.leaves base)
    | .aggregate _ leaves => .ok (leaves.map fun (offset, value) => (base + offset, value))
    | _ => .error .unsupported
  if !cells.valid type then throw .malformed
  pure (.aggregate type cells)

def recordField (register : Register) (offset : Nat) (type : Ty) : Except Fault Register := do
  let .aggregate owner cells := register | .error .malformed
  if fieldType owner offset ≠ some type then throw .malformed
  if aggregateType type then
    let some layout := type.layout | .error .unsupported
    let snapshot := subobjectCells cells offset layout.bytes
    if snapshot.valid type then pure (.aggregate type snapshot) else .error .malformed
  else pure (.value (← cells.read owner offset type))

def loadSelected (payload : Register) (selected : Ty) (offset : Nat) : Except Fault Register := do
  let .aggregate child cells := payload | .error .malformed
  if !acceptsView child offset selected then throw .malformed
  if aggregateType selected then
    let some layout := selected.layout | .error .unsupported
    let snapshot := subobjectCells cells offset layout.bytes
    if snapshot.valid selected then pure (.aggregate selected snapshot) else .error .malformed
  else pure (.value (← cells.read child offset selected))

def updateSelected (payload : Register) (selected : Ty) (offset : Nat)
    (value : Register) : Except Fault Register := do
  let .aggregate child cells := payload | .error .malformed
  if !acceptsView child offset selected || !value.hasType selected then throw .malformed
  let updated ← match value with
    | .value value => cells.write child offset value
    | .aggregate _ source => do
      let some layout := selected.layout | .error .unsupported
      pure (replaceSubobjectCells cells source offset layout.bytes)
    | _ => .error .unsupported
  pure (.aggregate child updated)

end Compiler.ZigAir.AggregateObject
