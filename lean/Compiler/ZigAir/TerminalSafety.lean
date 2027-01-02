-- SPDX-License-Identifier: Apache-2.0
import Compiler.ZigAir.CapturedAggregateCalls

/-! Opt-in terminal dispatch for authenticated AIR. The authority is supplied
independently of the instruction being interpreted. A missing match means
refusal, never permission to omit a call or an operand. -/
namespace Compiler.ZigAir.TerminalSafety
open Memory AggregateAir Captured
open CapturedCallMachine (Identity readIdentity)

inductive Arguments where
  | empty
  | words (first second : Nat)
  | message (bytes : List UInt8)

structure Site where
  caller : Identity
  index : Nat
  target : Identity
  arguments : Arguments

structure Dispatch where
  private mk ::
  site : Site

private def wordRef (table : List Raw) (index expected : Nat) (arg : Raw) : Option Unit := do
  let .object props := arg | none
  require (props.length == 2 && arg.textAt "kind" == some "instruction" &&
    arg.natAt "index" == some expected && expected < index)
  let item ← table[expected]?
  require (item.natAt "index" == some expected && item.boolAt "payloadVisited" == some true &&
    (item.get "unsupportedPayload").isNone)
  unsignedWord (← item.get "type")

-- The backing array includes the sentinel. The logical slice excludes it.
private def checkMessage (raw : Raw) (bytes : List UInt8) : Option Unit := do
  let .object props := raw | none
  require (props.length == 5 && raw.textAt "kind" == some "terminatedByteSlice" &&
    !bytes.isEmpty && bytes.length ≤ 256 && raw.natAt "length" == some bytes.length &&
    (← typeOf 17 (← raw.get "type")) == StaticByteSlice.type)
  require ((← (← raw.listAt "bytes").mapM Raw.natural) == bytes.map UInt8.toNat)
  let origin@(.object entries) ← raw.get "origin" | none
  require (entries.length == 4 && origin.textAt "kind" == some "unnamedConstant" &&
    origin.natAt "byteOffset" == some 0)
  let array@(.object keys) ← origin.get "objectType" | none
  let pointer ← origin.get "pointerType"
  require (keys.length == 5 && array.textAt "kind" == some "array" &&
    array.natAt "length" == some bytes.length && (← typeOf 17 (← array.get "child")) == StaticByteSlice.byte &&
    Raw.equal 32 (← pointer.get "child") array)
  let sentinel ← array.get "sentinel"
  let .constant (.scalar (.int false 8 0)) ← Captured.reference sentinel | none
  let plain ← (← array.replace "sentinel" .null).replace "length" (.number (bytes.length + 1))
  require ((← typeOf 17 (← pointer.replace "child" plain)) ==
    .pointer false false (.array (bytes.length + 1) StaticByteSlice.byte))

def decode (site : Site) (caller target : Raw) : Option Dispatch := do
  require ((← readIdentity caller) == site.caller && (← readIdentity target) == site.target)
  let table ← caller.listAt "instructions"
  let inst ← table[site.index]?
  require (inst.natAt "index" == some site.index && inst.textAt "tag" == some "call" &&
    inst.boolAt "payloadVisited" == some true && (inst.get "unsupportedPayload").isNone)
  let callee ← inst.get "callee"
  require (callee.textAt "kind" == some "function" &&
    (← readIdentity (← callee.get "identity")) == site.target)
  let sig@(.object keys) ← target.get "signature" | none
  let result := Raw.object [("kind", .string "noreturn")]
  require (keys.length == 6 && sig.boolAt "varArgs" == some false &&
    sig.boolAt "genericInstance" == some false && sig.natAt "noaliasBits" == some 0 &&
    Raw.equal 4 (← sig.get "callingConvention") (.object [("auto", .object [])]) &&
    Raw.equal 4 result (← inst.get "type") && Raw.equal 4 result (← sig.get "returnType"))
  match site.arguments, ← sig.listAt "parameters", ← inst.listAt "arguments" with
  | .empty, [], [] => pure ()
  | .words first second, [a,b], [x,y] =>
    unsignedWord a
    unsignedWord b
    wordRef table site.index first x
    wordRef table site.index second y
  | .message bytes, [a,b], [x,y] =>
    require (Raw.equal 32 a (← x.get "type") && Raw.equal 32 b (← y.get "type"))
    checkMessage x bytes
    let .constant (.optionalScalar (.int false 64) none) ← Captured.reference y | none
  | _, _, _ => none
  pure ⟨site⟩

private def readWord (env : Env) (index : Nat) : Except Fault Unit := do
  let .value (.scalar (.int false 64 _)) ← (Ref.local index).eval env | throw .malformed
  pure ()

def operands (dispatch : Dispatch) (env : Env) (state : State) : Except Fault Unit := do
  match dispatch.site.arguments with
  | .empty => pure ()
  | .words first second =>
    readWord env first
    readWord env second
  | .message bytes =>
    -- Resolve the whole immutable object before dispatch. The other
    -- argument is the checked null constant and needs no register read.
    let literal : StaticByteSlice.Literal := ⟨bytes ++ [0]⟩
    let _ ← literal.resolve state
    pure ()

abbrev Op := Sum AggregateCallClosure.Prim Dispatch
abbrev Code := Control.Code Ty Op Ref
abbrev Result := Control.Outcome Register Fault State

def semantics (targets : Array AggregateCallClosure.Runner) :
    Control.Semantics Ty Op Ref Register Fault State :=
  let base := AggregateCallClosure.semantics targets
  { hasType := base.hasType, truth := base.truth, evalRef := base.evalRef,
    malformed := base.malformed
    evalPrim := fun op args env state => match op with
      | .inl ordinary => base.evalPrim ordinary args env state
      | .inr dispatch =>
        match operands dispatch env state with
        | .error fault => (.error fault, state)
        | .ok () => (.error (.scalar .safetyPanic), state) }

-- This bit is a projection of a terminal fault. Other faults remain errors.
def safetyFailure : Result → Bool
  | .fault (.scalar .safetyPanic) _ => true
  | _ => false

def atDispatch (d : Dispatch) (next : Code) : Code :=
  .bind d.site.index (.scalar .unit) (.inr d) next

theorem stops (targets args env state) (d : Dispatch) (next : Code)
    (ready : operands d env state = .ok ()) :
    (atDispatch d next).eval (semantics targets) args env state =
      .fault (.scalar .safetyPanic) state := by
  simp only [atDispatch, Control.Code.eval, semantics, ready]

theorem failureBit (targets args env state) (d : Dispatch) (next : Code)
    (ready : operands d env state = .ok ()) :
    safetyFailure ((atDispatch d next).eval (semantics targets) args env state) = true := by
  rw [stops _ _ _ _ _ _ ready]
  rfl

theorem earlierFailure (targets args env state) (d : Dispatch) (next : Code) (f : Fault)
    (failed : operands d env state = .error f) :
    (atDispatch d next).eval (semantics targets) args env state = .fault f state := by
  simp only [atDispatch, Control.Code.eval, semantics, failed]

end Compiler.ZigAir.TerminalSafety
