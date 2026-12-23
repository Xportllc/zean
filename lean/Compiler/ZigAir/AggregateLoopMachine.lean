/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateCallClosure
import Compiler.ZigAir.Machine

/-! Execute a linked aggregate closure with AIR loops. Each step consumes one
control transition, including call and return. Suspension keeps the full
continuation stack and the current heap, including live callee storage. -/
namespace Compiler.ZigAir.AggregateLoopMachine
open Memory AggregateAir AggregateCallClosure

abbrev Cursor := Control.Machine.Config Ty AggregateCallClosure.Prim Ref Register State
abbrev Program := Array (Function true)

structure Activation where
  function : Nat
  returnType : Ty
  stackMark : Nat
  arguments : List Register
  cursor : Cursor

structure Caller where
  activation : Activation
  destination : Nat
  expected : Ty

structure Config where
  active : Activation
  callers : List Caller

inductive Execution where
  | running (config : Config)
  | finished (result : Except Fault Register) (state : State)

def Execution.state : Execution → State
  | .running config => config.active.cursor.state
  | .finished _ state => state

private def enter (body : Function true) (id : Nat) (args : List Register) (state : State) :
    Activation :=
  ⟨id, body.returnType, state.nextId, args, ⟨body.body, fun _ => none, state, []⟩⟩

def start (program : Program) (root : Nat) (args : List Register) (state : State) : Execution :=
  match program[root]? with
  | none => .finished (.error .unsupported) state
  | some body => if body.accepts args state then .running ⟨enter body root args state, []⟩
    else .finished (.error .malformed) state

private def unwind (state : State) (fault : Fault) (callers : List Caller) : Execution :=
  .finished (.error fault)
    (callers.foldl (fun current caller => cleanup caller.activation.stackMark current) state)

private def finish (config : Config) (outcome : Control.Outcome Register Fault State) : Execution :=
  let state := cleanup config.active.stackMark outcome.state
  match outcome with
  | .fault fault _ => unwind state fault config.callers
  | .jumped .. => unwind state .malformed config.callers
  | .returned result _ =>
    if !result.hasType config.active.returnType then unwind state .malformed config.callers
    else match config.callers with
    | [] => .finished (.ok result) state
    | caller :: rest =>
      if !result.hasType caller.expected then unwind state .malformed config.callers
      else
        let cursor := caller.activation.cursor
        .running ⟨{ caller.activation with cursor :=
          { cursor with env := cursor.env.set caller.destination result, state := state } }, rest⟩

private def invoke (program : Program) (config : Config) (destination : Nat) (expected : Ty)
    (target : Nat) (operands : Except Fault (List Register)) (next : Code true) : Execution :=
  let current := config.active
  let cursor := current.cursor
  let resolved : Except Fault Activation := do
    let args ← operands
    if target ≥ current.function then throw .unsupported
    let some body := program[target]? | .error .unsupported
    if !body.accepts args cursor.state then throw .malformed
    pure (enter body target args cursor.state)
  match resolved with
  | .error fault => finish config (.fault fault cursor.state)
  | .ok callee =>
    let caller := { current with cursor := { cursor with code := next } }
    .running ⟨callee, ⟨caller, destination, expected⟩ :: config.callers⟩

def step (program : Program) (config : Config) : Execution :=
  let current := config.active
  let cursor := current.cursor
  match cursor.code with
  | .bind destination expected (.invoke target references) next =>
    invoke program config destination expected target (references.mapM (·.eval cursor.env)) next
  | .bind destination expected (.invokeWithConstants target arguments) next =>
    invoke program config destination expected target
      (arguments.mapM (evalArgument cursor.env cursor.state)) next
  | _ =>
    match Control.Machine.step (semantics #[]) current.arguments cursor with
    | .finished outcome => finish config outcome
    | .suspended next => .running { config with active := { current with cursor := next } }

def advance (program : Program) : Nat → Execution → Execution
  | 0, execution => execution
  | _ + 1, done@(.finished ..) => done
  | fuel + 1, .running config => advance program fuel (step program config)

/-- A checked primitive advances the original machine and records the reached
heap. Local binds do not consult the call table. -/
theorem step_local_ok (program : Program) (config : Config) (id : Nat) (type : Ty)
    (operation : AggregateCall.Prim) (next : Code true) (value : Register) (after : State)
    (atBind : config.active.cursor.code = .bind id type (.local operation) next)
    (executed : (Prim.local operation).eval #[] config.active.arguments
      config.active.cursor.env config.active.cursor.state = (.ok value, after))
    (typed : value.hasType type = true) :
    step program config = .running { config with active := { config.active with
      cursor := { config.active.cursor with
        code := next, env := config.active.cursor.env.set id value, state := after } } } := by
  simp only [step, atBind, Control.Machine.step, AggregateCallClosure.semantics, AggregateCall.semantics,
    executed, typed, ↓reduceIte]

theorem step_local_fault_at_root (program : Program) (config : Config) (id : Nat)
    (type : Ty) (operation : AggregateCall.Prim) (next : Code true) (fault : Fault) (after : State)
    (atBind : config.active.cursor.code = .bind id type (.local operation) next)
    (executed : (Prim.local operation).eval #[] config.active.arguments
      config.active.cursor.env config.active.cursor.state = (.error fault, after))
    (root : config.callers = []) :
    step program config = .finished (.error fault) (cleanup config.active.stackMark after) := by
  simp only [step, atBind, Control.Machine.step, AggregateCallClosure.semantics,
    executed, finish, Control.Outcome.state, unwind, root, List.foldl_nil]

inductive Steps (program : Program) : Execution → Execution → Prop where
  | refl (execution : Execution) : Steps program execution execution
  | more (config : Config) : Steps program (step program config) after →
      Steps program (.running config) after

theorem advance_steps (program : Program) (fuel : Nat) (execution : Execution) :
    Steps program execution (advance program fuel execution) := by
  induction fuel generalizing execution with
  | zero => exact .refl _
  | succ fuel ih =>
    cases execution with
    | finished => exact .refl _
    | running config => exact .more config (ih (step program config))

theorem advance_add (program : Program) (first second : Nat) (execution : Execution) :
    advance program (first + second) execution =
      advance program second (advance program first execution) := by
  induction first generalizing execution with
  | zero => simp [advance]
  | succ first ih =>
    rw [Nat.succ_add]
    cases execution with
    | finished result state => cases second <;> rfl
    | running config =>
      simpa only [advance] using ih (step program config)

end Compiler.ZigAir.AggregateLoopMachine
