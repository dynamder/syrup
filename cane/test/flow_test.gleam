import cane/core
import cane/effect as eff
import cane/flow
import cane/key.{type KeySchema, default_namespace, key_schema}
import cane/runtime/actor as rt
import cane/runtime/process
import cane/symbol_table.{
  type OperationArg, type OperationHandler, type OperationOutcome, type Value,
}
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/option.{type Option, None, Some}
import gleam/otp/actor

fn schema(name: String, ops: List(String)) -> KeySchema {
  let assert Ok(schema) = key_schema(default_namespace(), name, ops)
  schema
}

fn decode_int(value: Value) -> Result(Int, String) {
  case decode.run(value, decode.int) {
    Ok(number) -> Ok(number)
    Error(_) -> Error("expected int")
  }
}

fn decode_string(value: Value) -> Result(String, String) {
  case decode.run(value, decode.string) {
    Ok(text) -> Ok(text)
    Error(_) -> Error("expected string")
  }
}

fn halt() -> eff.Effect {
  eff.Effect(fn(_feedback) { #(eff.Done, halt()) })
}

pub fn ast_building_and_run_are_lazy_test() -> Nil {
  let reported = process.new_ref()
  let raw_reported = process.new_ref()
  let raw_effect =
    eff.Effect(fn(_feedback: eff.EffectFeedback) {
      process.send(raw_reported, "raw")
      #(eff.Done, halt())
    })
  let node =
    flow.Op(
      eff.RunCustom(fn() {
        process.send(reported, "custom")
        dynamic.nil()
      }),
    )
    |> flow.loop(fn(_feedback) {
      process.send(reported, "stop")
      True
    })
    |> flow.branch(fn(_feedback) {
      process.send(reported, "decide")
      flow.Op(eff.Done)
    })
  let raw_node = flow.Raw(raw_effect)
  assert process.receive(reported, 0) == Error(Nil)
  assert process.receive(raw_reported, 0) == Error(Nil)

  let effect = flow.run(node)
  let raw_run = flow.run(raw_node)
  assert process.receive(reported, 0) == Error(Nil)
  assert process.receive(raw_reported, 0) == Error(Nil)

  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.RunCustom(_) = op1
  assert process.receive(reported, 0) == Error(Nil)
  let #(op2, _k2) = eff.advance(k1, eff.Custom(dynamic.nil()))
  let assert eff.Done = op2
  assert process.receive(reported, 0) == Ok("stop")
  assert process.receive(reported, 0) == Ok("decide")
  assert process.receive(reported, 0) == Error(Nil)

  let #(raw_op, _raw_k) = eff.advance(raw_run, eff.Nothing)
  let assert eff.Done = raw_op
  assert process.receive(raw_reported, 0) == Ok("raw")
  assert process.receive(raw_reported, 0) == Error(Nil)
}

pub fn appended_ops_emit_one_op_per_advance_test() -> Nil {
  let a = schema("a", [])
  let b = schema("b", [])
  let c = schema("c", ["go"])
  let effect =
    flow.run(
      flow.Op(eff.provide(a, 1))
      |> flow.op(eff.provide(b, "two"))
      |> flow.op(eff.Call(c.name, "go", dynamic.nil())),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Provide(key1, value1) = op1
  assert key1 == "a"
  assert decode_int(value1) == Ok(1)
  let #(op2, k2) = eff.advance(k1, eff.Nothing)
  let assert eff.Provide(key2, value2) = op2
  assert key2 == "b"
  assert decode_string(value2) == Ok("two")
  let #(op3, k3) = eff.advance(k2, eff.Nothing)
  let assert eff.Call(key3, op_name, _) = op3
  assert key3 == "c"
  assert op_name == "go"
  let #(op4, _k4) = eff.advance(k3, eff.Nothing)
  let assert eff.Done = op4
  Nil
}

pub fn branch_decide_timing_and_selection_test() -> Nil {
  let edge = schema("edge", ["bump", "again"])
  let ready = schema("ready", [])
  let decisions = process.new_ref()
  let decide = fn(feedback: eff.EffectFeedback) -> flow.AstNode {
    process.send(decisions, feedback)
    case eff.decode_outcome(decode_int, feedback) {
      Ok(1) -> flow.Op(eff.Call(edge.name, "again", dynamic.nil()))
      Ok(_) -> flow.Op(eff.provide(ready, 2))
      Error(_) -> flow.Op(eff.Abort)
    }
  }
  let effect =
    flow.run(
      flow.Op(eff.Call(edge.name, "bump", dynamic.nil()))
      |> flow.branch(decide),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Call(key1, "bump", _) = op1
  assert key1 == "edge"
  assert process.receive(decisions, 0) == Error(Nil)

  let #(op2, k2) = eff.advance(k1, eff.Value(process.to_dynamic(1)))
  let assert eff.Call(key2, "again", _) = op2
  assert key2 == "edge"
  let assert Ok(seen) = process.receive(decisions, 0)
  assert eff.decode_outcome(decode_int, seen) == Ok(1)
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op3, _k3) = eff.advance(k2, eff.Nothing)
  let assert eff.Done = op3
  assert process.receive(decisions, 0) == Error(Nil)

  let other =
    flow.run(
      flow.Op(eff.Call(edge.name, "bump", dynamic.nil())) |> flow.branch(decide),
    )
  let #(first_op, first_k) = eff.advance(other, eff.Nothing)
  let assert eff.Call(_, "bump", _) = first_op
  let #(second_op, _second_k) =
    eff.advance(first_k, eff.Value(process.to_dynamic(2)))
  let assert eff.Provide(ready_key, ready_value) = second_op
  assert ready_key == "ready"
  assert decode_int(ready_value) == Ok(2)
  let assert Ok(seen_two) = process.receive(decisions, 0)
  assert eff.decode_outcome(decode_int, seen_two) == Ok(2)
}

pub fn loop_rounds_wait_for_feedback_and_handoff_last_feedback_test() -> Nil {
  let edge = schema("edge", ["bump"])
  let ready = schema("ready", [])
  let stops = process.new_ref()
  let decisions = process.new_ref()
  let effect =
    flow.run(
      flow.Op(eff.Call(edge.name, "bump", dynamic.nil()))
      |> flow.loop(fn(feedback) {
        process.send(stops, feedback)
        case eff.decode_outcome(decode_int, feedback) {
          Ok(n) -> n >= 3
          Error(_) -> True
        }
      })
      |> flow.branch(fn(feedback) {
        process.send(decisions, feedback)
        case eff.decode_outcome(decode_int, feedback) {
          Ok(n) -> flow.Op(eff.provide(ready, n))
          Error(_) -> flow.Op(eff.Abort)
        }
      }),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Call(_, "bump", _) = op1
  assert process.receive(stops, 0) == Error(Nil)
  assert process.receive(decisions, 0) == Error(Nil)

  let #(op2, k2) = eff.advance(k1, eff.Value(process.to_dynamic(1)))
  let assert eff.Call(_, "bump", _) = op2
  let assert Ok(stop1) = process.receive(stops, 0)
  assert eff.decode_outcome(decode_int, stop1) == Ok(1)
  assert process.receive(stops, 0) == Error(Nil)
  assert process.receive(decisions, 0) == Error(Nil)

  let #(op3, k3) = eff.advance(k2, eff.Value(process.to_dynamic(2)))
  let assert eff.Call(_, "bump", _) = op3
  let assert Ok(stop2) = process.receive(stops, 0)
  assert eff.decode_outcome(decode_int, stop2) == Ok(2)
  assert process.receive(stops, 0) == Error(Nil)
  assert process.receive(decisions, 0) == Error(Nil)

  let #(op4, k4) = eff.advance(k3, eff.Value(process.to_dynamic(3)))
  let assert eff.Provide(ready_key, ready_value) = op4
  assert ready_key == "ready"
  assert decode_int(ready_value) == Ok(3)
  let assert Ok(stop3) = process.receive(stops, 0)
  assert eff.decode_outcome(decode_int, stop3) == Ok(3)
  let assert Ok(decision) = process.receive(decisions, 0)
  assert eff.decode_outcome(decode_int, decision) == Ok(3)
  assert process.receive(stops, 0) == Error(Nil)
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op5, _k5) = eff.advance(k4, eff.Nothing)
  let assert eff.Done = op5
  Nil
}

pub fn appended_ops_drop_intermediate_feedback_test() -> Nil {
  let edge = schema("edge", ["first", "second"])
  let decisions = process.new_ref()
  let effect =
    flow.run(
      flow.Op(eff.Call(edge.name, "first", dynamic.nil()))
      |> flow.op(eff.Call(edge.name, "second", dynamic.nil()))
      |> flow.branch(fn(feedback) {
        process.send(decisions, feedback)
        flow.Op(eff.Done)
      }),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Call(_, "first", _) = op1
  let #(op2, k2) = eff.advance(k1, eff.Value(process.to_dynamic(111)))
  let assert eff.Call(_, "second", _) = op2
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op3, _k3) = eff.advance(k2, eff.Value(process.to_dynamic(7)))
  let assert eff.Done = op3
  let assert Ok(seen) = process.receive(decisions, 0)
  assert eff.decode_outcome(decode_int, seen) == Ok(7)
  assert process.receive(decisions, 0) == Error(Nil)
}

pub fn appended_raw_receives_nothing_feedback_test() -> Nil {
  let a = schema("a", [])
  let seen = process.new_ref()
  let raw_effect =
    eff.Effect(fn(feedback: eff.EffectFeedback) {
      process.send(seen, feedback)
      #(
        eff.Provide("raw-x", process.to_dynamic(9)),
        eff.Effect(fn(_feedback) { #(eff.Done, halt()) }),
      )
    })
  let effect =
    flow.run(
      flow.Op(eff.provide(a, 1))
      |> flow.raw(raw_effect),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Provide(key, value) = op1
  assert key == "a"
  assert decode_int(value) == Ok(1)
  assert process.receive(seen, 0) == Error(Nil)
  let #(op2, _k2) = eff.advance(k1, eff.Value(process.to_dynamic(77)))
  let assert eff.Provide(raw_key, raw_value) = op2
  assert raw_key == "raw-x"
  assert decode_int(raw_value) == Ok(9)
  let assert Ok(seen_feedback) = process.receive(seen, 0)
  assert seen_feedback == eff.Nothing
  assert process.receive(seen, 0) == Error(Nil)
}

pub fn done_and_abort_short_circuit_test() -> Nil {
  let a = schema("a", [])
  let b = schema("b", [])
  let decisions = process.new_ref()
  let decide = fn(feedback: eff.EffectFeedback) -> flow.AstNode {
    process.send(decisions, feedback)
    flow.Op(eff.Done)
  }
  let done_effect =
    flow.run(
      flow.Op(eff.provide(a, 1))
      |> flow.op(eff.Done)
      |> flow.op(eff.provide(b, 2))
      |> flow.branch(decide),
    )
  let #(op1, k1) = eff.advance(done_effect, eff.Nothing)
  let assert eff.Provide(key_a, value_a) = op1
  assert key_a == "a"
  assert decode_int(value_a) == Ok(1)
  let #(op2, k2) = eff.advance(k1, eff.Nothing)
  let assert eff.Done = op2
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op3, _k3) = eff.advance(k2, eff.Nothing)
  let assert eff.Done = op3
  assert process.receive(decisions, 0) == Error(Nil)

  let abort_effect =
    flow.run(
      flow.Op(eff.Abort)
      |> flow.op(eff.provide(a, 1))
      |> flow.branch(decide),
    )
  let #(abort_op, abort_k) = eff.advance(abort_effect, eff.Nothing)
  let assert eff.Abort = abort_op
  let #(after_abort, _after_k) = eff.advance(abort_k, eff.Nothing)
  let assert eff.Done = after_abort
  assert process.receive(decisions, 0) == Error(Nil)
}

fn raw_chain() -> eff.Effect {
  let third =
    eff.Effect(fn(_feedback: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      #(eff.Done, halt())
    })
  let second =
    eff.Effect(fn(feedback: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
      let next = case eff.decode_outcome(decode_int, feedback) {
        Ok(n) -> n + 1
        Error(_) -> 0
      }
      #(eff.Provide("raw-b", process.to_dynamic(next)), third)
    })
  eff.Effect(fn(_feedback: eff.EffectFeedback) -> #(eff.EffectOp, eff.Effect) {
    #(eff.Provide("raw-a", process.to_dynamic(1)), second)
  })
}

pub fn raw_chain_splice_and_done_test() -> Nil {
  let a = schema("a", [])
  let decisions = process.new_ref()
  let effect =
    flow.run(
      flow.Op(eff.provide(a, 0))
      |> flow.raw(raw_chain())
      |> flow.branch(fn(feedback) {
        process.send(decisions, feedback)
        flow.Op(eff.Done)
      }),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Provide(key_a, value_a) = op1
  assert key_a == "a"
  assert decode_int(value_a) == Ok(0)
  let #(op2, k2) = eff.advance(k1, eff.Nothing)
  let assert eff.Provide(raw_a_key, raw_a_value) = op2
  assert raw_a_key == "raw-a"
  assert decode_int(raw_a_value) == Ok(1)
  let #(op3, k3) = eff.advance(k2, eff.Value(process.to_dynamic(41)))
  let assert eff.Provide(raw_b_key, raw_b_value) = op3
  assert raw_b_key == "raw-b"
  assert decode_int(raw_b_value) == Ok(42)
  let #(op4, k4) = eff.advance(k3, eff.Nothing)
  let assert eff.Done = op4
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op5, _k5) = eff.advance(k4, eff.Nothing)
  let assert eff.Done = op5
  assert process.receive(decisions, 0) == Error(Nil)
}

fn bump_handler(
  _arg: OperationArg,
  current: Option(Value),
) -> Result(#(Value, OperationOutcome), String) {
  case current {
    Some(value) ->
      case decode.run(value, decode.int) {
        Ok(number) -> {
          let next = number + 1
          Ok(#(process.to_dynamic(next), process.to_dynamic(next)))
        }
        Error(_) -> Error("expected int")
      }
    None -> Error("binding missing")
  }
}

fn stop_when_value_ge_3(feedback: eff.EffectFeedback) -> Bool {
  case eff.decode_outcome(decode_int, feedback) {
    Ok(n) -> n >= 3
    Error(_) -> True
  }
}

fn provide_ready_then_done_or_abort(
  ready: KeySchema,
) -> fn(eff.EffectFeedback) -> flow.AstNode {
  fn(feedback) {
    case eff.decode_outcome(decode_int, feedback) {
      Ok(n) ->
        case n >= 3 {
          True ->
            flow.Op(eff.provide(ready, n))
            |> flow.op(eff.Done)
          False -> flow.Op(eff.Abort)
        }
      Error(_) -> flow.Op(eff.Abort)
    }
  }
}

fn counter_component(counter: KeySchema) -> eff.ComponentSchema {
  eff.schema("counter", fn() {
    flow.run(
      flow.Op(eff.provide(counter, 0))
      |> flow.op(eff.Done),
    )
  })
  |> eff.provides([counter.name])
  |> eff.operation(counter.name, "bump", bump_handler)
  |> eff.build()
}

fn bump_consumer(counter: KeySchema, ready: KeySchema) -> eff.ComponentSchema {
  eff.schema("consumer", fn() {
    flow.run(
      flow.Op(eff.Call(counter.name, "bump", dynamic.nil()))
      |> flow.loop(stop_when_value_ge_3)
      |> flow.branch(provide_ready_then_done_or_abort(ready)),
    )
  })
  |> eff.requires([counter.name])
  |> eff.provides([ready.name])
  |> eff.build()
}

pub fn pipe_style_consumer_runs_on_kernel_test() -> Nil {
  let counter = schema("counter", ["bump"])
  let ready = schema("ready", [])
  let assert Ok(handle) = core.start()
  let assert Ok(provider_out) =
    core.insert(handle, None, counter_component(counter))
  assert provider_out.errors == []
  let assert Ok(consumer_out) =
    core.insert(handle, None, bump_consumer(counter, ready))
  assert consumer_out.errors == []
  let consumer_id = consumer_out.value
  let provider_id = provider_out.value

  let assert Ok(ready_lookup) = core.lookup(handle, consumer_id, "ready")
  assert ready_lookup.errors == []
  let assert Some(ready_value) = ready_lookup.value
  assert decode_int(ready_value) == Ok(3)

  let assert Ok(counter_lookup) = core.lookup(handle, provider_id, "counter")
  assert counter_lookup.errors == []
  let assert Some(counter_value) = counter_lookup.value
  assert decode_int(counter_value) == Ok(3)

  let assert Ok(settled) = core.settle(handle)
  assert settled.errors == []
}

type RoundMessage {
  NextRound(reply: process.ActorRef(Int))
}

fn handle_round(
  state: Int,
  message: RoundMessage,
) -> actor.Next(Int, RoundMessage) {
  case message {
    NextRound(reply) -> {
      let next = state + 1
      process.send(reply, next)
      actor.continue(next)
    }
  }
}

fn start_round_counter() -> process.ActorRef(RoundMessage) {
  let assert Ok(started) =
    rt.start_and_link_to(
      fn(_subject: process.ActorRef(RoundMessage)) -> Int { 0 },
      handle_round,
      None,
    )
  started.data
}

fn ping_handler(events: process.ActorRef(String)) -> OperationHandler {
  fn(_arg: OperationArg, current: Option(Value)) -> Result(
    #(Value, OperationOutcome),
    String,
  ) {
    case current {
      Some(value) -> {
        process.send(events, "call")
        Ok(#(value, process.to_dynamic(1)))
      }
      None -> Error("binding missing")
    }
  }
}

pub fn async_custom_inside_loop_round_test() -> Nil {
  let service = schema("service", ["ping"])
  let events = process.new_ref()
  let rounds = start_round_counter()
  let provider =
    eff.schema("provider", fn() {
      flow.run(
        flow.Op(eff.provide(service, 0))
        |> flow.op(eff.Done),
      )
    })
    |> eff.provides([service.name])
    |> eff.operation(service.name, "ping", ping_handler(events))
    |> eff.build()
  let custom_run = fn() -> Dynamic {
    let round =
      process.call(
        rounds,
        1000,
        fn(reply: process.ActorRef(Int)) -> RoundMessage { NextRound(reply:) },
      )
    process.send(events, "custom")
    process.to_dynamic(round)
  }
  let stop = fn(feedback: eff.EffectFeedback) -> Bool {
    case feedback {
      eff.Custom(value) ->
        case decode.run(value, decode.int) {
          Ok(round) -> round >= 2
          Error(_) -> True
        }
      _ -> True
    }
  }
  let consumer =
    eff.schema("alternating", fn() {
      flow.run(
        flow.Op(eff.Call(service.name, "ping", dynamic.nil()))
        |> flow.op(eff.RunCustom(custom_run))
        |> flow.loop(stop),
      )
    })
    |> eff.requires([service.name])
    |> eff.build()

  let assert Ok(handle) = core.start()
  let assert Ok(provider_out) = core.insert(handle, None, provider)
  assert provider_out.errors == []
  let assert Ok(consumer_out) = core.insert(handle, None, consumer)
  assert consumer_out.errors == []
  assert process.receive(events, 1000) == Ok("call")
  assert process.receive(events, 1000) == Ok("custom")
  assert process.receive(events, 1000) == Ok("call")
  assert process.receive(events, 1000) == Ok("custom")
  assert process.receive(events, 100) == Error(Nil)
}

pub fn loop_over_multi_step_subtree_test() -> Nil {
  let edge = schema("edge", ["a", "b"])
  let ready = schema("ready", [])
  let stops = process.new_ref()
  let decisions = process.new_ref()
  let stop = fn(feedback: eff.EffectFeedback) -> Bool {
    process.send(stops, feedback)
    case eff.decode_outcome(decode_int, feedback) {
      Ok(n) -> n >= 2
      Error(_) -> True
    }
  }
  let effect =
    flow.run(
      flow.Op(eff.Call(edge.name, "a", dynamic.nil()))
      |> flow.op(eff.Call(edge.name, "b", dynamic.nil()))
      |> flow.loop(stop)
      |> flow.branch(fn(feedback) {
        process.send(decisions, feedback)
        case eff.decode_outcome(decode_int, feedback) {
          Ok(n) -> flow.Op(eff.provide(ready, n))
          Error(_) -> flow.Op(eff.Abort)
        }
      }),
    )
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Call(_, "a", _) = op1
  let #(op2, k2) = eff.advance(k1, eff.Value(process.to_dynamic(10)))
  let assert eff.Call(_, "b", _) = op2
  assert process.receive(stops, 0) == Error(Nil)
  let #(op3, k3) = eff.advance(k2, eff.Value(process.to_dynamic(1)))
  let assert eff.Call(_, "a", _) = op3
  let assert Ok(stop1) = process.receive(stops, 0)
  assert eff.decode_outcome(decode_int, stop1) == Ok(1)
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op4, k4) = eff.advance(k3, eff.Value(process.to_dynamic(20)))
  let assert eff.Call(_, "b", _) = op4
  assert process.receive(stops, 0) == Error(Nil)
  let #(op5, k5) = eff.advance(k4, eff.Value(process.to_dynamic(2)))
  let assert eff.Provide(ready_key, ready_value) = op5
  assert ready_key == "ready"
  assert decode_int(ready_value) == Ok(2)
  let assert Ok(stop2) = process.receive(stops, 0)
  assert eff.decode_outcome(decode_int, stop2) == Ok(2)
  let assert Ok(decision) = process.receive(decisions, 0)
  assert eff.decode_outcome(decode_int, decision) == Ok(2)
  assert process.receive(stops, 0) == Error(Nil)
  assert process.receive(decisions, 0) == Error(Nil)
  let #(op6, _k6) = eff.advance(k5, eff.Nothing)
  let assert eff.Done = op6
  Nil
}

pub fn use_branch_style_compiles_and_runs_test() -> Nil {
  let a = schema("a", [])
  let b = schema("b", [])
  let effect =
    flow.run({
      use _ <- flow.branch(flow.Op(eff.provide(a, 1)))
      flow.Op(eff.provide(b, 2))
      |> flow.op(eff.Done)
    })
  let #(op1, k1) = eff.advance(effect, eff.Nothing)
  let assert eff.Provide(key1, value1) = op1
  assert key1 == "a"
  assert decode_int(value1) == Ok(1)
  let #(op2, k2) = eff.advance(k1, eff.Nothing)
  let assert eff.Provide(key2, value2) = op2
  assert key2 == "b"
  assert decode_int(value2) == Ok(2)
  let #(op3, _k3) = eff.advance(k2, eff.Nothing)
  let assert eff.Done = op3
  Nil
}
