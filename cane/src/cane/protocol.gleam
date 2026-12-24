//// Actor message protocol shared by core and component processes.

import cane/effect.{type ComponentSchema}
import cane/runtime/ffi
import cane/types.{
  type ComponentId, type CoreError, type CustomResult, type EnvError,
  type EnvState, type Key, type Outcome, type Value,
}
import gleam/dict.{type Dict}
import gleam/option.{type Option}

pub const call_timeout_ms = 5000

pub const operate_timeout_ms = 1000

pub const timeout_reason = "timeout"

pub type OperateResult =
  Result(#(Option(Value), Value), String)

pub type CoreMessage {
  Insert(
    reply: ffi.Subject(Result(Outcome(ComponentId), CoreError)),
    parent: Option(ComponentId),
    schema: ComponentSchema,
  )
  Retire(reply: ffi.Subject(Result(Outcome(Nil), CoreError)), id: ComponentId)
  Instantiate(
    reply: ffi.Subject(Result(ComponentId, CoreError)),
    parent: ComponentId,
    schema: ComponentSchema,
  )
  RetireSubtree(reply: ffi.Subject(Nil), root: ComponentId)
  Lookup(
    reply: ffi.Subject(Result(Outcome(Option(Value)), CoreError)),
    caller: ComponentId,
    key: Key,
  )
  Settle(reply: ffi.Subject(Result(Outcome(EnvState), CoreError)))
  CheckView(
    reply: ffi.Subject(Result(Dict(Key, ComponentId), Nil)),
    id: ComponentId,
  )
  GetProviderHandle(
    reply: ffi.Subject(Result(ffi.Subject(ComponentMessage), Nil)),
    provider: ComponentId,
  )
  ParentOf(
    reply: ffi.Subject(Result(Option(ComponentId), CoreError)),
    id: ComponentId,
  )
  ComponentDown(monitor: ffi.MonitorRef, reason: String)
  ProviderUnresponsive(provider: ComponentId)
  FromComponent(event: ComponentEvent)
  Shutdown
}

pub type ComponentEvent {
  LoadWaiting(id: ComponentId)
  BecameActive(id: ComponentId, keys: List(Key))
  EnteredUnloading(id: ComponentId, errors: List(EnvError), blocked: Bool)
  BecameInactive(id: ComponentId, errors: List(EnvError))
  ResolvedKey(provider: Option(ComponentId))
  BindingValue(value: Option(Value))
}

pub type ComponentMessage {
  StartLoad(view: Dict(Key, ComponentId))
  BeginStop
  ContinueUnload
  ResolveKey(key: Key)
  ReadBinding(key: Key)
  Operate(reply: ffi.Subject(OperateResult), key: Key, op: String, arg: Value)
  RestoreBinding(
    reply: ffi.Subject(Result(Nil, String)),
    key: Key,
    previous: Option(Value),
  )
  CustomFinished(result: CustomResult)
  Stop
}
