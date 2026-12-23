/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateAirProofs
import Compiler.ZigAir.AggregateCallClosure

namespace Compiler.ZigAir.AggregateAir.Tests
open Memory
deriving instance DecidableEq for Except

def owner : Ty := .aggregate "fixture.Pair" ⟨16, 8⟩ [(0, .scalar (.int false 64)), (8, .scalar (.int false 64))]
def word (n : Nat) : Value := .scalar (.int false 64 n)
def cell : Allocation := ⟨16, owner, [(0, word 7), (8, word 9)], true, false⟩
def state : State := ⟨[(0, cell)], 1, 32⟩
def pointer : Value := .pointer (.pointer true false owner) ⟨0, 0⟩
def partialValue : Register := .aggregate owner [(0, word 3)]
def after : State := { state with heap := [(0, { cell with cells := [(0, word 3)] })] }

theorem fixture_valid : state.valid = true ∧ after.valid = true := by decide +kernel

theorem partial_assignment_forgets_absent_leaves :
    store state pointer partialValue = .ok after ∧
    Memory.load after (.pointer (.pointer true false usize) ⟨0, 8⟩) = .error .uninitialized := by decide +kernel

theorem snapshot_is_value_not_local_alias :
    load state pointer = .ok (.aggregate owner [(0, word 7), (8, word 9)]) ∧
    load after pointer = .ok partialValue := by decide +kernel

theorem readonly_and_dead_reject :
    store state (.pointer (.pointer false false owner) ⟨0, 0⟩) partialValue = .error .readOnly ∧
    store { state with heap := [(0, { cell with writable := false })] } pointer partialValue = .error .readOnly ∧
    load {} pointer = .error .unallocated := by decide +kernel

theorem nominal_and_field_identity_reject :
    load state (.pointer (.pointer true false (.aggregate "Other" ⟨16, 8⟩
      [(0, .scalar (.int false 64)), (8, .scalar (.int false 64))])) ⟨0, 0⟩) = .error .unsupported ∧
    store state pointer (.aggregate owner [(8, .scalar (.int false 8 1))]) = .error .malformed := by decide +kernel

def outer : Ty := .aggregate "Outer" ⟨32, 8⟩
  [(0, .scalar (.int false 64)), (8, .object owner), (24, .scalar (.int false 64))]
def nested : State := ⟨[(0, ⟨16, outer, [(0, word 1), (8, word 7), (16, word 9), (24, word 2)],
  true, false⟩)], 1, 48⟩
def nestedPointer : Value := .pointer (.pointer true false owner) ⟨0, 8⟩
def nestedAfter : State := { nested with
  heap := [(0, ⟨16, outer, [(8, word 3), (0, word 1), (24, word 2)], true, false⟩)] }

theorem nested_aggregate_copy_preserves_siblings_and_absent_leaves :
    nested.valid = true ∧ nestedAfter.valid = true ∧
    load nested nestedPointer = .ok (.aggregate owner [(0, word 7), (8, word 9)]) ∧
    store nested nestedPointer partialValue = .ok nestedAfter ∧
    load nestedAfter nestedPointer = .ok partialValue ∧
    Memory.load nestedAfter (.pointer (.pointer true false usize) ⟨0, 16⟩) = .error .uninitialized := by decide +kernel

theorem overlapping_but_undeclared_aggregate_still_rejects :
    load nested (.pointer (.pointer true false owner) ⟨0, 16⟩) = .error .unsupported ∧
    store nested (.pointer (.pointer true false owner) ⟨0, 16⟩) partialValue = .error .unsupported := by decide +kernel

private def unit : Ref := .constant (.value (.scalar .unit))
private def ownerPointer : Ty := .pointer true false owner

def snapshotHelper : AggregateCallClosure.Function := ⟨[ownerPointer], owner,
  .bind 0 ownerPointer (.local (.primitive (.argument 0)))
    (.bind 1 owner (.local (.primitive (.load (.local 0)))) (.ret (.local 1)))⟩

def relayHelper : AggregateCallClosure.Function := ⟨[ownerPointer], owner,
  .bind 0 ownerPointer (.local (.primitive (.argument 0)))
    (.bind 1 owner (.invoke 0 [.local 0]) (.ret (.local 1)))⟩

theorem nested_calls_return_the_snapshot :
    AggregateCallClosure.run [snapshotHelper, relayHelper] 1 [.value nestedPointer] nested =
      (.ok (.aggregate owner [(0, word 7), (8, word 9)]), nested) := by decide +kernel

def failingHelper : AggregateCallClosure.Function := ⟨[ownerPointer], .scalar .unit,
  .bind 0 ownerPointer (.local (.primitive (.argument 0)))
    (.bind 1 (.scalar .unit) (.local (.primitive (.store (.local 0) (.constant partialValue))))
      (.bind 2 (.scalar .unit) (.local (.primitive .unreachable)) (.ret unit)))⟩

def callingWriter : AggregateCallClosure.Function := ⟨[ownerPointer], .scalar .unit,
  .bind 0 ownerPointer (.local (.primitive (.argument 0)))
    (.bind 1 (.scalar .unit) (.invoke 0 [.local 0])
      (.bind 2 (.scalar .unit) (.local (.primitive
        (.store (.local 0) (.constant (.aggregate owner [(0, word 20)]))))) (.ret unit)))⟩

theorem call_fault_retains_its_write_and_skips_the_callers_write :
    AggregateCallClosure.run [failingHelper, callingWriter] 1 [.value nestedPointer] nested =
      (.error (.scalar .illegalBehavior), nestedAfter) := by decide +kernel

theorem unlinked_helper_rejects :
    AggregateCallClosure.run [relayHelper, snapshotHelper] 0 [.value nestedPointer] nested =
      (.error .unsupported, nested) := by decide +kernel

theorem declared_array_bound_precedes_larger_heap :
    arrayElementPointer ⟨[(0, ⟨16, .array 4 usize, [], true, false⟩)], 1, 48⟩
      (.pointer (.pointer true false (.array 3 usize)) ⟨0, 0⟩) 3 = .error .sourceBounds := by decide +kernel

theorem forged_array_parent_rejects :
    arrayElementPointer state (.pointer (.pointer true false (.array 2 usize)) ⟨0, 0⟩) 0 =
      .error .unsupported := by decide +kernel

end Compiler.ZigAir.AggregateAir.Tests
