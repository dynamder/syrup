//// Key contracts and dependency probes: the single source for tenant
//// namespaces, contract schemas, and how the service probes its dependencies.

import cane/key.{
  type Key, type KeySchema, type Namespace, key_schema, named_namespace,
}
import cane/runtime/process as cane_process
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/result

pub type Probe {
  Probe(op: String, arg: Dynamic)
}

pub fn namespace(tenant: String) -> Namespace {
  let assert Ok(found) = named_namespace(tenant)
  found
}

pub fn settings(tenant: String) -> KeySchema {
  contract(tenant, "settings", ["get", "describe"])
}

pub fn log(tenant: String) -> KeySchema {
  contract(tenant, "log", ["append"])
}

pub fn metrics(tenant: String) -> KeySchema {
  contract(tenant, "metrics", ["record"])
}

pub fn service(tenant: String) -> KeySchema {
  contract(tenant, "service", ["status"])
}

/// Resolves how to probe a dependency key; unknown keys return an error.
pub fn probe(tenant: String, key: Key) -> Result(Probe, String) {
  probe_table(tenant)
  |> list.find(fn(entry) { entry.0 == key })
  |> result.map(fn(entry) { entry.1 })
  |> result.map_error(fn(_) { "unknown dependency key: " <> key })
}

fn contract(tenant: String, name: Key, ops: List(String)) -> KeySchema {
  let assert Ok(schema) = key_schema(namespace(tenant), name, ops)
  schema
}

fn probe_table(tenant: String) -> List(#(Key, Probe)) {
  [
    #(
      log(tenant).name,
      Probe(
        op: "append",
        arg: cane_process.to_dynamic("service peer event tenant=" <> tenant),
      ),
    ),
    #(
      metrics(tenant).name,
      Probe(op: "record", arg: cane_process.to_dynamic("service.attached")),
    ),
  ]
}
