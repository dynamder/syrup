import cane/component
import cane/component_id
import cane/effect as eff
import cane/env
import cane/key.{type Key}
import cane/protocol
import cane/runtime/process
import gleam/dynamic.{type Dynamic, nil}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{type Option, None}

pub fn start_component(
  id: component_id.ComponentId,
  schema: eff.ComponentSchema,
  core: process.ActorRef(protocol.CoreMessage),
) -> component.ComponentHandle {
  let assert Ok(started) =
    component.start(component.StartArgs(
      id: id,
      schema: schema,
      core: core,
      parent: None,
    ))
  started.data
}

pub fn add_component(
  environment: env.Env,
  parent: Option(component_id.ComponentId),
  schema: eff.ComponentSchema,
  handle: component.ComponentHandle,
) -> #(env.Env, component_id.ComponentId) {
  let #(with_id, id) = env.allocate_id(environment)
  #(env.insert_component(with_id, id, parent, schema, handle), id)
}

pub fn done() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Done, done())
  })
}

pub fn abort() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Abort, abort())
  })
}

pub fn once(action: eff.EffectOp) -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(action, done())
  })
}

pub fn decode_string(data: Dynamic) -> Result(String, Nil) {
  case decode.run(data, decode.string) {
    Ok(value) -> Ok(value)
    Error(_) -> Error(Nil)
  }
}

pub fn schema_done(
  name: String,
  deps: List(Key),
  provides: List(Key),
) -> eff.ComponentSchema {
  eff.schema(name, done)
  |> eff.requires(deps)
  |> eff.provides(provides)
  |> eff.build()
}

pub fn provides_schema(
  name: String,
  deps: List(Key),
  entries: List(#(Key, Dynamic)),
) -> eff.ComponentSchema {
  let keys = list.map(entries, fn(entry: #(Key, Dynamic)) -> Key { entry.0 })
  eff.schema(name, fn() -> eff.Effect { provide_effect(entries) })
  |> eff.requires(deps)
  |> eff.provides(keys)
  |> eff.build()
}

pub fn provide_effect(entries: List(#(Key, Dynamic))) -> eff.Effect {
  case entries {
    [] -> done()
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Provide(key, value), remaining_effect(rest))
      })
    }
  }
}

fn remaining_effect(entries: List(#(Key, Dynamic))) -> eff.Effect {
  case entries {
    [] ->
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Done, done())
      })
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
        #(eff.Provide(key, value), remaining_effect(rest))
      })
    }
  }
}

pub fn provide_then_abort(key: Key, value: Dynamic) -> eff.Effect {
  let aborting =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Abort, done())
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Provide(key, value), aborting)
  })
}

pub fn custom_then_provide_effect(
  run: eff.Custom,
  key: Key,
  transform: fn(Dynamic) -> Dynamic,
) -> eff.Effect {
  let done_effect =
    eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Done, done())
    })
  let after_custom =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Custom(value) -> #(eff.Provide(key, transform(value)), done_effect)
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.RunCustom(run), after_custom)
  })
}

pub fn allocate_ids(count: Int) -> List(component_id.ComponentId) {
  allocate_ids_loop(component_id.new_generator(), count, [])
}

fn allocate_ids_loop(
  generator: component_id.Generator,
  remaining: Int,
  acc: List(component_id.ComponentId),
) -> List(component_id.ComponentId) {
  case remaining <= 0 {
    True -> list.reverse(acc)
    False -> {
      let #(id, next) = component_id.allocate(generator)
      allocate_ids_loop(next, remaining - 1, [id, ..acc])
    }
  }
}

pub fn call_effect(key: Key) -> eff.Effect {
  once(eff.Call(key:, op: "noop", arg: nil()))
}

pub fn custom_then_done_effect(run: eff.Custom) -> eff.Effect {
  let after =
    eff.Effect(fn(last: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      case last {
        eff.Custom(_) -> #(eff.Done, done())
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.RunCustom(run), after)
  })
}
