import cane/component.{type Component, Component as ComponentCtor}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}
import cane/table.{type Table}
import cane/undo.{type Undo, Withdraw}
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{Some}

pub fn name(raw: String) -> InstanceName {
  let assert Ok(value) = instance_name.new(raw)
  value
}

pub fn key(raw: String) -> ServiceKey {
  let assert Ok(value) = service_key.new(raw)
  value
}

pub fn value(raw: String) -> ServiceValue {
  service_value.new(raw)
}

pub fn table(entries: List(#(String, String))) -> Table {
  list.fold(entries, dict.new(), fn(acc, entry) {
    dict.insert(acc, key(entry.0), value(entry.1))
  })
}

pub fn keys(raws: List(String)) -> List(ServiceKey) {
  list.map(raws, key)
}

pub fn effect(
  provides: List(ServiceKey),
  steps: List(#(Table, Undo)),
) -> Iterator {
  case steps {
    [] -> iterator.done()
    [head, ..rest] -> {
      let assert Ok(update) = update.new(provides, head.0)
      iterator.from_fn(fn(_ctx) {
        Some(Yield(update, head.1, effect(provides, rest)))
      })
    }
  }
}

pub fn component(
  deps: List(ServiceKey),
  provides: List(ServiceKey),
  steps: List(#(Table, Undo)),
) -> Component {
  ComponentCtor(deps: deps, provides: provides, effect: effect(provides, steps))
}

pub fn simple_component(
  deps: List(ServiceKey),
  provide: ServiceKey,
  installed: String,
) -> Component {
  component(deps, [provide], [
    #(table([#(service_key.to_string(provide), installed)]), Withdraw(provide)),
  ])
}

pub fn multi_step_component(
  deps: List(ServiceKey),
  provide: ServiceKey,
  values: List(String),
) -> Component {
  let steps =
    list.map(values, fn(installed) {
      #(
        table([#(service_key.to_string(provide), installed)]),
        Withdraw(provide),
      )
    })
  component(deps, [provide], steps)
}

pub fn failing_component(
  deps: List(ServiceKey),
  provides: List(ServiceKey),
  reason: String,
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: iterator.from_fn(fn(_ctx) { Some(Raise(reason)) }),
  )
}
