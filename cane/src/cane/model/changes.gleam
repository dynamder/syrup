import cane/model/identity.{type InstanceId, type ServiceKey}
import cane/model/values.{
  type RawServiceTable, type ServiceEntry, type ServiceTable,
}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}

/// 一次迭代对状态构造的新数据（论文的 δ）：自身完整新服务表 σ'_n，
/// 声明的依赖键处在提供者服务表上构造的新条目，以及可选的 Custom 补偿。
pub type IterationDelta {
  IterationDelta(
    service_table: ServiceTable,
    dependency_entries: List(#(ServiceKey, ServiceEntry)),
    custom: Option(fn() -> Nil),
  )
}

/// 在已校验服务表上构造一次迭代 delta。
pub fn delta(
  service_table: ServiceTable,
  dependency_entries: List(#(ServiceKey, ServiceEntry)),
) -> IterationDelta {
  IterationDelta(
    service_table: service_table,
    dependency_entries: dependency_entries,
    custom: None,
  )
}

/// 在已校验服务表上构造一次迭代 delta，并附带组件自定义补偿。
pub fn delta_with_custom(
  service_table: ServiceTable,
  dependency_entries: List(#(ServiceKey, ServiceEntry)),
  custom: fn() -> Nil,
) -> IterationDelta {
  IterationDelta(
    service_table: service_table,
    dependency_entries: dependency_entries,
    custom: Some(custom),
  )
}

/// 仅构造自身服务表变化的 delta。
pub fn table_only(service_table: ServiceTable) -> IterationDelta {
  IterationDelta(
    service_table: service_table,
    dependency_entries: [],
    custom: None,
  )
}

/// 取回 delta 的自身服务表。
pub fn service_table(delta: IterationDelta) -> ServiceTable {
  case delta {
    IterationDelta(service_table, _, _) -> service_table
  }
}

/// 取回 delta 的依赖键新条目列表。
pub fn dependency_entries(
  delta: IterationDelta,
) -> List(#(ServiceKey, ServiceEntry)) {
  case delta {
    IterationDelta(_, dependency_entries, _) -> dependency_entries
  }
}

/// 取回 delta 附带的 Custom 补偿。
pub fn custom(delta: IterationDelta) -> Option(fn() -> Nil) {
  case delta {
    IterationDelta(_, _, custom) -> custom
  }
}

/// 撤销栈元素：内核从旧表推导的 Env 逆，或组件提供的 Custom 补偿。
pub type Undo {
  /// 移除本步新增的自身服务键。
  Withdraw(ServiceKey)
  /// 恢复本步改写或删除的自身服务条目。
  Restore(ServiceKey, ServiceEntry)
  /// 恢复依赖键在提供者服务表中的旧条目。
  RestoreDependency(ServiceKey, ServiceEntry)
  /// 退役本步实例化的子实例。
  RetireInstance(InstanceId)
  /// 组件自定义补偿；由 runtime 在卸载时执行。
  Custom(fn() -> Nil)
}

/// 本撤回会写到自身服务表的键。
pub fn written_keys(undo: Undo) -> List(ServiceKey) {
  case undo {
    Withdraw(key) -> [key]
    Restore(key, _) -> [key]
    RestoreDependency(_, _) -> []
    RetireInstance(_) -> []
    Custom(_) -> []
  }
}

/// 按一条撤回记录复原原始服务表。
pub fn apply(table: RawServiceTable, undo: Undo) -> RawServiceTable {
  case undo {
    Withdraw(key) -> dict.delete(table, key)
    Restore(key, entry) -> dict.insert(table, key, entry)
    RestoreDependency(_, _) -> table
    RetireInstance(_) -> table
    Custom(_) -> table
  }
}

/// 按栈顺序应用全部撤回记录。
pub fn apply_all(
  table: RawServiceTable,
  undo_stack: List(Undo),
) -> RawServiceTable {
  list.fold(undo_stack, table, apply)
}
