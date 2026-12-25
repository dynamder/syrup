//// Coroutine-shaped component body: `run` is a lazy effect that starts a body
//// worker on first advance; each `yield` evaluates its thunk in that worker,
//// hands the kernel exactly one op, and returns the kernel feedback.
////
//// The body returns normally to mean `eff.Done`. After a terminal `eff.Done` or
//// `eff.Abort` step `yield` never returns because the worker kills itself.
//// There is no undo parameter on `yield`: put author compensation inside a
//// `eff.RunCustom` closure with `eff.register_undo`, so it observes the effect
//// result and runs only if that custom op was committed.
////
//// Timeouts are fixed: a body step must arrive within `step_timeout_ms` (also
//// the Stop latency bound while the body is busy), kernel feedback within
//// `feedback_timeout_ms` (must exceed one kernel op), and worker startup within
//// `handshake_timeout_ms`. If the component actor itself crashes its undo stack
//// is lost, so a live body worker can outlive it until its feedback timeout.

import cane/effect as eff
import cane/runtime/process
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/string

const step_timeout_ms = 3000

const feedback_timeout_ms = 30_000

const handshake_timeout_ms = 5000

/// Per-run handle passed to the body; only `yield` consumes it.
pub opaque type Handle {
  Handle(
    requests: process.ActorRef(WorkerRequest),
    feedback: process.ActorRef(eff.EffectFeedback),
  )
}

type WorkerStarted {
  WorkerStarted(
    requests: process.ActorRef(WorkerRequest),
    feedback: process.ActorRef(eff.EffectFeedback),
    body_pid: process.Pid,
  )
}

type BodyOutcome {
  BodyCompleted
  BodyCrashed(String)
}

type WorkerStatus {
  StatusReady
  StatusEnded(BodyOutcome)
}

type WorkerResult {
  ResultStep(eff.EffectOp)
  ResultEnded(BodyOutcome)
}

type WorkerRequest {
  AwaitReady(reply: process.ActorRef(WorkerStatus))
  TakeStep(reply: process.ActorRef(WorkerResult))
}

type Stage {
  AwaitWorker
  AwaitFeedback
}

/// Builds a lazy effect for `body`; construction starts no process and
/// evaluates no thunk. A normal body return acts as a final `eff.Done`.
pub fn run(body: fn(Handle) -> Nil) -> eff.Effect {
  eff.Effect(fn(_feedback: eff.EffectFeedback) { open(body) })
}

/// Evaluates `effect` in the body worker, delivers the resulting op to the
/// kernel, and blocks until the kernel returns that op's feedback.
///
/// Panics in `effect` surface as a component failure. After `eff.Done` or
/// `eff.Abort` this function never returns.
pub fn yield(
  handle: Handle,
  effect: fn() -> eff.EffectOp,
) -> eff.EffectFeedback {
  let Handle(requests, feedback) = handle
  case process.guard(effect) {
    Ok(op) ->
      case is_terminal(op) {
        True -> serve_terminal(requests, op)
        False -> await_delivery(requests, feedback, op)
      }
    Error(raw) ->
      serve_outcome(
        requests,
        BodyCrashed("yield thunk failed: " <> readable_panic(raw)),
      )
  }
}

fn open(body: fn(Handle) -> Nil) -> #(eff.EffectOp, eff.Effect) {
  let ready = process.new_ref()
  start_body(body, ready)
  case process.receive(ready, handshake_timeout_ms) {
    Ok(WorkerStarted(requests, feedback, body_pid)) -> {
      let kill = fn() { process.kill(body_pid) }
      let op = wait_step_op(requests, Some(kill))
      #(op, continue(requests, feedback, body_pid, AwaitWorker))
    }
    Error(_) -> #(
      fail_op(
        "yield handshake timeout after "
        <> int.to_string(handshake_timeout_ms)
        <> "ms",
      ),
      halted(),
    )
  }
}

fn start_body(
  body: fn(Handle) -> Nil,
  ready: process.ActorRef(WorkerStarted),
) -> Nil {
  process.spawn_custom(
    fn() -> Dynamic {
      let requests = process.new_ref()
      let feedback = process.new_ref()
      let pid = process.subject_pid(requests)
      process.send(ready, WorkerStarted(requests, feedback, pid))
      let handle = Handle(requests, feedback)
      let _ = case process.guard(fn() { body(handle) }) {
        Ok(_) -> serve_outcome(requests, BodyCompleted)
        Error(raw) ->
          serve_outcome(
            requests,
            BodyCrashed("yield body failed: " <> readable_panic(raw)),
          )
      }
      process.to_dynamic(Nil)
    },
    fn(_result: process.CustomResult) -> Nil { Nil },
  )
}

fn continue(
  requests: process.ActorRef(WorkerRequest),
  feedback: process.ActorRef(eff.EffectFeedback),
  body_pid: process.Pid,
  stage: Stage,
) -> eff.Effect {
  eff.Effect(fn(kernel_feedback: eff.EffectFeedback) {
    case stage {
      AwaitWorker ->
        take_wait_result(requests, feedback, body_pid, kernel_feedback)
      AwaitFeedback -> {
        process.send(feedback, kernel_feedback)
        #(
          wait_step_op(requests, None),
          continue(requests, feedback, body_pid, AwaitWorker),
        )
      }
    }
  })
}

fn take_wait_result(
  requests: process.ActorRef(WorkerRequest),
  feedback: process.ActorRef(eff.EffectFeedback),
  body_pid: process.Pid,
  kernel_feedback: eff.EffectFeedback,
) -> #(eff.EffectOp, eff.Effect) {
  let status = case kernel_feedback {
    eff.Custom(value) -> decode.run(value, decode.string)
    _ -> Error([])
  }
  case status {
    Ok("ok") -> take_step_result(requests, feedback, body_pid)
    Ok("timeout") -> {
      process.kill(body_pid)
      #(
        fail_op(
          "yield step timeout after " <> int.to_string(step_timeout_ms) <> "ms",
        ),
        halted(),
      )
    }
    Ok(other) ->
      case string.split_once(other, "failed:") {
        Ok(#(_, reason)) -> {
          process.kill(body_pid)
          #(fail_op("yield body failed: " <> reason), halted())
        }
        Error(_) -> {
          process.kill(body_pid)
          #(fail_op("yield step failed: " <> other), halted())
        }
      }
    Error(_) -> {
      process.kill(body_pid)
      #(fail_op("yield wait result unreadable"), halted())
    }
  }
}

fn take_step_result(
  requests: process.ActorRef(WorkerRequest),
  feedback: process.ActorRef(eff.EffectFeedback),
  body_pid: process.Pid,
) -> #(eff.EffectOp, eff.Effect) {
  case
    process.safe_call(
      requests,
      handshake_timeout_ms,
      fn(reply: process.ActorRef(WorkerResult)) -> WorkerRequest {
        TakeStep(reply)
      },
    )
  {
    Ok(ResultStep(op)) ->
      case is_terminal(op) {
        True -> {
          process.kill(body_pid)
          #(op, halted())
        }
        False -> #(op, continue(requests, feedback, body_pid, AwaitFeedback))
      }
    Ok(ResultEnded(BodyCompleted)) -> {
      process.kill(body_pid)
      #(eff.Done, halted())
    }
    Ok(ResultEnded(BodyCrashed(reason))) -> {
      process.kill(body_pid)
      #(fail_op(reason), halted())
    }
    Error(reason) -> {
      process.kill(body_pid)
      #(fail_op("yield body failed: " <> reason), halted())
    }
  }
}

fn wait_step_op(
  requests: process.ActorRef(WorkerRequest),
  register_kill: Option(fn() -> Nil),
) -> eff.EffectOp {
  eff.RunCustom(fn() -> Dynamic {
    case register_kill {
      Some(kill) -> eff.register_undo(kill)
      None -> Nil
    }
    let status = case
      process.safe_call(
        requests,
        step_timeout_ms,
        fn(reply: process.ActorRef(WorkerStatus)) -> WorkerRequest {
          AwaitReady(reply)
        },
      )
    {
      Ok(_) -> "ok"
      Error(reason) ->
        case reason == "timeout" {
          True -> "timeout"
          False -> "failed:" <> reason
        }
    }
    process.to_dynamic(status)
  })
}

fn await_delivery(
  requests: process.ActorRef(WorkerRequest),
  feedback: process.ActorRef(eff.EffectFeedback),
  op: eff.EffectOp,
) -> eff.EffectFeedback {
  case process.receive(requests, feedback_timeout_ms) {
    Ok(AwaitReady(reply)) -> {
      process.send(reply, StatusReady)
      await_delivery(requests, feedback, op)
    }
    Ok(TakeStep(reply)) -> {
      process.send(reply, ResultStep(op))
      await_feedback(feedback)
    }
    Error(_) -> kill_self()
  }
}

fn await_feedback(
  feedback: process.ActorRef(eff.EffectFeedback),
) -> eff.EffectFeedback {
  case process.receive(feedback, feedback_timeout_ms) {
    Ok(value) -> value
    Error(_) -> kill_self()
  }
}

fn serve_terminal(
  requests: process.ActorRef(WorkerRequest),
  op: eff.EffectOp,
) -> eff.EffectFeedback {
  case process.receive(requests, feedback_timeout_ms) {
    Ok(AwaitReady(reply)) -> {
      process.send(reply, StatusReady)
      serve_terminal(requests, op)
    }
    Ok(TakeStep(reply)) -> {
      process.send(reply, ResultStep(op))
      kill_self()
    }
    Error(_) -> kill_self()
  }
}

fn serve_outcome(
  requests: process.ActorRef(WorkerRequest),
  outcome: BodyOutcome,
) -> eff.EffectFeedback {
  case process.receive(requests, feedback_timeout_ms) {
    Ok(AwaitReady(reply)) -> {
      process.send(reply, StatusEnded(outcome))
      serve_outcome(requests, outcome)
    }
    Ok(TakeStep(reply)) -> {
      process.send(reply, ResultEnded(outcome))
      serve_outcome(requests, outcome)
    }
    Error(_) -> kill_self()
  }
}

fn kill_self() -> eff.EffectFeedback {
  let self_ref = process.new_ref()
  process.kill(process.subject_pid(self_ref))
  let _ = process.receive(self_ref, 60_000)
  eff.Nothing
}

fn fail_op(reason: String) -> eff.EffectOp {
  eff.RunCustom(fn() -> Dynamic { panic as { reason } })
}

fn halted() -> eff.Effect {
  eff.Effect(fn(_: eff.EffectFeedback) { #(eff.Done, halted()) })
}

fn is_terminal(op: eff.EffectOp) -> Bool {
  case op {
    eff.Done -> True
    eff.Abort -> True
    _ -> False
  }
}

fn readable_panic(raw: String) -> String {
  case string.split_once(raw, "message => <<\"") {
    Ok(#(_, rest)) ->
      case string.split_once(rest, "\">>") {
        Ok(#(message, _)) -> message
        Error(_) -> raw
      }
    Error(_) -> raw
  }
}
