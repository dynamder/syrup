import cane/model/changes.{delta, table_only}
import cane/model/effect.{
  type Component, type Iterator, Component as ComponentCtor, Raise, Yield,
}
import cane/model/identity
import cane/model/values
import gleam/dict.{type Dict}
import gleam/dynamic
import gleam/list
import gleam/option.{Some}
import gleam/string

pub fn name(raw: String) -> identity.InstanceName {
  let assert Ok(value) = identity.name(raw)
  value
}

pub fn namespace(raw: String) -> identity.Namespace {
  let assert Ok(value) = identity.namespace(raw)
  value
}

pub fn global() -> identity.Namespace {
  identity.global()
}

pub fn id(raw: String) -> identity.InstanceId {
  identity.instance_id(global(), name(raw))
}

pub fn id_in(namespace_raw: String, raw: String) -> identity.InstanceId {
  identity.instance_id(namespace(namespace_raw), name(raw))
}

pub fn key(raw: String) -> identity.ServiceKey {
  let assert Ok(value) = identity.key(raw)
  value
}

pub fn value(raw: String) -> values.Value {
  dynamic.string(raw)
}

pub fn entry(raw: String) -> values.ServiceEntry {
  fn(_metadata) { value(raw) }
}

pub fn read(entry: values.ServiceEntry) -> values.Value {
  entry([])
}

pub fn entry_table(
  entries: List(#(String, values.ServiceEntry)),
) -> values.RawServiceTable {
  list.fold(entries, dict.new(), fn(acc, pair) {
    dict.insert(acc, key(pair.0), pair.1)
  })
}

pub fn table(entries: List(#(String, String))) -> values.RawServiceTable {
  entries
  |> list.map(fn(pair) { #(pair.0, entry(pair.1)) })
  |> entry_table
}

pub fn read_table(
  table: values.RawServiceTable,
) -> Dict(identity.ServiceKey, values.Value) {
  dict.fold(table, dict.new(), fn(acc, key, entry_fn) {
    dict.insert(acc, key, read(entry_fn))
  })
}

pub fn empty_table() -> values.RawServiceTable {
  dict.new()
}

pub fn keys(raws: List(String)) -> List(identity.ServiceKey) {
  list.map(raws, key)
}

fn verified_table(
  provides: List(identity.ServiceKey),
  raw: values.RawServiceTable,
) -> values.ServiceTable {
  let assert Ok(service_table) = values.verify(provides, raw)
  service_table
}

fn signature_identity(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
) -> String {
  let deps_text =
    deps
    |> list.map(identity.key_to_string)
    |> string.join(",")
  let provides_text =
    provides
    |> list.map(identity.key_to_string)
    |> string.join(",")
  "deps:" <> deps_text <> "|provides:" <> provides_text
}

pub fn component_with_identity(
  component_identity: String,
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  iter: Iterator,
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: iter,
    identity: component_identity,
  )
}

pub fn make_effect(
  provides: List(identity.ServiceKey),
  steps: List(values.RawServiceTable),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let service_table = verified_table(provides, head)
      effect.from_fn(fn() {
        Some(
          Yield(table_only(service_table), effect.no_effect(), fn(_) {
            make_effect(provides, rest)
          }),
        )
      })
    }
  }
}

pub fn component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(values.RawServiceTable),
) -> Component {
  component_with_identity(
    signature_identity(deps, provides),
    deps,
    provides,
    make_effect(provides, steps),
  )
}

pub fn make_delta_effect(
  provides: List(identity.ServiceKey),
  steps: List(
    #(values.RawServiceTable, List(#(identity.ServiceKey, values.ServiceEntry))),
  ),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let service_table = verified_table(provides, head.0)
      let step = delta(service_table, head.1)
      effect.from_fn(fn() {
        Some(
          Yield(step, effect.no_effect(), fn(_) {
            make_delta_effect(provides, rest)
          }),
        )
      })
    }
  }
}

pub fn component_with_deltas(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(
    #(values.RawServiceTable, List(#(identity.ServiceKey, values.ServiceEntry))),
  ),
) -> Component {
  component_with_identity(
    signature_identity(deps, provides),
    deps,
    provides,
    make_delta_effect(provides, steps),
  )
}

pub fn component_with_effect(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  iter: Iterator,
) -> Component {
  component_with_identity(
    signature_identity(deps, provides),
    deps,
    provides,
    iter,
  )
}

pub fn simple_component(
  deps: List(identity.ServiceKey),
  provide: identity.ServiceKey,
  installed: String,
) -> Component {
  component(deps, [provide], [
    table([#(identity.key_to_string(provide), installed)]),
  ])
}

pub fn multi_step_component(
  deps: List(identity.ServiceKey),
  provide: identity.ServiceKey,
  installed_values: List(String),
) -> Component {
  let steps =
    list.map(installed_values, fn(installed) {
      table([#(identity.key_to_string(provide), installed)])
    })
  component(deps, [provide], steps)
}

pub fn failing_component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  reason: String,
) -> Component {
  component_with_identity(
    signature_identity(deps, provides),
    deps,
    provides,
    effect.from_fn(fn() { Some(Raise(reason)) }),
  )
}
