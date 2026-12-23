/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.StaticRecordTable
import Compiler.ZigAir.MemoryPointers
import Compiler.ZigAir.MemoryStackFrame

namespace Compiler.ZigAir.StaticRecordTable
open Memory

/-- The loader installs the captured initializer exactly once. Other live
objects may share the element type, including scratch copies of a rule. -/
def Table.Bound (table : Table) (state : State) (id base : Nat) : Prop :=
  state.heap.filter (fun (_, cell) => table.matches cell) = [(id, table.allocation base)]

variable {table : Table} {state before after : State} {id base index : Nat} {shape : Layout}

theorem Table.Bound.lookup (bound : table.Bound state id base) (valid : state.valid = true) :
    state.heap.lookup id = some (table.allocation base) := by
  apply lookup_of_mem_valid state id (table.allocation base) valid
  have member : (id, table.allocation base) ∈ state.heap.filter (fun (_, cell) => table.matches cell) := by
    rw [bound]
    simp
  exact (List.mem_filter.mp member).1

/-- Local allocations, local writes and callee cleanup cannot introduce a
second match for the same read-only native symbol. -/
theorem Table.Bound.stack (bound : table.Bound before id base) (frame : StackFrame before after) :
    table.Bound after id base := by
  obtain ⟨locals, heap, localStack⟩ := frame.extended
  have empty : locals.filter (fun (_, cell) => table.matches cell) = [] := by
    apply List.filter_eq_nil_iff.mpr
    intro entry member
    simp [Table.matches, (localStack entry member).1]
  unfold Table.Bound at *
  rw [heap, List.filter_append, empty, List.nil_append, bound]

private theorem Table.Bound.layout (bound : table.Bound state id base) (valid : state.valid = true) :
    table.owner.layout = some table.layout ∧ 0 < base ∧ base % table.layout.alignment = 0 ∧
      base + table.layout.bytes ≤ state.nextAddress ∧ state.nextAddress ≤ addressLimit := by
  obtain ⟨_, positive, region, shaped, aligned, addressBound, limit⟩ :=
    valid_lookup state id (table.allocation base) valid (bound.lookup valid)
  have regionEq : region = table.layout := by
    simp only [Table.allocation, Table.owner, Ty.layout] at shaped
    split at shaped
    · exact (Option.some.inj shaped).symm
    · contradiction
  subst region
  exact ⟨shaped, positive, aligned, addressBound, limit⟩

theorem Table.Bound.access (bound : table.Bound state id base) (valid : state.valid = true)
    (offset : Nat) (view : Layout) (inside : offset + view.bytes ≤ table.layout.bytes)
    (atAddress : offset < table.layout.bytes) (aligned : (base + offset) % view.alignment = 0) :
    Memory.access state ⟨id, offset⟩ view false = .ok (table.allocation base) := by
  obtain ⟨shaped, basePositive, _, addressBound, limit⟩ := bound.layout valid
  have checks : ¬(base = 0 ∨ base + table.layout.bytes > addressLimit ∨ base + offset ≥ addressLimit ∨
      offset + view.bytes > table.layout.bytes ∨ (base + offset) % view.alignment ≠ 0) := by omega
  simp only [Memory.access, bound.lookup valid, Table.allocation, shaped, Bool.false_and, Bool.false_eq_true,
    ↓reduceIte, ite_eq_right checks]

theorem Table.Bound.elementPointer (bound : table.Bound state id base)
    (valid : state.valid = true) (inside : index < table.length)
    (elementShape : table.element.layout = some shape) (positive : 0 < shape.bytes)
    (stride : shape.bytes % shape.alignment = 0)
    (extent : table.layout = ⟨table.length * shape.bytes, shape.alignment⟩) :
    table.elementPointer state index =
      .ok (.pointer (.pointer false false table.element) ⟨id, index * shape.bytes⟩) := by
  obtain ⟨_, _, aligned, _, _⟩ := bound.layout valid
  rw [extent] at aligned
  change base % shape.alignment = 0 at aligned
  have endWithin : index * shape.bytes + shape.bytes ≤ table.layout.bytes := by
    rw [extent]
    change _ ≤ table.length * shape.bytes
    rw [← Nat.succ_mul]
    exact Nat.mul_le_mul_right _ (Nat.succ_le_of_lt inside)
  have start := bound.access valid 0 ⟨0, shape.alignment⟩
    (Nat.zero_le _) (by omega) (by simpa using aligned)
  have finish := bound.access valid (index * shape.bytes) shape endWithin (by omega)
    (by simp [Nat.add_mod, Nat.mul_mod, aligned, stride])
  unfold Table.Bound at bound
  rw [Table.elementPointer, ite_eq_right (Nat.not_le_of_lt inside), bound]
  simpa only [Nat.zero_add] using
    elementPointer_of_access state false table.element ⟨id, 0⟩ index shape
      (table.allocation base) elementShape positive start (by simpa only [Nat.zero_add] using finish)

/-- All three memory operations of a table field read succeed whenever the
captured geometry admits the field and the captured initializer supplies it. -/
theorem Table.Bound.loadField (bound : table.Bound state id base) (valid : state.valid = true)
    (inside : index < table.length) (elementShape : table.element.layout = some shape)
    (positive : 0 < shape.bytes) (stride : shape.bytes % shape.alignment = 0)
    (extent : table.layout = ⟨table.length * shape.bytes, shape.alignment⟩)
    (field : Ty) (offset : Nat) (fieldLayout : Layout) (value : Value)
    (declared : fieldType table.element offset = some field)
    (elementView : acceptsView table.owner (index * shape.bytes) table.element = true)
    (fieldShape : field.layout = some fieldLayout) (fieldPositive : 0 < fieldLayout.bytes)
    (fieldFits : offset + fieldLayout.bytes ≤ shape.bytes)
    (fieldAligned : (base + (index * shape.bytes + offset)) % fieldLayout.alignment = 0)
    (initialized : table.cells.read table.owner (index * shape.bytes + offset) field = .ok value) :
    (do
      let entry ← table.elementPointer state index
      let pointer ← Memory.fieldPointer state entry offset
      Memory.load state pointer) = .ok value := by
  obtain ⟨_, _, aligned, _, _⟩ := bound.layout valid
  rw [extent] at aligned
  change base % shape.alignment = 0 at aligned
  have endWithin : index * shape.bytes + shape.bytes ≤ table.layout.bytes := by
    rw [extent]
    change _ ≤ table.length * shape.bytes
    rw [← Nat.succ_mul]
    exact Nat.mul_le_mul_right _ (Nat.succ_le_of_lt inside)
  have pointer := Table.Bound.elementPointer bound valid inside elementShape positive stride extent
  have entry := bound.access valid (index * shape.bytes) shape endWithin (by omega)
    (by simp [Nat.add_mod, Nat.mul_mod, aligned, stride])
  have member := bound.access valid (index * shape.bytes + offset) fieldLayout
    (by omega) (by omega) fieldAligned
  simp only [pointer, bind, Except.bind, Memory.fieldPointer, elementShape, entry, Table.allocation,
    elementView, Bool.not_true, Bool.false_eq_true, ↓reduceIte, declared, Memory.load, fieldShape, member,
    readCell, initialized]

end Compiler.ZigAir.StaticRecordTable
