/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateObject

/-! A tagged union is one typed heap leaf. Discriminant reads inspect it
without reading the active payload. Value projections check the active tag
before inspecting payload cells. Pointers into overlapping union storage
require a separate representation rule. -/
namespace Compiler.ZigAir.TaggedUnion
open Memory AggregateAir AggregateObject

def init (type : Ty) (tag : Nat) (register : Register) : Except Fault Value := do
  let .taggedUnion identity layout alternatives := type | .error .malformed
  let some child := type.unionPayload tag | .error .malformed
  let payload ← toObject child register
  let value := Value.taggedUnion identity layout alternatives tag (some payload)
  if value.valid then pure value else .error .malformed

def getTag (value : Value) : Except Fault Value := do
  let .taggedUnion _ layout _ tag _ := value | .error .malformed
  if !value.valid then throw .malformed
  pure (.scalar (.enumTag layout.tag tag))

def project (value : Value) (expected : Nat) : Except Fault Register := do
  let .taggedUnion identity layout alternatives actual payload := value | .error .malformed
  if !value.valid then .error .malformed
  else if actual ≠ expected then .error (.scalar .illegalBehavior)
  else
    let some child := (Ty.taggedUnion identity layout alternatives).unionPayload expected | .error .malformed
    match payload with
    | some object => pure (fromObject child object)
    | none => if child == .scalar .unit then pure (.value (.scalar .unit)) else .error .uninitialized

/-- A tag store preserves initialized payload bytes when the typed views agree.
A known empty payload can be retagged without reinterpreting bytes. A tag-only
change that would hide or reinterpret initialized bytes stays unsupported. -/
def setTag (state : State) (pointer tagValue : Value) : Except Fault State := do
  let .pointer (.pointer true false type@(.taggedUnion identity layout alternatives)) _ := pointer | .error .malformed
  let .scalar (.enumTag decl tag) := tagValue | .error .malformed
  if decl ≠ layout.tag then throw .malformed
  let some child := type.unionPayload tag | .error .malformed
  let prior ← match Memory.load state pointer with
    | .error .uninitialized => pure none
    | .ok (.taggedUnion _ _ _ actual payload) =>
      if type.unionPayload actual == some child then pure payload
      else if payload.isNone || type.unionPayload actual == some (.scalar .unit) then pure none
      else .error .unsupported
    | .ok _ => .error .malformed
    | .error fault => .error fault
  Memory.store state pointer (.taggedUnion identity layout alternatives tag prior)

def payloadPointer (state : State) (owner : Value) (tag : Nat) : Except Fault Register := do
  let .pointer (.pointer _ false type) address := owner | .error .malformed
  let some layout := type.layout | .error .unsupported
  let cell ← access state address layout false
  if !acceptsView cell.type address.offset type then throw .unsupported
  if (unionPointerType owner tag).isNone then throw .malformed
  pure (.unionPayloadPointer owner tag)

/-- A payload write keeps the existing discriminator. Replace only the active
alternative and use the normal heap store for permissions and provenance. -/
def storePayload (state : State) (owner : Value) (tag : Nat)
    (payload : Register) : Except Fault State := do
  let old ← Memory.load state owner
  let .taggedUnion _ _ _ active _ := old | .error .malformed
  if tag ≠ active then throw (.scalar .illegalBehavior)
  Memory.store state owner (← init old.type tag payload)

/-- A field pointer retains both its union owner and the active alternative
that must be checked before accessing it. -/
def memberPointer (owner : Value) (tag : Nat) (parent : Ty) (base offset : Nat) :
    Except Fault Register := do
  let some selected := fieldType parent offset | .error .unsupported
  let relative := base + offset
  if (unionMemberPointerType owner tag selected relative).isNone then throw .unsupported
  pure (.unionMemberPointer owner tag selected relative)

private def loadMember (state : State) (owner : Value) (tag : Nat) (selected : Ty)
    (offset : Nat) : Except Fault Register := do
  if (unionMemberPointerType owner tag selected offset).isNone then throw .malformed
  let payload ← Memory.load state owner >>= (project · tag)
  AggregateObject.loadSelected payload selected offset

private def storeMember (state : State) (owner : Value) (expected : Nat) (selected : Ty)
    (offset : Nat) (value : Register) : Except Fault State := do
  let some (.pointer true false child) := unionPointerType owner expected | .error .readOnly
  let .taggedUnion identity layout alternatives tag payload ← Memory.load state owner
    | .error .malformed
  if tag ≠ expected then throw (.scalar .illegalBehavior)
  if (unionMemberPointerType owner tag selected offset).isNone then throw .malformed
  -- A tag store may have selected an aggregate before any of its fields
  -- were initialized. Keep those missing leaves absent during each store.
  let current := fromObject child (payload.getD .uninitialized)
  let updated ← AggregateObject.updateSelected current selected offset value
  let contents ← toObject child updated true
  Memory.store state owner (.taggedUnion identity layout alternatives tag (some contents))

def load (state : State) (pointer : Register) : Except Fault Register :=
  match pointer with
  | .unionPayloadPointer owner tag => Memory.load state owner >>= (project · tag)
  | .unionMemberPointer owner tag selected offset => loadMember state owner tag selected offset
  | .value pointer => AggregateAir.load state pointer
  | _ => .error .unsupported

def store (state : State) (pointer payload : Register) : Except Fault State :=
  match pointer with
  | .unionPayloadPointer owner tag => storePayload state owner tag payload
  | .unionMemberPointer owner tag selected offset => storeMember state owner tag selected offset payload
  | .value pointer => AggregateAir.store state pointer payload
  | _ => .error .unsupported

theorem project_inactive (identity : String) (layout : TaggedLayout) (fields : List (Nat × Field))
    (actual expected : Nat) (payload : Option ObjectValue)
    (valid : (Value.taggedUnion identity layout fields actual payload).valid = true)
    (different : actual ≠ expected) :
    project (.taggedUnion identity layout fields actual payload) expected =
      .error (.scalar .illegalBehavior) := by
  simp [project, valid, different]

theorem getTag_with_uninitialized_payload (identity : String) (layout : TaggedLayout)
    (fields : List (Nat × Field)) (tag : Nat) (child : Ty)
    (alternative : (Ty.taggedUnion identity layout fields).unionPayload tag = some child)
    (valid : (Ty.taggedUnion identity layout fields).layout.isSome = true) :
    getTag (.taggedUnion identity layout fields tag none) = .ok (.scalar (.enumTag layout.tag tag)) := by
  simp [getTag, Value.valid, alternative, valid, pure, Except.pure]

theorem init_reads_active (identity : String) (layout : TaggedLayout) (fields : List (Nat × Field))
    (tag : Nat) (input : Register) (child : Ty) (payload : ObjectValue)
    (alternative : (Ty.taggedUnion identity layout fields).unionPayload tag = some child)
    (evaluated : toObject child input = .ok payload)
    (valid : (Value.taggedUnion identity layout fields tag (some payload)).valid = true) :
    (do
      let value ← init (.taggedUnion identity layout fields) tag input
      let observed ← getTag value
      let projected ← project value tag
      pure (observed, projected)) =
      .ok (.scalar (.enumTag layout.tag tag), fromObject child payload) := by
  simp [init, getTag, project, alternative, evaluated, valid, bind, Except.bind, pure, Except.pure]

end Compiler.ZigAir.TaggedUnion
