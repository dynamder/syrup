import cane/bindings.{type Bindings}
import cane/instance_name.{type InstanceName}
import cane/instance_phase.{
  type Active, type Inactive, type Loading, type Unloading,
  Active as ActivePhase, Inactive as InactivePhase, Loading as LoadingPhase,
  Unloading as UnloadingPhase,
}
import cane/iterator.{type Iterator}
import cane/providers.{type Providers}
import cane/service_key.{type ServiceKey}
import cane/undo.{type Undo}
import gleam/option.{type Option, None}

pub type Parent {
  Root
  Child(InstanceName)
}

pub type InstanceData {
  InstanceData(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
    parent: Parent,
    bindings: Bindings,
    retired: Bool,
    failure: Option(String),
  )
}

pub type Instance(phase) {
  Instance(data: InstanceData, phase: phase)
}

pub fn new(
  deps: List(ServiceKey),
  provides: List(ServiceKey),
  effect: Iterator,
  parent: Parent,
) -> Instance(Inactive) {
  Instance(
    data: InstanceData(
      deps: deps,
      provides: provides,
      effect: effect,
      parent: parent,
      bindings: bindings.empty(provides),
      retired: False,
      failure: None,
    ),
    phase: InactivePhase,
  )
}

pub fn retire(instance: Instance(phase)) -> Instance(phase) {
  case instance {
    Instance(data, phase) ->
      Instance(InstanceData(..data, retired: True), phase)
  }
}

pub fn loading_parts(
  instance: Instance(Loading),
) -> #(Iterator, List(Undo), Providers) {
  case instance.phase {
    LoadingPhase(remaining, undo, providers) -> #(remaining, undo, providers)
  }
}

pub fn active_parts(instance: Instance(Active)) -> #(List(Undo), Providers) {
  case instance.phase {
    ActivePhase(undo, providers) -> #(undo, providers)
  }
}

pub fn unloading_parts(
  instance: Instance(Unloading),
) -> #(List(Undo), Providers) {
  case instance.phase {
    UnloadingPhase(undo, providers) -> #(undo, providers)
  }
}
