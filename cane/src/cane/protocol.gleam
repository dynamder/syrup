//// Actor message protocol and cross-layer result/error vocabulary.

import cane/component_id.{type ComponentId}
import cane/effect.{type ComponentSchema}
import cane/key.{type Key}
import cane/provider_index.{type DependencyProviders}
import cane/runtime/process
import cane/symbol_table.{type Value}
import gleam/option.{type Option}

pub const request_timeout_ms = 5000

pub const call_timeout_ms = 1000

pub const timeout_reason = "timeout"

pub type EnvState {
  Stable
  Unstable
}

pub type EnvError {
  UnknownComponent(component: ComponentId)
  UnknownParent(parent: ComponentId)
  CustomFailed(component: ComponentId, reason: String)
  UndeclaredProvide(component: ComponentId, key: Key)
  DuplicateProvide(component: ComponentId, key: Key)
  UndoProviderMissing(provider: ComponentId, key: Key)
  UndoFailed(component: ComponentId, reason: String)
  CallProviderMissing(component: ComponentId, key: Key)
  CallFailed(component: ComponentId, key: Key, reason: String)
  CoreUnavailable(component: ComponentId, reason: String)
  InstantiateFailed(
    parent: ComponentId,
    child: Option(ComponentId),
    reason: String,
  )
  ComponentCrashed(component: ComponentId, reason: String)
}

pub type CoreError {
  CoreEnvError(error: EnvError)
  CoreComponentStartFailed(component: ComponentId, reason: String)
}

pub type Outcome(a) {
  Outcome(value: a, errors: List(EnvError))
}

pub type CallResult =
  Result(#(Option(Value), Value), String)

pub type CoreMessage {
  Insert(
    reply: process.ActorRef(Result(Outcome(ComponentId), CoreError)),
    parent: Option(ComponentId),
    schema: ComponentSchema,
  )
  Retire(
    reply: process.ActorRef(Result(Outcome(Nil), CoreError)),
    id: ComponentId,
  )
  Instantiate(
    reply: process.ActorRef(Result(ComponentId, CoreError)),
    parent: ComponentId,
    schema: ComponentSchema,
  )
  RetireSubtree(reply: process.ActorRef(Nil), root: ComponentId)
  Lookup(
    reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError)),
    caller: ComponentId,
    key: Key,
  )
  Settle(reply: process.ActorRef(Result(Outcome(EnvState), CoreError)))
  CheckView(
    reply: process.ActorRef(Result(DependencyProviders(ComponentId), Nil)),
    id: ComponentId,
  )
  GetProviderHandle(
    reply: process.ActorRef(Result(process.ActorRef(ComponentMessage), Nil)),
    provider: ComponentId,
  )
  ParentOf(
    reply: process.ActorRef(Result(Option(ComponentId), CoreError)),
    id: ComponentId,
  )
  ComponentDown(monitor: process.MonitorRef, reason: String)
  ProviderUnresponsive(provider: ComponentId)
  FromComponent(event: ComponentEvent)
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
  StartLoad(dependency_providers: DependencyProviders(ComponentId))
  BeginStop
  ContinueUnload
  ResolveKey(key: Key)
  ReadBinding(key: Key)
  Call(reply: process.ActorRef(CallResult), key: Key, op: String, arg: Value)
  RestoreBinding(
    reply: process.ActorRef(Result(Nil, String)),
    key: Key,
    previous: Option(Value),
  )
  CustomFinished(result: process.CustomResult)
  Stop
}
