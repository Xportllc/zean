/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.Memory

namespace Compiler.ZigAir.StaticRecordTable
open Memory

/-- A captured immutable native symbol and its complete typed initializer.
A replay supplies the corresponding live allocation in its initial heap. -/
structure Table where
  symbol : String
  element : Ty
  length : Nat
  layout : Layout
  cells : Cells
  deriving DecidableEq, Repr

def Table.owner (table : Table) : Ty :=
  .aggregate table.symbol table.layout [(0, .object (.array table.length table.element))]

def Table.allocation (table : Table) (base : Nat) : Allocation :=
  ⟨base, table.owner, table.cells, false, false⟩

def Table.matches (table : Table) (cell : Allocation) : Bool :=
  cell.type == table.owner && !cell.writable && !cell.stack && cell.cells == table.cells

def Table.elementPointer (table : Table) (state : State) (index : Nat) : Except Fault Value :=
  if table.length ≤ index then .error .sourceBounds else do
    let [(id, _)] := state.heap.filter (fun (_, cell) => table.matches cell)
      | .error .memoryValidity
    Memory.elementPointer state (.pointer (.pointer false true table.element) ⟨id, 0⟩) index

theorem Table.out_of_bounds (table : Table) (state : State) (index : Nat)
    (outside : table.length ≤ index) :
    table.elementPointer state index = .error .sourceBounds := by
  simp [elementPointer, outside]

end Compiler.ZigAir.StaticRecordTable
