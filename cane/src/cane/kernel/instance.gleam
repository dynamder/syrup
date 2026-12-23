import cane/model/changes
import cane/model/effect.{type Iterator}
import cane/model/identity.{type InstanceName, type ServiceKey}
import cane/model/values.{type Providers, type ServiceTable, empty_service_table}
import gleam/option.{type Option, None}

pub type Inactive {
  Inactive
}

pub type Loading {
  Loading(remaining: Iterator, undo: List(changes.Undo), providers: Providers)
}

pub type Active {
  Active(undo: List(changes.Undo), providers: Providers)
}

pub type Unloading {
  Unloading(undo: List(changes.Undo), providers: Providers)
}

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
    service_table: ServiceTable,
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
      service_table: empty_service_table(),
      retired: False,
      failure: None,
    ),
    phase: Inactive,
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
) -> #(Iterator, List(changes.Undo), Providers) {
  case instance.phase {
    Loading(remaining, undo, providers) -> #(remaining, undo, providers)
  }
}

pub fn active_parts(
  instance: Instance(Active),
) -> #(List(changes.Undo), Providers) {
  case instance.phase {
    Active(undo, providers) -> #(undo, providers)
  }
}

pub fn unloading_parts(
  instance: Instance(Unloading),
) -> #(List(changes.Undo), Providers) {
  case instance.phase {
    Unloading(undo, providers) -> #(undo, providers)
  }
}
