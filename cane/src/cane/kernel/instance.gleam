import cane/model/changes.{type IterationDelta, type Undo}
import cane/model/effect.{type Continuation, type Iterator, type SideEffect}
import cane/model/identity.{type InstanceId, type ServiceKey}
import cane/model/values.{type Providers, type ServiceTable, empty_service_table}
import gleam/option.{type Option, None}

pub type Inactive {
  Inactive
}

/// 等待 runtime 回传结果的一步：预计算的 delta、要执行的副作用与 continuation。
/// landing 表示该步在 target 已翻转时按 L-Divert 落地，只应用后即转入卸载。
pub type PendingStep {
  PendingStep(
    token: Int,
    delta: IterationDelta,
    effect: SideEffect,
    next: Continuation,
    landing: Bool,
  )
}

/// 加载中实例的状态：剩余迭代器、已积累的撤销、绑定的提供者视图（committed view）、
/// 已消耗的激活步数与等待 runtime 的待决步。
pub type Loading {
  Loading(
    remaining: Iterator,
    undo: List(Undo),
    committed: Providers,
    steps: Int,
    pending: Option(PendingStep),
  )
}

pub type Active {
  Active(undo: List(Undo), providers: Providers)
}

pub type Unloading {
  Unloading(undo: List(Undo), providers: Providers)
}

pub type Parent {
  Root
  Child(InstanceId)
}

/// 实例数据：outcome 对应论文的 FAILED，记录预期内失败的原因。
pub type InstanceData {
  InstanceData(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
    parent: Parent,
    service_table: ServiceTable,
    retired: Bool,
    outcome: Option(String),
    component_identity: String,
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
  component_identity: String,
) -> Instance(Inactive) {
  Instance(
    data: InstanceData(
      deps: deps,
      provides: provides,
      effect: effect,
      parent: parent,
      service_table: empty_service_table(),
      retired: False,
      outcome: None,
      component_identity: component_identity,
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
) -> #(Iterator, List(Undo), Providers) {
  case instance.phase {
    Loading(remaining, undo, committed, _, _) -> #(remaining, undo, committed)
  }
}

pub fn loading_steps(instance: Instance(Loading)) -> Int {
  case instance.phase {
    Loading(_, _, _, steps, _) -> steps
  }
}

pub fn loading_pending(instance: Instance(Loading)) -> Option(PendingStep) {
  case instance.phase {
    Loading(_, _, _, _, pending) -> pending
  }
}

pub fn active_parts(instance: Instance(Active)) -> #(List(Undo), Providers) {
  case instance.phase {
    Active(undo, providers) -> #(undo, providers)
  }
}

pub fn unloading_parts(
  instance: Instance(Unloading),
) -> #(List(Undo), Providers) {
  case instance.phase {
    Unloading(undo, providers) -> #(undo, providers)
  }
}
