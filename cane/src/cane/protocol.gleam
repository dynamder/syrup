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

pub type CoreMessage {
  Insert(
    reply: ffi.Subject(Result(Outcome(ComponentId), CoreError)),
    parent: Option(ComponentId),
    schema: ComponentSchema,
  )
  Retire(reply: ffi.Subject(Result(Outcome(Nil), CoreError)), id: ComponentId)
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
  CustomFinished(result: CustomResult)
  Stop
}
