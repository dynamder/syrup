import cane/action.{type Action, Reject}
import cane/bindings
import cane/derivation
import cane/event.{type Event, Insert, InsertAnonymous, Remove, Retire}
import cane/instance.{type Instance, Active, Inactive, Reloading, Unloading}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/kernel_error
import cane/service_key
import cane/state.{type State}
import cane/step.{type DivertBranch, Abort, Land}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo}
import cane/update.{UndeclaredKey}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import support/generator.{
  type Schedule, KernelOrder, ReverseOrder, ReversePhases,
}
import support/harness.{
  type Move, type Rule, ByEvent, ByRule, RAdvance, RBegin, RDivert,
  RDivertWithoutStep, RFail, RFinish, RInsert, RInsertAnonymous, RLeave, RRemove,
  RRetire, RUnload, describe_move, fuel_for, step_checked,
}
import support/model

pub type UnloadRecord {
  UnloadRecord(step: Int, name: InstanceName, accumulator: List(Undo))
}

pub opaque type Run {
  Run(
    state: State,
    ctx: model.ModelCtx,
    schedule: Schedule,
    branch: DivertBranch,
    max_script_len: Int,
    tables: List(#(Int, Dict(InstanceName, Table))),
    unloads: List(UnloadRecord),
    acted_on: List(#(Int, InstanceName)),
  )
}

pub fn run_new(
  state: State,
  ctx: model.ModelCtx,
  schedule: Schedule,
  branch: DivertBranch,
  max_script_len: Int,
) -> Run {
  Run(
    state: state,
    ctx: ctx,
    schedule: schedule,
    branch: branch,
    max_script_len: max_script_len,
    tables: [],
    unloads: [],
    acted_on: [],
  )
}

pub fn run_state(run: Run) -> State {
  run.state
}

pub fn run_ctx(run: Run) -> model.ModelCtx {
  run.ctx
}

pub fn run_table_history(run: Run) -> List(#(Int, Dict(InstanceName, Table))) {
  run.tables
}

pub fn run_unloads(run: Run) -> List(UnloadRecord) {
  run.unloads
}

pub fn run_acted_on(run: Run) -> List(#(Int, InstanceName)) {
  run.acted_on
}

pub fn tables_of(state: State) -> Dict(InstanceName, Table) {
  dict.fold(state.instances, dict.new(), fn(acc, name, instance) {
    dict.insert(acc, name, bindings.table(instance.bindings))
  })
}

fn instance_at(state: State, name: InstanceName) -> Option(Instance) {
  case state.lookup(state, name) {
    Ok(instance) -> Some(instance)
    Error(_) -> None
  }
}

fn sorted_names(state: State) -> List(InstanceName) {
  state.instances
  |> dict.keys
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a), instance_name.to_string(b))
  })
}

fn target_equals_omega(
  state: State,
  name: InstanceName,
  omega: Resolution,
) -> Bool {
  case derivation.expected_resolution(state, name) {
    Ok(Some(target)) -> derivation.same_resolution(target, omega)
    Ok(None) -> False
    Error(_) -> False
  }
}

fn expected_is_some(state: State, name: InstanceName) -> Bool {
  case derivation.expected_resolution(state, name) {
    Ok(Some(_)) -> True
    _ -> False
  }
}

type Phase {
  LeavePhase
  UnloadPhase
  BeginPhase
  ProbePhase
}

fn ordered_names(state: State, schedule: Schedule) -> List(InstanceName) {
  let names = sorted_names(state)
  case schedule {
    ReverseOrder -> list.reverse(names)
    KernelOrder -> names
    ReversePhases -> names
  }
}

fn phase_order(schedule: Schedule) -> List(Phase) {
  case schedule {
    KernelOrder -> [LeavePhase, UnloadPhase, BeginPhase, ProbePhase]
    ReverseOrder -> [LeavePhase, UnloadPhase, BeginPhase, ProbePhase]
    ReversePhases -> [ProbePhase, BeginPhase, UnloadPhase, LeavePhase]
  }
}

fn find_leave(state: State, names: List(InstanceName)) -> Option(Move) {
  case names {
    [] -> None
    [name, ..rest] ->
      case instance_at(state, name) {
        Some(instance) ->
          case instance.state {
            Active(_, omega) ->
              case target_equals_omega(state, name, omega) {
                True -> find_leave(state, rest)
                False -> Some(ByRule(RLeave(name)))
              }
            _ -> find_leave(state, rest)
          }
        None -> find_leave(state, rest)
      }
  }
}

fn find_unload(state: State, names: List(InstanceName)) -> Option(Move) {
  case names {
    [] -> None
    [name, ..rest] ->
      case instance_at(state, name) {
        Some(instance) ->
          case instance.state {
            Unloading(_, _) ->
              case derivation.is_relied_on(state, name) {
                True -> find_unload(state, rest)
                False -> Some(ByRule(RUnload(name)))
              }
            _ -> find_unload(state, rest)
          }
        None -> find_unload(state, rest)
      }
  }
}

fn find_begin(state: State, names: List(InstanceName)) -> Option(Move) {
  case names {
    [] -> None
    [name, ..rest] ->
      case instance_at(state, name) {
        Some(instance) ->
          case instance.state {
            Inactive ->
              case instance.outcome {
                Some(_) -> find_begin(state, rest)
                None ->
                  case expected_is_some(state, name) {
                    True -> Some(ByRule(RBegin(name)))
                    False -> find_begin(state, rest)
                  }
              }
            _ -> find_begin(state, rest)
          }
        None -> find_begin(state, rest)
      }
  }
}

fn probe_move(
  state: State,
  name: InstanceName,
  _instance: Instance,
  remaining: Iterator,
  omega: Resolution,
  branch: DivertBranch,
) -> Rule {
  case target_equals_omega(state, name, omega) {
    True -> {
      let assert Ok(ctx) = derivation.context_for(state, name, omega)
      case iterator.next(remaining, ctx) {
        None -> RFinish(name)
        Some(Yield(recorded_update, undo, next)) ->
          RAdvance(name, recorded_update, undo, next)
        Some(Raise(reason)) -> RFail(name, reason)
      }
    }
    False ->
      case branch {
        Abort -> RDivertWithoutStep(name)
        Land -> {
          let assert Ok(ctx) = derivation.context_for(state, name, omega)
          case iterator.next(remaining, ctx) {
            None -> RDivert(name, None)
            Some(Yield(recorded_update, undo, _next)) ->
              RDivert(name, Some(#(recorded_update, undo)))
            Some(Raise(reason)) -> RFail(name, reason)
          }
        }
      }
  }
}

fn find_probe(
  state: State,
  names: List(InstanceName),
  branch: DivertBranch,
) -> Option(Move) {
  case names {
    [] -> None
    [name, ..rest] ->
      case instance_at(state, name) {
        Some(instance) ->
          case instance.state {
            Reloading(remaining, _, omega) ->
              Some(
                ByRule(probe_move(
                  state,
                  name,
                  instance,
                  remaining,
                  omega,
                  branch,
                )),
              )
            _ -> find_probe(state, rest, branch)
          }
        None -> find_probe(state, rest, branch)
      }
  }
}

fn find_in_phase(
  state: State,
  names: List(InstanceName),
  phase: Phase,
  branch: DivertBranch,
) -> Option(Move) {
  case phase {
    LeavePhase -> find_leave(state, names)
    UnloadPhase -> find_unload(state, names)
    BeginPhase -> find_begin(state, names)
    ProbePhase -> find_probe(state, names, branch)
  }
}

fn find_move(
  state: State,
  names: List(InstanceName),
  phases: List(Phase),
  branch: DivertBranch,
) -> Option(Move) {
  case phases {
    [] -> None
    [phase, ..rest] ->
      case find_in_phase(state, names, phase, branch) {
        Some(move) -> Some(move)
        None -> find_move(state, names, rest, branch)
      }
  }
}

pub fn next_lifecycle_move(run: Run) -> Option(Move) {
  find_move(
    run.state,
    ordered_names(run.state, run.schedule),
    phase_order(run.schedule),
    run.branch,
  )
}

pub fn lifecycle_rule_applies(run: Run) -> Bool {
  list.any(sorted_names(run.state), fn(name) {
    case instance_at(run.state, name) {
      Some(instance) ->
        case instance.state {
          Active(_, omega) -> !target_equals_omega(run.state, name, omega)
          Unloading(_, _) -> !derivation.is_relied_on(run.state, name)
          Inactive ->
            case instance.outcome {
              Some(_) -> False
              None -> expected_is_some(run.state, name)
            }
          Reloading(_, _, _) -> True
        }
      None -> False
    }
  })
}

fn next_step_number(run: Run) -> Int {
  model.episode_tracker_step(run.ctx.episodes) + 1
}

fn unload_snapshot(
  state: State,
  move: Move,
  step: Int,
) -> Option(UnloadRecord) {
  case move {
    ByRule(RUnload(name)) ->
      case instance_at(state, name) {
        Some(instance) ->
          case instance.state {
            Unloading(accumulator, _) ->
              Some(UnloadRecord(
                step: step,
                name: name,
                accumulator: accumulator,
              ))
            _ -> None
          }
        None -> None
      }
    _ -> None
  }
}

fn rule_target(state: State, rule: Rule) -> InstanceName {
  case rule {
    RInsert(name, _) -> name
    RInsertAnonymous(_) -> instance_name.generated(state.next_generated)
    RRetire(name) -> name
    RRemove(name) -> name
    RBegin(name) -> name
    RAdvance(name, _, _, _) -> name
    RFail(name, _) -> name
    RFinish(name) -> name
    RDivert(name, _) -> name
    RDivertWithoutStep(name) -> name
    RLeave(name) -> name
    RUnload(name) -> name
  }
}

fn event_target(state: State, event: Event) -> InstanceName {
  case event {
    Insert(name, _) -> name
    InsertAnonymous(_) -> instance_name.generated(state.next_generated)
    Retire(name) -> name
    Remove(name) -> name
  }
}

fn acted_on_name(state: State, move: Move) -> InstanceName {
  case move {
    ByRule(rule) -> rule_target(state, rule)
    ByEvent(event, _) -> event_target(state, event)
  }
}

fn has_reject(actions: List(Action)) -> Bool {
  case actions {
    [] -> False
    [Reject(_), ..] -> True
    [_, ..rest] -> has_reject(rest)
  }
}

fn first_reject(actions: List(Action)) -> Option(kernel_error.KernelError) {
  case actions {
    [] -> None
    [Reject(error), ..] -> Some(error)
    [_, ..rest] -> first_reject(rest)
  }
}

fn describe_error(error: kernel_error.KernelError) -> String {
  case error {
    kernel_error.DuplicateName(name) ->
      "DuplicateName(" <> instance_name.to_string(name) <> ")"
    kernel_error.DuplicateKeyInComponent(key) ->
      "DuplicateKeyInComponent(" <> service_key.to_string(key) <> ")"
    kernel_error.DuplicateProvider(key, name) ->
      "DuplicateProvider("
      <> service_key.to_string(key)
      <> ","
      <> instance_name.to_string(name)
      <> ")"
    kernel_error.UnknownInstance(unknown) ->
      "UnknownInstance(" <> instance_name.to_string(unknown.name) <> ")"
    kernel_error.NotRetired(name) ->
      "NotRetired(" <> instance_name.to_string(name) <> ")"
    kernel_error.NotInactive(name) ->
      "NotInactive(" <> instance_name.to_string(name) <> ")"
    kernel_error.BindingsNotEmpty(name) ->
      "BindingsNotEmpty(" <> instance_name.to_string(name) <> ")"
    kernel_error.RemovingWithChildren(name) ->
      "RemovingWithChildren(" <> instance_name.to_string(name) <> ")"
    kernel_error.NotReloading(name) ->
      "NotReloading(" <> instance_name.to_string(name) <> ")"
    kernel_error.UndeclaredKey(name, UndeclaredKey(key)) ->
      "UndeclaredKey("
      <> instance_name.to_string(name)
      <> ","
      <> service_key.to_string(key)
      <> ")"
    kernel_error.UndeclaredUndoKey(name, key) ->
      "UndeclaredUndoKey("
      <> instance_name.to_string(name)
      <> ","
      <> service_key.to_string(key)
      <> ")"
    kernel_error.StepLimitExceeded -> "StepLimitExceeded"
    kernel_error.NotActive(name) ->
      "NotActive(" <> instance_name.to_string(name) <> ")"
    kernel_error.NotUnloading(name) ->
      "NotUnloading(" <> instance_name.to_string(name) <> ")"
    kernel_error.TargetUnavailable(name) ->
      "TargetUnavailable(" <> instance_name.to_string(name) <> ")"
    kernel_error.TargetDrifted(name) ->
      "TargetDrifted(" <> instance_name.to_string(name) <> ")"
    kernel_error.TargetUnchanged(name) ->
      "TargetUnchanged(" <> instance_name.to_string(name) <> ")"
    kernel_error.Failed(name) ->
      "Failed(" <> instance_name.to_string(name) <> ")"
    kernel_error.ReliedOn(name) ->
      "ReliedOn(" <> instance_name.to_string(name) <> ")"
  }
}

fn is_lifecycle_rule(rule: Rule) -> Bool {
  case rule {
    RLeave(_) -> True
    RUnload(_) -> True
    RBegin(_) -> True
    RAdvance(_, _, _, _) -> True
    RFail(_, _) -> True
    RFinish(_) -> True
    RDivert(_, _) -> True
    RDivertWithoutStep(_) -> True
    RInsert(_, _) -> False
    RInsertAnonymous(_) -> False
    RRetire(_) -> False
    RRemove(_) -> False
  }
}

fn assert_move_accepted(move: Move, actions: List(Action)) -> Nil {
  case first_reject(actions) {
    None -> Nil
    Some(error) ->
      case move {
        ByRule(rule) ->
          case is_lifecycle_rule(rule) {
            True ->
              panic as {
                "driver decision table disagrees with the kernel: move="
                <> describe_move(move)
                <> " error="
                <> describe_error(error)
              }
            False ->
              panic as {
                "orchestration move rejected: move="
                <> describe_move(move)
                <> " error="
                <> describe_error(error)
              }
          }
        ByEvent(_, _) ->
          panic as {
            "orchestration event rejected: move="
            <> describe_move(move)
            <> " error="
            <> describe_error(error)
          }
      }
  }
}

fn apply_and_record(run: Run, move: Move) -> #(Run, List(Action)) {
  let step = next_step_number(run)
  let pending_unload = unload_snapshot(run.state, move, step)
  let target = acted_on_name(run.state, move)
  let #(next_state, actions, next_ctx) = step_checked(run.state, move, run.ctx)
  let rejected = has_reject(actions)
  let next_tables = list.append(run.tables, [#(step, tables_of(next_state))])
  let next_unloads = case pending_unload, rejected {
    Some(record), False -> list.append(run.unloads, [record])
    _, _ -> run.unloads
  }
  let next_acted = case rejected {
    True -> run.acted_on
    False -> list.append(run.acted_on, [#(step, target)])
  }
  #(
    Run(
      ..run,
      state: next_state,
      ctx: next_ctx,
      tables: next_tables,
      unloads: next_unloads,
      acted_on: next_acted,
    ),
    actions,
  )
}

pub fn run_apply(run: Run, move: Move) -> Run {
  let #(next_run, actions) = apply_and_record(run, move)
  assert_move_accepted(move, actions)
  next_run
}

pub fn run_lifecycle_steps(run: Run, count: Int) -> Run {
  case count <= 0 {
    True -> run
    False ->
      case derivation.is_settled(run.state) {
        True -> run
        False ->
          case next_lifecycle_move(run) {
            None -> run
            Some(move) -> run_lifecycle_steps(run_apply(run, move), count - 1)
          }
      }
  }
}

fn settle_limit(run: Run) -> Int {
  fuel_for(dict.size(run.state.instances), run.max_script_len)
}

fn settle_loop(run: Run, remaining: Int) -> Run {
  case derivation.is_settled(run.state) {
    True -> run
    False ->
      case remaining <= 0 {
        True ->
          panic as "driver.settle exceeded step limit while state is not settled"
        False ->
          case next_lifecycle_move(run) {
            None ->
              panic as "driver.settle: state not settled but no lifecycle rule applies"
            Some(move) -> settle_loop(run_apply(run, move), remaining - 1)
          }
      }
  }
}

pub fn settle(run: Run) -> Run {
  settle_loop(run, settle_limit(run))
}
