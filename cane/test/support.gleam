import cane/component
import cane/effect as eff
import cane/protocol
import cane/runtime/process
import cane/step_result as sr
import cane/types
import gleam/dynamic.{type Dynamic, nil}
import gleam/dynamic/decode
import gleam/list
import gleam/option.{None}

pub fn start_component(
  id: types.ComponentId,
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

pub fn done() -> eff.Effect {
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Done, done())
  })
}

pub fn abort() -> eff.Effect {
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Abort, abort())
  })
}

pub fn once(step: eff.Step) -> eff.Effect {
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Next(step), done())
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
  let keys =
    list.map(entries, fn(entry: #(types.Key, Dynamic)) -> types.Key { entry.0 })
  eff.schema(name, deps, keys, fn() -> eff.Effect { provide_effect(entries) })
}

pub fn provide_effect(entries: List(#(types.Key, Dynamic))) -> eff.Effect {
  case entries {
    [] -> done()
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(eff.Provide(key, value)), remaining_effect(rest))
      })
    }
  }
}

fn remaining_effect(entries: List(#(types.Key, Dynamic))) -> eff.Effect {
  case entries {
    [] ->
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Done, done())
      })
    [entry, ..rest] -> {
      let #(key, value) = entry
      eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
        #(eff.Next(eff.Provide(key, value)), remaining_effect(rest))
      })
    }
  }
}

pub fn provide_then_abort(key: types.Key, value: Dynamic) -> eff.Effect {
  let aborting =
    eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      #(eff.Abort, done())
    })
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Next(eff.Provide(key, value)), aborting)
  })
}

pub fn custom_then_provide_effect(
  run: eff.Custom,
  key: types.Key,
  transform: fn(Dynamic) -> Dynamic,
) -> eff.Effect {
  let done_effect =
    eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      #(eff.Done, done())
    })
  let after_custom =
    eff.Effect(fn(last: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      case last {
        sr.Custom(value) -> #(
          eff.Next(eff.Provide(key, transform(value))),
          done_effect,
        )
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Next(eff.Custom(run)), after_custom)
  })
}

pub fn operate_effect(key: types.Key) -> eff.Effect {
  once(eff.Operate(key:, op: "noop", arg: nil()))
}

pub fn custom_then_done_effect(run: eff.Custom) -> eff.Effect {
  let after =
    eff.Effect(fn(last: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
      case last {
        sr.Custom(_) -> #(eff.Done, done())
        _ -> #(eff.Abort, done())
      }
    })
  eff.Effect(fn(_: sr.StepResult) -> #(eff.EffectStep, eff.Effect) {
    #(eff.Next(eff.Custom(run)), after)
  })
}
