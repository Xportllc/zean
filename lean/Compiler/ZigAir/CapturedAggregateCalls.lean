/-
// Copyright (C) 2026 OKcontract Pte. Ltd.
// SPDX-License-Identifier: Apache-2.0
-/
import Compiler.ZigAir.AggregateCallClosure
import Compiler.ZigAir.TerminalSafety
import Compiler.ZigAir.CapturedCallMachine

/-! Decode a finite, acyclic closure of captured aggregate helpers. This
reuses the captured control decoder, keeps its source guard instructions,
and replaces memory loads and stores with the aggregate-aware operations. -/
namespace Compiler.ZigAir.CapturedAggregateCalls
open Memory Captured
open CapturedCallMachine (Identity readIdentity)

private def reference (ref : MemoryAir.Ref) : AggregateAir.Ref :=
  match ref with
  | .local id => .local id
  | .constant value => .constant (.value value)

private inductive DecodedPrim where
  | memory (operation : MemoryAir.Prim)
  | aggregate (operation : AggregateCallClosure.Prim)

private def transport (slots : List Nat) (shared : Nat) : Control.Code Ty DecodedPrim MemoryAir.Ref loops →
    AggregateCallClosure.Code loops
  | .bind id type operation next =>
    let decoded : AggregateCallClosure.Prim := match operation with
      | .memory (.alloc type) =>
        if slots.contains id then .returnSlotAlias shared else .local (.primitive (.memory (.alloc type)))
      | .memory (.load pointer) => .local (.primitive (.load (reference pointer)))
      | .memory (.store pointer value) => .local (.primitive (.store (reference pointer) (reference value)))
      | .memory (.argument index) => .local (.primitive (.argument index))
      | .memory (.fieldPointer pointer offset) => .local (.primitive (.fieldPointer (reference pointer) offset))
      | .memory primitive => .local (.primitive (.memory primitive))
      | .aggregate operation => operation
    .bind id type decoded (transport slots shared next)
  | .branch condition yes no => .branch (reference condition) (transport slots shared yes) (transport slots shared no)
  | .block id type body next => .block id type (transport slots shared body) (transport slots shared next)
  | .jump id value => .jump id (reference value)
  | .ret value => .ret (reference value)
  | .loop enabled id body => .loop enabled id (transport slots shared body)
  | .repeat enabled target => .repeat enabled target

private structure Entry (loops : Bool) where
  identity : Identity
  input : Input
  function : AggregateCallClosure.Function loops
  traps : Bool

private structure ArrayArgument where
  bytes : Nat
  alignment : Nat

private def mentionsSpill : Nat → Raw → Bool
  | 0, _ => true
  | fuel + 1, .object fields =>
    ((Raw.object fields).textAt "kind" == some "instruction" &&
      ((Raw.object fields).natAt "index" == some 1 || (Raw.object fields).natAt "index" == some 3)) ||
    fields.any (mentionsSpill fuel ∘ Prod.snd)
  | fuel + 1, .array items => items.any (mentionsSpill fuel)
  | _ + 1, _ => false

/-- An over-aligned read-only byte-array parameter may be represented by an
ordinary pointer after an executable alignment and extent check on entry.
Only the checked parameter and its unused stack spill may carry the erased
type. In particular, this does not normalize aligned casts or return types. -/
private def prepareArrayArgument (raw : Raw) (optimization : Optimization) :
    Option (Input × ArrayArgument) := do
  let signature ← raw.get "signature"
  let [parameter] ← signature.listAt "parameters" | none
  let flags ← parameter.get "flags"
  let alignment ← flags.natAt "alignment"
  require ([2, 4, 8, 16].contains alignment)
  let normalized ← parameter.replace "flags" (← flags.replace "alignment" .null)
  let .pointer false false (.array bytes (.scalar (.int false 8))) ← typeOf 17 normalized | none
  require (0 < bytes && bytes ≤ 256)
  let argument :: spill :: store :: alias :: tail ← raw.listAt "instructions" | none
  let root ← (← raw.listAt "body").mapM Raw.natural
  require (root.take 4 == [0, 1, 2, 3] && decide root.Nodup &&
    argument.textAt "tag" == some "arg" && spill.textAt "tag" == some "alloc" &&
    store.textAt "tag" == some "store_safe" && alias.textAt "tag" == some "ptr_cast")
  require (Raw.equal 128 (← argument.get "type") parameter &&
    (← store.get "lhs" >>= Captured.reference) == .local 1 &&
    (← store.get "rhs" >>= Captured.reference) == .local 0 &&
    (← alias.get "operand" >>= Captured.reference) == .local 1)
  let spillType ← spill.get "type"
  let aliasType ← alias.get "type"
  require (Raw.equal 128 (← spillType.get "child") parameter &&
    Raw.equal 128 (← aliasType.get "child") parameter &&
    !(tail.any (mentionsSpill 128)))
  let sig ← signature.replace "parameters" (.array [normalized])
  let argument ← argument.replace "type" normalized
  let spill ← spill.replace "type" (← spillType.replace "child" normalized)
  let alias ← alias.replace "type" (← aliasType.replace "child" normalized)
  let prepared ← (← raw.replace "signature" sig).replace "instructions"
    (.array (argument :: spill :: store :: alias :: tail))
  let input ← prepare prepared .directCall optimization
  require (input.guards.isEmpty && input.parameters == [.pointer false false (.array bytes StaticByteSlice.byte)])
  pure (input, ⟨bytes, alignment⟩)

private def trapBody (input : Input) : Option (AggregateCallClosure.Code loops) := do
  require input.guards.isEmpty
  let indices ← input.root.mapM Raw.natural
  require (decide indices.Nodup && indices.length ==
    (input.table.filter fun inst => inst.boolAt "payloadVisited" == some true).length)
  let body ← input.root.mapM fun id => do
    let index ← id.natural
    let inst ← input.table[index]?
    require (inst.natAt "index" == some index && inst.boolAt "payloadVisited" == some true)
    pure inst
  let trap :: reversedPrefix := body.reverse | none
  let .object fields := trap | none
  let tag@(.object typeFields) ← trap.get "type" | none
  require (typeFields.length == 1 && trap.textAt "tag" == some "trap" && tag.textAt "kind" == some "noreturn" &&
    (fields.length == 4 || (fields.length == 5 && trap.boolAt "unsupportedPayload" == some true)))
  let mut next := 0
  for inst in reversedPrefix.reverse do
    let .object fields := inst | none
    let type ← inst.get "type"
    if inst.textAt "tag" == some "arg" then
      require (fields.length == 5 && (← inst.natAt "zirParameterIndex") == (← input.mapping[next]?) &&
        (← typeOf 17 type) == (← input.parameters[next]?))
      next := next + 1
    else require (fields.length == 5 && inst.textAt "tag" == some "dbg_stmt" &&
      inst.boolAt "debugOnly" == some true && type.textAt "kind" == some "void")
  require (next == input.parameters.length)
  pure (.bind (← trap.natAt "index") (.scalar .unit) (.local (.primitive .unreachable))
    (.ret (.constant (.value (.scalar .unit)))))

/-- Distinguish projections from a union alternative from ordinary
pointers into a struct, even when both have the same pointee type. -/
private def projectedUnion (input : Input) (ref : Raw) : Bool := Id.run do
  let some (.local id) := Captured.reference ref | return false
  let some inst := input.table[id]? | return false
  let some tag := inst.textAt "tag" | return false
  unless tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_" do return false
  let some base := inst.get "operand" | return false
  let some (.pointer _ false (.taggedUnion ..)) := referenceType input.table base | return false
  return true

private def unionOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let result ← typeOf 17 (← inst.get "type")
  if tag == "set_union_tag" then
    let pointer ← inst.get "lhs"
    let newTag ← inst.get "rhs"
    let .pointer true false (.taggedUnion _ layout _) ← referenceType input.table pointer | none
    require (result == .scalar .unit &&
      (← referenceType input.table newTag) == .scalar (.enumeration layout.tag))
    let ptr := reference (← Captured.reference pointer)
    let value := reference (← Captured.reference newTag)
    pure (if projectedUnion input pointer then .setNestedUnionTag ptr value else .setUnionTag ptr value)
  else
    let operand ← inst.get "operand"
    let source ← referenceType input.table operand
    let ref := reference (← Captured.reference operand)
    if tag == "get_union_tag" then
      let .taggedUnion _ layout _ := source | none
      require (result == .scalar (.enumeration layout.tag))
      pure (.getUnionTag ref)
    else
      let constructing := tag == "union_init"
      let index ← inst.natAt "fieldIndex"
      if tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_" then
        let .pointer writable false (.taggedUnion _ _ alternatives) := source | none
        let (value, field) ← alternatives[index]?
        require (tag == "struct_field_ptr" || tag == "struct_field_ptr_index_" ++ toString index)
        require (result == .pointer writable false field.type)
        pure (if projectedUnion input operand then .nestedUnionFieldPointer ref value else .unionFieldPointer ref value)
      else
        let .taggedUnion _ _ alternatives := if constructing then result else source | none
        let (value, field) ← alternatives[index]?
        require ((if constructing then source else result) == field.type)
        pure (if constructing then .unionInit result value ref else .unionField ref value)

private def optionalRecordOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let .object props := inst | none
  require (props.length == 5)
  let operand ← inst.get "operand"
  let source ← referenceType input.table operand
  let result ← typeOf 17 (← inst.get "type")
  let ref := reference (← Captured.reference operand)
  match tag with
  | "wrap_optional" =>
    let .optionalObject child _ := result | none
    require (OptionalRecordAir.byValue child && source == child)
    pure (.wrapOptionalRecord result ref)
  | "optional_payload" | "is_null" | "is_non_null" =>
    let .optionalObject child _ := source | none
    require (OptionalRecordAir.byValue child)
    if tag == "optional_payload" then
      require (result == child)
      pure (.optionalRecordPayload ref)
    else
      require (result == .scalar .bool)
      pure (.optionalRecordPresent (tag == "is_non_null") false ref)
  | "optional_payload_ptr" | "optional_payload_ptr_set" | "is_null_ptr" | "is_non_null_ptr" =>
    let .pointer writable false (.optionalObject child _) := source | none
    require (OptionalRecordAir.byValue child)
    if tag == "optional_payload_ptr_set" then
      let .aggregate .. := child | none
      require (writable && result == .pointer true false child)
      pure (.setOptionalRecordPayloadPointer ref)
    else if tag == "optional_payload_ptr" then
      let .aggregate .. := child | none
      require (result == .pointer writable false child)
      pure (.optionalRecordPayloadPointer ref)
    else
      require (result == .scalar .bool)
      pure (.optionalRecordPresent (tag == "is_non_null_ptr") true ref)
  | _ => none

/-- Check all operands before erasing the storage-free logical positions. -/
def mixedWordInit (table : List Raw) (inst : Raw) : Option AggregateCallClosure.Prim := do
  let raw ← inst.get "type"
  require ((← inst.textAt "tag") == "aggregate_init" && (← inst.boolAt "payloadVisited") &&
    (inst.get "unsupportedPayload").isNone && (← raw.textAt "kind") == "mixedWordTuple")
  let index ← inst.natAt "index"
  let result ← typeOf 17 raw
  let fields ← raw.listAt "fields"
  let elements ← inst.listAt "elements"
  require (fields.length == elements.length)
  let operands ← (fields.zip elements).mapM fun (field, element) => do
    if let some fixed := field.get "constant" then
      require (fixed.equal 16 element)
      pure none
    else
      if (← element.textAt "kind") == "instruction" then
        let .object props := element | none
        let id ← element.natAt "index"
        require (props.length == 2 && id < index)
        let source ← table[id]?
        require ((← source.natAt "index") == id && (← source.boolAt "payloadVisited"))
        unsignedWord (← source.get "type")
      else
        let _ ← wordLiteral element
      require ((← referenceType table element) == .scalar (.int false 64))
      pure (some (← field.natAt "offset", reference (← Captured.reference element)))
  pure (.recordInit result (operands.filterMap id))

private def recordOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let resultRaw ← inst.get "type"
  if tag == "aggregate_init" && resultRaw.textAt "kind" == some "mixedWordTuple" then
    return ← mixedWordInit input.table inst
  let result ← typeOf 17 resultRaw
  if tag == "aggregate_init" then
    let .aggregate .. := result | none
    let fields ← resultRaw.listAt "fields"
    let elements ← inst.listAt "elements"
    require (fields.length == elements.length)
    let operands ← (fields.zip elements).mapM fun (field, element) => do
      let declared ← field.get "type"
      if (zeroStorage 17 declared).isSome then
        singletonValue 17 declared element
        pure none
      else
        let offset ← field.natAt "offset"
        require ((← referenceType input.table element) == (← typeOf 17 declared))
        pure (some (offset, reference (← Captured.reference element)))
    pure (.recordInit result (operands.filterMap id))
  else
    let operand ← inst.get "operand"
    let owner ← referenceType input.table operand
    let .aggregate .. := owner | none
    let fields ← (← referenceTypeRaw input.table operand).listAt "fields"
    let selected ← fields[← inst.natAt "fieldIndex"]?
    let offset ← selected.natAt "offset"
    require (fieldType owner offset == some result &&
      (← typeOf 17 (← selected.get "type")) == result)
    pure (.recordField (reference (← Captured.reference operand)) offset result)

/-- Interpret a small read-only array of scalar-field records. The source
identity and all typed leaves must match its initial memory allocation. -/
def staticRecordTable (raw : Raw) : Option StaticRecordTable.Table := do
  let .object props := raw | none
  require (props.length == 5 && raw.textAt "kind" == some "staticRecordTable")
  let identity ← readIdentity (← raw.get "identity")
  let .pointer false false source ← typeOf 17 (← raw.get "type") | none
  let arrayWire ← raw.get "arrayType"
  let array@(.array length child) ← typeOf 17 arrayWire | none
  let .aggregate _ itemLayout fields := child | none
  let abi ← array.layout
  let rows ← raw.listAt "rows"
  require (source == array && length == rows.length && 1 ≤ length && length ≤ 64 &&
    1 ≤ fields.length && fields.length ≤ 16)
  let declared ← (← arrayWire.get "child").listAt "fields"
  require (declared.length == fields.length)
  let symbol := s!"static:{identity.name.utf8ByteSize}:{identity.name}{identity.file.utf8ByteSize}:{identity.file}{identity.sha256}"
  let cells : Cells ← rows.zipIdx.flatMapM fun (row, index) => do
    let .object rowProps := row | none
    let values ← row.listAt "fields"
    require (rowProps.length == 3 && row.textAt "kind" == some "aggregate" &&
      (← typeOf 17 (← row.get "type")) == child && values.length == fields.length)
    (declared.zip values).mapM fun (field, value) => do
      let offset ← field.natAt "offset"
      let fieldTy ← typeOf 17 (← field.get "type")
      let .constant result@(.scalar _) ← Captured.reference value | none
      require (fieldType child offset == some fieldTy && result.hasType fieldTy)
      pure (index * itemLayout.bytes + offset, result)
  let table : StaticRecordTable.Table := ⟨symbol, child, length, abi, cells⟩
  require (cells.valid table.owner)
  pure table

private def wordArrayOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let .object properties := inst | none
  let result ← typeOf 17 (← inst.get "type")
  if tag == "aggregate_init" then
    let .array count child := result | none
    let elements ← inst.listAt "elements"
    require (properties.length == 5 && child == usize && count == elements.length &&
      1 ≤ count && count ≤ 64)
    pure (.wordArrayInit (← elements.mapM fun operand => do
      require ((← referenceType input.table operand) == usize)
      pure (reference (← Captured.reference operand))))
  else
    let lhs ← inst.get "lhs"
    let rhs ← inst.get "rhs"
    let .array count child ← referenceType input.table lhs | none
    require (properties.length == 6 && result == usize && child == usize &&
      1 ≤ count && count ≤ 64 && (← referenceType input.table rhs) == usize)
    pure (.wordArrayElement (reference (← Captured.reference lhs))
      (reference (← Captured.reference rhs)))

private def byteCastOrPointerComparison (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let .object properties := inst | none
  if tag == "bit_cast" then
    let operand ← inst.get "operand"
    require (properties.length == 5)
    let source ← referenceType input.table operand
    let result ← typeOf 17 (← inst.get "type")
    let value := reference (← Captured.reference operand)
    match source, result with
    | .array 4 (.scalar (.int false 8)), .scalar (.int false 32) => pure (.bytesToU32 value)
    | .array 8 (.scalar (.int false 8)), .scalar (.int false 64) =>
      -- Preserve the byte register through the existing little-endian
      -- word decoder. A scalar bitcast cannot read an aggregate register.
      pure (.local (.primitive (.bytesToWord value)))
    | .pointer _ true child, .scalar (.int false 64) =>
      require child.layout.isSome
      pure (.manyPointerAddress child value)
    | _, _ => none
  else
    require (["cmp_eq", "cmp_neq"].contains tag && properties.length == 6 &&
      (← typeOf 17 (← inst.get "type")) == .scalar .bool)
    let lhs ← inst.get "lhs"
    let rhs ← inst.get "rhs"
    let .pointer _ true child ← referenceType input.table lhs | none
    let .pointer _ true rightChild ← referenceType input.table rhs | none
    require (child == rightChild && child.layout.isSome)
    let left := reference (← Captured.reference lhs)
    let right := reference (← Captured.reference rhs)
    if child == .scalar (.int false 8) then
      pure (.compareBytePointers (tag == "cmp_eq") left right)
    else
      pure (.compareManyPointers (tag == "cmp_eq") child left right)

private def packedWordComparison (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let .object properties := inst | none
  require (["cmp_eq", "cmp_neq"].contains tag && properties.length == 6 &&
    (← typeOf 17 (← inst.get "type")) == .scalar .bool)
  let lhs ← inst.get "lhs"
  let rhs ← inst.get "rhs"
  let packed ← referenceTypeRaw input.table lhs
  let right ← referenceTypeRaw input.table rhs
  require (packed.textAt "containerLayout" == some "packed" &&
    right.textAt "containerLayout" == some "packed")
  let owner@(.aggregate _ abi [(0, .scalar (.int _ width))]) ← typeOf 17 packed | none
  require (width == 8 * abi.bytes && (← typeOf 17 right) == owner)
  pure (.comparePackedWord (tag == "cmp_eq") owner (reference (← Captured.reference lhs))
    (reference (← Captured.reference rhs)))

private def overflowOperation (input : Input) (inst : Raw) (op : Scalar.Arithmetic) :
    Option AggregateCallClosure.Prim := do
  let .object properties := inst | none
  require (properties.length == 6)
  let type ← inst.get "type"
  require (type.textAt "kind" == some "overflowTuple")
  let result ← typeOf 17 type
  let [number, _] ← type.listAt "fields" | none
  let child ← typeOf 17 (← number.get "type")
  let lhs ← inst.get "lhs"
  let rhs ← inst.get "rhs"
  require ((← referenceType input.table lhs) == child &&
    (← referenceType input.table rhs) == child)
  pure (.overflow op result (reference (← Captured.reference lhs))
    (reference (← Captured.reference rhs)))

private def vectorOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  let .object properties := inst | none
  let resultWire ← inst.get "type"
  let result ← typeOf 17 resultWire
  if tag == "cmp_vector" then
    let lanes ← resultWire.natAt "length"
    require (properties.length == 7 && result == Ty.registerVector true lanes)
    let op ← match ← inst.textAt "operation" with
      | "eq" => some Scalar.Comparison.eq
      | "neq" => some Scalar.Comparison.ne
      | "lt" => some Scalar.Comparison.lt
      | "lte" => some Scalar.Comparison.le
      | "gt" => some Scalar.Comparison.gt
      | "gte" => some Scalar.Comparison.ge
      | _ => none
    let lhs ← inst.get "lhs"
    let rhs ← inst.get "rhs"
    require ((← referenceType input.table lhs) == Ty.registerVector false lanes &&
      (← referenceType input.table rhs) == Ty.registerVector false lanes)
    pure (.compareByteVectors op (reference (← Captured.reference lhs))
      (reference (← Captured.reference rhs)))
  else
    let operand ← inst.get "operand"
    let sourceWire ← referenceTypeRaw input.table operand
    let source ← typeOf 17 sourceWire
    let ref := reference (← Captured.reference operand)
    if tag == "bit_cast" then
      let .array lanes (.scalar (.int false 8)) := source | none
      require (properties.length == 5 && result == Ty.registerVector false lanes)
      pure (.asByteVector ref)
    else
      let lanes ← sourceWire.natAt "length"
      require (properties.length == 6 && source == Ty.registerVector true lanes &&
        result == .scalar .bool)
      let op ← inst.textAt "operation"
      require (op == "And" || op == "Or")
      pure (.reduceMask (op == "And") ref)

private def errorObjectOperation (input : Input) (inst : Raw) (tag : String) :
    Option DecodedPrim := do
  let .object properties := inst | none
  require (properties.length == 5)
  let operand ← inst.get "operand"
  let source ← referenceType input.table operand
  let result ← typeOf 17 (← inst.get "type")
  let ref ← Captured.reference operand
  if tag == "wrap_errunion_payload" || tag == "wrap_errunion_err" then
    let .errorObject child allowed _ := result | none
    let payload := tag == "wrap_errunion_payload"
    if payload then require (source == child)
    else
      let .errorValue .tag names := source | none
      require (names.all allowed.contains)
    pure (.aggregate (.wrapAggregateError result payload (reference ref)))
  else if ["errunion_payload_ptr_set", "unwrap_errunion_payload_ptr",
      "is_err_ptr", "is_non_err_ptr"].contains tag then
    let .pointer writable false (.errorObject child _ _) := source | none
    if tag == "is_err_ptr" || tag == "is_non_err_ptr" then
      require (result == .scalar .bool)
      pure (.aggregate (.testErrorPointer (tag == "is_non_err_ptr") (reference ref)))
    else
      let setSuccess := tag == "errunion_payload_ptr_set"
      require ((!setSuccess || writable) && result == .pointer writable false child)
      pure (.aggregate (.errorPayloadPointer setSuccess (reference ref)))
  else
    let .errorObject child allowed _ := source | none
    if tag == "is_err" || tag == "is_non_err" then
      require (result == .scalar .bool)
      pure (.memory (.testError (tag == "is_non_err") ref))
    else
      require (tag == "unwrap_errunion_payload" || tag == "unwrap_errunion_err")
      let payload := tag == "unwrap_errunion_payload"
      require (result == if payload then child else .errorValue .tag allowed)
      pure (.memory (.unwrapError payload ref))

def emptySlice (raw : Raw) : Option AggregateCallClosure.Prim := do
  let .object fields := raw | none
  require (fields.length == 4 && raw.textAt "kind" == some "emptySlice" && raw.natAt "length" == some 0)
  require ((← typeOf 17 (← raw.get "type")) == StaticEmptySlice.type)
  let origin@(.object originFields) ← raw.get "origin" | none
  require (originFields.length == 4 && origin.textAt "kind" == some "unnamedConstant" &&
    origin.natAt "byteOffset" == some 0)
  let storage := Ty.array 0 StaticEmptySlice.byte
  require ((← typeOf 17 (← origin.get "objectType")) == storage &&
    (← typeOf 17 (← origin.get "pointerType")) == .pointer false false storage)
  pure .staticEmptySlice

def staticByteSlice (raw : Raw) : Option StaticByteSlice.Literal := do
  let .object fields := raw | none
  require (fields.length == 5 && raw.textAt "kind" == some "staticByteSlice" &&
    (← typeOf 17 (← raw.get "type")) == StaticByteSlice.type)
  let length ← raw.natAt "length"
  require (1 ≤ length && length ≤ 256)
  let origin@(.object originFields) ← raw.get "origin" | none
  require (originFields.length == 4 && origin.textAt "kind" == some "unnamedConstant" &&
    origin.natAt "byteOffset" == some 0)
  let array := Ty.array length StaticByteSlice.byte
  require ((← typeOf 17 (← origin.get "objectType")) == array &&
    (← typeOf 17 (← origin.get "pointerType")) == .pointer false false array)
  let bytes ← raw.listAt "bytes"
  require (bytes.length == length)
  pure ⟨← bytes.mapM fun rawByte => do
    let byte ← rawByte.natural
    require (byte < 256)
    pure (UInt8.ofNat byte)⟩

/-- Resolve against the complete immutable object, including its final zero.
Only a direct, read-only pointer to the original array is admitted. -/
def terminatedPointer (raw : Raw) : Option StaticByteSlice.Literal := do
  let .object props := raw | none
  let bytes ← raw.listAt "bytes"
  require (props.length == 6 && raw.textAt "kind" == some "terminatedBytePointer" &&
    !bytes.isEmpty && bytes.length ≤ 256 && raw.natAt "length" == some bytes.length &&
    raw.natAt "sentinel" == some 0)
  let origin@(.object fields) ← raw.get "origin" | none
  let pointer ← raw.get "type"
  require (fields.length == 4 && origin.textAt "kind" == some "unnamedConstant" &&
    origin.natAt "byteOffset" == some 0 && pointer.equal 32 (← origin.get "pointerType"))
  let array@(.object keys) ← origin.get "objectType" | none
  require (keys.length == 5 && array.textAt "kind" == some "array" &&
    array.natAt "length" == some bytes.length && array.equal 32 (← pointer.get "child"))
  let sentinel@(.object parts) ← array.get "sentinel" | none
  let .constant (.scalar (.int false 8 0)) ← Captured.reference sentinel | none
  require (parts.length == 3 && (← sentinel.get "type").equal 8 (← array.get "child"))
  let plain ← (← array.replace "sentinel" .null).replace "length" (.number (bytes.length + 1))
  require ((← typeOf 17 (← pointer.replace "child" plain)) ==
    .pointer false false (.array (bytes.length + 1) StaticByteSlice.byte))
  let data ← bytes.mapM fun b => do
    let n ← b.natural
    require (n < 256)
    pure (UInt8.ofNat n)
  pure ⟨data ++ [0]⟩

/-- A constant alternative carries every declared scalar field exactly once.
Match the actual tag, which need not be the alternative's ordinal. -/
def recordUnion (raw : Raw) : Option Value := do
  let .object props := raw | none
  let ty ← raw.get "type"
  let owner@(.taggedUnion _ _ alternatives) ← typeOf 17 ty | none
  let tag ← raw.natAt "tag"
  let index ← alternatives.findIdx? (·.1 == tag)
  let alt ← (← ty.listAt "alternatives")[index]?
  let child@(.aggregate _ _ members) ← owner.unionPayload tag | none
  let payload@(.object entries) ← raw.get "payload" | none
  let declared ← alt.get "type"
  require (props.length == 4 && raw.textAt "kind" == some "recordUnion" &&
    entries.length == 3 && payload.textAt "kind" == some "aggregate" &&
    declared.equal 64 (← payload.get "type"))
  let fields ← declared.listAt "fields"
  let values ← payload.listAt "fields"
  require (!fields.isEmpty && fields.length ≤ 64 && fields.length == members.length &&
    values.length == fields.length)
  let items ← (fields.zip values).mapM fun (field, v) => do
    let offset ← field.natAt "offset"
    let .object keys := v | none
    require (keys.length == 3 && v.textAt "kind" == some "constant" &&
      (← field.get "type").equal 16 (← v.get "type"))
    let .constant value@(.scalar _) ← Captured.reference v | none
    require (fieldType child offset == some value.type && value.valid)
    pure (offset, AggregateAir.Register.value value)
  let .ok record := AggregateObject.initRecord child items | none
  let .ok value := TaggedUnion.init owner tag record | none
  pure value

private def callArgument (table : List Raw) (parameter operand : Raw) :
    Option AggregateCallClosure.CallArgument := do
  require ((← referenceType table operand) == (← typeOf 17 parameter))
  if operand.textAt "kind" == some "staticByteSlice" then
    pure (.inr (← staticByteSlice operand))
  else if operand.textAt "kind" == some "recordUnion" then
    require (parameter.equal 128 (← operand.get "type"))
    pure (.inl (.constant (.value (← recordUnion operand))))
  else pure (.inl (reference (← Captured.reference operand)))

private def refArgument : AggregateCallClosure.CallArgument → Option AggregateAir.Ref
  | .inl ref => some ref
  | .inr _ => none

private def recordLiteral : Nat → Raw → Raw → Option AggregateAir.Register
  | 0, _, _ => none
  | fuel + 1, declared, literal => do
    require (Raw.equal 128 declared (← literal.get "type"))
    let type ← typeOf 17 declared
    if literal.textAt "kind" == some "aggregate" then
      let .object properties := literal | none
      let .aggregate .. := type | none
      let fields ← declared.listAt "fields"
      let members ← literal.listAt "fields"
      require (properties.length == 3 && fields.length == members.length)
      let values ← (fields.zip members).mapM fun (field, member) => do
        let child ← field.get "type"
        if (zeroStorage 17 child).isSome then
          singletonValue 17 child member
          pure none
        else
          return some (← field.natAt "offset", ← recordLiteral fuel child member)
      let result ← (AggregateObject.initRecord type (values.filterMap id)).toOption
      require (result.hasType type)
      pure result
    else
      let .constant value ← Captured.reference literal | none
      require (value.hasType type)
      pure (.value value)

private def contextProjection (table : List Raw) (inst : Raw) : Option FieldProjection := do
  let field ← fieldProjection table inst
  require (!field.many && ContextSlot.isImage field.owner)
  let child ← typeOf 17 field.declared
  require (fieldType field.owner field.offset == some child &&
    (← typeOf 17 (← inst.get "type")) == .pointer field.writable false child)
  pure field

def byteArrayLiteral (raw : Raw) (expected : Ty) : Option (List UInt8) := do
  let .object props := raw | none
  let .array length (.scalar (.int false 8)) := expected | none
  require (props.length == 3 && raw.textAt "kind" == some "byteArrayConstant" &&
    (← typeOf 17 (← raw.get "type")) == expected && 0 < length && length ≤ 256)
  let values ← raw.listAt "bytes"
  require (values.length == length)
  values.mapM fun value => do
    let byte ← value.natural
    require (byte < 256)
    pure (UInt8.ofNat byte)

private def contextOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  if tag == "ptr_cast" then
    let target ← inst.get "type"
    let .pointer writable false image ← typeOf 17 target | none
    let operand ← inst.get "operand"
    let .pointer sourceWritable false slot ← referenceType input.table operand | none
    require (writable == sourceWritable && ContextSlot.isImage image && ContextSlot.isSlot slot)
    let source ← referenceTypeRaw input.table operand
    require ((← (← source.get "child").textAt "containerLayout") == "extern" &&
      (← (← target.get "child").textAt "containerLayout") == "extern")
    pure (.contextSlotCast image (reference (← Captured.reference operand)))
  else if tag == "load" then
    let operand ← inst.get "operand"
    let .local fieldId ← Captured.reference operand | none
    let field ← contextProjection input.table (← input.table[fieldId]?)
    let .scalar (.int false width) ← typeOf 17 field.declared | none
    require ([8, 32].contains width &&
      (← typeOf 17 (← inst.get "type")) == .scalar (.int false width))
    pure (.contextSlotLoad (reference field.reference) (.local fieldId) field.offset)
  else if tag == "store_safe" || tag == "store" then
    let .local fieldId ← Captured.reference (← inst.get "lhs") | none
    let field ← contextProjection input.table (← input.table[fieldId]?)
    let source ← inst.get "rhs"
    let type ← typeOf 17 field.declared
    require (field.writable && (← referenceType input.table source) == type &&
      (← typeOf 17 (← inst.get "type")) == .scalar .unit)
    let operand ← match type with
      | .scalar (.int false bits) => do
        require ([8, 32].contains bits)
        pure (.inl (reference (← Captured.reference source)))
      | .array 3 byte => do
        require (byte == ContextSlot.byte)
        pure (.inr (← byteArrayLiteral source type))
      | _ => none
    pure (.contextSlotStore (reference field.reference) (.local fieldId) field.offset operand)
  else
    require (tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_")
    let field ← contextProjection input.table inst
    pure (.contextSlotField (reference field.reference) field.offset)

private def frameReadProjection (table : List Raw) (inst : Raw) : Option FieldProjection := do
  let field ← fieldProjection table inst
  require (!field.writable && !field.many && FrameSlotRead.isFrame field.owner)
  let child ← typeOf 17 field.declared
  require (fieldType field.owner field.offset == some child &&
    (← typeOf 17 (← inst.get "type")) == .pointer false false child)
  pure field

-- Restrict the overlay write path to field pointers projected from a
-- returned mutable frame. Ordinary typed stack records keep ordinary stores.
private def frameWriteProjection (table : List Raw) (inst : Raw) : Option FieldProjection := do
  let field ← fieldProjection table inst
  let .local base ← pure field.reference | none
  require (field.writable && !field.many && FrameSlotRead.isFrame field.owner &&
    (← table[base]?).textAt "tag" == some "call")
  let child ← typeOf 17 field.declared
  require (fieldType field.owner field.offset == some child &&
    (← typeOf 17 (← inst.get "type")) == .pointer true false child)
  pure field

private def frameWriteOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  if tag == "store_safe" || tag == "store" then
    let .local fieldId ← Captured.reference (← inst.get "lhs") | none
    let field ← frameWriteProjection input.table (← input.table[fieldId]?)
    let source ← inst.get "rhs"
    let type ← typeOf 17 field.declared
    require ((← referenceType input.table source) == type &&
      (← typeOf 17 (← inst.get "type")) == .scalar .unit)
    let operand ← match type with
      | .scalar _ => do pure (.inl (reference (← Captured.reference source)))
      | .array 100 _ => do pure (.inr (← byteArrayLiteral source type))
      | _ => none
    pure (.frameSlotStore (reference field.reference) (.local fieldId) field.offset operand)
  else
    require (tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_")
    let field ← frameWriteProjection input.table inst
    pure (.frameSlotReadField (reference field.reference) field.offset)

private def frameReadOperation (input : Input) (inst : Raw) (tag : String) :
    Option AggregateCallClosure.Prim := do
  if tag == "ptr_cast" then
    let target ← inst.get "type"
    let .pointer writable false frame ← typeOf 17 target | none
    let operand ← inst.get "operand"
    let .pointer sourceWritable false slot ← referenceType input.table operand | none
    require (sourceWritable == writable && FrameSlotRead.isFrame frame && FrameSlotRead.isSlot slot)
    let source ← referenceTypeRaw input.table operand
    require ((← (← source.get "child").textAt "containerLayout") == "extern" &&
      (← (← target.get "child").textAt "containerLayout") == "extern")
    pure (.frameSlotReadCast frame (reference (← Captured.reference operand)))
  else if tag == "load" then
    let operand ← inst.get "operand"
    if let some (.pointer false false frame) := referenceType input.table operand then
      if FrameSlotRead.isFrame frame then
        require ((← typeOf 17 (← inst.get "type")) == frame)
        return .frameSlotSnapshot (reference (← Captured.reference operand))
    let .local fieldId ← Captured.reference operand | none
    let field ← frameReadProjection input.table (← input.table[fieldId]?)
    let .scalar scalar ← typeOf 17 field.declared | none
    require ((← typeOf 17 (← inst.get "type")) == .scalar scalar)
    pure (.frameSlotReadLoad (reference field.reference) (.local fieldId) field.offset)
  else
    require (tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_")
    let field ← frameReadProjection input.table inst
    pure (.frameSlotReadField (reference field.reference) field.offset)

/-- Forward a payload pointer through the private stack slot used by the
capture. The sequence lives in one branch, has no intervening operations
apart from the read-only cast, and neither stack pointer can escape. The
allocation and cast still run and the reload retains the tagged owner. -/
private def payloadPointerSpill (input : Input) (store : Raw) :
    Option (Nat × Nat × AggregateAir.Ref) := do
  require (store.textAt "tag" == some "store_safe" && store.boolAt "payloadVisited" == some true)
  let .local source ← Captured.reference (← store.get "rhs") | none
  let src ← input.table[source]?
  require (src.textAt "tag" == some "optional_payload_ptr")
  let .local slot ← Captured.reference (← store.get "lhs") | none
  let alloc ← input.table[slot]?
  require (alloc.textAt "tag" == some "alloc" && alloc.textAt "allocationKind" == some "stack")
  let storeId ← store.natAt "index"
  let castId := storeId + 1
  let cast ← input.table[castId]?
  require (cast.textAt "tag" == some "ptr_cast")
  let .local castSlot ← Captured.reference (← cast.get "operand") | none
  require (castSlot == slot)
  let load ← input.table.find? fun inst => inst.textAt "tag" == some "load" &&
    (inst.get "operand" >>= Captured.reference) == some (.local castId)
  let loadId ← load.natAt "index"
  let pointer@(.pointer true false (.aggregate ..)) ← typeOf 17 (← src.get "type") | none
  require ((← typeOf 17 (← alloc.get "type")) == .pointer true false pointer &&
    (← typeOf 17 (← cast.get "type")) == .pointer false false pointer &&
    (← typeOf 17 (← store.get "type")) == .scalar .unit &&
    (← typeOf 17 (← load.get "type")) == pointer)
  let debug (inst : Raw) := inst.boolAt "debugOnly" == some true &&
    (inst.textAt "tag").any (fun tag =>
      ["dbg_stmt", "dbg_empty_stmt", "dbg_var_val", "dbg_var_ptr", "dbg_arg_inline"].contains tag)
  let pattern := [source, slot, storeId, castId, loadId]
  let consecutive (items : List Raw) :=
    let ids := items.filterMap fun raw => do
      let id ← raw.natural
      let node ← input.table[id]?
      if debug node then none else some id
    (ids.dropWhile (· != source)).take pattern.length == pattern
  require (input.table.any fun inst =>
    inst.textAt "tag" == some "cond_br" &&
      (inst.listAt "thenBody").any consecutive)
  for (ref, users) in [(slot, [storeId, castId]), (castId, [loadId])] do
    require (!(input.guards.any (·.usesInstruction ref 128)) &&
      !(input.table.any fun inst => !debug inst && inst.usesInstruction ref 128 &&
        !(inst.natAt "index").any users.contains))
  pure (storeId, loadId, .local source)

private def operation (earlier : List (Entry loops)) (input : Input)
    (spills : List (Nat × Nat × AggregateAir.Ref))
    (arrayArgument : Option ArrayArgument) (inst : Raw) :
    Option DecodedPrim := do
  let tag ← inst.textAt "tag"
  let index ← inst.natAt "index"
  if spills.any (·.1 == index) then
    pure (.aggregate (.local (.primitive (.copy (.constant (.value (.scalar .unit)))))))
  else if let some (_, _, payload) := spills.find? (·.2.1 == index) then
    pure (.aggregate (.local (.primitive (.copy payload))))
  else if tag == "arg" && index == 0 && arrayArgument.isSome then
    let shape ← arrayArgument
    let .argument 0 ← Captured.primitive input.mapping inst input.table | none
    pure (.aggregate (.alignedByteArrayArgument 0 shape.bytes shape.alignment))
  else if tag == "ret" || tag == "ret_safe" then
    let operand ← inst.get "operand"
    require (input.returnType == StaticEmptySlice.type &&
      (← (← inst.get "type").textAt "kind") == "noreturn")
    pure (.aggregate (← emptySlice operand))
  else if ["call", "call_never_inline", "call_never_tail"].contains tag then
    let callee ← inst.get "callee"
    require ((← callee.textAt "kind") == "function")
    let identity ← readIdentity (← callee.get "identity")
    let target ← earlier.findIdx? (·.identity == identity)
    let entry ← earlier[target]?
    let declaration := entry.input
    let arguments ← callArgumentsWith (callArgument input.table) inst declaration.parameterTypes
    let result ← inst.get "type"
    require (arguments.length == declaration.parameters.length)
    if entry.traps then require (result.textAt "kind" == some "noreturn")
    else require ((← typeOf 17 result) == declaration.returnType)
    if let some refs := arguments.mapM refArgument then
      pure (.aggregate (.invoke target refs))
    else pure (.aggregate (.invokeWithConstants target arguments))
  else if let some context := contextOperation input inst tag then
    pure (.aggregate context)
  else if let some frame := frameWriteOperation input inst tag then
    pure (.aggregate frame)
  else if let some frame := frameReadOperation input inst tag then
    pure (.aggregate frame)
  else if (tag == "store" || tag == "store_safe") &&
      (inst.get "rhs" >>= (·.textAt "kind")) == some "undefined" then
    let .object properties := inst | none
    let destination ← inst.get "lhs"
    let .pointer true false (child@(.aggregate ..)) ← referenceType input.table destination | none
    let fill@(.object fields) ← inst.get "rhs" | none
    let layout ← child.layout
    require (properties.length == 6 && fields.length == 2 && layout.bytes > 0 &&
      (← typeOf 17 (← fill.get "type")) == child &&
      (← typeOf 17 (← inst.get "type")) == .scalar .unit)
    pure (.aggregate (.local (.primitive (.invalidateObject (reference (← Captured.reference destination))))))
  else if (tag == "store" || tag == "store_safe") &&
      (inst.get "rhs" >>= (·.textAt "kind")) == some "aggregate" then
    let .object properties := inst | none
    let destination ← inst.get "lhs"
    let .pointer true false type ← referenceType input.table destination | none
    let declared ← (← referenceTypeRaw input.table destination).get "child"
    require (properties.length == 6 && (← typeOf 17 (← inst.get "type")) == .scalar .unit)
    let value ← recordLiteral 17 declared (← inst.get "rhs")
    require (value.hasType type)
    pure (.aggregate (.local (.primitive (.store (reference (← Captured.reference destination))
      (.constant value)))))
  else if (tag == "store" || tag == "store_safe") &&
      (inst.get "rhs" >>= (·.textAt "kind")) == some "byteArrayConstant" then
    let .object properties := inst | none
    let destination ← inst.get "lhs"
    let .pointer true false type ← referenceType input.table destination | none
    require (properties.length == 6 && (← typeOf 17 (← inst.get "type")) == .scalar .unit)
    let bytes ← byteArrayLiteral (← inst.get "rhs") type
    pure (.aggregate (.storeByteArrayLiteral (reference (← Captured.reference destination)) bytes))
  else if ["get_union_tag", "set_union_tag", "union_init"].contains tag then
    pure (.aggregate (← unionOperation input inst tag))
  else if ["add_with_overflow", "sub_with_overflow", "mul_with_overflow"].contains tag then
    let op := if tag == "add_with_overflow" then Scalar.Arithmetic.add
      else if tag == "sub_with_overflow" then .sub else .mul
    pure (.aggregate (← overflowOperation input inst op))
  else if tag == "cmp_vector" || tag == "reduce" ||
      (tag == "bit_cast" && (inst.get "type" >>= (·.textAt "kind")) == some "vector") then
    pure (.aggregate (← vectorOperation input inst tag))
  else if tag == "int_cast_safe" &&
      ((inst.get "type" >>= (·.textAt "kind")) == some "finiteEnum" ||
        (inst.get "type" >>= (·.textAt "kind")) == some "enum") then
    let .object props := inst | none
    let operand ← inst.get "operand"
    let .scalar (.enumeration decl) ← typeOf 17 (← inst.get "type") | none
    require (props.length == 5 && (decl.isOpenU64 || [8, 32].contains decl.width) &&
      (← referenceType input.table operand) == .scalar (.int false decl.width))
    pure (.aggregate (.checkedEnum decl (reference (← Captured.reference operand))))
  else if tag == "bit_cast" &&
      (inst.get "operand" >>= referenceTypeRaw input.table >>= (·.textAt "kind")) == some "finiteEnum" then
    let .object props := inst | none
    let operand ← inst.get "operand"
    let .scalar (.enumeration decl) ← referenceType input.table operand | none
    require (props.length == 5 && (decl.isOpenU64 || [8, 32].contains decl.width) &&
      (← typeOf 17 (← inst.get "type")) == .scalar (.int false decl.width))
    pure (.aggregate (.enumToUnsigned decl (reference (← Captured.reference operand))))
  else if tag == "not" && (inst.get "type" >>= typeOf 17) == some (.scalar (.int false 32)) then
    let .object props := inst | none
    let operand ← inst.get "operand"
    require (props.length == 5 && (← referenceType input.table operand) == .scalar (.int false 32))
    pure (.aggregate (.complementU32 (reference (← Captured.reference operand))))
  else if tag == "not" && (inst.get "type" >>= typeOf 17) == some (.scalar (.int false 64)) then
    let .object props := inst | none
    let operand ← inst.get "operand"
    require (props.length == 5)
    unsignedWord (← inst.get "type")
    unsignedWord (← referenceTypeRaw input.table operand)
    pure (.aggregate (.complementU64 (reference (← Captured.reference operand))))
  else if tag == "bit_cast" &&
      (inst.get "type" >>= (·.textAt "kind")) == some "globalErrorSet" then
    let .object properties := inst | none
    let operand ← inst.get "operand"
    let .errorValue .tag _ ← referenceType input.table operand | none
    require (properties.length == 5 &&
      (← typeOf 17 (← inst.get "type")) == .errorValue .globalTag [])
    pure (.aggregate (.widenErrorTag (reference (← Captured.reference operand))))
  else if let some comparison := packedWordComparison input inst tag then
    pure (.aggregate comparison)
  else if let some bytes := byteCastOrPointerComparison input inst tag then
    pure (.aggregate bytes)
  else if let some operation := errorObjectOperation input inst tag then pure operation
  else if tag == "load" && (match inst.get "type" >>= typeOf 17 with
      | some (.array lanes (.scalar (.int false 8))) => 1 ≤ lanes && lanes ≤ 64
      | _ => false) then
    let .object properties := inst | none
    let operand ← inst.get "operand"
    let .pointer _ false child ← referenceType input.table operand | none
    require (properties.length == 5 && child == (← typeOf 17 (← inst.get "type")))
    pure (.aggregate (.local (.primitive (.loadBytes (reference (← Captured.reference operand))))))
  else if tag == "ptr_elem_ptr" &&
      (inst.get "lhs" >>= (·.textAt "kind")) == some "terminatedBytePointer" then
    let .object props := inst | none
    let literal ← terminatedPointer (← inst.get "lhs")
    let index ← inst.get "rhs"
    require (props.length == 6 && (← referenceType input.table index) == usize &&
      (← typeOf 17 (← inst.get "type")) == .pointer false false StaticByteSlice.byte)
    pure (.aggregate (.literalElementPointer literal (reference (← Captured.reference index))))
  else if tag == "ptr_elem_ptr" &&
      (inst.get "lhs" >>= (·.textAt "kind")) == some "staticRecordTable" then
    let .object props := inst | none
    let table ← staticRecordTable (← inst.get "lhs")
    let index ← inst.get "rhs"
    require (props.length == 6 && (← referenceType input.table index) == usize &&
      (← typeOf 17 (← inst.get "type")) == .pointer false false table.element)
    pure (.aggregate (.staticElementPointer table (reference (← Captured.reference index))))
  else if tag == "array_elem_val" ||
      (tag == "aggregate_init" && (inst.get "type" >>= (·.textAt "kind")) == some "array") then
    pure (.aggregate (← wordArrayOperation input inst tag))
  else if tag == "aggregate_init" then
    pure (.aggregate (← recordOperation input inst tag))
  else if tag == "struct_field_val" then
    pure (.aggregate (← (unionOperation input inst tag).orElse (fun _ => recordOperation input inst tag)))
  else if (tag == "struct_field_ptr" || tag.startsWith "struct_field_ptr_index_") &&
      (match inst.get "operand" >>= referenceType input.table with
       | some (.pointer _ _ (.taggedUnion ..)) => true | _ => false) then
    pure (.aggregate (← unionOperation input inst tag))
  else if let some optional := optionalRecordOperation input inst tag then
    pure (.aggregate optional)
  else
    if tag == "load" then
      let .pointer _ _ child ← referenceType input.table (← inst.get "operand") | none
      require ((← typeOf 17 (← inst.get "type")) == child)
      match child with | .array .. | .record .. => none | _ => pure ()
    if tag == "store" || tag == "store_safe" then
      let .pointer true _ child ← referenceType input.table (← inst.get "lhs") | none
      require (child == (← referenceType input.table (← inst.get "rhs")) &&
        (← typeOf 17 (← inst.get "type")) == .scalar .unit)
      match child with | .array .. | .record .. => none | _ => pure ()
    pure (.memory (← Captured.primitive input.mapping inst input.table))

private abbrev ExternLayouts := List (Nat × Option Raw)

private def externLayout (layouts : ExternLayouts) (key : Nat) : Option (Option Raw) :=
  (layouts.find? (·.1 == key)).map Prod.snd

private def collectExternLayouts : Nat → Raw → ExternLayouts → ExternLayouts
  | 0, _, layouts => layouts
  | fuel + 1, .array items, layouts =>
    items.foldl (fun layouts item => collectExternLayouts fuel item layouts) layouts
  | fuel + 1, raw@(.object properties), layouts =>
    let layouts := Id.run do
      if raw.textAt "kind" != some "struct" || raw.textAt "containerLayout" != some "extern" then
        return layouts
      let some key := raw.natAt "captureExternType" | return layouts
      match externLayout layouts key with
      | none => return (key, some raw) :: layouts
      | some (some prior) =>
        if raw.equal 128 prior then return layouts
        else return layouts.map fun pair => if pair.1 == key then (key, none) else pair
      | some none => return layouts
    properties.foldl (fun layouts (_, value) => collectExternLayouts fuel value layouts) layouts
  | _ + 1, _, layouts => layouts

private def linkExternLayouts (layouts : ExternLayouts) : Nat → Raw → Option Raw
  | 0, _ => none
  | fuel + 1, .array items => return .array (← items.mapM (linkExternLayouts layouts fuel))
  | fuel + 1, raw@(.object properties) => do
    let kind := raw.textAt "kind"
    require (kind != some "deferredExternStruct")
    if kind == some "pointer" &&
        (raw.get "child" >>= (·.textAt "kind")) == some "deferredExternStruct" then
      let marker@(.object fields) ← raw.get "child" | none
      require (fields.length == 2)
      let key ← marker.natAt "captureExternType"
      let declaration ← (← externLayout layouts key)
      let .aggregate .. ← typeOf 17 declaration | none
      let abi ← declaration.get "layout"
      let earlier ← raw.get "pointeeLayout"
      require (earlier.equal 8 abi || (earlier.textAt "kind" == some "unsupported" &&
        earlier.textAt "reason" == some "non-scalar-layout"))
      pure (.object (properties.map fun (name, value) =>
        (name, if name == "child" then declaration else if name == "pointeeLayout" then abi else value)))
    else
      return .object (← properties.mapM fun (name, value) =>
        return (name, ← linkExternLayouts layouts fuel value))
  | _ + 1, raw => some raw

/-- Resolve deferred extern pointees using type indices from one compiler
invocation. Additional types from that invocation can witness layouts absent
from the call closure. A witness supplies no instructions or callable code.
Missing, conflicting or unsupported layouts fail to link. -/
def resolveExternPointees (records : List Raw) (typeWitnesses : List Raw := []) : Option (List Raw) := do
  let layouts := (typeWitnesses ++ records).foldl
    (fun layouts raw => collectExternLayouts 128 raw layouts) []
  records.mapM (linkExternLayouts layouts 128)

abbrev TerminalTable := List (TerminalSafety.Site × Raw)

private def decodeWith (loops : Bool) (records : List Raw) (optimization : Optimization)
    (terminals : TerminalTable := []) :
    Option (List (AggregateCallClosure.Function loops)) := do
  let entries ← records.foldlM (init := []) fun (earlier : List (Entry loops)) raw => do
    let identity ← readIdentity raw
    require (!earlier.any (·.identity == identity))
    let traps := ((raw.get "signature" >>= (·.get "returnType")) >>= (·.textAt "kind")) == some "noreturn"
    let (input, arrayArgument) ←
      if let some input := prepare raw .directCall optimization traps then some (input, none)
      else if traps then none
      else (prepareArrayArgument raw optimization).map fun (input, shape) => (input, some shape)
    let slots := input.table.filter fun inst =>
      inst.boolAt "payloadVisited" == some true && inst.textAt "tag" == some "ret_ptr"
    let slot := match input.returnType with
      | .taggedUnion .. | .errorObject .. | .optionalObject (.aggregate ..) _ |
        .optionalObject (.taggedUnion ..) _ | .optionalScalar _ => some input.returnType
      | type => if AggregateAir.aggregateType type then some type else none
    let body ← if traps then trapBody input else do
      let spills := input.table.filterMap (payloadPointerSpill input)
      let ordinary := operation earlier input spills arrayArgument
      let decodeOp := fun (inst : Raw) => do
        let index ← inst.natAt "index"
        match terminals.filter (fun t => t.1.caller == identity && t.1.index == index) with
        | [] => ordinary inst
        | [(site, target)] =>
          require (Raw.equal 128 inst (← (← raw.listAt "instructions")[index]?))
          let d ← TerminalSafety.decode site raw target
          pure (.aggregate (.terminal d.site.arguments))
        | _ => none
      let decoded ← bodyWithReturnSlot DecodedPrim.memory decodeOp
        loops true input.table input.guards slot 1024 input.root
      if slots.length ≤ 1 then pure (transport [] 0 decoded) else do
        -- All ret_ptr instructions in a call refer to one caller-owned ABI slot.
        -- Materialize it once before executing that callee, and keep it private
        -- to the call through the same cleanup used for ordinary return slots.
        let type ← slot
        let ids ← slots.mapM (·.natAt "index")
        let shared := 3 * input.table.length + input.guards.length + 256 * input.table.length
        pure (.bind shared (.pointer true false type) (.local (.primitive (.memory (.alloc type))))
          (transport ids shared decoded))
    pure (earlier ++ [⟨identity, input, ⟨input.parameters, input.returnType, body⟩, traps⟩])
  pure (entries.map Entry.function)

def decode (records : List Raw) (optimization : Optimization := .releaseSafe) :
    Option (List AggregateCallClosure.Function) := do
  decodeWith false (← resolveExternPointees records) optimization

def decodeLooping (records : List Raw) (optimization : Optimization := .releaseSafe) :
    Option (List (AggregateCallClosure.Function true)) := do
  decodeWith true (← resolveExternPointees records) optimization

private def terminalIds : AggregateCallClosure.Code true → List Nat
  | .bind id _ (.terminal _) k => id :: terminalIds k
  | .bind _ _ _ k => terminalIds k
  | .branch _ a b | .block _ _ a b => terminalIds a ++ terminalIds b
  | .loop _ _ body => terminalIds body
  | .jump .. | .ret .. | .repeat .. => []

/-- Explicitly authorized endpoints only. Compare the emitted instructions
with the complete inventory so that a skipped site cannot silently pass. -/
def decodeTerminals (records : List Raw) (terminals : TerminalTable) :
    Option (List (AggregateCallClosure.Function true)) := do
  let linked ← resolveExternPointees records
  let functions ← decodeWith true linked .releaseSafe terminals
  require (functions.length == records.length)
  let mut total := 0
  for (raw, f) in records.zip functions do
    let identity ← readIdentity raw
    let expected := (terminals.filter (·.1.caller == identity)).map (·.1.index)
    -- A covered enum can have a synthetic unreachable fallback in the
    -- ordinary decoder. Require the captured no-return calls independently
    -- so that fallback cannot conceal an omitted terminal authorization.
    let mut required := []
    for (inst, i) in (← raw.listAt "instructions").zipIdx do
      if inst.boolAt "payloadVisited" == some true &&
          (inst.get "type" >>= (·.textAt "kind")) == some "noreturn" &&
          ((inst.get "callee").isSome || ((inst.textAt "tag").getD "").startsWith "call") then
        require (inst.textAt "tag" == some "call" && inst.natAt "index" == some i)
        required := i :: required
    require (required.length == expected.length && required.all expected.contains)
    let actual := terminalIds f.body
    require (decide actual.Nodup && expected.length == actual.length && actual.all expected.contains)
    total := total + actual.length
  require (total == terminals.length)
  pure functions

end Compiler.ZigAir.CapturedAggregateCalls
