import cane/runtime/ffi
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}

pub type Probe {
  Probe(process: ffi.Process, monitor: ffi.Monitor, tag: Dynamic)
}

pub type ProbeMessage {
  Arrive(label: String)
  DelayArrive(label: String, delay_ms: Int)
  Release(label: String)
  ReleaseAll
  Record(label: String)
  QueryArrivals
  QueryRecords
  WaitArrived(label: String)
  WaitCount(count: Int)
  Stop
}

pub type ProbeReply {
  ProbeDone
  Arrived(labels: List(String))
  Records(labels: List(String))
}

type WaitCondition {
  WaitLabel(label: String)
  WaitCountAtLeast(count: Int)
}

type ProbeState {
  ProbeState(
    pending: List(#(String, ffi.Process, Dynamic)),
    history: List(String),
    records: List(String),
    waiters: List(#(WaitCondition, ffi.Process, Dynamic)),
  )
}

pub fn start() -> Probe {
  let #(process, monitor, tag) =
    ffi.spawn_monitor(fn(_me) {
      loop(ProbeState(pending: [], history: [], records: [], waiters: []))
    })
  Probe(process: process, monitor: monitor, tag: tag)
}

fn loop(state: ProbeState) -> Dynamic {
  let message: Option(ffi.Call(ProbeMessage)) = ffi.receive_message(1000)
  case message {
    None -> loop(state)
    Some(ffi.Call(from, tag, msg)) -> handle(from, tag, msg, state)
  }
}

fn satisfied(history: List(String), condition: WaitCondition) -> Bool {
  case condition {
    WaitLabel(label) -> list.contains(history, label)
    WaitCountAtLeast(count) -> list.length(history) >= count
  }
}

fn resolve_waiters(
  history: List(String),
  waiters: List(#(WaitCondition, ffi.Process, Dynamic)),
) -> #(
  List(#(ffi.Process, Dynamic)),
  List(#(WaitCondition, ffi.Process, Dynamic)),
) {
  list.fold(waiters, #([], []), fn(acc, waiter) {
    case satisfied(history, waiter.0) {
      True -> #(list.append(acc.0, [#(waiter.1, waiter.2)]), acc.1)
      False -> #(acc.0, list.append(acc.1, [waiter]))
    }
  })
}

fn notify(waiters: List(#(ffi.Process, Dynamic))) -> Nil {
  list.each(waiters, fn(waiter) {
    ffi.send_tagged(waiter.0, waiter.1, ProbeDone)
  })
}

fn handle(
  from: ffi.Process,
  tag: Dynamic,
  message: ProbeMessage,
  state: ProbeState,
) -> Dynamic {
  case message {
    Arrive(label) -> {
      let state =
        ProbeState(
          ..state,
          pending: list.append(state.pending, [#(label, from, tag)]),
          history: list.append(state.history, [label]),
        )
      let #(resolved, waiters) = resolve_waiters(state.history, state.waiters)
      notify(resolved)
      loop(ProbeState(..state, waiters: waiters))
    }
    DelayArrive(label, delay_ms) -> {
      let _ = ffi.receive_message(delay_ms)
      let state =
        ProbeState(..state, history: list.append(state.history, [label]))
      let #(resolved, waiters) = resolve_waiters(state.history, state.waiters)
      notify(resolved)
      ffi.send_tagged(from, tag, ProbeDone)
      loop(ProbeState(..state, waiters: waiters))
    }
    Release(label) -> {
      let #(matching, remaining) =
        list.partition(state.pending, fn(entry) { entry.0 == label })
      list.each(matching, fn(entry) {
        ffi.send_tagged(entry.1, entry.2, ProbeDone)
      })
      ffi.send_tagged(from, tag, ProbeDone)
      loop(ProbeState(..state, pending: remaining))
    }
    ReleaseAll -> {
      list.each(state.pending, fn(entry) {
        ffi.send_tagged(entry.1, entry.2, ProbeDone)
      })
      ffi.send_tagged(from, tag, ProbeDone)
      loop(ProbeState(..state, pending: []))
    }
    Record(label) -> {
      let state =
        ProbeState(..state, records: list.append(state.records, [label]))
      ffi.send_tagged(from, tag, ProbeDone)
      loop(state)
    }
    QueryArrivals -> {
      ffi.send_tagged(from, tag, Arrived(state.history))
      loop(state)
    }
    QueryRecords -> {
      ffi.send_tagged(from, tag, Records(state.records))
      loop(state)
    }
    WaitArrived(label) ->
      case list.contains(state.history, label) {
        True -> {
          ffi.send_tagged(from, tag, ProbeDone)
          loop(state)
        }
        False ->
          loop(
            ProbeState(
              ..state,
              waiters: list.append(state.waiters, [
                #(WaitLabel(label), from, tag),
              ]),
            ),
          )
      }
    WaitCount(count) ->
      case list.length(state.history) >= count {
        True -> {
          ffi.send_tagged(from, tag, ProbeDone)
          loop(state)
        }
        False ->
          loop(
            ProbeState(
              ..state,
              waiters: list.append(state.waiters, [
                #(WaitCountAtLeast(count), from, tag),
              ]),
            ),
          )
      }
    Stop -> {
      ffi.send_tagged(from, tag, ProbeDone)
      dynamic.nil()
    }
  }
}

fn call(probe: Probe, message: ProbeMessage) -> ProbeReply {
  let assert ffi.Replied(reply) = ffi.request(probe.process, message, 5000)
  reply
}

pub fn arrive(probe: Probe, label: String) -> Nil {
  let assert ProbeDone = call(probe, Arrive(label))
  Nil
}

pub fn block(probe: Probe, label: String) -> Nil {
  let assert ffi.Replied(ProbeDone) =
    ffi.request(probe.process, Arrive(label), 30_000)
  Nil
}

pub fn arrive_after(probe: Probe, label: String, delay_ms: Int) -> Nil {
  let assert ffi.Replied(ProbeDone) =
    ffi.request(probe.process, DelayArrive(label, delay_ms), 5000)
  Nil
}

pub fn release(probe: Probe, label: String) -> Nil {
  let assert ProbeDone = call(probe, Release(label))
  Nil
}

pub fn release_all(probe: Probe) -> Nil {
  let assert ProbeDone = call(probe, ReleaseAll)
  Nil
}

pub fn record(probe: Probe, label: String) -> Nil {
  let assert ProbeDone = call(probe, Record(label))
  Nil
}

pub fn arrivals(probe: Probe) -> List(String) {
  let assert Arrived(labels) = call(probe, QueryArrivals)
  labels
}

pub fn records(probe: Probe) -> List(String) {
  let assert Records(labels) = call(probe, QueryRecords)
  labels
}

pub fn wait_arrived(probe: Probe, label: String) -> Nil {
  let assert ProbeDone = call(probe, WaitArrived(label))
  Nil
}

pub fn wait_count(probe: Probe, count: Int, timeout_ms: Int) -> Bool {
  case ffi.request(probe.process, WaitCount(count), timeout_ms) {
    ffi.Replied(ProbeDone) -> True
    _ -> False
  }
}

pub fn stop(probe: Probe) -> Nil {
  let assert ffi.Replied(ProbeDone) = ffi.request(probe.process, Stop, 5000)
  let outcome: ffi.TaskOutcome(Dynamic) =
    ffi.await(probe.process, probe.monitor, probe.tag, 5000)
  let assert ffi.TaskReturned(_) = outcome
  Nil
}
