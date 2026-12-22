import cane/bindings.{type Bindings}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator}
import cane/service_key.{type ServiceKey}
import cane/table.{type Resolution}
import cane/undo.{type Undo}
import gleam/option.{type Option}

/// π：实例在依赖树中的父节点；根组件为 Root。
pub type Parent {
  Root
  Child(InstanceName)
}

/// θ（Def 49 式 43 p32）：实例生命周期。accumulator 是待撤回的 Undo 栈，
/// resolution 是当前已提交的 ω。`Reloading.remaining` 必须与实例同名 owner。
pub type Lifecycle {
  Inactive
  Reloading(
    remaining: Iterator,
    accumulator: List(Undo),
    resolution: Resolution,
  )
  Active(accumulator: List(Undo), resolution: Resolution)
  Unloading(accumulator: List(Undo), resolution: Resolution)
}

/// 论文 fiber，Def 49 p32：注册表 F_γ 的一行 ⟨d,p,e,π,σ,τ,θ⟩ 加 §4.4 outcome。
/// `outcome = Some(reason)` 表示该实例失败，`is_settled` 对其容忍。
pub type Instance {
  Instance(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
    parent: Parent,
    bindings: Bindings,
    retired: Bool,
    outcome: Option(String),
    state: Lifecycle,
  )
}
