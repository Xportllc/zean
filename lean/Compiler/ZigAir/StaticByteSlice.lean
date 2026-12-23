/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.StaticEmptySlice

namespace Compiler.ZigAir.StaticByteSlice
open Memory

/-- Complete initializer of an anonymous byte array. The capture admits
only slices starting at offset zero and spanning the complete array. -/
structure Literal where
  bytes : List UInt8
  deriving DecidableEq, Repr

abbrev byte := StaticEmptySlice.byte
abbrev type := StaticEmptySlice.type

def Literal.owner (literal : Literal) : Ty :=
  .aggregate ("zean.capture.byteSlice:" ++ String.ofList (literal.bytes.map (Char.ofNat ·.toNat)))
    ⟨literal.bytes.length, 1⟩
    [(0, .object (.array literal.bytes.length byte))]

def Literal.cells (literal : Literal) : Cells :=
  literal.bytes.zipIdx.map fun (value, i) => (i, .scalar (.int false 8 value.toNat))

def Literal.allocation (literal : Literal) (base : Nat) : Allocation :=
  ⟨base, literal.owner, literal.cells, false, false⟩

/-- Resolve the constant against its unique immutable allocation. The capture
describes initialized bytes, while the replay supplies their live address. -/
def Literal.resolve (literal : Literal) (state : State) : Except Fault Value := do
  if literal.bytes.isEmpty then throw .malformed
  let [(id, _)] := state.heap.filter (fun (_, cell) =>
    cell.type == literal.owner && !cell.writable && !cell.stack && cell.cells == literal.cells)
    | .error .memoryValidity
  let _ ← Memory.access state ⟨id, 0⟩ ⟨literal.bytes.length, 1⟩ false
  pure (.slice type ⟨id, 0⟩ literal.bytes.length)

theorem Literal.resolve_after_cleanup (literal : Literal) (frame : StackFrame before after) :
    literal.resolve (Memory.cleanup before.nextId after) = literal.resolve before := by
  simp only [resolve, Memory.access, frame.cleanup_heap]

end Compiler.ZigAir.StaticByteSlice
