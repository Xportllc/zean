/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.CapturedAggregateCalls
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.CheckedAggregateAirTests
open Compiler.ZigAir Memory AggregateAir AggregatePrimitives

example : checkedArithmetic .add false 32 4294967295 2 = (1, true) := by decide
example : checkedArithmetic .sub false 32 0 1 = (4294967295, true) := by decide
example : checkedArithmetic .mul true 32 (-2147483648) (-1) = (-2147483648, true) := by decide
example : checkedArithmetic .add false 32 7 9 = (16, false) := by decide

example : compareBytes .eq [1, 2, 3, 4] [1, 2, 3, 5] = [true, true, true, false] := by decide

private def pairType : Ty :=
  .aggregate "Pair" ⟨16, 8⟩ [(0, .scalar (.int false 64)), (8, .scalar (.int false 64))]

private def pair : Register :=
  .aggregate pairType [(0, .scalar (.int false 64 17)), (8, .scalar (.int false 64 23))]

private def checkedPair : Ty := .errorObject pairType ["Rejected"] ⟨24, 8⟩

private def rejected : Register := .value (.errorValue .tag ["Rejected"] (some "Rejected"))

example : (do
    let .value union ← wrapError checkedPair true pair | throw Fault.malformed
    AggregatePrimitives.unwrapError true union) = .ok pair := by decide

example : (do
    let .value union ← wrapError checkedPair false rejected | throw Fault.malformed
    AggregatePrimitives.testError false union) = .ok (.value (.scalar (.bool true))) := by decide

example : (do
    let .value union ← wrapError checkedPair false rejected | throw Fault.malformed
    AggregatePrimitives.unwrapError false union) = .ok rejected := by decide

example : (do
    let .value union ← wrapError checkedPair false rejected | throw Fault.malformed
    AggregatePrimitives.unwrapError true union) = .error (.scalar .illegalBehavior) := by decide

private def slot : Value := .pointer (.pointer true false checkedPair) ⟨0, 0⟩

private def initial : State := ⟨[(0, ⟨16, checkedPair, [], true, false⟩)], 1, 40⟩

example : (do
    let (_, after) ← initSuccessPointer initial slot
    let written ← AggregatePrimitives.storePayload after slot (.scalar (.int false 64)) 8
      (.value (.scalar (.int false 64 23)))
    AggregatePrimitives.loadPayload written slot (.scalar (.int false 64)) 8) =
      .ok (.value (.scalar (.int false 64 23))) := by decide +kernel

example : (do
    let (_, after) ← initSuccessPointer initial slot
    let .value failure ← wrapError checkedPair false rejected | throw Fault.malformed
    let replaced ← Memory.store after slot failure
    AggregatePrimitives.loadPayload replaced slot (.scalar (.int false 64)) 0) =
      .error (.scalar .illegalBehavior) := by decide +kernel

end Compiler.Tests.ZigAir.CheckedAggregateAirTests
