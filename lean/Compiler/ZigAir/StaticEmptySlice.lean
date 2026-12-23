/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.MemoryStackFrame

namespace Compiler.ZigAir.StaticEmptySlice
open Memory

abbrev byte : Ty := .scalar (.int false 8)
abbrev type : Ty := .slice false byte

/-- The capture identifies anonymous zero-sized storage but does not identify
its address. A dedicated zero-byte object supports storing the slice and
reading its length. Address comparisons against this object are unsupported. -/
def storageType : Ty := .record "zean.capture.anonymousEmptyByteStorage" ⟨0, 1⟩

def allocation (base : Nat) : Allocation := ⟨base, storageType, [], false, false⟩

def resolve (state : State) : Except Fault Value := do
  let [(id, _)] := state.heap.filter (fun (_, cell) =>
    cell.type == storageType && !cell.writable && !cell.stack && cell.cells.isEmpty)
    | .error .memoryValidity
  let _ ← Memory.access state ⟨id, 0⟩ ⟨0, 1⟩ false
  pure (.slice type ⟨id, 0⟩ 0)

/-- Retiring a callee's local allocations cannot change the caller's
binding of the anonymous empty object. -/
theorem resolve_after_cleanup (frame : StackFrame before after) :
    resolve (Memory.cleanup before.nextId after) = resolve before := by
  simp only [resolve, Memory.access, frame.cleanup_heap]

end Compiler.ZigAir.StaticEmptySlice
