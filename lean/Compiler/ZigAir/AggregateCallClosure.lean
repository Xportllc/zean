/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.TerminalOperands
import Compiler.ZigAir.StaticRecordTable
import Compiler.ZigAir.StaticByteSlice
import Compiler.ZigAir.AggregatePrimitives
import Compiler.ZigAir.ContextSlot
import Compiler.ZigAir.FrameSlotRead
import Compiler.ZigAir.AggregateCall
import Compiler.ZigAir.TaggedUnion
import Compiler.ZigAir.OptionalRecordAir

/-! Acyclic aggregate helpers execute against the caller's heap. Linking a
function captures only the already linked declarations. The ordinary finite
interpreter retains the call's reached effects and cleans its local storage. -/

namespace Compiler.ZigAir.AggregateCallClosure
open Memory AggregateAir

abbrev CallArgument := Sum Ref StaticByteSlice.Literal

def evalArgument (env : Env) (state : State) : CallArgument → Except Fault Register
  | .inl ref => ref.eval env
  | .inr literal => (literal.resolve state).map Register.value

inductive Prim where
  | terminal (arguments : TerminalSafety.Arguments)
  | local (operation : AggregateCall.Prim)
  | alignedByteArrayArgument (index bytes alignment : Nat)
  | contextSlotCast (image : Ty) (source : Ref)
  | contextSlotField (source : Ref) (offset : Nat)
  | contextSlotLoad (source field : Ref) (offset : Nat)
  | contextSlotStore (source field : Ref) (offset : Nat) (value : Sum Ref (List UInt8))
  | storeByteArrayLiteral (destination : Ref) (bytes : List UInt8)
  | frameSlotStore (source field : Ref) (offset : Nat) (value : Sum Ref (List UInt8))
  | frameSlotReadCast (frame : Ty) (source : Ref)
  | frameSlotReadField (source : Ref) (offset : Nat)
  | frameSlotReadLoad (source field : Ref) (offset : Nat)
  | frameSlotSnapshot (source : Ref)
  | returnSlotAlias (slot : Nat)
  | invoke (target : Nat) (arguments : List Ref)
  | invokeWithConstants (target : Nat) (arguments : List CallArgument)
  | unionInit (type : Ty) (tag : Nat) (payload : Ref)
  | getUnionTag (value : Ref)
  | unionField (value : Ref) (tag : Nat)
  | setNestedUnionTag (pointer tag : Ref)
  | nestedUnionFieldPointer (owner : Ref) (tag : Nat)
  | setUnionTag (pointer tag : Ref)
  | unionFieldPointer (owner : Ref) (tag : Nat)
  | wrapOptionalRecord (type : Ty) (payload : Ref)
  | optionalRecordPayload (value : Ref)
  | optionalRecordPresent (nonNull throughPointer : Bool) (operand : Ref)
  | optionalRecordPayloadPointer (owner : Ref)
  | setOptionalRecordPayloadPointer (owner : Ref)
  | recordInit (type : Ty) (fields : List (Nat × Ref))
  | staticEmptySlice
  | staticElementPointer (table : StaticRecordTable.Table) (index : Ref)
  | literalElementPointer (literal : StaticByteSlice.Literal) (index : Ref)
  | checkedEnum (decl : Scalar.EnumDecl) (operand : Ref)
  | enumToUnsigned (decl : Scalar.EnumDecl) (operand : Ref)
  | complementU32 (operand : Ref)
  | complementU64 (operand : Ref)
  | widenErrorTag (operand : Ref)
  | bytesToU32 (operand : Ref)
  | compareBytePointers (equal : Bool) (left right : Ref)
  | compareManyPointers (equal : Bool) (child : Ty) (left right : Ref)
  | manyPointerAddress (child : Ty) (source : Ref)
  | comparePackedWord (equal : Bool) (owner : Ty) (left right : Ref)
  | wordArrayInit (elements : List Ref)
  | wordArrayElement (array index : Ref)
  | recordField (operand : Ref) (offset : Nat) (type : Ty)
  | overflow (op : Scalar.Arithmetic) (type : Ty) (left right : Ref)
  | asByteVector (operand : Ref)
  | compareByteVectors (op : Scalar.Comparison) (left right : Ref)
  | reduceMask (allLanes : Bool) (operand : Ref)
  | wrapAggregateError (type : Ty) (payload : Bool) (operand : Ref)
  | errorPayloadPointer (setSuccess : Bool) (owner : Ref)
  | testErrorPointer (success : Bool) (owner : Ref)
  deriving DecidableEq, Repr

abbrev Code (loops : Bool := false) := Control.Code Ty Prim Ref loops
abbrev Runner := List Register → State → Except Fault Register × State

structure Function (loops : Bool := false) where
  parameters : List Ty
  returnType : Ty
  body : Code loops
  deriving DecidableEq, Repr

private def runTarget (targets : Array Runner) (target : Nat) (operands : Except Fault (List Register))
    (state : State) : Except Fault Register × State :=
  match operands with
  | .error fault => (.error fault, state)
  | .ok operands =>
    match targets[target]? with
    | none => (.error .unsupported, state)
    | some run => run operands state

def Prim.eval (operation : Prim) (targets : Array Runner) (args : List Register)
    (env : Env) (state : State) : Except Fault Register × State :=
  match operation with
  | .terminal arguments => arguments.eval env state
  | .alignedByteArrayArgument index bytes alignment =>
    (do
      let type := Ty.pointer false false (.array bytes StaticByteSlice.byte)
      let some value@(.value (.pointer actual address)) := args[index]? | .error .malformed
      if actual != type || bytes == 0 || ![2, 4, 8, 16].contains alignment then throw .malformed
      let _ ← Memory.access state address ⟨bytes, alignment⟩ false
      pure value, state)
  | .contextSlotCast image source =>
    (source.value env >>= ContextSlot.cast state image, state)
  | .contextSlotField source offset =>
    ((source.value env >>= (ContextSlot.fieldPointer state · offset)).map Register.value, state)
  | .contextSlotLoad source field offset =>
    ((do ContextSlot.load state (← source.value env) (← field.value env) offset), state)
  | .contextSlotStore source field offset operand =>
    let value : Except Fault Register := match operand with
      | .inl ref => ref.eval env
      | .inr bytes => pure (.bytes (bytes.map (BitVec.ofNat 8 ∘ UInt8.toNat)))
    let stored := do
      ContextSlot.store state (← source.value env) (← field.value env) offset (← value)
    match stored with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .frameSlotStore source field offset operand =>
    let value : Except Fault Register := match operand with
      | .inl ref => ref.eval env
      | .inr bytes => pure (.bytes (bytes.map (BitVec.ofNat 8 ∘ UInt8.toNat)))
    let stored := do
      FrameSlotRead.storeField state (← source.value env) (← field.value env) offset (← value)
    match stored with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .frameSlotReadCast frame source =>
    ((source.value env >>= FrameSlotRead.cast state frame).map Register.value, state)
  | .frameSlotReadField source offset =>
    ((source.value env >>= (FrameSlotRead.fieldPointer state · offset)).map Register.value, state)
  | .frameSlotReadLoad source field offset =>
    ((do FrameSlotRead.load state (← source.value env) (← field.value env) offset), state)
  | .frameSlotSnapshot source =>
    (source.value env >>= FrameSlotRead.snapshot state, state)
  | .storeByteArrayLiteral destination bytes =>
    match destination.value env >>= (AggregatePrimitives.storeByteArray state · bytes) with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .returnSlotAlias slot => ((Ref.local slot).eval env, state)
  | .local (.primitive (.load pointer)) =>
    let result := do
      let target ← pointer.eval env
      match target with
      | .objectPayloadPointer owner selected offset =>
        AggregatePrimitives.loadPayload state owner selected offset
      | _ => TaggedUnion.load state target
    (result, state)
  | .local (.primitive (.store pointer value)) =>
    let result := do
      let target ← pointer.eval env
      let payload ← value.eval env
      match target with
      | .objectPayloadPointer owner selected offset =>
        AggregatePrimitives.storePayload state owner selected offset payload
      | _ =>
        match TaggedUnion.store state target payload with
        | .error .unsupported => FrameSlotRead.store state target payload
        | result => result
    match result with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .local (.primitive (.fieldPointer pointer offset)) =>
    let result := do
      let target ← pointer.eval env
      match target with
      | .unionPayloadPointer owner tag =>
        let some (.pointer _ false child) := unionPointerType owner tag | .error .malformed
        TaggedUnion.memberPointer owner tag child 0 offset
      | .unionMemberPointer owner tag selected base =>
        TaggedUnion.memberPointer owner tag selected base offset
      | .nestedUnionPointer owner outer inner selected base =>
        TaggedUnion.nestedField owner outer inner selected base offset
      | _ => OptionalRecordAir.fieldPointer state target offset
    (result, state)
  | .local (.primitive (.memory (.testError success ref))) =>
    match ref.eval (values env) with
    | .ok value@(.errorObject ..) => (AggregatePrimitives.testError success value, state)
    | _ => (AggregateCall.Prim.primitive (.memory (.testError success ref))).eval args env state
  | .local (.primitive (.memory (.unwrapError payload ref))) =>
    match ref.eval (values env) with
    | .ok value@(.errorObject ..) => (AggregatePrimitives.unwrapError payload value, state)
    | _ => (AggregateCall.Prim.primitive (.memory (.unwrapError payload ref))).eval args env state
  | .local primitive => primitive.eval args env state
  | .invoke target arguments =>
    runTarget targets target (arguments.mapM (·.eval env)) state
  | .invokeWithConstants target arguments =>
    runTarget targets target (arguments.mapM (evalArgument env state)) state
  | .unionInit type tag payload =>
    ((payload.eval env >>= TaggedUnion.init type tag).map Register.value, state)
  | .getUnionTag value =>
    ((value.value env >>= TaggedUnion.getTag).map Register.value, state)
  | .unionField value tag =>
    (value.value env >>= (TaggedUnion.project · tag), state)
  | .unionFieldPointer owner tag =>
    (owner.value env >>= (TaggedUnion.payloadPointer state · tag), state)
  | .nestedUnionFieldPointer owner tag =>
    (owner.eval env >>= (TaggedUnion.nestedPointer state · tag), state)
  | .setNestedUnionTag pointer tag =>
    match (do TaggedUnion.setNestedTag state (← pointer.eval env) (← tag.value env)) with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .setUnionTag pointer tag =>
    match (do TaggedUnion.setTag state (← pointer.value env) (← tag.value env)) with
    | .ok after => (.ok (.value (.scalar .unit)), after)
    | .error fault => (.error fault, state)
  | .wrapOptionalRecord type payload =>
    ((payload.eval env >>= OptionalRecordAir.wrap type).map Register.value, state)
  | .optionalRecordPayload value =>
    (value.value env >>= OptionalRecordAir.payload, state)
  | .optionalRecordPresent nonNull throughPointer operand =>
    let result := do
      let operand ← operand.value env
      let value ← if throughPointer then Memory.load state operand else pure operand
      let present ← OptionalRecordAir.present value
      pure (.value (.scalar (.bool (present == nonNull))))
    (result, state)
  | .optionalRecordPayloadPointer owner =>
    (owner.value env >>= OptionalRecordAir.payloadPointer state, state)
  | .setOptionalRecordPayloadPointer owner =>
    match owner.value env >>= OptionalRecordAir.setPayloadPointer state with
    | .ok (pointer, after) => (.ok pointer, after)
    | .error fault => (.error fault, state)
  | .recordInit type fields =>
    let operands := fields.mapM fun (offset, ref) => (offset, ·) <$> ref.eval env
    (operands >>= AggregateObject.initRecord type, state)
  | .staticEmptySlice => ((StaticEmptySlice.resolve state).map Register.value, state)
  | .staticElementPointer table index =>
    (do let .scalar (.int false 64 number) ← index.value env | .error .malformed
        (table.elementPointer state number.toNat).map Register.value, state)
  | .literalElementPointer literal index =>
    (do let .scalar (.int false 64 number) ← index.value env | .error .malformed
        let view ← literal.resolve state
        (Memory.sliceElementPointer state view number.toNat).map Register.value, state)
  | .checkedEnum decl ref =>
    (do let .scalar (.int false bits value) ← ref.value env | .error .malformed
        if bits != decl.width || !(decl.isOpenU64 || [8, 32].contains bits) then throw .malformed
        if !decl.hasTag value.toNat then throw (.scalar .safetyPanic)
        pure (.value (.scalar (.enumTag decl value.toNat))), state)
  | .enumToUnsigned decl ref =>
    (do let .scalar (.enumTag actual tag) ← ref.value env | .error .malformed
        if actual != decl || ![8, 32].contains decl.width || !decl.hasTag tag then throw .malformed
        pure (.value (.scalar (.int false decl.width tag))), state)
  | .complementU32 ref =>
    (do let .scalar (.int false 32 value) ← ref.value env | .error .malformed
        pure (.value (.scalar (.int false 32 (4294967295 - value)))), state)
  | .complementU64 ref =>
    (do let .scalar (.int false 64 value) ← ref.value env | .error .malformed
        pure (.value (.scalar (.int false 64 (18446744073709551615 - value)))), state)
  | .widenErrorTag ref =>
    (do let .errorValue .tag _ (some name) ← ref.value env | .error .malformed
        pure (.value (.errorValue .globalTag [] (some name))), state)
  | .bytesToU32 ref =>
    (do let .bytes data ← ref.eval env | .error .malformed
        AggregatePrimitives.bytesToU32 data, state)
  | .compareBytePointers equal lhs rhs =>
    ((do AggregatePrimitives.compareBytePointers equal state (← lhs.value env) (← rhs.value env)), state)
  | .compareManyPointers equal child lhs rhs =>
    ((do AggregatePrimitives.compareManyPointers equal child state (← lhs.value env) (← rhs.value env)), state)
  | .manyPointerAddress child source =>
    (source.value env >>= AggregatePrimitives.manyPointerAddress child state, state)
  | .comparePackedWord equal owner lhs rhs =>
    ((do AggregatePrimitives.comparePackedWord equal owner (← lhs.eval env) (← rhs.eval env)), state)
  | .wordArrayInit elements =>
    let result := elements.mapM fun ref => do
      let .scalar (.int false 64 word) ← ref.value env | .error .malformed
      pure (BitVec.ofInt 64 word)
    (result.map .words, state)
  | .wordArrayElement array index =>
    (do
      let .words words ← array.eval env | .error .malformed
      let .scalar (.int false 64 number) ← index.value env | .error .malformed
      AggregatePrimitives.wordArrayElement words number.toNat, state)
  | .recordField operand offset type =>
    (operand.eval env >>= (AggregateObject.recordField · offset type), state)

  | .overflow op type left right =>
    ((do AggregatePrimitives.overflow op type (← left.value env) (← right.value env)), state)
  | .asByteVector operand =>
    (do
      let .bytes data ← operand.eval env | .error .malformed
      pure (.byteVector data), state)
  | .compareByteVectors op left right =>
    (do
      let .byteVector lhs ← left.eval env | .error .malformed
      let .byteVector rhs ← right.eval env | .error .malformed
      if lhs.length != rhs.length then throw .malformed
      pure (.maskVector (AggregatePrimitives.compareBytes op lhs rhs)), state)
  | .reduceMask allLanes operand =>
    (do
      let .maskVector mask ← operand.eval env | .error .malformed
      pure (.value (.scalar (.bool (if allLanes then mask.all id else mask.any id)))), state)
  | .wrapAggregateError type payload operand =>
    (operand.eval env >>= AggregatePrimitives.wrapError type payload, state)

  | .errorPayloadPointer setSuccess owner =>
    if setSuccess then
      match owner.value env >>= AggregatePrimitives.initSuccessPointer state with
      | .ok (pointer, after) => (.ok pointer, after)
      | .error fault => (.error fault, state)
    else (owner.value env >>= AggregatePrimitives.successPointer state, state)
  | .testErrorPointer success owner =>
    ((owner.value env >>= Memory.load state) >>= AggregatePrimitives.testError success, state)

def semantics (targets : Array Runner) : Control.Semantics Ty Prim Ref Register Fault State :=
  { AggregateCall.semantics with evalPrim := fun operation => operation.eval targets }

def Function.accepts (function : Function loops) (args : List Register) (state : State) : Bool :=
  state.valid && args.length == function.parameters.length &&
    (args.zip function.parameters).all (fun (value, type) => value.hasType type)

def Function.run (function : Function) (targets : Array Runner) (args : List Register)
    (state : State) : Except Fault Register × State :=
  if function.accepts args state then
    AggregateAir.Program.finish function.returnType state.nextId
      (function.body.eval (semantics targets) args (fun _ => none) state)
  else (.error .malformed, state)

def link (functions : List Function) : Array Runner :=
  functions.foldl (fun targets function => targets.push (function.run targets)) #[]

def run (functions : List Function) (root : Nat) (args : List Register) (state : State) :
    Except Fault Register × State :=
  match (link functions)[root]? with
  | none => (.error .unsupported, state)
  | some entry => entry args state

theorem invoke_resolves (targets : Array Runner) (target : Nat) (callee : Runner)
    (references : List Ref) (args operands : List Register) (env : Env) (state : State)
    (found : targets[target]? = some callee)
    (read : references.mapM (fun ref => ref.eval env) = .ok operands) :
    (Prim.invoke target references).eval targets args env state = callee operands state := by
  simp only [Prim.eval, runTarget, read, found]

theorem invoke_constants_resolves (targets : Array Runner) (target : Nat) (callee : Runner)
    (arguments : List CallArgument) (args operands : List Register) (env : Env) (state : State)
    (found : targets[target]? = some callee)
    (read : arguments.mapM (evalArgument env state) = .ok operands) :
    (Prim.invokeWithConstants target arguments).eval targets args env state = callee operands state := by
  simp only [Prim.eval, runTarget, read, found]

theorem invoke_missing_target (targets : Array Runner) (target : Nat)
    (references : List Ref) (args operands : List Register) (env : Env) (state : State)
    (missing : targets[target]? = none)
    (read : references.mapM (fun ref => ref.eval env) = .ok operands) :
    (Prim.invoke target references).eval targets args env state = (.error .unsupported, state) := by
  simp only [Prim.eval, runTarget, read, missing]

end Compiler.ZigAir.AggregateCallClosure
