/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.CapturedAggregateCalls
import Compiler.ZigAir.MemoryEffects
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.TaggedUnionTests
open Compiler.ZigAir Memory

private def tag : Scalar.EnumDecl :=
  ⟨"fixture.Kind", "zig_air_tagged_union.zig", "fixture", 8,
    [("narrow", 19), ("wide", 3), ("empty", 201)]⟩

private def layout : TaggedLayout := ⟨⟨8, 4⟩, tag, 4, 0, 4⟩
private def fields : List (Nat × Field) :=
  [(19, .scalar (.int false 16)), (3, .scalar (.int false 32)), (201, .scalar .unit)]
private def choice : Ty := .taggedUnion "fixture.Choice" layout fields
private def value : Value := .scalar (.int false 32 4294967295)
private def wide : Value := .taggedUnion "fixture.Choice" layout fields 3 (some (.leaf value))
private def ptr : Value := .pointer (.pointer true false choice) ⟨0, 0⟩
private def heap (cells : Cells) : State := ⟨[(0, ⟨16, choice, cells, true, false⟩)], 1, 24⟩

example : TaggedUnion.init choice 3 (.value value) = .ok wide := by decide +kernel
example : TaggedUnion.getTag wide = .ok (.scalar (.enumTag tag 3)) := by decide +kernel
example : TaggedUnion.project wide 3 = .ok (.value value) := by decide +kernel
example : TaggedUnion.project wide 19 = .error (.scalar .illegalBehavior) := by decide +kernel
example : TaggedUnion.setTag (heap [(0, wide)]) ptr (.scalar (.enumTag tag 19)) =
    .error .unsupported := by decide +kernel

example :
    (do let after ← TaggedUnion.setTag (heap []) ptr (.scalar (.enumTag tag 3))
        let selected ← Memory.load after ptr
        TaggedUnion.getTag selected) = .ok (.scalar (.enumTag tag 3)) := by decide +kernel

example :
    (do let after ← TaggedUnion.setTag (heap []) ptr (.scalar (.enumTag tag 3))
        let selected ← Memory.load after ptr
        TaggedUnion.project selected 3) = .error .uninitialized := by decide +kernel

example :
    (do let after ← TaggedUnion.setTag (heap []) ptr (.scalar (.enumTag tag 201))
        let selected ← Memory.load after ptr
        TaggedUnion.getTag selected) = .ok (.scalar (.enumTag tag 201)) := by decide +kernel

example :
    (do let tagged ← TaggedUnion.setTag (heap []) ptr (.scalar (.enumTag tag 3))
        let field ← TaggedUnion.payloadPointer tagged ptr 3
        let written ← TaggedUnion.store tagged field (.value value)
        let selected ← Memory.load written ptr
        let loaded ← TaggedUnion.load written field
        pure (selected, loaded)) = .ok (wide, .value value) := by decide +kernel

example :
    (do let field ← TaggedUnion.payloadPointer (heap [(0, wide)]) ptr 19
        TaggedUnion.store (heap [(0, wide)]) field (.value (.scalar (.int false 16 1)))) =
      .error (.scalar .illegalBehavior) := by decide +kernel

example : (Ty.taggedUnion "overlap" { layout with tagOffset := 2 } fields).layout = none := by
  decide +kernel

example : (Ty.taggedUnion "duplicate" layout
    [(3, .scalar (.int false 32)), (3, .scalar (.int false 16)), (201, .scalar .unit)]).layout = none := by
  decide +kernel

example : (Ty.taggedUnion "twoCases"
    { layout with tag := { tag with width := 1, tags := [("zero", 0), ("one", 1)] } }
    [(0, .scalar (.int false 32)), (1, .scalar .unit)]).layout = some layout.abi := by
  decide +kernel

private def commonFields : List (Nat × Field) :=
  [(19, .scalar (.int false 32)), (3, .scalar (.int false 32)), (201, .scalar .unit)]
private def common : Ty := .taggedUnion "fixture.Common" layout commonFields
private def commonHeap : State :=
  ⟨[(0, ⟨16, common,
    [(0, .taggedUnion "fixture.Common" layout commonFields 3 (some (.leaf value)))], true, false⟩)], 1, 24⟩

example :
    (do let owner := Value.pointer (.pointer true false common) ⟨0, 0⟩
        let old ← TaggedUnion.payloadPointer commonHeap owner 3
        let after ← TaggedUnion.setTag commonHeap owner (.scalar (.enumTag tag 19))
        let current ← TaggedUnion.payloadPointer after owner 19
        let loaded ← TaggedUnion.load after current
        pure (loaded == AggregateAir.Register.value value &&
          decide (TaggedUnion.load after old = Except.error (.scalar .illegalBehavior)))) =
      (Except.ok true : Except Fault Bool) := by decide +kernel

private def pair : Ty := .aggregate "fixture.Pair" ⟨8, 4⟩
  [(0, .scalar (.int false 32)), (4, .scalar (.int false 32))]
private def recordFields : List (Nat × Field) := [(3, .object pair), (201, .scalar .unit)]
private def recordTag : Scalar.EnumDecl := { tag with tags := [("wide", 3), ("empty", 201)] }
private def recordChoice : Ty := .taggedUnion "fixture.RecordChoice"
  ⟨⟨12, 4⟩, recordTag, 8, 0, 8⟩ recordFields

example :
    (do let empty : State := ⟨[(0, ⟨16, recordChoice, [], true, false⟩)], 1, 28⟩
        let owner := Value.pointer (.pointer true false recordChoice) ⟨0, 0⟩
        let tagged ← TaggedUnion.setTag empty owner (.scalar (.enumTag recordTag 3))
        let first ← TaggedUnion.memberPointer owner 3 pair 0 0
        let second ← TaggedUnion.memberPointer owner 3 pair 0 4
        let firstWritten ← TaggedUnion.store tagged first (.value value)
        let secondBefore := TaggedUnion.load firstWritten second
        let complete ← TaggedUnion.store firstWritten second (.value (.scalar (.int false 32 17)))
        let firstAfter ← TaggedUnion.load complete first
        let secondAfter ← TaggedUnion.load complete second
        pure (decide (secondBefore = .error .uninitialized) &&
          firstAfter == .value value && secondAfter == .value (.scalar (.int false 32 17)))) =
      (Except.ok true : Except Fault Bool) := by
  decide +kernel

private def envelope : Ty := .taggedUnion "fixture.Envelope"
  ⟨⟨16,4⟩,recordTag,12,0,12⟩ [(3,.object recordChoice),(201,.scalar .unit)]

set_option maxHeartbeats 1200000 in
example :
    (do let initial : State := ⟨[(0,⟨16,envelope,[],true,false⟩)],1,32⟩
        let owner := Value.pointer (.pointer true false envelope) ⟨0,0⟩
        let started ← TaggedUnion.setTag initial owner (.scalar (.enumTag recordTag 3))
        let outer ← TaggedUnion.payloadPointer started owner 3
        let tagged ← TaggedUnion.setNestedTag started outer (.scalar (.enumTag recordTag 3))
        let inner ← TaggedUnion.nestedPointer tagged outer 3
        let first ← TaggedUnion.nestedField owner 3 3 pair 0 0
        let second ← TaggedUnion.nestedField owner 3 3 pair 0 4
        let partialState ← TaggedUnion.store tagged first (.value value)
        let missing := TaggedUnion.load partialState second
        let complete ← TaggedUnion.store partialState second (.value (.scalar (.int false 32 17)))
        let firstAfter ← TaggedUnion.load complete first
        let secondAfter ← TaggedUnion.load complete second
        let wrong := TaggedUnion.load tagged (.nestedUnionPointer owner 3 201 (.scalar .unit) 0)
        pure (inner == .nestedUnionPointer owner 3 3 pair 0 && decide (missing = .error .uninitialized) &&
          firstAfter == .value value && secondAfter == .value (.scalar (.int false 32 17)) &&
          decide (wrong = .error (.scalar .illegalBehavior)))) = (Except.ok true : Except Fault Bool) := by
  decide +kernel

private def byteArray : Ty := .array 4 (.scalar (.int false 8))
private def withArray : Ty := .aggregate "fixture.WithArray" ⟨8,4⟩
  [(0,.scalar (.int false 32)), (4,.object byteArray)]
private def sparse : Cells := [(0,value),(6,.scalar (.int false 8 37))]

example : AggregateObject.toObject withArray (.aggregate withArray sparse) =
    .error .uninitialized := by decide +kernel

example :
    (do let obj ← AggregateObject.toObject withArray (.aggregate withArray sparse) true
        pure (obj.hasType withArray && AggregateObject.fromObject withArray obj ==
          .aggregate withArray sparse)) = (Except.ok true : Except Fault Bool) := by decide +kernel

example : (ObjectValue.fields [(4,.leaf (.scalar (.int false 8 37)))]).hasType byteArray =
    false := by decide +kernel

example : (ObjectValue.fields [(0,.leaf value)]).hasType byteArray = false := by decide +kernel

end Compiler.Tests.ZigAir.TaggedUnionTests
