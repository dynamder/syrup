//// Actor message protocol and cross-layer result/error vocabulary.

import cane/component/id.{type ComponentId}
import cane/component/symbol_table.{
  type OperationArg, type OperationOutcome, type Value,
}
import cane/effect.{type ComponentSchema}
import cane/key.{type Key}
import cane/provider_index.{type DependencyProviders}
import cane/runtime/process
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
  Result(#(Option(Value), OperationOutcome), String)

pub type CoreMessage {
  ClientRequestedComponentInsertion(
    reply: process.ActorRef(Result(Outcome(ComponentId), CoreError)),
    parent: Option(ComponentId),
    schema: ComponentSchema,
  )
  ClientRequestedComponentRetirement(
    reply: process.ActorRef(Result(Outcome(Nil), CoreError)),
    id: ComponentId,
  )
  ComponentRequestedChildInstantiation(
    reply: process.ActorRef(Result(ComponentId, CoreError)),
    parent: ComponentId,
    schema: ComponentSchema,
  )
  ComponentRequestedSubtreeRetirement(
    reply: process.ActorRef(Nil),
    root: ComponentId,
  )
  ClientRequestedBindingLookup(
    reply: process.ActorRef(Result(Outcome(Option(Value)), CoreError)),
    caller: ComponentId,
    key: Key,
  )
  ClientRequestedSettlement(
    reply: process.ActorRef(Result(Outcome(EnvState), CoreError)),
  )
  ComponentRequestedCurrentDependencyProviders(
    reply: process.ActorRef(Result(DependencyProviders(ComponentId), Nil)),
    id: ComponentId,
  )
  ComponentRequestedProviderHandle(
    reply: process.ActorRef(Result(process.ActorRef(ComponentMessage), Nil)),
    provider: ComponentId,
  )
  ClientRequestedComponentParent(
    reply: process.ActorRef(Result(Option(ComponentId), CoreError)),
    id: ComponentId,
  )
  MonitorReportedComponentExit(monitor: process.MonitorRef, reason: String)
  ComponentReportedProviderUnresponsive(provider: ComponentId)
  ComponentReportedEvent(event: ComponentEvent)
}

pub type ComponentEvent {
  ComponentWaitedForCustomResult(id: ComponentId)
  ComponentEnteredActiveState(id: ComponentId, keys: List(Key))
  ComponentEnteredUnloadingState(
    id: ComponentId,
    errors: List(EnvError),
    blocked: Bool,
  )
  ComponentEnteredInactiveState(id: ComponentId, errors: List(EnvError))
  ComponentResolvedDependencyKey(provider: Option(ComponentId))
  ComponentReturnedBindingValue(value: Option(Value))
}

pub type ComponentMessage {
  CoreRequestedComponentLoad(
    dependency_providers: DependencyProviders(ComponentId),
    dependency_refs: DependencyProviders(process.ActorRef(ComponentMessage)),
  )
  CoreRequestedDependencyProvidersUpdate(
    dependency_providers: DependencyProviders(ComponentId),
    dependency_refs: DependencyProviders(process.ActorRef(ComponentMessage)),
  )
  CoreRequestedComponentStop
  CoreGrantedUnloadContinuation
  CoreRequestedKeyResolution(key: Key)
  CoreRequestedBindingRead(key: Key)
  ComponentRequestedBindingCall(
    reply: process.ActorRef(CallResult),
    key: Key,
    op: String,
    arg: OperationArg,
  )
  ComponentRequestedBindingRestore(
    reply: process.ActorRef(Result(Nil, String)),
    key: Key,
    previous: Option(Value),
  )
  CustomTaskReportedCompletion(result: process.CustomResult)
  CoreRequestedComponentTermination
}
