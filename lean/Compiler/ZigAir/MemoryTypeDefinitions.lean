/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.Scalar
import Compiler.ZigAir.Target

namespace Compiler.ZigAir.Memory

def addressLimit : Nat := 2 ^ 64

theorem addressLimit_target : addressLimit = 2 ^ Target.pointerBits := rfl

structure Layout where
  bytes : Nat
  alignment : Nat
  deriving DecidableEq, Repr

structure TaggedLayout where
  abi : Layout
  tag : Scalar.EnumDecl
  tagOffset : Nat
  payloadOffset : Nat
  payloadBytes : Nat
  deriving DecidableEq, Repr

inductive ErrorValueKind where
  | tag
  | result
  | globalTag
  deriving DecidableEq, Repr

mutual
/-- The closed field vocabulary of native Expression descriptors and their
representative-list headers. Pointer and record-slice targets retain their
captured nominal identity; a checked view resolves a complete record's fields.
It is immutable type metadata, not another allocation/value representation. -/
inductive Field where
  | scalar (type : Scalar.Ty)
  | pointer (writable : Bool) (identity : String) (layout : Layout)
  | slice (writable : Bool) (child : Scalar.Ty)
  | recordSlice (writable : Bool) (identity : String) (layout : Layout)
  /-- A complete immutable declared subobject. Direct whole-object heap loads/stores remain unsupported. -/
  | object (child : Ty)
  deriving Repr

inductive Ty where
  | scalar (type : Scalar.Ty)
  /-- Concrete error sets can occupy a typed leaf on the captured target.
  Global tags and void error unions stay register-only. No numeric error
  discriminant is inferred from the declaration order. -/
  | errorValue (kind : ErrorValueKind) (allowed : List String)
  /-- By-value named errors with a scalar success payload and no ABI layout. -/
  | errorScalar (child : Scalar.Ty) (allowed : List String)
  /-- Atomic typed optional scalar. Its captured extent gives no rule for
  projecting payload/discriminator bytes; only admitted children have layouts. -/
  | optionalScalar (child : Scalar.Ty)
  /-- A captured concrete error union with an aggregate success payload.
  The active variant is atomic in the typed heap. -/
  | errorObject (child : Ty) (allowed : List String) (layout : Layout)
  /-- A captured optional slice/record. The complete child declaration and
  optional extent are metadata; no payload/discriminator byte view is admitted. -/
  | optionalObject (child : Ty) (layout : Layout)
  | pointer (writable many : Bool) (child : Ty)
  | slice (writable : Bool) (child : Ty)
  | array (length : Nat) (child : Ty)
  /-- Nominal allocation metadata only. Field loads/stores are unsupported;
  clients must bind the identity and extent to a captured native layout. -/
  | record (identity : String) (layout : Layout)
  /-- A captured struct with complete scalar/pointer/slice fields in increasing
  byte-offset order. Field objects may be nested; direct whole-struct heap reads stay unsupported.
  Complete subobjects refine typed leaves in the existing heap, not a second object store. -/
  | aggregate (identity : String) (layout : Layout) (fields : List (Nat × Field))
  /-- Atomic storage for a tagged union. Alternatives are keyed by the captured
  numeric discriminator. Their payloads overlap in the native layout. -/
  | taggedUnion (identity : String) (layout : TaggedLayout) (alternatives : List (Nat × Field))
  deriving Repr
end


end Compiler.ZigAir.Memory
