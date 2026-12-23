import cane/model/identity.{type InstanceName, type ServiceKey, key_to_string}
import gleam/dict.{type Dict}
import gleam/list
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

/// 服务键到值的表。
pub type Table =
  Dict(ServiceKey, ServiceValue)

/// 按服务键字符串升序排列表内键，供 Action 输出与确定性遍历。
pub fn sorted_keys(table: Table) -> List(ServiceKey) {
  table
  |> dict.to_list
  |> list.map(fn(entry) { entry.0 })
  |> list.sort(fn(a, b) { string.compare(key_to_string(a), key_to_string(b)) })
}

/// 依赖键到提供者实例名字的映射。
pub type Providers =
  Dict(ServiceKey, InstanceName)

/// 空提供者表。
pub fn empty() -> Providers {
  dict.new()
}

/// 查询某个服务键的提供者。
pub fn get(providers: Providers, key: ServiceKey) -> Result(InstanceName, Nil) {
  dict.get(providers, key)
}

/// 两个提供者表是否记录完全相同的键与提供者身份。
pub fn same(left: Providers, right: Providers) -> Bool {
  dict.size(left) == dict.size(right)
  && list.all(dict.to_list(left), fn(entry) {
    case dict.get(right, entry.0) {
      Ok(provider) -> provider == entry.1
      Error(Nil) -> False
    }
  })
}
