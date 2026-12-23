import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import gleam/dict.{type Dict}
import gleam/list

pub type Providers =
  Dict(ServiceKey, InstanceName)

pub fn empty() -> Providers {
  dict.new()
}

pub fn get(providers: Providers, key: ServiceKey) -> Result(InstanceName, Nil) {
  dict.get(providers, key)
}

pub fn insert(
  providers: Providers,
  key: ServiceKey,
  provider: InstanceName,
) -> Providers {
  dict.insert(providers, key, provider)
}

pub fn same(left: Providers, right: Providers) -> Bool {
  dict.size(left) == dict.size(right)
  && list.all(dict.to_list(left), fn(entry) {
    case dict.get(right, entry.0) {
      Ok(provider) -> provider == entry.1
      Error(Nil) -> False
    }
  })
}
