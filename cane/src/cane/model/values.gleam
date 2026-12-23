import cane/model/identity.{type InstanceId, type ServiceKey, key_to_string}
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// 服务值；内核不解释其内容。
pub type Value =
  Dynamic

/// 服务条目：接收调用方附带的元数据列表并返回值。
pub type ServiceEntry =
  fn(List(Dynamic)) -> Value

/// 服务键到条目的原始表。
pub type RawServiceTable =
  Dict(ServiceKey, ServiceEntry)

/// 按键写入：写入条目（新增或改值），或删除键。
pub type EntryChange {
  SetEntry(key: ServiceKey, entry: ServiceEntry)
  DeleteEntry(key: ServiceKey)
}

/// 表的键越出实例声明的 provides。
pub type UndeclaredKey {
  UndeclaredKey(key: ServiceKey)
}

/// 已按 provides 校验的自身服务表（论文的 σ_n）。
/// 不透明，保证 dom(table) ⊆ provides 只能经 verify / set_entry 成立。
pub opaque type ServiceTable {
  ServiceTable(table: RawServiceTable)
}

/// 列表是否包含指定服务键。
pub fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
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

/// 在已校验的服务表上设置一个键的条目。
pub fn set_entry(
  provides: List(ServiceKey),
  table: ServiceTable,
  key: ServiceKey,
  entry: ServiceEntry,
) -> Result(ServiceTable, UndeclaredKey) {
  case contains_key(provides, key) {
    False -> Error(UndeclaredKey(key: key))
    True -> Ok(ServiceTable(dict.insert(table.table, key, entry)))
  }
}

/// 取回已校验服务表的原始表。
pub fn to_raw(table: ServiceTable) -> RawServiceTable {
  table.table
}

/// 从原始表按键取条目。
pub fn lookup(table: RawServiceTable, key: ServiceKey) -> Option(ServiceEntry) {
  case dict.get(table, key) {
    Ok(entry) -> Some(entry)
    Error(Nil) -> None
  }
}

/// 原始表是否包含某个键。
pub fn has_key(table: RawServiceTable, key: ServiceKey) -> Bool {
  dict.has_key(table, key)
}

/// 按服务键字符串升序排列表内键，供 Action 输出与确定性遍历。
pub fn sorted_keys(table: RawServiceTable) -> List(ServiceKey) {
  table
  |> dict.to_list
  |> list.map(fn(entry) { entry.0 })
  |> list.sort(fn(a, b) { string.compare(key_to_string(a), key_to_string(b)) })
}

/// 依赖键到提供者实例身份的映射。
pub type Providers =
  Dict(ServiceKey, InstanceId)

/// 空提供者表。
pub fn empty_providers() -> Providers {
  dict.new()
}

/// 查询某个服务键的提供者。
pub fn get_provider(
  providers: Providers,
  key: ServiceKey,
) -> Result(InstanceId, Nil) {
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
