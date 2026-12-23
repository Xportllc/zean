/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateObject
import Compiler.ZigAir.MemoryOptionalObject

/-! An optional record or tagged union occupies one typed heap leaf. A record
payload pointer retains the optional's storage identity and exposes declared subobjects.
The presence check is repeated on dereference because a different alias may
have replaced the optional. -/
namespace Compiler.ZigAir.OptionalRecordAir
open Memory AggregateAir AggregateObject

def byValue (type : Ty) : Bool :=
  match type with | .aggregate .. | .taggedUnion .. => true | _ => false

def wrap (type : Ty) (input : Register) : Except Fault Value := do
  let .optionalObject child layout := type | .error .malformed
  if !byValue child || type.layout.isNone then throw .malformed
  pure (.optionalObject child layout (some (← toObject child input true)))

def read (value : Value) : Except Fault (Ty × Option ObjectValue) := do
  let .optionalObject child layout _ := value | .error .malformed
  if !byValue child then throw .malformed
  pure (child, ← OptionalObject.payload child layout value)

def present (value : Value) : Except Fault Bool :=
  (read value).map (·.2.isSome)

def payload (value : Value) : Except Fault Register := do
  let (child, some contents) ← read value | .error (.scalar .illegalBehavior)
  pure (fromObject child contents)

def payloadPointer (state : State) (owner : Value) : Except Fault Register := do
  let (child, some _) ← read (← Memory.load state owner) | .error (.scalar .illegalBehavior)
  if (objectPayloadPointerType owner child 0).isSome then pure (.objectPayloadPointer owner child 0)
  else .error .malformed

/-- AIR initializes the presence discriminator and discards the old payload.
Later field stores can populate it one declared subobject at a time. -/
def setPayloadPointer (state : State) (owner : Value) : Except Fault (Register × State) := do
  let .pointer (.pointer true false (.optionalObject child@(.aggregate ..) abi)) _ := owner
    | .error .readOnly
  let after ← Memory.store state owner (.optionalObject child abi (some .uninitialized))
  pure (.objectPayloadPointer owner child 0, after)

def fieldPointer (state : State) (pointer : Register) (fieldOffset : Nat) : Except Fault Register := do
  match pointer with
  | .objectPayloadPointer owner selected offset =>
    let some field := fieldType selected fieldOffset | .error .unsupported
    let relative := offset + fieldOffset
    if (objectPayloadPointerType owner field relative).isSome then
      pure (.objectPayloadPointer owner field relative)
    else .error .unsupported
  | .value pointer => pure (.value (← Memory.fieldPointer state pointer fieldOffset))
  | _ => .error .unsupported

def loadPayloadWith (readPayload : Value → Except Fault Register) (state : State) (owner : Value) (selected : Ty) (offset : Nat) : Except Fault Register := do
  if (objectPayloadPointerType owner selected offset).isNone then throw .malformed
  let payload ← readPayload (← Memory.load state owner)
  loadSelected payload selected offset

def loadPayload (state : State) (owner : Value) (selected : Ty) (offset : Nat) :
    Except Fault Register := loadPayloadWith payload state owner selected offset

def updatePayloadWith (readPayload : Value → Except Fault Register) (state : State) (owner : Value) (selected : Ty) (offset : Nat)
    (value : Register) : Except Fault ObjectValue := do
  if (objectPayloadPointerType owner selected offset).isNone || !value.hasType selected then throw .malformed
  let payload ← readPayload (← Memory.load state owner)
  let updated ← updateSelected payload selected offset value
  toObject updated.type updated true

def storePayload (state : State) (owner : Value) (selected : Ty) (offset : Nat)
    (value : Register) : Except Fault State := do
  let .pointer (.pointer true false (.optionalObject child abi)) _ := owner | .error .readOnly
  let updated ← updatePayloadWith payload state owner selected offset value
  Memory.store state owner (.optionalObject child abi (some updated))

/-- Updating a present payload writes only the optional's own typed heap leaf,
even when the optional is a field of a larger admission state. -/
theorem storePayload_frames (before after : State) (address : Address) (child : Ty) (abi : Layout)
    (selected : Ty) (offset : Nat) (value : Register) (readType : Ty) (readOffset : Nat)
    (stored : storePayload before (.pointer (.pointer true false (.optionalObject child abi)) address)
      selected offset value = .ok after)
    (apart : address.offset ∉ readType.readOffsets readOffset) :
    Memory.load after (.pointer (.pointer false false readType) ⟨address.allocation, readOffset⟩) =
      Memory.load before (.pointer (.pointer false false readType) ⟨address.allocation, readOffset⟩) := by
  cases updated : updatePayloadWith payload before (.pointer (.pointer true false (.optionalObject child abi)) address)
      selected offset value with
  | error fault => simp [storePayload, updated, bind, Except.bind] at stored
  | ok contents =>
    have saved : Memory.store before (.pointer (.pointer true false (.optionalObject child abi)) address)
        (.optionalObject child abi (some contents)) = .ok after := by
      simpa [storePayload, updated, bind, Except.bind] using stored
    apply Memory.load_disjoint_after_store before true false (.optionalObject child abi) address
      (.optionalObject child abi (some contents)) after false false readType readOffset saved
    intro position included entry written
    have same : entry = (address.offset, .optionalObject child abi (some contents)) := by
      simpa [Memory.Value.leaves] using written
    subst entry
    intro conflict
    change position = address.offset at conflict
    exact apart (conflict ▸ included)

/-- A well-typed value survives wrapping and immediate projection unchanged.
In particular, an optional tagged union keeps the active tag and payload. -/
theorem wrap_leaf_roundtrip (child : Ty) (abi : Layout) (value : Value)
    (admitted : byValue child = true) (layout : (Ty.optionalObject child abi).layout.isSome = true)
    (typed : value.hasType child = true) :
    (wrap (.optionalObject child abi) (.value value) >>= payload) = .ok (.value value) := by
  have register : (Register.value value).hasType child = true := typed
  have object : OptionalObject.Typed child (some (.leaf value)) := by
    intro contents same
    cases same
    exact typed
  have shaped : (Ty.optionalObject child abi).layout ≠ none := by
    intro missing
    simp [missing] at layout
  simp [wrap, admitted, shaped, AggregateObject.toObject, register, payload, read,
    OptionalObject.payload_value _ _ _ object, AggregateObject.fromObject,
    bind, Except.bind, pure, Except.pure]

theorem null_is_absent (child : Ty) (layout : Layout) (identity : String) (fields : List (Nat × Field))
    (record : child = .aggregate identity layout fields) (abi : Layout) :
    present (.optionalObject child abi none) = .ok false := by
  subst child
  simp [present, read, byValue, OptionalObject.payload, Value.hasType, Value.type, Value.valid,
    bind, Except.bind, pure, Except.pure, Except.map]

theorem null_payload_faults (identity : String) (layout abi : Layout) (fields : List (Nat × Field)) :
    payload (.optionalObject (.aggregate identity layout fields) abi none) =
      .error (.scalar .illegalBehavior) := by
  simp [payload, read, byValue, OptionalObject.payload, Value.hasType, Value.type, Value.valid,
    bind, Except.bind, pure, Except.pure]

end Compiler.ZigAir.OptionalRecordAir
