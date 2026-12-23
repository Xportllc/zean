/-
Copyright (C) 2026 OKcontract Pte. Ltd.
SPDX-License-Identifier: Apache-2.0
-/
import Compiler.Tutorial.Buffer.Proofs
import Compiler.Tutorial.Buffer.Broken.Generated

/-! Kernel-checked counterexamples for the captured off-by-one edit. No
undefined native operation is executed to obtain these witnesses. -/
namespace Compiler.Tutorial.Buffer.Broken
open Compiler.ZigAir Compiler.ZigAir.Memory Compiler.ZigAir.MemoryAir
open Compiler.ZigAir.Memory.WordArray

def caller : State :=
  ⟨[(0, ⟨8, .array 3 word, [(0, number 10), (4, number 20), (8, number 30)], true, false⟩)], 1, 20⟩

def whole : View := ⟨0, 0, 3⟩
def middle : View := ⟨0, 1, 1⟩

theorem caller_valid : caller.valid = true := by decide
theorem whole_writable : Writable caller whole :=
  ⟨3, _, rfl, rfl, rfl, by decide⟩
theorem middle_writable : Writable caller middle :=
  ⟨3, _, rfl, rfl, rfl, by decide⟩

def boundary := Generated.fn_replace.run (arguments whole 3 99) caller
def escaped := Generated.fn_replace.run (arguments middle 1 99) caller

/-- At the allocation boundary, the bad guard reaches an invalid access. -/
theorem boundary_fault : boundary.1 = .error .memoryValidity := rfl
theorem boundary_heap : boundary.2.heap = caller.heap := by decide

/-- Inside a larger allocation, the same bug silently writes outside the
logical buffer. Physical allocation bounds alone would miss this contract bug. -/
theorem escaped_success : escaped.1 = .ok (.scalar (.bool true)) := rfl
theorem escaped_changes_neighbor :
    load caller (whole.pointer 2) = .ok (number 30) ∧
    load escaped.2 (whole.pointer 2) = .ok (number 99) := ⟨rfl, rfl⟩
theorem escaped_not_framed : ¬ HeapFrame middle caller escaped.2 := by
  intro framed
  have unchanged := framed.outside 8 (Or.inr (by decide))
  change (Except.ok (number 99) : Except Fault Value) = .ok (number 30) at unchanged
  cases unchanged

/-- The repaired capture rejects both boundary inputs and preserves the heap. -/
theorem repaired_boundaries :
    (V2.Generated.fn_replace.run (arguments whole 3 99) caller).1 = .ok (.scalar (.bool false)) ∧
    (V2.Generated.fn_replace.run (arguments middle 1 99) caller).2.heap = caller.heap := ⟨rfl, rfl⟩

namespace FaultOrder

/-! A hand-composed sequence of AIR stores on the same caller buffer. The
middle store can target the same one-past index as `boundary` or a valid word. -/

private def storeWord (index : Nat) (value : BitVec 32) : Prim :=
  .store (.constant (whole.pointer index)) (.constant (number value))

private def remainingWrites (middleIndex : Nat) : Code :=
  .bind 1 (.scalar .unit) (storeWord middleIndex 55)
    (.bind 2 (.scalar .unit) (storeWord 1 77) (.ret (.constant (.scalar .unit))))

private def writeSequence (middleIndex : Nat) : Program :=
  ⟨[], .scalar .unit, .bind 0 (.scalar .unit) (storeWord 0 99) (remainingWrites middleIndex)⟩

private abbrev emptyEnv : MemoryAir.Env := fun _ => none

private def afterFirstWrite : State := (semantics.evalPrim (storeWord 0 99) [] emptyEnv caller).2

private theorem fault_outcome :
    (writeSequence 3).body.eval semantics [] emptyEnv caller = .fault .memoryValidity afterFirstWrite := by
  have reached : Control.Machine.Steps semantics []
      (.suspended ⟨(writeSequence 3).body.enableLoops, emptyEnv, caller, []⟩)
      (.suspended ⟨(remainingWrites 3).enableLoops, emptyEnv.set 0 (.scalar .unit), afterFirstWrite, []⟩) := by
    exact Control.Machine.Steps.bind_ok semantics [] rfl rfl (.refl _)
  exact Control.Machine.eval_fault_after_reached_bind semantics [] (writeSequence 3).body
    emptyEnv caller reached rfl

/-- The first store survives the allocation-boundary fault and the scheduled
last store leaves its target at the original value. -/
theorem write_before_fault_survives_and_later_write_is_skipped :
    ∃ after, (writeSequence 3).run [] caller = (.error .memoryValidity, after) ∧
      load after (whole.pointer 0) = .ok (number 99) ∧
      load after (whole.pointer 1) = .ok (number 20) ∧
      load after (whole.pointer 2) = .ok (number 30) := by
  refine ⟨afterFirstWrite, ?_, rfl, rfl, rfl⟩
  have accepted : (writeSequence 3).accepts [] caller = true := rfl
  unfold Program.run
  rw [ite_eq_left accepted, fault_outcome]
  rfl

/-- With the middle store in bounds, the same last instruction writes `77`. -/
theorem later_write_runs_without_fault :
    ((writeSequence 2).run [] caller).1 = .ok (.scalar .unit) ∧
      load ((writeSequence 2).run [] caller).2 (whole.pointer 0) = .ok (number 99) ∧
      load ((writeSequence 2).run [] caller).2 (whole.pointer 1) = .ok (number 77) ∧
      load ((writeSequence 2).run [] caller).2 (whole.pointer 2) = .ok (number 55) :=
  ⟨rfl, rfl, rfl, rfl⟩

end FaultOrder

end Compiler.Tutorial.Buffer.Broken
