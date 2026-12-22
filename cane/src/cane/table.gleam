import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}
import gleam/dict.{type Dict}
import gleam/list
import gleam/string

/// 服务键到值的表；σ_n、σ_γ 与 State.unowned 的底层表示。
pub type Table =
  Dict(ServiceKey, ServiceValue)

/// ω（Def 49 p32）：依赖键 → 提供者名字，只记身份不记值。
pub type Resolution =
  Dict(ServiceKey, InstanceName)

/// 按 `service_key.to_string` 升序排列表内键，供 Action 输出与确定性遍历。
pub fn sorted_keys(table: Table) -> List(ServiceKey) {
  table
  |> dict.to_list
  |> list.map(fn(entry) { entry.0 })
  |> list.sort(fn(a, b) {
    string.compare(service_key.to_string(a), service_key.to_string(b))
  })
}
