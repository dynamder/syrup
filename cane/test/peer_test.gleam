import cane/component/id.{type ComponentId}
import cane/component/peer
import cane/component/schema as cs
import cane/component/yield
import cane/core
import cane/effect as eff
import cane/key.{default_namespace, key_schema}
import cane/protocol
import cane/runtime/process
import gleam/dynamic
import gleam/list
import gleam/option.{None}
import gleam/string
import support

fn await_added(reports: process.ActorRef(#(String, String))) -> String {
  let assert Ok(#("added", key)) = process.receive(reports, 2000)
  key
}

pub fn optional_provider_changes_notify_without_reload_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let reports = process.new_ref()
  let lifecycle = process.new_ref()
  let assert Ok(metric) = key_schema(default_namespace(), "late_metric", [])
  let assert Ok(own) = key_schema(default_namespace(), "late_own", [])
  let dependent =
    cs.new("optional-watcher")
    |> cs.optional([metric])
    |> cs.provides([own])
    |> cs.on_event(fn(event: peer.Event) -> Nil {
      case event {
        peer.DependencyAdded(key, _provider) ->
          process.send(reports, #("added", key))
        peer.DependencyRemoved(key) -> process.send(reports, #("removed", key))
      }
    })
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      process.send(lifecycle, "loaded")
      let _ =
        yield.yield(handle, fn() {
          eff.RunCustom(fn() -> dynamic.Dynamic {
            eff.register_undo(fn() { process.send(lifecycle, "unloaded") })
            dynamic.nil()
          })
        })
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  let dependent_id = support.insert_ok(core_handle, None, dependent)
  assert process.receive(lifecycle, 1000) == Ok("loaded")
  assert process.receive(reports, 100) == Error(Nil)
  support.assert_lookup_string(core_handle, dependent_id, "late_own", "alive")

  let provider_id =
    support.insert_ok(
      core_handle,
      None,
      support.provides_schema("late-provider", [], [
        #("late_metric", dynamic.string("v")),
      ]),
    )
  assert process.receive(reports, 2000) == Ok(#("added", "late_metric"))
  support.assert_lookup_string(core_handle, dependent_id, "late_own", "alive")

  support.retire_ok(core_handle, provider_id)
  assert process.receive(reports, 2000) == Ok(#("removed", "late_metric"))
  support.settle_stable(core_handle)
  assert process.receive(lifecycle, 100) == Error(Nil)
  assert process.receive(reports, 100) == Error(Nil)
  support.assert_lookup_string(core_handle, dependent_id, "late_own", "alive")
  support.assert_unknown(core_handle, provider_id, "late_metric")
}

pub fn activation_notifies_resolved_dependencies_only_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let reports = process.new_ref()
  let assert Ok(req) = key_schema(default_namespace(), "initial_req", [])
  let assert Ok(opt) = key_schema(default_namespace(), "initial_opt", [])
  let assert Ok(missing) =
    key_schema(default_namespace(), "initial_missing", [])
  let assert Ok(own) = key_schema(default_namespace(), "initial_own", [])
  let provider =
    eff.schema("bundle", fn() {
      support.provide_effect([
        #(req.name, dynamic.string("r")),
        #(opt.name, dynamic.string("o")),
      ])
    })
    |> eff.provides([req.name, opt.name])
    |> eff.build()
  let dependent =
    cs.new("initial-consumer")
    |> cs.required([req])
    |> cs.optional([opt, missing])
    |> cs.provides([own])
    |> cs.on_event(fn(event: peer.Event) -> Nil {
      case event {
        peer.DependencyAdded(key, _provider) ->
          process.send(reports, #("added", key))
        peer.DependencyRemoved(key) -> process.send(reports, #("removed", key))
      }
    })
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(own, "ok") })
      Nil
    })
    |> cs.build()
  support.insert_ok(core_handle, None, provider)
  let dependent_id = support.insert_ok(core_handle, None, dependent)
  let received = [await_added(reports), await_added(reports)]
  assert list.sort(received, string.compare) == ["initial_opt", "initial_req"]
  assert process.receive(reports, 100) == Error(Nil)
  support.assert_lookup_string(core_handle, dependent_id, "initial_own", "ok")
}

pub fn optional_provider_replacement_notifies_new_peer_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let lifecycle = process.new_ref()
  let reports = process.new_ref()
  let assert Ok(counter) =
    key_schema(default_namespace(), "swap_counter", ["bump"])
  let assert Ok(own) = key_schema(default_namespace(), "swap_own", [])
  let consumer =
    cs.new("swap-consumer")
    |> cs.optional([counter])
    |> cs.provides([own])
    |> cs.on_event(fn(event: peer.Event) -> Nil {
      case event {
        peer.DependencyAdded(key, provider_peer) -> {
          let outcome = peer.call(provider_peer, key, "bump", dynamic.nil())
          process.send(reports, #("added", key, outcome))
        }
        peer.DependencyRemoved(key) ->
          process.send(reports, #("removed", key, Error("removed")))
      }
    })
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      process.send(lifecycle, "loaded")
      let _ =
        yield.yield(handle, fn() {
          eff.RunCustom(fn() -> dynamic.Dynamic {
            eff.register_undo(fn() { process.send(lifecycle, "unloaded") })
            dynamic.nil()
          })
        })
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  let provider_a =
    support.insert_ok(core_handle, None, support.counter_schema(counter))
  let consumer_id = support.insert_ok(core_handle, None, consumer)
  assert process.receive(lifecycle, 1000) == Ok("loaded")
  let assert Ok(#("added", "swap_counter", first)) =
    process.receive(reports, 2000)
  let assert Ok(first_value) = first
  assert support.decode_int(first_value) == Ok(1)
  support.assert_lookup_int(core_handle, provider_a, "swap_counter", 1)

  let assert Ok(replaced) =
    core.replace(core_handle, provider_a, support.counter_schema(counter))
  assert replaced.errors == []
  let provider_b = replaced.value
  let assert Ok(#("removed", "swap_counter", _)) =
    process.receive(reports, 2000)
  let assert Ok(#("added", "swap_counter", second)) =
    process.receive(reports, 2000)
  let assert Ok(second_value) = second
  assert support.decode_int(second_value) == Ok(1)
  support.assert_lookup_int(core_handle, provider_b, "swap_counter", 1)
  support.assert_unknown(core_handle, provider_a, "swap_counter")
  support.settle_stable(core_handle)
  assert process.receive(lifecycle, 100) == Error(Nil)
  assert process.receive(reports, 100) == Error(Nil)
  support.assert_lookup_string(core_handle, consumer_id, "swap_own", "alive")
}

pub fn activation_delivers_initial_dependencies_in_key_order_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let reports = process.new_ref()
  let assert Ok(z_req) = key_schema(default_namespace(), "z_req", [])
  let assert Ok(m_opt) = key_schema(default_namespace(), "m_opt", [])
  let assert Ok(a_opt) = key_schema(default_namespace(), "a_opt", [])
  let assert Ok(b_opt) = key_schema(default_namespace(), "b_opt", [])
  let provider =
    support.provides_schema("ordered-bundle", [], [
      #("z_req", dynamic.string("z")),
      #("m_opt", dynamic.string("m")),
      #("a_opt", dynamic.string("a")),
      #("b_opt", dynamic.string("b")),
    ])
  let consumer =
    cs.new("ordered-consumer")
    |> cs.required([z_req])
    |> cs.optional([m_opt, a_opt, b_opt])
    |> cs.on_event(fn(event: peer.Event) -> Nil {
      case event {
        peer.DependencyAdded(key, _provider) -> process.send(reports, key)
        peer.DependencyRemoved(_) -> Nil
      }
    })
    |> cs.build()
  support.insert_ok(core_handle, None, provider)
  support.insert_ok(core_handle, None, consumer)
  let received =
    list.map([1, 2, 3, 4], fn(_) {
      let assert Ok(key) = process.receive(reports, 2000)
      key
    })
  assert received == ["a_opt", "b_opt", "m_opt", "z_req"]
  support.settle_stable(core_handle)
}

pub fn event_handler_peer_call_reaches_provider_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let reports = process.new_ref()
  let assert Ok(counter) =
    key_schema(default_namespace(), "peer_counter", ["bump"])
  let provider = support.counter_schema(counter)
  let consumer =
    cs.new("peer-caller")
    |> cs.required([counter])
    |> cs.on_event(fn(event: peer.Event) -> Nil {
      case event {
        peer.DependencyAdded(key, provider_peer) -> {
          let outcome = peer.call(provider_peer, key, "bump", dynamic.nil())
          process.send(reports, #(key, outcome))
        }
        peer.DependencyRemoved(_) -> Nil
      }
    })
    |> cs.build()
  let provider_id = support.insert_ok(core_handle, None, provider)
  support.insert_ok(core_handle, None, consumer)
  let assert Ok(#(key, outcome)) = process.receive(reports, 2000)
  assert key == "peer_counter"
  let assert Ok(decoded) = outcome
  assert support.decode_int(decoded) == Ok(1)
  support.assert_lookup_int(core_handle, provider_id, "peer_counter", 1)
}

fn has_custom_failed(errors: List(protocol.EnvError), id: ComponentId) -> Bool {
  list.any(errors, fn(error: protocol.EnvError) -> Bool {
    case error {
      protocol.CustomFailed(component, reason) ->
        component == id && string.contains(reason, "event-handler-boom")
      _ -> False
    }
  })
}

fn await_custom_failed(
  handle: core.CoreHandle,
  id: ComponentId,
  errors: List(protocol.EnvError),
  attempts: Int,
) -> List(protocol.EnvError) {
  case has_custom_failed(errors, id) || attempts <= 0 {
    True -> errors
    False -> {
      let delay = process.new_ref()
      let _ = process.receive(delay, 20)
      case core.settle(handle) {
        Ok(outcome) ->
          await_custom_failed(
            handle,
            id,
            list.append(errors, outcome.errors),
            attempts - 1,
          )
        Error(_) -> errors
      }
    }
  }
}

pub fn event_handler_panic_unloads_with_custom_failed_test() -> Nil {
  let assert Ok(core_handle) = core.start()
  let assert Ok(req) = key_schema(default_namespace(), "panic_req", [])
  let assert Ok(own) = key_schema(default_namespace(), "panic_own", [])
  let provider =
    support.provides_schema("panic-provider", [], [
      #("panic_req", dynamic.string("v")),
    ])
  let consumer =
    cs.new("panicking-handler")
    |> cs.required([req])
    |> cs.provides([own])
    |> cs.on_event(fn(_event: peer.Event) -> Nil {
      panic as "event-handler-boom"
    })
    |> cs.start(fn(handle: yield.Handle) -> Nil {
      let _ = yield.yield(handle, fn() { eff.provide(own, "alive") })
      Nil
    })
    |> cs.build()
  support.insert_ok(core_handle, None, provider)
  let assert Ok(out) = core.insert(core_handle, None, consumer)
  let consumer_id = out.value
  let errors = await_custom_failed(core_handle, consumer_id, out.errors, 100)
  assert has_custom_failed(errors, consumer_id)
  support.settle_stable(core_handle)
  support.assert_lookup_none(core_handle, consumer_id, "panic_own")
}
