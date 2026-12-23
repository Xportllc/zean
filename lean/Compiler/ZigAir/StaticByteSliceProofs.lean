/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.StaticByteSlice
import Compiler.ZigAir.MemoryByteArray

namespace Compiler.ZigAir.StaticByteSlice
open Memory

private def entries (bytes : List UInt8) (offset : Nat) : Cells :=
  (bytes.zipIdx offset).map fun (byte, index) => (index, .scalar (.int false 8 byte.toNat))

private theorem entry (bytes : List UInt8) (offset index : Nat) (inside : index < bytes.length) :
    (entries bytes offset).lookup (offset + index) = some (.scalar (.int false 8 bytes[index].toNat)) := by
  induction bytes generalizing offset index with
  | nil => simp at inside
  | cons byte tail ih =>
    cases index with
    | zero => simp [entries, Cells.lookup, List.zipIdx_cons]
    | succ index =>
      have different : offset ≠ offset + 1 + index := by omega
      have next := ih (offset + 1) index (by simpa using inside)
      have aligned : offset + (index + 1) = offset + 1 + index := by omega
      simpa [entries, Cells.lookup, List.zipIdx_cons, different, aligned] using next

private theorem owner_layout (literal : Literal) (positive : 0 < literal.bytes.length) :
    literal.owner.layout = some ⟨literal.bytes.length, 1⟩ := by
  simp [Literal.owner, Ty.layout, Field.layouts, Field.layout, Ty.leafLayout, checkFields, positive]

theorem Literal.resolve_bound (literal : Literal) (state : State) (id base : Nat)
    (valid : state.valid = true) (positive : 0 < literal.bytes.length)
    (installed : state.heap.filter (fun (_, cell) =>
      cell.type == literal.owner && !cell.writable && !cell.stack && cell.cells == literal.cells) =
      [(id, literal.allocation base)]) :
    literal.resolve state = .ok (.slice type ⟨id, 0⟩ literal.bytes.length) := by
  have member : (id, literal.allocation base) ∈ state.heap.filter (fun (_, cell) =>
      cell.type == literal.owner && !cell.writable && !cell.stack && cell.cells == literal.cells) := by
    rw [installed]
    simp
  have found := lookup_of_mem_valid state id (literal.allocation base) valid (List.mem_filter.mp member).1
  have accessed := root_access state id (literal.allocation base) ⟨literal.bytes.length, 1⟩ false valid
    found (owner_layout literal positive) positive (by simp)
  have nonempty : literal.bytes.isEmpty = false := by
    cases bytes : literal.bytes <;> simp [bytes] at positive ⊢
  simp only [Literal.resolve, nonempty, Bool.false_eq_true, ↓reduceIte, installed, bind, Except.bind,
    accessed, pure, Except.pure]

private theorem owner_bytes (literal : Literal) (positive : 0 < literal.bytes.length) :
    ByteArray.DeclaredBytes literal.owner 0 literal.bytes.length := by
  intro index inside
  simp [Literal.owner, acceptsView, leafType, Ty.project, Ty.aggregateValid, Field.projectFields,
    Field.layout, Field.layouts, Field.contains, Ty.layout, Ty.leafLayout, checkFields, ByteArray.byte,
    ScalarBytes.locate, ScalarBytes.locateFields, ScalarBytes.locateField, ScalarBytes.atom, inside, positive,
    Nat.mod_one]

/-- An installed literal supplies its exact bytes, for every caller heap
which retains that immutable allocation. -/
theorem Literal.region (literal : Literal) (state : State) (id base : Nat)
    (positive : 0 < literal.bytes.length)
    (found : state.heap.lookup id = some (literal.allocation base)) :
    ByteArray.Region state ⟨⟨id, 0⟩, literal.bytes.length⟩ false := by
  exact ⟨⟨literal.bytes.length, 1⟩, literal.allocation base, found, owner_layout literal positive,
    by simp, positive, by simp, owner_bytes literal positive⟩

theorem Literal.read_byte (literal : Literal) (state : State) (id base index : Nat)
    (valid : state.valid = true) (inside : index < literal.bytes.length)
    (found : state.heap.lookup id = some (literal.allocation base)) :
    ScalarBytes.readAt state ⟨id, index⟩ =
      .ok (BitVec.ofNat 8 literal.bytes[index].toNat) := by
  let view : ByteArray.View := ⟨⟨id, 0⟩, literal.bytes.length⟩
  have region := literal.region state id base (by omega) found
  obtain ⟨cell, viewed, declared, located, accessed⟩ := region.access valid inside
  have eq : cell = literal.allocation base := by
    have lookup := (access_success_region _ _ _ _ _ accessed).1
    exact Option.some.inj (lookup.symm.trans found)
  subst cell
  have loaded : Memory.load state (view.pointer false false index) =
      .ok (ByteArray.number (BitVec.ofNat 8 literal.bytes[index].toNat)) := by
    have atView : acceptsView literal.owner index ByteArray.byte = true := by
      simpa only [Literal.allocation, ByteArray.View.at, Nat.zero_add] using viewed
    have leaf : leafType literal.owner index = some ByteArray.byte := by
      simpa only [Literal.allocation, ByteArray.View.at, Nat.zero_add] using declared
    have memory : Memory.access state ⟨id, index⟩ ⟨1, 1⟩ false =
        .ok (literal.allocation base) := by
      simpa only [view, ByteArray.View.at, Nat.zero_add] using accessed
    have contents : literal.cells.lookup index =
        some (.scalar (.int false 8 literal.bytes[index].toNat)) := by
      simpa [Literal.cells, entries] using entry literal.bytes 0 index inside
    have fits : literal.bytes[index].toNat < 256 := UInt8.toNat_lt _
    have typed := ByteArray.number_typed (BitVec.ofNat 8 literal.bytes[index].toNat)
    simp only [ByteArray.number, BitVec.toNat_ofNat, Nat.mod_eq_of_lt fits] at typed
    simp only [view, ByteArray.View.pointer, ByteArray.View.at, Nat.zero_add, Memory.load,
      Ty.layout, Ty.leafLayout, memory, bind, Except.bind, readCell, Literal.allocation,
      Cells.read, atView, Bool.not_true, Bool.false_eq_true, ↓reduceIte, Cells.readLeaf,
      leaf, ne_self_iff_false, contents, typed, ByteArray.number,
      BitVec.toNat_ofNat, Nat.mod_eq_of_lt fits]
  simpa only [view, ByteArray.View.at, Nat.zero_add] using region.readByte_of_load valid inside loaded

end Compiler.ZigAir.StaticByteSlice
