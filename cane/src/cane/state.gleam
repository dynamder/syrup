import cane/instance.{type Instance}
import cane/instance_name.{type InstanceName}
import cane/table.{type Table}
import gleam/dict.{type Dict}

/// 内核状态：F_γ : 𝔑 ⇀ 𝔉Γ（Def 50 p32），加 Γ 中未被任何 σ 命名的其余部分
/// 与匿名实例名字计数器。
pub type State {
  State(
    instances: Dict(InstanceName, Instance),
    /// Γ 中不属于任何实例的其余绑定（Def 50 p32），M0 不读写；
    /// 不要与迭代器上下文 `cane/context.Context` 混淆。
    unowned: Table,
    next_generated: Int,
  )
}

/// 按名字查找实例时该名字不在 F_γ 中（唯一“未知实例”概念类型）。
pub type UnknownInstance {
  UnknownInstance(name: InstanceName)
}

/// 初始状态：空注册表、空 unowned、匿名名字计数器为 0。
pub fn empty() -> State {
  State(instances: dict.new(), unowned: dict.new(), next_generated: 0)
}

/// 按名字取实例；未知名字返回 `Error(UnknownInstance)`，不存在静默 None 路径。
pub fn lookup(
  state: State,
  name: InstanceName,
) -> Result(Instance, UnknownInstance) {
  case state {
    State(instances, _, _) ->
      case dict.get(instances, name) {
        Ok(instance) -> Ok(instance)
        Error(Nil) -> Error(UnknownInstance(name: name))
      }
  }
}
