import cane/kernel/env.{type Env, InactiveEntry, LoadingEntry}
import cane/kernel/instance
import cane/kernel/operations
import cane/kernel/query
import cane/kernel/step as kernel_step
import cane/model/effect
import cane/model/identity.{type InstanceId}
import cane/model/protocol.{
  type Action, type Error, type Event, ExposeService, FailureReason, Insert,
  InsertAnonymous, InsertChild, Reject, Remove, Retire, RollbackFailed,
  RunCustom, RunCustomBestEffort, RunEffect, StopComponent, UnexposeService,
}
import cane/runtime/chains
import cane/runtime/ffi
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/option.{type Option, None, Some}

const kernel_wait_ms = 1000

const timeout_reason = "timeout"

const stale_crash_reason = "stale task crash"

/// 运行选项：fuel 为每实例激活步数上界；四个超时均为毫秒且必须有限。
pub type Options {
  Options(
    fuel: Int,
    effect_timeout_ms: Int,
    custom_timeout_ms: Int,
    transition_timeout_ms: Int,
    control_timeout_ms: Int,
    branch: kernel_step.InterruptBranch,
  )
}

pub type CustomFailureReason {
  CustomCrashed(reason: Dynamic)
  CustomTimedOut
}

pub type CustomFailure {
  CustomFailure(id: InstanceId, best_effort: Bool, reason: CustomFailureReason)
}

pub type Report {
  Report(
    rejects: List(Error),
    custom_failures: List(CustomFailure),
    stops: List(InstanceId),
  )
}

/// 当前 Env 与运行时累积报告；报告里的 rejects 与 custom_failures 用于暴露失败。
pub type Snapshot {
  Snapshot(env: Env, report: Report)
}

pub type RuntimeError {
  RuntimeTimedOut
  RuntimeStoppedUnexpectedly
}

pub opaque type Runtime {
  Runtime(
    process: ffi.Process,
    monitor: ffi.Monitor,
    tag: Dynamic,
    control_timeout_ms: Int,
  )
}

/// 默认 fuel=64、副作用与 Custom 超时各 5000ms、转换超时 5000ms、
/// 控制超时 60000ms、target 翻转按 Land 处理。
pub fn default_options() -> Options {
  Options(
    fuel: 64,
    effect_timeout_ms: 5000,
    custom_timeout_ms: 5000,
    transition_timeout_ms: 5000,
    control_timeout_ms: 60_000,
    branch: kernel_step.Land,
  )
}

type PendingTask {
  EffectTask(id: InstanceId, token: Int, effect: fn() -> Dynamic)
  CustomTask(id: InstanceId, callback: fn() -> Nil, best_effort: Bool)
}

type RunningTask {
  RunningTask(task: PendingTask, process: ffi.Process)
}

type ChainState {
  ChainState(
    members: List(InstanceId),
    running: List(RunningTask),
    waiting: List(PendingTask),
  )
}

type Request {
  SubmitEvent(event: Event)
  DeliverEffect(id: InstanceId, token: Int, result: Result(Dynamic, String))
  AwaitIdle
  CancelAwait
  SnapshotRequest
  StopRequest
}

type Response {
  EventAccepted
  EffectAccepted
  IdleReached
  SnapshotResponse(snapshot: Snapshot)
  Stopped
}

type Transition {
  StepTransition(event: Event)
  ResumeTransition(id: InstanceId, token: Int, result: Result(Dynamic, String))
}

type TransitionFailure {
  TransitionCrashed
  TransitionTimedOut
}

type KernelCast {
  EffectFinished(id: InstanceId, token: Int, outcome: ffi.TaskOutcome(Dynamic))
  CustomFinished(
    id: InstanceId,
    best_effort: Bool,
    outcome: ffi.TaskOutcome(Dynamic),
  )
}

type KernelMessage {
  Call(from: ffi.Process, tag: Dynamic, message: Request)
  Cast(cast: KernelCast)
  TaskResult(tag: Dynamic, value: Dynamic)
}

type KernelState {
  KernelState(
    env: Env,
    options: Options,
    chains: List(ChainState),
    waiters: List(#(ffi.Process, Dynamic)),
    report: Report,
  )
}

fn empty_report() -> Report {
  Report(rejects: [], custom_failures: [], stops: [])
}

/// 启动持有 Env 的内核进程；调用方负责用 stop 结束它。
pub fn start(options: Options) -> Runtime {
  let #(process, monitor, tag) =
    ffi.spawn_monitor(fn(me) {
      kernel_loop(
        me,
        KernelState(
          env: env.empty(),
          options: options,
          chains: [],
          waiters: [],
          report: empty_report(),
        ),
      )
    })
  Runtime(
    process: process,
    monitor: monitor,
    tag: tag,
    control_timeout_ms: bounded_timeout(options.control_timeout_ms),
  )
}

fn request_kernel(
  runtime: Runtime,
  message: Request,
) -> Result(Response, RuntimeError) {
  let outcome: ffi.ReplyOutcome(Response) =
    ffi.request(runtime.process, message, runtime.control_timeout_ms)
  case outcome {
    ffi.Replied(response) -> Ok(response)
    ffi.TimedOut -> Error(RuntimeTimedOut)
  }
}

/// 提交事件并等待内核串行应用与派发动作；不等待副作用完成。
pub fn submit(runtime: Runtime, event: Event) -> Result(Nil, RuntimeError) {
  case request_kernel(runtime, SubmitEvent(event)) {
    Ok(EventAccepted) -> Ok(Nil)
    Ok(_) -> Error(RuntimeStoppedUnexpectedly)
    Error(error) -> Error(error)
  }
}

/// 按原令牌向内核回传副作用结果；重复或迟到的令牌由内核拒绝而不是应用。
pub fn deliver_effect(
  runtime: Runtime,
  id: InstanceId,
  token: Int,
  result: Result(Dynamic, String),
) -> Result(Nil, RuntimeError) {
  case request_kernel(runtime, DeliverEffect(id, token, result)) {
    Ok(EffectAccepted) -> Ok(Nil)
    Ok(_) -> Error(RuntimeStoppedUnexpectedly)
    Error(error) -> Error(error)
  }
}

/// 等待所有链任务结束且 Env 稳定；控制超时取 Options，超时时撤销已登记 waiter。
pub fn await_idle(runtime: Runtime) -> Result(Nil, RuntimeError) {
  case ffi.request(runtime.process, AwaitIdle, runtime.control_timeout_ms) {
    ffi.Replied(IdleReached) -> Ok(Nil)
    ffi.Replied(_) -> Error(RuntimeStoppedUnexpectedly)
    ffi.TimedOut -> {
      ffi.send_call(runtime.process, CancelAwait)
      Error(RuntimeTimedOut)
    }
  }
}

/// 读取当前 Env 与累积报告。
pub fn snapshot(runtime: Runtime) -> Result(Snapshot, RuntimeError) {
  case request_kernel(runtime, SnapshotRequest) {
    Ok(SnapshotResponse(snapshot)) -> Ok(snapshot)
    Ok(_) -> Error(RuntimeStoppedUnexpectedly)
    Error(error) -> Error(error)
  }
}

/// 停止内核进程并等待其退出。
pub fn stop(runtime: Runtime) -> Result(Nil, RuntimeError) {
  case request_kernel(runtime, StopRequest) {
    Ok(Stopped) ->
      case
        ffi.await(
          runtime.process,
          runtime.monitor,
          runtime.tag,
          runtime.control_timeout_ms,
        )
      {
        ffi.TaskReturned(_) -> Ok(Nil)
        _ -> Error(RuntimeStoppedUnexpectedly)
      }
    Ok(_) -> Error(RuntimeStoppedUnexpectedly)
    Error(error) -> {
      ffi.demonitor(runtime.monitor)
      Error(error)
    }
  }
}

fn kernel_loop(me: ffi.Process, state: KernelState) -> Dynamic {
  let message: Option(KernelMessage) = ffi.receive_message(kernel_wait_ms)
  case message {
    None -> kernel_loop(me, state)
    Some(received) -> handle_message(me, state, received)
  }
}

fn handle_message(
  me: ffi.Process,
  state: KernelState,
  message: KernelMessage,
) -> Dynamic {
  case message {
    TaskResult(_, _) -> kernel_loop(me, state)
    Cast(cast) -> {
      let next_state = handle_cast(me, state, cast)
      kernel_loop(me, flush_idle(next_state))
    }
    Call(from, tag, request) -> handle_call(me, state, from, tag, request)
  }
}

fn handle_call(
  me: ffi.Process,
  state: KernelState,
  from: ffi.Process,
  tag: Dynamic,
  request: Request,
) -> Dynamic {
  case request {
    AwaitIdle ->
      case is_idle(state) {
        True -> {
          ffi.send_tagged(from, tag, IdleReached)
          kernel_loop(me, state)
        }
        False -> kernel_loop(me, add_waiter(state, from, tag))
      }
    CancelAwait -> kernel_loop(me, remove_waiters_from(state, from))
    StopRequest -> {
      ffi.send_tagged(from, tag, Stopped)
      dynamic.nil()
    }
    SubmitEvent(event) -> {
      let next_state = case perform_transition(state, StepTransition(event)) {
        Ok(#(next_env, actions)) -> {
          let applied = KernelState(..state, env: next_env)
          dispatch_actions(me, applied, actions)
        }
        Error(TransitionCrashed) -> recover_event_crash(me, state, event)
        Error(TransitionTimedOut) -> recover_event_timeout(me, state, event)
      }
      ffi.send_tagged(from, tag, EventAccepted)
      kernel_loop(me, flush_idle(next_state))
    }
    DeliverEffect(id, token, result) -> {
      let next_state = case
        perform_transition(state, ResumeTransition(id, token, result))
      {
        Ok(#(next_env, actions)) -> {
          let applied = KernelState(..state, env: next_env)
          dispatch_actions(me, applied, actions)
        }
        Error(TransitionCrashed) -> handle_effect_crash(me, state, id, token)
        Error(TransitionTimedOut) -> handle_effect_timeout(me, state, id, token)
      }
      ffi.send_tagged(from, tag, EffectAccepted)
      kernel_loop(me, flush_idle(next_state))
    }
    SnapshotRequest -> {
      ffi.send_tagged(
        from,
        tag,
        SnapshotResponse(Snapshot(env: state.env, report: state.report)),
      )
      kernel_loop(me, state)
    }
  }
}

fn handle_cast(
  me: ffi.Process,
  state: KernelState,
  cast: KernelCast,
) -> KernelState {
  let next = case cast {
    EffectFinished(id, token, outcome) -> {
      let state = finish_effect(state, id, token)
      case env.has_instance(state.env, id) {
        False -> state
        True ->
          case outcome {
            ffi.TaskReturned(value) ->
              resume_from_effect(me, state, id, token, Ok(value))
            ffi.TaskTimedOut ->
              resume_from_effect(me, state, id, token, Error(timeout_reason))
            ffi.TaskCrashed(_) -> handle_effect_crash(me, state, id, token)
          }
      }
    }
    CustomFinished(id, best_effort, outcome) -> {
      let state = finish_custom(state, id, best_effort)
      handle_custom_outcome(me, state, id, best_effort, outcome)
    }
  }
  start_ready(me, next)
}

fn transition_result(
  env_snapshot: Env,
  options: Options,
  transition: Transition,
) -> #(Env, List(Action)) {
  case transition {
    StepTransition(event) ->
      kernel_step.step_with(env_snapshot, event, options.branch, options.fuel)
    ResumeTransition(id, token, result) ->
      kernel_step.resume_effect_with(
        env_snapshot,
        id,
        token,
        result,
        options.branch,
        options.fuel,
      )
  }
}

fn perform_transition(
  state: KernelState,
  transition: Transition,
) -> Result(#(Env, List(Action)), TransitionFailure) {
  let #(process, monitor, tag) =
    ffi.spawn_monitor(fn(_) {
      transition_result(state.env, state.options, transition)
    })
  let timeout = bounded_timeout(state.options.transition_timeout_ms)
  let outcome: ffi.TaskOutcome(#(Env, List(Action))) =
    ffi.await(process, monitor, tag, timeout)
  case outcome {
    ffi.TaskReturned(#(next_env, actions)) -> Ok(#(next_env, actions))
    ffi.TaskCrashed(_) -> Error(TransitionCrashed)
    ffi.TaskTimedOut -> Error(TransitionTimedOut)
  }
}

fn resume_from_effect(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  token: Int,
  result: Result(Dynamic, String),
) -> KernelState {
  case perform_transition(state, ResumeTransition(id, token, result)) {
    Ok(#(next_env, actions)) -> {
      let next_state = KernelState(..state, env: next_env)
      dispatch_actions(me, next_state, actions)
    }
    Error(TransitionCrashed) -> handle_effect_crash(me, state, id, token)
    Error(TransitionTimedOut) -> handle_effect_timeout(me, state, id, token)
  }
}

fn handle_effect_timeout(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  token: Int,
) -> KernelState {
  let #(next_env, actions) =
    kernel_step.resume_effect_with(
      state.env,
      id,
      token,
      Error(timeout_reason),
      state.options.branch,
      state.options.fuel,
    )
  let next_state = KernelState(..state, env: next_env)
  dispatch_actions(me, next_state, actions)
}

fn handle_effect_crash(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  token: Int,
) -> KernelState {
  case awaiting_token(state.env, id, token) {
    True -> {
      let #(next_env, actions) = kernel_step.panic_instance(state.env, id)
      let pruned = prune_removed_tasks(state, next_env)
      dispatch_actions(me, pruned, actions)
    }
    False -> {
      let #(next_env, actions) =
        kernel_step.resume_effect_with(
          state.env,
          id,
          token,
          Error(stale_crash_reason),
          state.options.branch,
          state.options.fuel,
        )
      let next_state = KernelState(..state, env: next_env)
      dispatch_actions(me, next_state, actions)
    }
  }
}

fn recover_event_crash(
  me: ffi.Process,
  state: KernelState,
  event: Event,
) -> KernelState {
  case event {
    Insert(id, component) -> panic_inserted_component(me, state, id, component)
    InsertChild(id, parent, _) ->
      case env.has_instance(state.env, id) {
        True -> panic_if_present(me, state, id)
        False -> panic_if_present(me, state, parent)
      }
    InsertAnonymous(namespace, component) ->
      case operations.insert_anonymous(state.env, namespace, component) {
        Ok(#(with_instance, id)) ->
          panic_if_present(me, KernelState(..state, env: with_instance), id)
        Error(_) -> state
      }
    Retire(id) -> panic_if_present(me, state, id)
    Remove(id) -> panic_if_present(me, state, id)
  }
}

fn fail_loading_timeout(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  loading: instance.Instance(instance.Loading),
) -> KernelState {
  let #(next_env, actions, errors) =
    operations.fail_loading(state.env, id, loading, timeout_reason)
  let rejects =
    list.map(errors, fn(error) {
      Reject(RollbackFailed(id, FailureReason(timeout_reason), error))
    })
  let applied = KernelState(..state, env: next_env)
  dispatch_actions(me, applied, list.append(actions, rejects))
}

fn fail_instance_timeout(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
) -> KernelState {
  case env.find(state.env, id) {
    Some(LoadingEntry(loading)) ->
      case instance.loading_pending(loading) {
        None -> fail_loading_timeout(me, state, id, loading)
        Some(_) -> state
      }
    Some(InactiveEntry(inactive)) ->
      case operations.start_loading(state.env, id, inactive) {
        Ok(loading_env) ->
          case env.find(loading_env, id) {
            Some(LoadingEntry(loading)) ->
              fail_loading_timeout(
                me,
                KernelState(..state, env: loading_env),
                id,
                loading,
              )
            _ -> state
          }
        Error(_) -> state
      }
    _ -> state
  }
}

fn recover_event_timeout(
  me: ffi.Process,
  state: KernelState,
  event: Event,
) -> KernelState {
  case event {
    Insert(id, component) ->
      case env.has_instance(state.env, id) {
        True -> fail_instance_timeout(me, state, id)
        False ->
          case operations.insert(state.env, id, component) {
            Ok(with_instance) ->
              fail_instance_timeout(
                me,
                KernelState(..state, env: with_instance),
                id,
              )
            Error(_) -> state
          }
      }
    InsertChild(id, parent, _) ->
      case env.has_instance(state.env, id) {
        True -> fail_instance_timeout(me, state, id)
        False -> fail_instance_timeout(me, state, parent)
      }
    InsertAnonymous(namespace, component) ->
      case operations.insert_anonymous(state.env, namespace, component) {
        Ok(#(with_instance, id)) ->
          fail_instance_timeout(
            me,
            KernelState(..state, env: with_instance),
            id,
          )
        Error(_) -> state
      }
    Retire(id) -> fail_instance_timeout(me, state, id)
    Remove(id) -> fail_instance_timeout(me, state, id)
  }
}

fn panic_inserted_component(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  component: effect.Component,
) -> KernelState {
  case env.has_instance(state.env, id) {
    True -> panic_if_present(me, state, id)
    False ->
      case operations.insert(state.env, id, component) {
        Ok(with_instance) ->
          panic_if_present(me, KernelState(..state, env: with_instance), id)
        Error(_) -> state
      }
  }
}

fn awaiting_token(env_state: Env, id: InstanceId, token: Int) -> Bool {
  case env.find(env_state, id) {
    Some(LoadingEntry(loading)) ->
      case instance.loading_pending(loading) {
        Some(instance.PendingStep(pending_token, _, _, _, _)) ->
          pending_token == token
        None -> False
      }
    _ -> False
  }
}

fn handle_custom_outcome(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
  best_effort: Bool,
  outcome: ffi.TaskOutcome(Dynamic),
) -> KernelState {
  case outcome {
    ffi.TaskReturned(_) -> state
    ffi.TaskCrashed(reason) -> {
      let state =
        record_custom_failure(state, id, best_effort, CustomCrashed(reason))
      case best_effort {
        True -> state
        False -> panic_if_present(me, state, id)
      }
    }
    ffi.TaskTimedOut -> {
      let state = record_custom_failure(state, id, best_effort, CustomTimedOut)
      case best_effort {
        True -> state
        False -> panic_if_present(me, state, id)
      }
    }
  }
}

fn panic_if_present(
  me: ffi.Process,
  state: KernelState,
  id: InstanceId,
) -> KernelState {
  case env.has_instance(state.env, id) {
    False -> state
    True -> {
      let #(next_env, actions) = kernel_step.panic_instance(state.env, id)
      let pruned = prune_removed_tasks(state, next_env)
      dispatch_actions(me, pruned, actions)
    }
  }
}

fn record_custom_failure(
  state: KernelState,
  id: InstanceId,
  best_effort: Bool,
  reason: CustomFailureReason,
) -> KernelState {
  let report = state.report
  let failure = CustomFailure(id: id, best_effort: best_effort, reason: reason)
  let next_report =
    Report(
      ..report,
      custom_failures: list.append(report.custom_failures, [failure]),
    )
  KernelState(..state, report: next_report)
}

fn dispatch_actions(
  me: ffi.Process,
  state: KernelState,
  actions: List(Action),
) -> KernelState {
  let next =
    list.fold(actions, state, fn(current, action) {
      case action {
        RunEffect(id, token, effect) ->
          enqueue_task(current, id, EffectTask(id, token, effect))
        RunCustom(id, callback) ->
          enqueue_task(current, id, CustomTask(id, callback, False))
        RunCustomBestEffort(id, callback) ->
          enqueue_task(current, id, CustomTask(id, callback, True))
        Reject(error) -> append_reject(current, error)
        StopComponent(id) -> append_stop(current, id)
        ExposeService(_, _) -> current
        UnexposeService(_, _) -> current
      }
    })
  start_ready(me, next)
}

fn append_reject(state: KernelState, error: Error) -> KernelState {
  let report = state.report
  let next_report =
    Report(..report, rejects: list.append(report.rejects, [error]))
  KernelState(..state, report: next_report)
}

fn append_stop(state: KernelState, id: InstanceId) -> KernelState {
  let report = state.report
  let next_report = Report(..report, stops: list.append(report.stops, [id]))
  KernelState(..state, report: next_report)
}

fn append_unique(
  existing: List(InstanceId),
  incoming: List(InstanceId),
) -> List(InstanceId) {
  list.fold(incoming, existing, fn(acc, id) {
    case list.contains(acc, id) {
      True -> acc
      False -> list.append(acc, [id])
    }
  })
}

fn partition_chains(
  chains_list: List(ChainState),
  members: List(InstanceId),
) -> #(List(ChainState), List(ChainState)) {
  list.fold(chains_list, #([], []), fn(acc, chain) {
    let matches =
      list.any(chain.members, fn(member) { list.contains(members, member) })
    case matches {
      True -> #(list.append(acc.0, [chain]), acc.1)
      False -> #(acc.0, list.append(acc.1, [chain]))
    }
  })
}

fn task_id(task: PendingTask) -> InstanceId {
  case task {
    EffectTask(id, _, _) -> id
    CustomTask(id, _, _) -> id
  }
}

fn prune_removed_tasks(state: KernelState, next_env: Env) -> KernelState {
  let removed =
    env.all_entries(state.env)
    |> list.filter_map(fn(entry) {
      case env.has_instance(next_env, entry.0) {
        True -> Error(Nil)
        False -> Ok(entry.0)
      }
    })
  let chains_list =
    list.filter_map(state.chains, fn(chain) {
      let running =
        list.filter_map(chain.running, fn(running) {
          case list.contains(removed, task_id(running.task)) {
            True -> {
              ffi.kill(running.process)
              Error(Nil)
            }
            False -> Ok(running)
          }
        })
      let waiting =
        list.filter(chain.waiting, fn(task) {
          !list.contains(removed, task_id(task))
        })
      case running, waiting {
        [], [] -> Error(Nil)
        _, _ -> Ok(ChainState(..chain, running: running, waiting: waiting))
      }
    })
  KernelState(..state, env: next_env, chains: chains_list)
}

fn enqueue_task(
  state: KernelState,
  id: InstanceId,
  task: PendingTask,
) -> KernelState {
  let members = chains.component(state.env, id)
  let #(matching, others) = partition_chains(state.chains, members)
  let group = case matching {
    [] -> ChainState(members: members, running: [], waiting: [task])
    [first, ..rest] -> {
      let merged_members =
        list.fold(rest, first.members, fn(acc, chain) {
          append_unique(acc, chain.members)
        })
        |> append_unique(members)
      let merged_running =
        list.fold(rest, first.running, fn(acc, chain) {
          list.append(acc, chain.running)
        })
      let merged_waiting =
        list.fold(rest, first.waiting, fn(acc, chain) {
          list.append(acc, chain.waiting)
        })
      ChainState(
        members: merged_members,
        running: merged_running,
        waiting: list.append(merged_waiting, [task]),
      )
    }
  }
  KernelState(..state, chains: [group, ..others])
}

fn start_ready(me: ffi.Process, state: KernelState) -> KernelState {
  let chains_list =
    list.map(state.chains, fn(chain) {
      case chain.running, chain.waiting {
        [], [task, ..rest] -> {
          let process = spawn_worker(me, state.options, task)
          ChainState(
            ..chain,
            running: [RunningTask(task: task, process: process)],
            waiting: rest,
          )
        }
        _, _ -> chain
      }
    })
  KernelState(..state, chains: chains_list)
}

fn spawn_worker(
  me: ffi.Process,
  options: Options,
  task: PendingTask,
) -> ffi.Process {
  let timeout = case task {
    EffectTask(_, _, _) -> bounded_timeout(options.effect_timeout_ms)
    CustomTask(_, _, _) -> bounded_timeout(options.custom_timeout_ms)
  }
  let #(process, monitor, _tag) =
    ffi.spawn_monitor(fn(_worker) { run_worker(me, task, timeout) })
  ffi.demonitor(monitor)
  process
}

fn bounded_timeout(timeout_ms: Int) -> Int {
  case timeout_ms < 0 {
    True -> 0
    False -> timeout_ms
  }
}

fn run_worker(me: ffi.Process, task: PendingTask, timeout: Int) -> Dynamic {
  ffi.trap_exits()
  case task {
    EffectTask(id, token, effect) -> {
      let outcome = await_task(fn(_) { effect() }, timeout)
      ffi.send(me, Cast(EffectFinished(id, token, outcome)))
    }
    CustomTask(id, callback, best_effort) -> {
      let outcome =
        await_task(
          fn(_) {
            callback()
            dynamic.nil()
          },
          timeout,
        )
      ffi.send(me, Cast(CustomFinished(id, best_effort, outcome)))
    }
  }
  dynamic.nil()
}

fn await_task(
  run: fn(ffi.Process) -> Dynamic,
  timeout_ms: Int,
) -> ffi.TaskOutcome(Dynamic) {
  let #(process, monitor, tag) = ffi.spawn_linked_monitor(run)
  ffi.await(process, monitor, tag, timeout_ms)
}

fn remove_running(
  running: List(RunningTask),
  matches: fn(PendingTask) -> Bool,
) -> #(List(RunningTask), Bool) {
  list.fold(running, #([], False), fn(acc, item) {
    case matches(item.task) {
      True -> #(acc.0, True)
      False -> #(list.append(acc.0, [item]), acc.1)
    }
  })
}

fn drop_if_empty(
  chain: ChainState,
  running: List(RunningTask),
) -> Result(ChainState, Nil) {
  let updated = ChainState(..chain, running: running)
  case updated.running, updated.waiting {
    [], [] -> Error(Nil)
    _, _ -> Ok(updated)
  }
}

fn finish_effect(
  state: KernelState,
  id: InstanceId,
  token: Int,
) -> KernelState {
  let chains_list =
    list.filter_map(state.chains, fn(chain) {
      let #(remaining, matched) =
        remove_running(chain.running, fn(task) {
          case task {
            EffectTask(run_id, run_token, _) ->
              run_id == id && run_token == token
            _ -> False
          }
        })
      case matched {
        True -> drop_if_empty(chain, remaining)
        False -> Ok(chain)
      }
    })
  KernelState(..state, chains: chains_list)
}

fn finish_custom(
  state: KernelState,
  id: InstanceId,
  best_effort: Bool,
) -> KernelState {
  let chains_list =
    list.filter_map(state.chains, fn(chain) {
      let #(remaining, matched) =
        remove_running(chain.running, fn(task) {
          case task {
            CustomTask(run_id, _, run_best_effort) ->
              run_id == id && run_best_effort == best_effort
            _ -> False
          }
        })
      case matched {
        True -> drop_if_empty(chain, remaining)
        False -> Ok(chain)
      }
    })
  KernelState(..state, chains: chains_list)
}

fn is_idle(state: KernelState) -> Bool {
  let chains_idle =
    list.all(state.chains, fn(chain) {
      case chain.running, chain.waiting {
        [], [] -> True
        _, _ -> False
      }
    })
  chains_idle && query.is_quiescent(state.env)
}

fn add_waiter(
  state: KernelState,
  from: ffi.Process,
  tag: Dynamic,
) -> KernelState {
  KernelState(..state, waiters: list.append(state.waiters, [#(from, tag)]))
}

fn remove_waiters_from(state: KernelState, from: ffi.Process) -> KernelState {
  let remaining = list.filter(state.waiters, fn(waiter) { waiter.0 != from })
  KernelState(..state, waiters: remaining)
}

fn flush_idle(state: KernelState) -> KernelState {
  case is_idle(state) {
    False -> state
    True ->
      case state.waiters {
        [] -> state
        waiters -> {
          list.each(waiters, fn(waiter) {
            ffi.send_tagged(waiter.0, waiter.1, IdleReached)
          })
          KernelState(..state, waiters: [])
        }
      }
  }
}
