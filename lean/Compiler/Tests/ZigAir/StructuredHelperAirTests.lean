/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateLoopMachine
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.StructuredHelperAirTests
open Compiler.ZigAir Memory AggregateAir AggregateCallClosure

private def u32 : Ty := .scalar (.int false 32)
private def unit : Ty := .scalar .unit
private def bool : Ty := .scalar .bool
private def word (num : Int) : Value := .scalar (.int false 32 num)
private def literal (num : Int) : Ref := .constant (.value (word num))

private def increment : Function true := ⟨[u32], u32,
  .bind 0 u32 (.local (.primitive (.argument 0)))
    (.bind 1 u32 (.local (.primitive (.memory (.scalar (.arithmetic .add .wrapping (.local 0)
      (.constant (.int false 32 1))))))) (.ret (.local 1)))⟩

private def enterLoop : Function true := ⟨[u32], u32,
  .bind 0 u32 (.local (.primitive (.argument 0)))
    (.bind 1 (.pointer true false u32) (.local (.primitive (.memory (.alloc u32))))
      (.bind 2 unit (.local (.primitive (.store (.local 1) (literal 0))))
        (.loop rfl 3
          (.bind 4 u32 (.local (.primitive (.load (.local 1))))
            (.bind 5 bool (.local (.primitive (.memory (.scalar (.comparison .lt (.local 4) (.local 0))))))
              (.branch (.local 5)
                (.bind 6 u32 (.invoke 0 [.local 4])
                  (.bind 7 unit (.local (.primitive (.store (.local 1) (.local 6)))) (.repeat rfl 3)))
                (.ret (.local 4))))))))⟩

private def program : AggregateLoopMachine.Program := #[increment, enterLoop]
private def start : AggregateLoopMachine.Execution :=
  AggregateLoopMachine.start program 1 [.value (word 9)] {}

example :
    (match AggregateLoopMachine.advance program 4 start with
     | .running config => (config.active.cursor.state.heap.lookup 0).isSome
     | .finished .. => false) = true := by decide +kernel

example :
    (match AggregateLoopMachine.advance program 200 (AggregateLoopMachine.advance program 4 start) with
     | .finished (.ok (.value result)) state => result == word 9 && state.heap.isEmpty
     | _ => false) = true := by decide +kernel

private def cellType : Ty := .aggregate "fixture.Pair" ⟨8, 4⟩
  [(0, .object u32), (4, .object u32)]
private def slotType : Ty := .optionalObject cellType ⟨12, 4⟩
private def slot : Value := .pointer (.pointer true false slotType) ⟨0, 0⟩
private def before : State :=
  ⟨[(0, ⟨16, slotType, [(0, .optionalObject cellType ⟨12, 4⟩
    (some (.fields [(0, .leaf (word 1)), (4, .leaf (word 2))])))], true, false⟩)], 1, 40⟩

example :
    (do let (_, after) ← OptionalRecordAir.setPayloadPointer before slot
        let value ← Memory.load after slot
        OptionalRecordAir.present value) = .ok true := by decide +kernel

example :
    (do let (_, after) ← OptionalRecordAir.setPayloadPointer before slot
        OptionalRecordAir.loadPayload after slot u32 4) = .error .uninitialized := by decide +kernel

example :
    (do let (_, after) ← OptionalRecordAir.setPayloadPointer before slot
        let partialWrite ← OptionalRecordAir.storePayload after slot u32 0 (.value (word 77))
        OptionalRecordAir.loadPayload partialWrite slot u32 4) = .error .uninitialized := by decide +kernel

example :
    (do let (_, after) ← OptionalRecordAir.setPayloadPointer before slot
        let partialWrite ← OptionalRecordAir.storePayload after slot u32 0 (.value (word 77))
        let complete ← OptionalRecordAir.storePayload partialWrite slot u32 4 (.value (word 9))
        OptionalRecordAir.loadPayload complete slot cellType 0) =
      .ok (.aggregate cellType [(0, word 77), (4, word 9)]) := by decide +kernel

end Compiler.Tests.ZigAir.StructuredHelperAirTests
