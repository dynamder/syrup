import cane/model/identity.{type InstanceName, type ServiceKey, key_to_string}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// 服务值；任意字符串都合法，包括空串。
pub opaque type ServiceValue {
  ServiceValue(String)
}

/// 构造服务值。
pub fn new(raw: String) -> ServiceValue {
  ServiceValue(raw)
}

/// 取回服务值的原始字符串。
pub fn to_string(value: ServiceValue) -> String {
  case value {
    ServiceValue(raw) -> raw
  }
}

/// 服务键到值的原始表。
pub type RawServiceTable =
  Dict(ServiceKey, ServiceValue)

/// 表的键越出实例声明的 provides。
pub type UndeclaredKey {
  UndeclaredKey(key: ServiceKey)
}

/// 已按 provides 校验的自身服务表（论文的 σ_n）。
/// 不透明，保证 `dom(table) ⊆ provides` 只能经 `verify` / `set_value` 成立。
pub opaque type ServiceTable {
  ServiceTable(table: RawServiceTable)
}

/// 对服务表的只读视图/投影（自身表读视图、dep_values、visible_services）。
pub opaque type ServiceTableView {
  ServiceTableView(table: RawServiceTable)
}

fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
}

/// 校验原始表的键都属于 provides。
pub fn verify(
  provides: List(ServiceKey),
  table: RawServiceTable,
) -> Result(ServiceTable, UndeclaredKey) {
  case
    dict.to_list(table)
    |> list.find(fn(entry) { !contains_key(provides, entry.0) })
  {
    Ok(entry) -> Error(UndeclaredKey(key: entry.0))
    Error(Nil) -> Ok(ServiceTable(table))
  }
}

/// 空的服务表。
pub fn empty_service_table() -> ServiceTable {
  ServiceTable(dict.new())
}

/// 在已校验的服务表上设置一个键的值。
pub fn set_value(
  provides: List(ServiceKey),
  table: ServiceTable,
  key: ServiceKey,
  value: ServiceValue,
) -> Result(ServiceTable, UndeclaredKey) {
  case contains_key(provides, key) {
    False -> Error(UndeclaredKey(key: key))
    True -> Ok(ServiceTable(dict.insert(table.table, key, value)))
  }
}

/// 取回已校验服务表的原始表。
pub fn to_raw(table: ServiceTable) -> RawServiceTable {
  table.table
}

/// 由已校验服务表派生只读视图。
pub fn view(table: ServiceTable) -> ServiceTableView {
  ServiceTableView(table.table)
}

/// 由原始表派生只读视图。
pub fn from_raw(table: RawServiceTable) -> ServiceTableView {
  ServiceTableView(table)
}

/// 取回视图背后的原始表。
pub fn view_to_raw(view: ServiceTableView) -> RawServiceTable {
  view.table
}

/// 从视图按键读取服务值。
pub fn get(view: ServiceTableView, key: ServiceKey) -> Option(ServiceValue) {
  case dict.get(view.table, key) {
    Ok(value) -> Some(value)
    Error(Nil) -> None
  }
}

/// 视图是否包含某个键。
pub fn has_key(view: ServiceTableView, key: ServiceKey) -> Bool {
  dict.has_key(view.table, key)
}

/// 按服务键字符串升序排列表内键，供 Action 输出与确定性遍历。
pub fn sorted_keys(table: RawServiceTable) -> List(ServiceKey) {
  table
  |> dict.to_list
  |> list.map(fn(entry) { entry.0 })
  |> list.sort(fn(a, b) { string.compare(key_to_string(a), key_to_string(b)) })
}

/// 依赖键到提供者实例名字的映射。
pub type Providers =
  Dict(ServiceKey, InstanceName)

/// 空提供者表。
pub fn empty_providers() -> Providers {
  dict.new()
}

/// 查询某个服务键的提供者。
pub fn get_provider(
  providers: Providers,
  key: ServiceKey,
) -> Result(InstanceName, Nil) {
  dict.get(providers, key)
}

/// 两个提供者表是否记录完全相同的键与提供者身份。
pub fn same_providers(left: Providers, right: Providers) -> Bool {
  dict.size(left) == dict.size(right)
  && list.all(dict.to_list(left), fn(entry) {
    case dict.get(right, entry.0) {
      Ok(provider) -> provider == entry.1
      Error(Nil) -> False
    }
  })
}
