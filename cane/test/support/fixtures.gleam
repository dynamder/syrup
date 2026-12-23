import cane/model/changes.{type Undo, Withdraw, delta, table_only}
import cane/model/effect.{
  type Component, type Iterator, Component as ComponentCtor, Raise, Yield,
}
import cane/model/identity
import cane/model/values
import gleam/dict
import gleam/list
import gleam/option.{Some}

pub fn name(raw: String) -> identity.InstanceName {
  let assert Ok(value) = identity.name(raw)
  value
}

pub fn key(raw: String) -> identity.ServiceKey {
  let assert Ok(value) = identity.key(raw)
  value
}

pub fn value(raw: String) -> values.ServiceValue {
  values.new(raw)
}

pub fn table(entries: List(#(String, String))) -> values.RawServiceTable {
  list.fold(entries, dict.new(), fn(acc, entry) {
    dict.insert(acc, key(entry.0), value(entry.1))
  })
}

pub fn view(entries: List(#(String, String))) -> values.ServiceTableView {
  values.from_raw(table(entries))
}

pub fn empty_view() -> values.ServiceTableView {
  values.from_raw(dict.new())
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

pub fn make_effect(
  provides: List(identity.ServiceKey),
  steps: List(#(values.RawServiceTable, Undo)),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let service_table = verified_table(provides, head.0)
      effect.from_fn(fn(_ctx) {
        Some(Yield(
          table_only(service_table),
          head.1,
          make_effect(provides, rest),
        ))
      })
    }
  }
}

pub fn component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(#(values.RawServiceTable, Undo)),
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: make_effect(provides, steps),
  )
}

pub fn make_delta_effect(
  provides: List(identity.ServiceKey),
  steps: List(
    #(
      values.RawServiceTable,
      List(#(identity.ServiceKey, values.ServiceValue)),
      Undo,
    ),
  ),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let service_table = verified_table(provides, head.0)
      let step = delta(service_table, head.1)
      effect.from_fn(fn(_ctx) {
        Some(Yield(step, head.2, make_delta_effect(provides, rest)))
      })
    }
  }
}

pub fn component_with_deltas(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(
    #(
      values.RawServiceTable,
      List(#(identity.ServiceKey, values.ServiceValue)),
      Undo,
    ),
  ),
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: make_delta_effect(provides, steps),
  )
}

pub fn component_with_effect(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  iter: Iterator,
) -> Component {
  ComponentCtor(deps: deps, provides: provides, effect: iter)
}

pub fn simple_component(
  deps: List(identity.ServiceKey),
  provide: identity.ServiceKey,
  installed: String,
) -> Component {
  component(deps, [provide], [
    #(table([#(identity.key_to_string(provide), installed)]), Withdraw(provide)),
  ])
}

pub fn multi_step_component(
  deps: List(identity.ServiceKey),
  provide: identity.ServiceKey,
  installed_values: List(String),
) -> Component {
  let steps =
    list.map(installed_values, fn(installed) {
      #(
        table([#(identity.key_to_string(provide), installed)]),
        Withdraw(provide),
      )
    })
  component(deps, [provide], steps)
}

pub fn failing_component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  reason: String,
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: effect.from_fn(fn(_ctx) { Some(Raise(reason)) }),
  )
}
