//// Shared domain types, contracts, snapshots, and errors.

import gleam/dynamic.{type Dynamic}
import gleam/option.{type Option}

pub type Key =
  String

pub type Value =
  Dynamic

pub type CustomResult =
  Result(#(Dynamic, List(fn() -> Nil)), #(String, List(fn() -> Nil)))

pub type Namespace =
  String

pub const default_namespace: Namespace = "default"

pub type ComponentId =
  Int

pub type KeySchema {
  KeySchema(name: Key, ops: List(String))
}

pub type Lifecycle {
  LifecycleInactive
  LifecycleLoading
  LifecycleActive
  LifecycleUnloading
}

pub type EnvState {
  Stable
  Unstable
}

pub type OperationHandler =
  fn(Key, String, Dynamic, Option(Value)) -> Result(#(Value, Dynamic), String)

pub type EnvError {
  UnknownComponent(component: ComponentId)
  UnknownParent(parent: ComponentId)
  UnsupportedStep(component: ComponentId, step: String)
  CustomFailed(component: ComponentId, reason: String)
  UndeclaredProvide(component: ComponentId, key: Key)
  DuplicateProvide(component: ComponentId, key: Key)
  ProviderConflict(component: ComponentId, key: Key)
  UndoProviderMissing(provider: ComponentId, key: Key)
  UndoFailed(component: ComponentId, reason: String)
  OperateProviderMissing(component: ComponentId, key: Key)
  OperateFailed(component: ComponentId, key: Key, reason: String)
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
