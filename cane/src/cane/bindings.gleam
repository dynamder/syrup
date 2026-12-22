import cane/service_key.{type ServiceKey}
import cane/table.{type Table}
import cane/update.{type Update}
import gleam/dict

/// σ_n：该实例自己建立的绑定表，连同它声明的 provides。
/// 不透明，只能由 `from_update` 或 `empty` 构造，保持 dom(table) ⊆ provides。
pub opaque type Bindings {
  Bindings(provides: List(ServiceKey), table: Table)
}

/// 用一次已校验的 Update 替换本实例的绑定表。
pub fn from_update(update: Update) -> Bindings {
  Bindings(provides: update.provides(update), table: update.table(update))
}

/// 初始 σ_n = ∅（O-Insert）：保留声明 provides，表为空。
pub fn empty(provides: List(ServiceKey)) -> Bindings {
  Bindings(provides: provides, table: dict.new())
}

/// 本实例当前绑定表。
pub fn table(bindings: Bindings) -> Table {
  case bindings {
    Bindings(_, table) -> table
  }
}

/// 本实例声明的 provides。
pub fn provides(bindings: Bindings) -> List(ServiceKey) {
  case bindings {
    Bindings(provides, _) -> provides
  }
}
