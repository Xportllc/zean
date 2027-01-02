-- SPDX-License-Identifier: Apache-2.0
import Compiler.ZigAir.AggregateAir
import Compiler.ZigAir.StaticByteSlice

namespace Compiler.ZigAir.TerminalSafety
open Memory AggregateAir

inductive Arguments where
  | empty
  | words (first second : Nat)
  | message (bytes : List UInt8)
  deriving DecidableEq, Repr

private def readWord (env : Env) (index : Nat) : Except Fault Unit := do
  let .value (.scalar (.int false 64 _)) ← (Ref.local index).eval env | throw .malformed
  pure ()

def Arguments.check (args : Arguments) (env : Env) (state : State) : Except Fault Unit := do
  match args with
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

def Arguments.eval (args : Arguments) (env : Env) (state : State) :
    Except Fault Register × State :=
  match args.check env state with
  | .error fault => (.error fault, state)
  | .ok () => (.error (.scalar .safetyPanic), state)

end Compiler.ZigAir.TerminalSafety
