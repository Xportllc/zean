/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.CapturedAggregateCalls
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.AdmissionValueAirTests
open Compiler.ZigAir Memory AggregateAir

private def tag : Scalar.EnumDecl :=
  ⟨"Span.Tag", "fixture.zig", "fixture", 8, [("valid", 0), ("out_of_bounds", 1)]⟩

private def layout : TaggedLayout := ⟨⟨16, 8⟩, tag, 8, 0, 8⟩
private def alternatives : List (Nat × Field) := [(0, .object usize), (1, .scalar .unit)]
private def span : Ty := .taggedUnion "Span" layout alternatives
private def optionalSpan : Ty := .optionalObject span ⟨24, 8⟩
private def word (value : Int) : Value := .scalar (.int false 64 value)

example : optionalSpan.layout = some ⟨24, 8⟩ := by decide +kernel

example :
    (do let chosen ← TaggedUnion.init span 0 (.value (word 23))
        let optional ← OptionalRecordAir.wrap optionalSpan (.value chosen)
        let .value decoded ← OptionalRecordAir.payload optional | throw Fault.malformed
        TaggedUnion.project decoded 0) = .ok (.value (word 23)) := by decide +kernel

example :
    (do let chosen ← TaggedUnion.init span 1 (.value (.scalar .unit))
        let optional ← OptionalRecordAir.wrap optionalSpan (.value chosen)
        let .value decoded ← OptionalRecordAir.payload optional | throw Fault.malformed
        TaggedUnion.getTag decoded) = .ok (.scalar (.enumTag tag 1)) := by decide +kernel

example : OptionalRecordAir.present (.optionalObject span ⟨24, 8⟩ none) = .ok false := by
  decide +kernel

example : OptionalRecordAir.payload (.optionalObject span ⟨24, 8⟩ none) =
    .error (.scalar .illegalBehavior) := by decide +kernel

private def wordOptional (bytes alignment : Int) : Captured.Raw :=
  .object [("kind", .string "optionalScalar"),
    ("child", .object [("kind", .string "int"), ("bits", .number 64),
      ("signedness", .string "unsigned")]),
    ("layout", .object [("kind", .string "abi"), ("bytes", .number bytes),
      ("alignment", .number alignment)])]

example : Captured.typeOf 17 (wordOptional 16 8) = some (.optionalScalar (.int false 64)) := by
  decide +kernel

example : Captured.typeOf 17 (wordOptional 8 8) = none := by decide +kernel

example : (Register.words [11, 17, 23, 31]).hasType (.array 4 usize) = true := by decide +kernel

example : AggregatePrimitives.wordArrayElement [11, 17, 23, 31] 2 = .ok (.value (word 23)) := by
  decide +kernel

example : AggregatePrimitives.wordArrayElement [11, 17, 23, 31] 4 =
    .error (.scalar .illegalBehavior) := by decide +kernel

example : (Ty.optionalScalar (.enumeration tag)).layout = some ⟨2, 1⟩ := by decide +kernel

example : AggregatePrimitives.bytesToU32 [1, 2, 3, 4] =
    .ok (.value (.scalar (.int false 32 67305985))) := by decide +kernel

example : AggregatePrimitives.bytesToU32 [1, 2, 3] = .error .malformed := by decide +kernel

example :
    ((AggregateCallClosure.Prim.widenErrorTag
      (.constant (.value (.errorValue .tag ["Overflow"] (some "Overflow"))))).eval
      #[] [] (fun _ => none) {}).1 =
        .ok (.value (.errorValue .globalTag [] (some "Overflow"))) := by
  decide +kernel

end Compiler.Tests.ZigAir.AdmissionValueAirTests
