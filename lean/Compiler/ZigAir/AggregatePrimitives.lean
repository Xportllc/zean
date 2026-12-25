/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.OptionalRecordAir
import Compiler.ZigAir.StaticEmptySlice
import Compiler.ZigAir.MemoryByteSlice

namespace Compiler.ZigAir.AggregatePrimitives
open Memory AggregateAir

def byteArrayCells (bytes : List UInt8) : Cells :=
  ByteSlice.cellsFrom (bytes.map UInt8.toBitVec) 0

/-- An AIR store of a fully initialized byte array replaces one declared
subobject atomically. The byte count comes from the typed literal and must
match the destination exactly. -/
def storeByteArray (state : State) (pointer : Value) (bytes : List UInt8) : Except Fault State := do
  let .pointer (.pointer writable false (.array length (.scalar (.int false 8)))) address := pointer
    | .error .malformed
  if !writable then throw .readOnly
  if length != bytes.length || length == 0 || length > 256 then throw .malformed
  let allocation ← access state address ⟨length, 1⟩ true
  if !acceptsView allocation.type address.offset (.array length ByteRange.byte) then throw .unsupported
  let cells := replaceSubobjectCells allocation.cells (byteArrayCells bytes) address.offset length
  if !cells.valid allocation.type then throw .malformed
  pure { state with heap := state.heap.replace address.allocation { allocation with cells } }

def checkedArithmetic (op : Scalar.Arithmetic) (signed : Bool) (width : Nat)
    (left right : Int) : Int × Bool :=
  let number := op.eval left right
  (Scalar.normalize signed width number, !(Scalar.Ty.int signed width).contains number)

theorem checkedArithmetic_flag (op : Scalar.Arithmetic) (signed : Bool) (width : Nat)
    (left right : Int) :
    (checkedArithmetic op signed width left right).2 = false ↔
      (Scalar.Ty.int signed width).lower ≤ op.eval left right ∧
        op.eval left right < (Scalar.Ty.int signed width).upper := by
  simp [checkedArithmetic, Scalar.Ty.contains]

theorem checkedArithmetic_value_in_range (op : Scalar.Arithmetic) (signed : Bool) (width : Nat)
    (left right : Int) (positive : 0 < width) :
    (Scalar.Ty.int signed width).contains (checkedArithmetic op signed width left right).1 =
      true := by
  apply decide_eq_true
  let number := op.eval left right
  have powerPositive : (0 : Int) < 2 ^ width := Int.pow_pos (by decide)
  have lower := Int.emod_nonneg number (b := (2 : Int) ^ width) (by omega)
  have upper := Int.emod_lt_of_pos number powerPositive
  cases signed with
  | false => exact ⟨lower, upper⟩
  | true =>
    cases width with
    | zero => omega
    | succ bits =>
      change -(2 ^ bits) ≤ Scalar.normalize true (bits + 1) number ∧
        Scalar.normalize true (bits + 1) number < 2 ^ bits
      have halfPositive : (0 : Int) < 2 ^ bits := Int.pow_pos (by decide)
      simp only [Scalar.normalize, Nat.add_sub_cancel, Nat.zero_lt_succ, true_and]
      split
      · rename_i large
        have high : 2 ^ bits ≤ number % (2 : Int) ^ (bits + 1) := of_decide_eq_true large
        rw [Int.pow_succ] at high upper ⊢
        omega
      · rename_i small
        have low : ¬ 2 ^ bits ≤ number % (2 : Int) ^ (bits + 1) := by
          intro contrary
          exact small (decide_eq_true contrary)
        omega

def overflow (op : Scalar.Arithmetic) (type : Ty) (left right : Value) :
    Except Fault Register := do
  let .scalar (.int signed width lhs) := left | .error .malformed
  let .scalar (.int rightSigned rightWidth rhs) := right | .error .malformed
  if signed != rightSigned || width != rightWidth then throw .malformed
  let (result, flag) := checkedArithmetic op signed width lhs rhs
  AggregateObject.initRecord type [(0, .value (.scalar (.int signed width result))),
    (width / 8, .value (.scalar (.int false 1 (if flag then 1 else 0))))]

def compareBytes (op : Scalar.Comparison) (left right : List (BitVec 8)) : List Bool :=
  List.zipWith (fun a b => op.eval a.toNat b.toNat) left right

theorem all_equal_lanes (left right : List (BitVec 8)) (sameSize : left.length = right.length) :
    (compareBytes .eq left right).all id = decide (left = right) := by
  induction left generalizing right with
  | nil => cases right <;> simp_all [compareBytes]
  | cons a left ih =>
    cases right with
    | nil => simp at sameSize
    | cons b right =>
      simp only [List.length_cons, Nat.add_right_cancel_iff] at sameSize
      change (decide ((a.toNat : Int) = (b.toNat : Int)) &&
        (compareBytes .eq left right).all id) = decide (a :: left = b :: right)
      rw [ih right sameSize]
      have lane : ((a.toNat : Int) = (b.toNat : Int)) ↔ a = b :=
        Int.ofNat_inj.trans BitVec.toNat_inj
      simp [lane]

def wrapError (type : Ty) (payload : Bool) (input : Register) : Except Fault Register := do
  let .errorObject child allowed layout := type | .error .malformed
  if payload then
    let value ← AggregateObject.toObject child input true
    pure (.value (.errorObject child allowed layout none (some value)))
  else
    let .value (.errorValue .tag _ (some name)) := input | .error .malformed
    if !allowed.contains name then throw .malformed
    pure (.value (.errorObject child allowed layout (some name) none))

def testError (success : Bool) (value : Value) : Except Fault Register := do
  let .errorObject _ _ _ error _ := value | .error .malformed
  pure (.value (.scalar (.bool (error.isNone == success))))

def unwrapError (payload : Bool) (value : Value) : Except Fault Register := do
  let .errorObject child allowed _ error object := value | .error .malformed
  if payload then
    let some selected := object | .error (.scalar .illegalBehavior)
    pure (AggregateObject.fromObject child selected)
  else
    let some name := error | .error (.scalar .illegalBehavior)
    pure (.value (.errorValue .tag allowed (some name)))

def errorPayload (value : Value) : Except Fault Register := unwrapError true value

def successPointer (state : State) (owner : Value) : Except Fault Register := do
  let .pointer (.pointer _ false (.errorObject child _ _)) _ := owner | .error .malformed
  let _ ← errorPayload (← Memory.load state owner)
  if (objectPayloadPointerType owner child 0).isNone then throw .malformed
  pure (.objectPayloadPointer owner child 0)

def initSuccessPointer (state : State) (owner : Value) : Except Fault (Register × State) := do
  let .pointer (.pointer true false (.errorObject child@(.aggregate ..) allowed abi)) _ := owner
    | .error .readOnly
  let after ← Memory.store state owner (.errorObject child allowed abi none (some .uninitialized))
  pure (.objectPayloadPointer owner child 0, after)

def loadPayload (state : State) (owner : Value) (selected : Ty) (offset : Nat) :
    Except Fault Register :=
  let read := match owner.type with
    | .pointer _ false (.errorObject ..) => errorPayload
    | _ => OptionalRecordAir.payload
  OptionalRecordAir.loadPayloadWith read state owner selected offset

def storePayload (state : State) (owner : Value) (selected : Ty) (offset : Nat)
    (value : Register) : Except Fault State :=
  match owner with
  | .pointer (.pointer true false (.errorObject child allowed abi)) _ => do
    let contents ← OptionalRecordAir.updatePayloadWith errorPayload state owner selected offset value
    Memory.store state owner (.errorObject child allowed abi none (some contents))
  | _ => OptionalRecordAir.storePayload state owner selected offset value

/-- The capture target is little-endian. The source contributes exactly four bytes. -/
def bytesToU32 (bytes : List (BitVec 8)) : Except Fault Register := do
  let [first, second, third, fourth] := bytes | .error .malformed
  let value := first.toNat + 256 * second.toNat + 65536 * third.toNat + 16777216 * fourth.toNat
  pure (.value (.scalar (.int false 32 value)))

/-- A single integer spanning a packed record is its entire value. Compare
that initialized integer independently of the register's cell representation. -/
def comparePackedWord (equal : Bool) (owner : Ty) (left right : Register) :
    Except Fault Register := do
  let .aggregate _ abi [(0, .scalar (.int _ width))] := owner | throw .malformed
  if width != 8 * abi.bytes || !left.hasType owner || !right.hasType owner then throw .malformed
  let .aggregate _ lhs := left | throw .malformed
  let .aggregate _ rhs := right | throw .malformed
  let some x := lhs.lookup 0 | throw .uninitialized
  let some y := rhs.lookup 0 | throw .uninitialized
  pure (.value (.scalar (.bool ((x == y) == equal))))

/-- Compare the addresses of admitted many-item pointers to the same element
type. A zero-width access admits one-past pointers without reading a cell. -/
def compareManyPointers (equal : Bool) (child : Ty) (state : State) (left right : Value) :
    Except Fault Register := do
  let .pointer (.pointer _ true leftChild) lhs := left | .error .malformed
  let .pointer (.pointer _ true rightChild) rhs := right | .error .malformed
  if leftChild ≠ child ∨ rightChild ≠ child then throw .malformed
  let some layout := child.layout | .error .unsupported
  let leftAllocation ← access state lhs ⟨0, layout.alignment⟩ false
  let rightAllocation ← access state rhs ⟨0, layout.alignment⟩ false
  if leftAllocation.type == StaticEmptySlice.storageType ||
      rightAllocation.type == StaticEmptySlice.storageType then throw .unsupported
  let same := leftAllocation.base + lhs.offset == rightAllocation.base + rhs.offset
  pure (.value (.scalar (.bool (same == equal))))

/-- Read a many-item pointer's modeled address as a u64. An address integer
carries no pointer provenance and is never used to reconstruct a pointer. -/
def manyPointerAddress (child : Ty) (state : State) (value : Value) : Except Fault Register := do
  let .pointer (.pointer _ true actual) address := value | .error .malformed
  if actual ≠ child then throw .malformed
  let some layout := child.layout | .error .unsupported
  let allocation ← access state address ⟨0, layout.alignment⟩ false
  if allocation.type == StaticEmptySlice.storageType then throw .unsupported
  pure (.value (.scalar (.int false 64 (allocation.base + address.offset))))

/-- The byte comparison used by the captured equality helper. -/
def compareBytePointers (equal : Bool) (state : State) (left right : Value) : Except Fault Register :=
  compareManyPointers equal (.scalar (.int false 8)) state left right

def wordArrayElement (words : List (BitVec 64)) (index : Nat) : Except Fault Register :=
  match words[index]? with
  | none => .error (.scalar .illegalBehavior)
  | some word => .ok (.value (.scalar (.int false 64 word.toNat)))

theorem wordArrayElement_at (words : List (BitVec 64)) (index : Nat)
    (inside : index < words.length) :
    wordArrayElement words index =
      .ok (.value (.scalar (.int false 64 (words[index]'inside).toNat))) := by
  simp [wordArrayElement, List.getElem?_eq_getElem inside]

end Compiler.ZigAir.AggregatePrimitives
