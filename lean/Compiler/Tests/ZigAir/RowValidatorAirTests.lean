/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.CapturedAggregateCalls
import Compiler.ZigAir.AggregateLoopMachine
import Compiler.ZigAir.ResultDecision

namespace Compiler.Tests.ZigAir.RowValidatorAirTests
open Compiler.ZigAir Memory AggregateAir

private def terminalBlockFixture (target : Nat) (trailing : Bool) : List Captured.Raw :=
  let unit := Captured.Raw.object [("kind", .string "unit")]
  let node (index : Nat) (tag type : String) (props : List (String × Captured.Raw)) :=
    Captured.Raw.object ([("index", .number index), ("tag", .string tag),
      ("type", .object [("kind", .string type)]), ("payloadVisited", .boolean true)] ++ props)
  [node 0 "block" "void" [("body", .array (if trailing then [.number 1, .number 2] else [.number 1]))],
    node 1 "block" "noreturn" [("body", .array [.number 2])],
    node 2 "br" "noreturn" [("target", .number target), ("operand", unit)],
    node 3 "ret_safe" "noreturn" [("operand", unit)]]

private def terminalBody (target : Nat) (trailing : Bool) :=
  Captured.body false [] (terminalBlockFixture target trailing) [] 16 [.number 0, .number 3]

example : terminalBody 0 false =
    some (.block 0 (.scalar .unit) (.jump 0 (.constant (.scalar .unit)))
      (.ret (.constant (.scalar .unit)))) := by rfl'

example : (terminalBody 1 false).isNone = true := by rfl'
example : (terminalBody 0 true).isNone = true := by rfl'

private def decodedBoolComparison (tag : String) (right : Int) : Option MemoryAir.Prim :=
  let type := Captured.Raw.object [("kind", .string "bool")]
  let operand (bit : Int) := Captured.Raw.object
    [("kind", .string "constant"), ("type", type), ("value", .number bit)]
  Captured.primitive [] (.object [("index", .number 0), ("tag", .string tag),
    ("payloadVisited", .boolean true), ("type", type), ("lhs", operand 1), ("rhs", operand right)])

example : (decodedBoolComparison "cmp_eq" 1).map
    (fun prim => (prim.eval [] (fun _ => none) {}).1) = some (.ok (.scalar (.bool true))) := by
  rfl'

example : (decodedBoolComparison "cmp_neq" 0).map
    (fun prim => (prim.eval [] (fun _ => none) {}).1) = some (.ok (.scalar (.bool true))) := by
  rfl'

example : (decodedBoolComparison "cmp_lt" 0).isNone = true := by rfl'

private def packedWord : Ty :=
  .aggregate "fixture.PackedWord" ⟨8, 8⟩ [(0, .scalar (.int false 64))]

private def packed (number : Int) : Register :=
  .aggregate packedWord [(0, .scalar (.int false 64 number))]

example : AggregatePrimitives.comparePackedWord true packedWord (packed 7) (packed 7) =
    .ok (.value (.scalar (.bool true))) := by decide +kernel

example : AggregatePrimitives.comparePackedWord false packedWord (packed 7) (packed 9) =
    .ok (.value (.scalar (.bool true))) := by decide +kernel

example : AggregatePrimitives.comparePackedWord true packedWord (.aggregate packedWord []) (packed 7) =
    .error .uninitialized := by decide +kernel

private def capturedPackedComparison : Captured.Raw :=
  let hash := Captured.Raw.string (String.ofList (List.replicate 64 '0'))
  let identity := [("sourceFile", Captured.Raw.string "fixture.zig"), ("sourceSha256", hash)]
  let bits := Captured.Raw.object [("kind", .string "int"), ("bits", .number 64),
    ("signedness", .string "unsigned")]
  let word := Captured.Raw.object [("kind", .string "struct"), ("containerLayout", .string "packed"),
    ("identity", .object (("name", .string "fixture.PackedWord") :: identity)),
    ("layout", .object [("kind", .string "abi"), ("bytes", .number 8), ("alignment", .number 8)]),
    ("fields", .array [.object [("index", .number 0), ("name", .string "raw"), ("offset", .number 0),
      ("explicitAlignment", .null), ("type", bits)]])]
  let bool := Captured.Raw.object [("kind", .string "bool")]
  let ref (id : Int) := Captured.Raw.object [("kind", .string "instruction"), ("index", .number id)]
  let op (id : Int) (tag : String) (ty : Captured.Raw) (fields : List (String × Captured.Raw)) :=
    Captured.Raw.object ([("index", .number id), ("tag", .string tag), ("payloadVisited", .boolean true),
      ("type", ty)] ++ fields)
  .object (identity ++ [
    ("name", .string "fixture.equal"), ("schema", .string "oksolc.fresh-air.v3"),
    ("capturePoint", .string "after-sema-before-legalize"), ("sourceValidityConditionsPreserved", .boolean false),
    ("bodyTraversal", .string "supported-structured-containers-only"),
    ("configuration", .object [("arch", .string "aarch64"), ("os", .string "macos"),
      ("pointerBits", .number 64), ("endianness", .string "little"), ("optimize", .string "ReleaseSafe"),
      ("useLlvm", .boolean true), ("isTest", .boolean false)]),
    ("signature", .object [("genericInstance", .boolean false), ("varArgs", .boolean false),
      ("noaliasBits", .number 0), ("parameters", .array [word, word]), ("returnType", bool)]),
    ("sourceValidity", .object [("schema", .string "oksolc.source-validity.v1"),
      ("coverage", .string "runtime-slice-results"), ("complete", .boolean false), ("slices", .array [])]),
    ("sourceOperationTags", .array []), ("body", .array ([0, 1, 2, 3].map Captured.Raw.number)),
    ("instructions", .array [
      op 0 "arg" word [("zirParameterIndex", .number 0)], op 1 "arg" word [("zirParameterIndex", .number 1)],
      op 2 "cmp_eq" bool [("lhs", ref 0), ("rhs", ref 1)],
      op 3 "ret_safe" (.object [("kind", .string "noreturn")]) [("operand", ref 2)]])])

example : (do
    let program ← CapturedAggregateCalls.decodeLooping [capturedPackedComparison]
    let execution := AggregateLoopMachine.start program.toArray 0 [packed 7, packed 7] {}
    let .finished (.ok (.value (.scalar (.bool answer)))) _ :=
      AggregateLoopMachine.advance program.toArray 16 execution | none
    some answer) = some true := by rfl'

private def eventClass : Scalar.EnumDecl :=
  ⟨"fixture.EventClass", "fixture.zig", "fixture", 32, [("first", 1), ("last", 4294967295)]⟩

private def u32 : Ty := .scalar (.int false 32)
private def value (word : Int) : Value := .scalar (.int false 32 word)

private def convert (word : Int) : Except Fault Register :=
  ((AggregateCallClosure.Prim.checkedEnum eventClass (.constant (.value (value word)))).eval
    #[] [] (fun _ => none) {}).1

example : (Ty.scalar (.enumeration eventClass)).layout = some ⟨4, 4⟩ := by decide +kernel

example : convert 4294967295 = .ok (.value (.scalar (.enumTag eventClass 4294967295))) := by
  decide +kernel

example : convert 2 = .error (.scalar .safetyPanic) := by decide +kernel

private def rule : Ty := .aggregate "fixture.Rule" ⟨4, 4⟩ [(0, .object u32)]

private def table : StaticRecordTable.Table :=
  ⟨"fixture.profile", rule, 2, ⟨8, 4⟩, [(0, value 17), (4, value 31)]⟩

private def state (allocation : Allocation) : State := ⟨[(0, allocation)], 1, 24⟩

private def invalidateField (writable : Bool) : Except Fault Register × State :=
  let owner := Ty.aggregate "fixture.Owner" ⟨8, 4⟩ [(0, .object rule), (4, .object u32)]
  let initial := state ⟨16, owner, [(0, value 17), (4, value 31)], true, false⟩
  let pointer := Value.pointer (.pointer writable false rule) ⟨0, 0⟩
  (Prim.invalidateObject (.constant (.value pointer))).eval [] (fun _ => none) initial

example : (invalidateField true).1 = .ok (.value (.scalar .unit)) ∧
    ((invalidateField true).2.heap.lookup 0).map (·.cells) = some [(4, value 31)] := by
  decide +kernel

example : (invalidateField false).1 = .error .readOnly ∧
    ((invalidateField false).2.heap.lookup 0).map (·.cells) = some [(0, value 17), (4, value 31)] := by
  decide +kernel

private def alignedArgument (offset : Nat) : Register :=
  .value (.pointer (.pointer false false (.array 4 StaticByteSlice.byte)) ⟨0, offset⟩)

private def alignedInput : State :=
  state ⟨16, .array 8 StaticByteSlice.byte, [], false, false⟩

private def checkAligned (offset : Nat) : Except Fault Register × State :=
  (AggregateCallClosure.Prim.alignedByteArrayArgument 0 4 4).eval
    #[] [alignedArgument offset] (fun _ => none) alignedInput

example : checkAligned 4 = (.ok (alignedArgument 4), alignedInput) := by rfl'
example : checkAligned 1 = (.error .memoryValidity, alignedInput) := by rfl'
example : checkAligned 8 = (.error .memoryValidity, alignedInput) := by rfl'

private def slotType : Ty :=
  .aggregate "fixture.Slot" ⟨16, 16⟩ [(0, .object (.array 16 ContextSlot.byte))]

private def imageType : Ty :=
  .aggregate "fixture.Image" ⟨16, 4⟩
    [(0, .scalar ContextSlot.word), (4, .scalar (.int false 8)),
      (5, .object (.array 3 ContextSlot.byte)), (8, .scalar ContextSlot.word), (12, .scalar ContextSlot.word)]

private def loadImageWord (cells : Cells) (base : Nat) : Except Fault Register := do
  let state : State := ⟨[(0, ⟨base, slotType, cells, false, false⟩)], 1, 48⟩
  let slot := Value.pointer (.pointer false false slotType) ⟨0, 0⟩
  let .value image ← ContextSlot.cast state imageType slot | .error .malformed
  let field ← ContextSlot.fieldPointer state image 8
  ContextSlot.load state image field 8

private def wordBytes : Cells :=
  [(8, .scalar (.int false 8 120)), (9, .scalar (.int false 8 86)),
    (10, .scalar (.int false 8 52)), (11, .scalar (.int false 8 18))]

example : loadImageWord wordBytes 16 = .ok (.value (.scalar (.int false 32 305419896))) := by decide +kernel
example : loadImageWord [] 16 = .error .uninitialized := by decide +kernel
example : loadImageWord wordBytes 17 = .error .memoryValidity := by decide +kernel

private def storeContextWord (writable : Bool) : Except Fault (List (BitVec 8)) := do
  let state : State := ⟨[(0, ⟨16, .array 2 slotType,
    [(24, .scalar (.int false 8 99))], writable, false⟩)], 1, 48⟩
  let slot := Value.pointer (.pointer true false slotType) ⟨0, 0⟩
  let .value image ← ContextSlot.cast state imageType slot | .error .malformed
  let field ← ContextSlot.fieldPointer state image 8
  let after ← ContextSlot.store state image field 8 (.value (.scalar (.int false 32 305419896)))
  return (← ByteRange.read after ⟨0, 8⟩ 4) ++ (← ByteRange.read after ⟨0, 24⟩ 1)

example : storeContextWord true = .ok [120, 86, 52, 18, 99] := by decide +kernel
example : storeContextWord false = .error .readOnly := by decide +kernel

example : (do let entry ← table.elementPointer (state (table.allocation 16)) 1
              let field ← Memory.fieldPointer (state (table.allocation 16)) entry 0
              Memory.load (state (table.allocation 16)) field) = .ok (value 31) := by
  decide +kernel

example : table.elementPointer (state { table.allocation 16 with writable := true }) 1 =
    .error .memoryValidity := by decide +kernel

example : table.elementPointer (state { table.allocation 16 with cells := [(0, value 17), (4, value 99)] }) 1 =
    .error .memoryValidity := by decide +kernel

example : table.elementPointer (state (table.allocation 16)) 2 = .error .sourceBounds := by
  decide +kernel

private def emptyState : State := state (StaticEmptySlice.allocation 16)
private def emptyAddress : Address := ⟨0, 0⟩

example : emptyState.valid = true := by decide +kernel

example : StaticEmptySlice.resolve emptyState =
    .ok (.slice StaticEmptySlice.type emptyAddress 0) := by decide +kernel

example : StaticEmptySlice.resolve {} = .error .memoryValidity := by decide +kernel

example : StaticEmptySlice.resolve (state { StaticEmptySlice.allocation 16 with writable := true }) =
    .error .memoryValidity := by decide +kernel

example :
    (do
      let slice ← StaticEmptySlice.resolve emptyState
      let (slot, allocated) ← Memory.allocate emptyState StaticEmptySlice.type
      let stored ← Memory.store allocated slot slice
      let length ← Memory.pointerField true slot
      Memory.load stored length) = .ok (.scalar (.int false 64 0)) := by decide +kernel

example :
    Memory.load emptyState (.pointer (.pointer false false StaticEmptySlice.byte) emptyAddress) =
      .error .memoryValidity := by decide +kernel

example :
    AggregatePrimitives.compareBytePointers true emptyState
      (.pointer (.pointer false true StaticEmptySlice.byte) emptyAddress)
      (.pointer (.pointer false true StaticEmptySlice.byte) emptyAddress) =
      .error .unsupported := by decide +kernel

private def slotPointerState : State :=
  ⟨[(0, ⟨16, .array 2 slotType, [], true, false⟩)], 1, 48⟩

private def slotPointer (writable : Bool) (offset : Nat) : Value :=
  .pointer (.pointer writable true slotType) ⟨0, offset⟩

example : AggregatePrimitives.compareManyPointers true slotType slotPointerState
    (slotPointer true 16) (slotPointer false 16) = .ok (.value (.scalar (.bool true))) := by decide +kernel

example : AggregatePrimitives.compareManyPointers true slotType slotPointerState
    (slotPointer true 0) (slotPointer false 32) = .ok (.value (.scalar (.bool false))) := by decide +kernel

example : AggregatePrimitives.compareManyPointers true slotType slotPointerState
    (slotPointer true 0) (slotPointer false 1) = .error .memoryValidity := by decide +kernel

example : AggregatePrimitives.manyPointerAddress slotType slotPointerState
    (slotPointer false 32) = .ok (.value (.scalar (.int false 64 48))) := by decide +kernel

example : AggregatePrimitives.manyPointerAddress slotType slotPointerState
    (slotPointer false 33) = .error .memoryValidity := by decide +kernel

private def constantBytes : StaticByteSlice.Literal := ⟨[0, 7, 0]⟩
private def byteState : State := state (constantBytes.allocation 16)
private def bytePointer : Value := .pointer (.pointer false true StaticByteSlice.byte) ⟨0, 0⟩

example : byteState.valid = true := by decide +kernel

example : constantBytes.resolve byteState = .ok (.slice StaticByteSlice.type ⟨0, 0⟩ 3) := by
  decide +kernel

example : constantBytes.resolve (state { constantBytes.allocation 16 with cells := [] }) =
    .error .memoryValidity := by decide +kernel

example :
    (do
      let pointer ← Memory.elementPointer byteState bytePointer 1
      Memory.load byteState pointer) = .ok (.scalar (.int false 8 7)) := by decide +kernel

private def loadStaticLength : AggregateCallClosure.Function true :=
  ⟨[StaticByteSlice.type], Memory.usize,
   .bind 0 StaticByteSlice.type (.local (.primitive (.argument 0)))
    (.bind 1 Memory.usize (.local (.primitive (.memory (.sliceLen (.local 0))))) (.ret (.local 1)))⟩

private def callStaticLength : AggregateCallClosure.Function true :=
  ⟨[], Memory.usize,
   .bind 0 Memory.usize (.invokeWithConstants 0 [.inr constantBytes]) (.ret (.local 0))⟩

private def staticLength : Except Fault Register :=
  let program := #[loadStaticLength, callStaticLength]
  match AggregateLoopMachine.advance program 9 (AggregateLoopMachine.start program 1 [] byteState) with
  | .finished result _ => result
  | .running _ => .error .unsupported

example : staticLength = .ok (.value (.scalar (.int false 64 3))) := by decide +kernel

private def externLayout (bytes alignment : Nat) : Captured.Raw :=
  .object [("kind", .string "abi"), ("bytes", .number bytes), ("alignment", .number alignment)]

private def externType (key : Nat) (name : String) : Captured.Raw :=
  .object [("kind", .string "struct"), ("containerLayout", .string "extern"),
    ("captureExternType", .number key), ("layout", externLayout 16 16),
    ("identity", .object [("name", .string name), ("sourceFile", .string "fixture.zig"),
      ("sourceSha256", .string (String.ofList (List.replicate 64 '0')))]),
    ("fields", .array [.object [("index", .number 0), ("name", .string "bytes"),
      ("offset", .number 0), ("explicitAlignment", .number 16),
      ("type", .object [("kind", .string "array"), ("length", .number 16),
        ("sentinel", .null), ("layout", externLayout 16 1),
        ("child", .object [("kind", .string "int"), ("bits", .number 8),
          ("signedness", .string "unsigned")])])]])]

private def deferredPointer : Captured.Raw :=
  .object [("kind", .string "pointer"), ("layout", externLayout 16 8), ("sentinel", .null),
    ("flags", .object [("size", .string "slice"), ("isConst", .boolean true),
      ("isVolatile", .boolean false), ("allowZero", .boolean false), ("addressSpace", .string "generic"),
      ("vectorIndex", .null), ("hostSizeBytes", .number 0), ("bitOffset", .number 0),
      ("alignment", .null)]),
    ("child", .object [("kind", .string "deferredExternStruct"), ("captureExternType", .number 7)]),
    ("pointeeLayout", .object [("kind", .string "unsupported"),
      ("reason", .string "non-scalar-layout")])]

private def linkedPointee (definitions : List Captured.Raw) : Option Ty := do
  let first :: _ ← CapturedAggregateCalls.resolveExternPointees (deferredPointer :: definitions) | none
  Captured.typeOf 17 first

example : (linkedPointee [externType 7 "fixture.Slot"]).isSome = true := by rfl'
example : linkedPointee [externType 8 "fixture.Slot"] = none := by rfl'
example : linkedPointee [externType 7 "fixture.Slot", externType 7 "fixture.Other"] = none := by
  rfl'

example : ((do
    let [pointer] ← CapturedAggregateCalls.resolveExternPointees
      [deferredPointer] [externType 7 "fixture.Slot"] | none
    Captured.typeOf 17 pointer).isSome) = true := by rfl'

private def frameSlot : Ty :=
  .aggregate "fixture.FrameSlot" ⟨128, 16⟩ [(0, .object (.array 128 ContextSlot.byte))]

private def frameTag : Scalar.EnumDecl :=
  ⟨"fixture.FrameTag", "fixture.zig", "fixture", 8, [("root", 1)]⟩

private def frameType : Ty :=
  .aggregate "fixture.Frame" ⟨128, 4⟩
    [(0, .scalar (.enumeration frameTag)), (1, .scalar (.enumeration frameTag)),
      (2, .scalar (.int false 8)), (3, .scalar (.int false 8)),
      (4, .scalar ContextSlot.word), (8, .scalar ContextSlot.word),
      (12, .scalar ContextSlot.word), (16, .scalar ContextSlot.word),
      (20, .scalar ContextSlot.word), (24, .scalar ContextSlot.word),
      (28, .object (.array 100 ContextSlot.byte))]

private def readFrame (allocation : Allocation) (offset : Nat) : Except Fault Register := do
  let heap := state allocation
  let view ← FrameSlotRead.cast heap frameType (.pointer (.pointer false false frameSlot) ⟨0, 0⟩)
  let field ← FrameSlotRead.fieldPointer heap view offset
  FrameSlotRead.load heap view field offset

example : readFrame ⟨16, frameSlot, wordBytes, false, false⟩ 8 =
    .ok (.value (.scalar (.int false 32 305419896))) := by rfl'
example : readFrame ⟨16, frameSlot, [], false, false⟩ 8 = .error .uninitialized := by rfl'
example : readFrame ⟨16, frameSlot, [(0, .scalar (.int false 8 2))], false, false⟩ 0 =
    .error .memoryValidity := by rfl'
example : readFrame ⟨20, frameSlot, wordBytes, false, false⟩ 8 = .error .memoryValidity := by rfl'

private def initializedTail : List UInt8 :=
  (List.range 100).map fun i => UInt8.ofNat (i + 1)

private def copyFrameSlot : Except Fault (Register × Option Value) := do
  let header : Cells := [(0, .scalar (.enumTag frameTag 1)), (1, .scalar (.enumTag frameTag 1)),
    (2, .scalar (.int false 8 0)), (3, .scalar (.int false 8 0))]
  let words : Cells := [4,8,12,16,20,24].map fun offset => (offset, value (305419888 + offset))
  let tail : Cells := initializedTail.zipIdx.map fun (byte, index) =>
    (index + 28, Value.scalar (.int false 8 byte.toNat))
  let memory : State := ⟨[(0, ⟨16, .array 2 frameSlot, [(128, .scalar (.int false 8 42))],
    true, false⟩)], 1, 272⟩
  let pointer ← FrameSlotRead.cast memory frameType (.pointer (.pointer true false frameSlot) ⟨0,0⟩)
  let stored ← FrameSlotRead.store memory (.value pointer) (.aggregate frameType (header ++ words ++ tail))
  let selected ← FrameSlotRead.cast stored frameType (.pointer (.pointer false false frameSlot) ⟨0,0⟩)
  let field ← FrameSlotRead.fieldPointer stored selected 8
  let leaf ← FrameSlotRead.load stored selected field 8
  pure (leaf, (stored.heap.lookup 0).bind (fun allocation => allocation.cells.lookup 128))

example : copyFrameSlot = .ok
    (.value (.scalar (.int false 32 305419896)), some (.scalar (.int false 8 42))) := by
  decide +kernel

private def initializedFrames : State :=
  ⟨[(0, ⟨16, .array 2 frameType, [(24, value 19), (130, .scalar (.int false 8 25))],
    true, false⟩)], 1, 272⟩

private def tailPointer (writable : Bool) (length : Nat) (offset : Nat := 28) : Value :=
  .pointer (.pointer writable false (.array length ContextSlot.byte)) ⟨0, offset⟩

example : (do
    let after ← AggregatePrimitives.storeByteArray initializedFrames (tailPointer true 100) initializedTail
    let actual ← ByteRange.read after ⟨0, 28⟩ 100
    let some allocation := after.heap.lookup 0 | .error .unallocated
    pure (actual.map BitVec.toNat, allocation.cells.lookup 24, allocation.cells.lookup 130)) =
    .ok ((List.range 100).map (· + 1), some (value 19), some (.scalar (.int false 8 25))) := by
  decide +kernel

example : AggregatePrimitives.storeByteArray initializedFrames (tailPointer true 99) initializedTail =
    .error .malformed := by rfl'

example : AggregatePrimitives.storeByteArray initializedFrames (tailPointer false 100) initializedTail =
    .error .readOnly := by rfl'

example : AggregatePrimitives.storeByteArray initializedFrames (tailPointer true 100 29) initializedTail =
    .error .unsupported := by rfl'

end Compiler.Tests.ZigAir.RowValidatorAirTests
