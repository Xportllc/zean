/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.MemoryTypeEquality

namespace Compiler.ZigAir.Memory

structure Address where
  allocation : Nat
  offset : Nat := 0
  deriving DecidableEq, Repr

mutual
inductive Value where
  | scalar (value : Scalar.Value)
  | errorValue (kind : ErrorValueKind) (allowed : List String) (name : Option String)
  | errorScalar (child : Scalar.Ty) (allowed : List String) (result : Sum String Scalar.Value)
  | optionalScalar (child : Scalar.Ty) (payload : Option Scalar.Value)
  | pointer (type : Ty) (address : Address)
  | slice (type : Ty) (address : Address) (length : Nat)
  | errorObject (child : Ty) (allowed : List String) (layout : Layout) (error : Option String)
      (payload : Option ObjectValue)
  | optionalObject (child : Ty) (layout : Layout) (payload : Option ObjectValue)
  /-- The discriminator can be initialized before its payload. Only the active
  payload is represented. It is never exposed through a byte or pointer cast. -/
  | taggedUnion (identity : String) (layout : TaggedLayout) (alternatives : List (Nat × Field))
      (tag : Nat) (payload : Option ObjectValue)
  deriving Repr

/-- An evaluated aggregate payload. Record entries follow the complete ordered
declaration. An uninitialized entry supplies no storage leaf or pointer identity. -/
inductive ObjectValue where
  | leaf (value : Value)
  | fields (values : List (Nat × ObjectValue))
  | uninitialized
  deriving Repr
end

-- Total structural equality for the nested value vocabulary.
mutual
private def Value.decEq (a b : Value) : Decidable (a = b) :=
  match a, b with
  | .scalar a, .scalar b => decidable_of_iff (a = b) (by simp)
  | .errorValue a0 a1 a2, .errorValue b0 b1 b2 =>
    decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2) (by simp)
  | .errorScalar a0 a1 a2, .errorScalar b0 b1 b2 =>
    decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2) (by simp)
  | .optionalScalar a0 a1, .optionalScalar b0 b1 => decidable_of_iff (a0 = b0 ∧ a1 = b1) (by simp)
  | .pointer a0 a1, .pointer b0 b1 => decidable_of_iff (a0 = b0 ∧ a1 = b1) (by simp)
  | .slice a0 a1 a2, .slice b0 b1 b2 => decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2) (by simp)
  | .errorObject a0 a1 a2 a3 a4, .errorObject b0 b1 b2 b3 b4 =>
    letI : Decidable (a4 = b4) := optionalDecEq a4 b4
    decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2 ∧ a3 = b3 ∧ a4 = b4) (by simp)
  | .errorObject .., .scalar .. | .scalar .., .errorObject ..
  | .errorObject .., .optionalObject .. | .optionalObject .., .errorObject ..
  | .errorObject .., .optionalScalar .. | .optionalScalar .., .errorObject ..
  | .errorObject .., .errorValue .. | .errorValue .., .errorObject ..
  | .errorObject .., .errorScalar .. | .errorScalar .., .errorObject ..
  | .errorObject .., .pointer .. | .pointer .., .errorObject ..
  | .errorObject .., .slice .. | .slice .., .errorObject ..
  | .errorObject .., .taggedUnion .. | .taggedUnion .., .errorObject .. =>
    isFalse (by intro impossible; cases impossible)
  | .optionalObject a0 a1 a2, .optionalObject b0 b1 b2 =>
    letI : Decidable (a2 = b2) := optionalDecEq a2 b2
    decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2) (by simp)
  | .taggedUnion a0 a1 a2 a3 a4, .taggedUnion b0 b1 b2 b3 b4 =>
    letI : Decidable (a4 = b4) := optionalDecEq a4 b4
    decidable_of_iff (a0 = b0 ∧ a1 = b1 ∧ a2 = b2 ∧ a3 = b3 ∧ a4 = b4) (by simp)
  | .taggedUnion .., .scalar .. | .scalar .., .taggedUnion ..
  | .taggedUnion .., .errorValue .. | .errorValue .., .taggedUnion ..
  | .taggedUnion .., .errorScalar .. | .errorScalar .., .taggedUnion ..
  | .taggedUnion .., .optionalScalar .. | .optionalScalar .., .taggedUnion ..
  | .taggedUnion .., .optionalObject .. | .optionalObject .., .taggedUnion ..
  | .taggedUnion .., .pointer .. | .pointer .., .taggedUnion ..
  | .taggedUnion .., .slice .. | .slice .., .taggedUnion .. =>
    isFalse (by intro impossible; cases impossible)
  | .scalar _, .optionalScalar _ _ | .scalar _, .pointer _ _ | .scalar _, .slice _ _ _ | .scalar _, .optionalObject _ _ _
  | .optionalScalar _ _, .scalar _ | .optionalScalar _ _, .pointer _ _ | .optionalScalar _ _, .slice _ _ _
  | .optionalScalar _ _, .optionalObject _ _ _
  | .pointer _ _, .scalar _ | .pointer _ _, .optionalScalar _ _ | .pointer _ _, .slice _ _ _ | .pointer _ _, .optionalObject _ _ _
  | .slice _ _ _, .scalar _ | .slice _ _ _, .optionalScalar _ _ | .slice _ _ _, .pointer _ _ | .slice _ _ _, .optionalObject _ _ _
  | .optionalObject _ _ _, .scalar _ | .optionalObject _ _ _, .optionalScalar _ _
  | .optionalObject _ _ _, .pointer _ _ | .optionalObject _ _ _, .slice _ _ _ => isFalse (by intro h; cases h)
  | .errorValue .., .scalar _ | .scalar _, .errorValue ..
  | .errorValue .., .optionalScalar .. | .optionalScalar .., .errorValue ..
  | .errorValue .., .pointer .. | .pointer .., .errorValue ..
  | .errorValue .., .slice .. | .slice .., .errorValue ..
  | .errorValue .., .optionalObject .. | .optionalObject .., .errorValue .. => isFalse (by intro h; cases h)
  | .errorScalar .., .scalar _ | .scalar _, .errorScalar ..
  | .errorScalar .., .errorValue .. | .errorValue .., .errorScalar ..
  | .errorScalar .., .optionalScalar .. | .optionalScalar .., .errorScalar ..
  | .errorScalar .., .pointer .. | .pointer .., .errorScalar ..
  | .errorScalar .., .slice .. | .slice .., .errorScalar ..
  | .errorScalar .., .optionalObject .. | .optionalObject .., .errorScalar .. => isFalse (by intro h; cases h)
termination_by structural a

private def ObjectValue.decEq (a b : ObjectValue) : Decidable (a = b) :=
  match a, b with
  | .leaf a, .leaf b =>
    letI : Decidable (a = b) := Value.decEq a b
    decidable_of_iff (a = b) (by simp)
  | .fields a, .fields b =>
    letI : Decidable (a = b) := fieldsDecEq a b
    decidable_of_iff (a = b) (by simp)
  | .leaf _, .fields _ | .fields _, .leaf _ => isFalse (by intro h; cases h)
  | .uninitialized, .uninitialized => isTrue rfl
  | .uninitialized, .leaf _ | .leaf _, .uninitialized
  | .uninitialized, .fields _ | .fields _, .uninitialized => isFalse (by intro h; cases h)
termination_by structural a

private def optionalDecEq (a b : Option ObjectValue) : Decidable (a = b) :=
  match a, b with
  | none, none => isTrue rfl
  | none, some _ | some _, none => isFalse (by intro h; cases h)
  | some a, some b =>
    letI : Decidable (a = b) := ObjectValue.decEq a b
    decidable_of_iff (a = b) (by simp)
termination_by structural a

private def fieldsDecEq (a b : List (Nat × ObjectValue)) : Decidable (a = b) :=
  match a, b with
  | [], [] => isTrue rfl
  | [], _ :: _ | _ :: _, [] => isFalse (by intro h; cases h)
  | ha :: ta, hb :: tb =>
    letI : Decidable (ha.2 = hb.2) := ObjectValue.decEq ha.2 hb.2
    letI : Decidable (ta = tb) := fieldsDecEq ta tb
    decidable_of_iff (ha.1 = hb.1 ∧ ha.2 = hb.2 ∧ ta = tb) (by simp [Prod.ext_iff, and_assoc])
termination_by structural a
end

instance : DecidableEq Value := Value.decEq
instance : DecidableEq ObjectValue := ObjectValue.decEq

end Compiler.ZigAir.Memory
