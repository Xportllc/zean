/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.CapturedAggregateCalls
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.OptionalRecordAirTests
open Compiler.ZigAir Memory AggregateAir

private def u32 : Scalar.Ty := .int false 32
private def pair (name : String) : Ty := .aggregate name ⟨8, 4⟩ [(0, .scalar u32), (4, .scalar u32)]
private def retention := pair "fixture.Retention"
private def failure := pair "fixture.Failure"
private def optional (child : Ty) : Ty := .optionalObject child ⟨12, 4⟩
private def active : Ty := .aggregate "fixture.Active" ⟨24, 4⟩
  [(0, .object (optional failure)), (12, .object (optional retention))]
private def word (n : Int) : Value := .scalar (.int false 32 n)
private def presentValue (child : Ty) (a b : Int) : Value :=
  .optionalObject child ⟨12, 4⟩ (some (.fields [(0, .leaf (word a)), (4, .leaf (word b))]))
private def missing (child : Ty) : Value := .optionalObject child ⟨12, 4⟩ none
private def init (f r : Value) : State :=
  ⟨[(0, ⟨16, active, [(0, f), (12, r)], true, false⟩)], 1, 40⟩
private def slot (offset : Nat) (child : Ty) : Value :=
  .pointer (.pointer true false (optional child)) ⟨0, offset⟩

example : OptionalRecordAir.wrap (optional failure)
    (.aggregate failure [(0, word 18), (4, word 9)]) = .ok (presentValue failure 18 9) := by
  decide +kernel

example :
    (do let before := init (presentValue failure 18 9) (presentValue retention 7 31)
        let owner ← OptionalRecordAir.payloadPointer before (slot 12 retention)
        let count ← OptionalRecordAir.fieldPointer before owner 0
        let after ← OptionalRecordAir.storePayload before (slot 12 retention) (.scalar u32) 0
          (.value (word 23))
        let recorded ← Memory.load after (slot 0 failure)
        let retained ← Memory.load after (slot 12 retention)
        let written ← match count with
          | .optionalPayloadPointer pointer selected offset =>
            OptionalRecordAir.loadPayload after pointer selected offset
          | _ => .error .malformed
        pure (recorded, retained, written)) =
      .ok (presentValue failure 18 9, presentValue retention 23 31, .value (word 23)) := by
    decide +kernel

example :
    (do let before := init (presentValue failure 18 9) (presentValue retention 7 31)
        let _ ← OptionalRecordAir.payloadPointer before (slot 12 retention)
        let after ← Memory.store before (slot 12 retention) (missing retention)
        OptionalRecordAir.loadPayload after (slot 12 retention) (.scalar u32) 0) =
      .error (.scalar .illegalBehavior) := by decide +kernel

example : OptionalRecordAir.payloadPointer (init (missing failure) (missing retention))
    (slot 12 retention) = .error (.scalar .illegalBehavior) := by decide +kernel

end Compiler.Tests.ZigAir.OptionalRecordAirTests
