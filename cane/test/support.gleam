import cane/component
import cane/effect as eff
import cane/step_result as sr
import cane/types
import gleam/dynamic.{type Dynamic, nil}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}

pub fn start_component(id, schema, core) {
  let assert Ok(started) =
    component.start(component.StartArgs(
      id: id,
      schema: schema,
      core: core,
      parent: None,
    ))
  started.data
}

pub fn done() -> eff.Effect {
  eff.Effect(fn(_) { #(eff.Done, done()) })
}

pub fn abort() -> eff.Effect {
  eff.Effect(fn(_) { #(eff.Abort, abort()) })
}

pub fn once(step: eff.Step) -> eff.Effect {
  eff.Effect(fn(_) { #(eff.Next(step), done()) })
}

pub fn decode_string(data: Dynamic) -> Result(String, Nil) {
  case decode.run(data, decode.string) {
    Ok(value) -> Ok(value)
    Error(_) -> Error(Nil)
  }
}

pub fn schema_done(
  name: String,
  deps: List(types.Key),
  provides: List(types.Key),
) -> eff.ComponentSchema {
  eff.schema(name, deps, provides, done)
}

pub fn provides_schema(
  name: String,
  deps: List(types.Key),
  entries: List(#(types.Key, Dynamic)),
) -> eff.ComponentSchema {
  let keys = list.map(entries, fn(entry) { entry.0 })
  eff.schema(name, deps, keys, fn() { provide_effect(entries) })
}

pub fn provide_effect(entries: List(#(types.Key, Dynamic))) -> eff.Effect {
  case entries {
    [] -> done()
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_) {
        #(eff.Next(eff.Provide(key, value)), remaining_effect(rest))
      })
    }
  }
}

fn remaining_effect(entries: List(#(types.Key, Dynamic))) -> eff.Effect {
  case entries {
    [] -> eff.Effect(fn(_) { #(eff.Done, done()) })
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_) {
        #(eff.Next(eff.Provide(key, value)), remaining_effect(rest))
      })
    }
  }
}

pub fn provide_then_abort(key: types.Key, value: Dynamic) -> eff.Effect {
  let aborting = eff.Effect(fn(_) { #(eff.Abort, done()) })
  eff.Effect(fn(_) { #(eff.Next(eff.Provide(key, value)), aborting) })
}

pub fn custom_then_provide_effect(
  run: eff.Custom,
  key: types.Key,
  transform: fn(Dynamic) -> Dynamic,
) -> eff.Effect {
  let done_effect = eff.Effect(fn(_) { #(eff.Done, done()) })
  let after_custom =
    eff.Effect(fn(last) {
      case last {
        sr.Custom(value) -> #(
          eff.Next(eff.Provide(key, transform(value))),
          done_effect,
        )
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_) { #(eff.Next(eff.Custom(run)), after_custom) })
}

pub fn operate_effect(key: types.Key) -> eff.Effect {
  once(eff.Operate(key:, op: "noop", arg: nil()))
}

pub fn custom_then_done_effect(run: eff.Custom) -> eff.Effect {
  let after =
    eff.Effect(fn(last) {
      case last {
        sr.Custom(_) -> #(eff.Done, done())
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_) { #(eff.Next(eff.Custom(run)), after) })
}
