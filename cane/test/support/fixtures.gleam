import cane/model/changes.{
  type Undo, Withdraw, change, new as update_new, update_only,
}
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

pub fn table(entries: List(#(String, String))) -> values.Table {
  list.fold(entries, dict.new(), fn(acc, entry) {
    dict.insert(acc, key(entry.0), value(entry.1))
  })
}

pub fn keys(raws: List(String)) -> List(identity.ServiceKey) {
  list.map(raws, key)
}

pub fn make_effect(
  provides: List(identity.ServiceKey),
  steps: List(#(values.Table, Undo)),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let assert Ok(update) = update_new(provides, head.0)
      effect.from_fn(fn(_ctx) {
        Some(Yield(update_only(update), head.1, make_effect(provides, rest)))
      })
    }
  }
}

pub fn component(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(#(values.Table, Undo)),
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: make_effect(provides, steps),
  )
}

pub fn make_change_effect(
  provides: List(identity.ServiceKey),
  steps: List(
    #(values.Table, List(#(identity.ServiceKey, values.ServiceValue)), Undo),
  ),
) -> Iterator {
  case steps {
    [] -> effect.done()
    [head, ..rest] -> {
      let assert Ok(update) = update_new(provides, head.0)
      let step = change(update, head.1)
      effect.from_fn(fn(_ctx) {
        Some(Yield(step, head.2, make_change_effect(provides, rest)))
      })
    }
  }
}

pub fn component_with_changes(
  deps: List(identity.ServiceKey),
  provides: List(identity.ServiceKey),
  steps: List(
    #(values.Table, List(#(identity.ServiceKey, values.ServiceValue)), Undo),
  ),
) -> Component {
  ComponentCtor(
    deps: deps,
    provides: provides,
    effect: make_change_effect(provides, steps),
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
