/// 迭代器调用计数替代（本轮确立）：纯 Gleam 不使用 erlang Ref 计数器，也不提供
/// iterator_calls。需要断言 Abort 不调用 next / Land 调用一次时，使用哨兵迭代器：
/// - 哨兵 next 返回 Some(Raise("SENTINEL"))：Abort 分支不调用 next，故 step_with(..., Abort, fuel)
///   后不会出现 outcome=Some("SENTINEL")、bindings/accumulator 也不变；若误调用则 fail 置 outcome。
/// - 哨兵 Yield 携带可识别的 update/undo：Land 分支调用一次并应用，该 update 进入 bindings、
///   undo 前插入 accumulator，从而证明调用且应用一次。
/// 观察一律只比较数据字段（StateView/表/accumulator），不得用 == 比较 State 或 Instance。
import cane/action.{
  type Action, ExposeService, Reject, RunUndo, StopComponent, UnexposeService,
}
import cane/component.{type Component}
import cane/equiv
import cane/event.{type Event, Insert, InsertAnonymous, Remove, Retire}
import cane/instance_name.{type InstanceName}
import cane/invariant.{
  type Violation, CommittedNotTotal, CommittedTargetInactive,
  CommittedTargetMissing, ParentMissing, ProvisionOverlap,
}
import cane/iterator.{type Iterator}
import cane/kernel_error.{type KernelError}
import cane/rules
import cane/service_key
import cane/state.{type State}
import cane/step.{type DivertBranch, Abort, Land}
import cane/undo.{type Undo}
import cane/update.{type Update}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string
import support/model.{type ModelCtx, ModelCtx as ModelCtxCtor}

pub type Rule {
  RInsert(InstanceName, Component)
  RInsertAnonymous(Component)
  RRetire(InstanceName)
  RRemove(InstanceName)
  RBegin(InstanceName)
  RAdvance(InstanceName, Update, Undo, Iterator)
  RFail(InstanceName, String)
  RFinish(InstanceName)
  RDivert(InstanceName, Option(#(Update, Undo)))
  RDivertWithoutStep(InstanceName)
  RLeave(InstanceName)
  RUnload(InstanceName)
}

pub type Move {
  ByEvent(Event, DivertBranch)
  ByRule(Rule)
}

/// fuel 单位：轮。取 4 * (instances + 2) * (max_script_len + 4)。
pub fn fuel_for(instances: Int, max_script_len: Int) -> Int {
  4 * { instances + 2 } * { max_script_len + 4 }
}

fn apply_state_result(
  state: State,
  result: Result(State, KernelError),
) -> #(State, List(Action)) {
  case result {
    Ok(next_state) -> #(next_state, [])
    Error(error) -> #(state, [Reject(error)])
  }
}

fn apply_action_result(
  state: State,
  result: Result(#(State, List(Action)), KernelError),
) -> #(State, List(Action)) {
  case result {
    Ok(outcome) -> outcome
    Error(error) -> #(state, [Reject(error)])
  }
}

fn apply_rule(state: State, rule: Rule) -> #(State, List(Action)) {
  case rule {
    RInsert(name, component) ->
      apply_state_result(state, rules.insert(state, name, component))
    RInsertAnonymous(component) ->
      case rules.insert_anonymous(state, component) {
        Ok(#(next_state, _name)) -> #(next_state, [])
        Error(error) -> #(state, [Reject(error)])
      }
    RRetire(name) -> apply_state_result(state, rules.retire(state, name))
    RRemove(name) -> apply_state_result(state, rules.remove(state, name))
    RBegin(name) -> apply_state_result(state, rules.begin(state, name))
    RAdvance(name, recorded_update, undo, next) ->
      apply_action_result(
        state,
        rules.advance(state, name, recorded_update, undo, next),
      )
    RFail(name, reason) ->
      apply_state_result(state, rules.fail(state, name, reason))
    RFinish(name) -> apply_action_result(state, rules.finish(state, name))
    RDivert(name, landed) ->
      apply_state_result(state, rules.divert(state, name, landed))
    RDivertWithoutStep(name) ->
      apply_state_result(state, rules.divert_without_step(state, name))
    RLeave(name) -> apply_action_result(state, rules.leave(state, name))
    RUnload(name) -> apply_action_result(state, rules.unload(state, name))
  }
}

fn run_move(state: State, move: Move, fuel: Int) -> #(State, List(Action)) {
  case move {
    ByEvent(event, branch) -> step.step_with(state, event, branch, fuel)
    ByRule(rule) -> apply_rule(state, rule)
  }
}

fn describe_event(event: Event) -> String {
  case event {
    Insert(name, _) -> "Insert(" <> instance_name.to_string(name) <> ")"
    InsertAnonymous(_) -> "InsertAnonymous"
    Retire(name) -> "Retire(" <> instance_name.to_string(name) <> ")"
    Remove(name) -> "Remove(" <> instance_name.to_string(name) <> ")"
  }
}

fn describe_rule(rule: Rule) -> String {
  case rule {
    RInsert(name, _) -> "insert(" <> instance_name.to_string(name) <> ")"
    RInsertAnonymous(_) -> "insert_anonymous"
    RRetire(name) -> "retire(" <> instance_name.to_string(name) <> ")"
    RRemove(name) -> "remove(" <> instance_name.to_string(name) <> ")"
    RBegin(name) -> "begin(" <> instance_name.to_string(name) <> ")"
    RAdvance(name, _, _, _) ->
      "advance(" <> instance_name.to_string(name) <> ")"
    RFail(name, reason) ->
      "fail(" <> instance_name.to_string(name) <> "," <> reason <> ")"
    RFinish(name) -> "finish(" <> instance_name.to_string(name) <> ")"
    RDivert(name, landed) ->
      case landed {
        Some(_) -> "divert_land(" <> instance_name.to_string(name) <> ")"
        None -> "divert_none(" <> instance_name.to_string(name) <> ")"
      }
    RDivertWithoutStep(name) ->
      "divert_without_step(" <> instance_name.to_string(name) <> ")"
    RLeave(name) -> "leave(" <> instance_name.to_string(name) <> ")"
    RUnload(name) -> "unload(" <> instance_name.to_string(name) <> ")"
  }
}

pub fn describe_move(move: Move) -> String {
  case move {
    ByEvent(event, branch) -> {
      let branch_text = case branch {
        Land -> "Land"
        Abort -> "Abort"
      }
      "ByEvent(" <> describe_event(event) <> "," <> branch_text <> ")"
    }
    ByRule(rule) -> "ByRule(" <> describe_rule(rule) <> ")"
  }
}

fn describe_action_kind(action: Action) -> String {
  case action {
    ExposeService(_, _) -> "ExposeService"
    UnexposeService(_, _) -> "UnexposeService"
    RunUndo(_, _) -> "RunUndo"
    StopComponent(_) -> "StopComponent"
    Reject(_) -> "Reject"
  }
}

fn describe_actions(actions: List(Action)) -> String {
  actions
  |> list.map(describe_action_kind)
  |> string.join(",")
}

fn describe_violation(violation: Violation) -> String {
  case violation {
    ParentMissing(name, parent) ->
      "ParentMissing("
      <> instance_name.to_string(name)
      <> ","
      <> instance_name.to_string(parent)
      <> ")"
    ProvisionOverlap(left, right, key) ->
      "ProvisionOverlap("
      <> instance_name.to_string(left)
      <> ","
      <> instance_name.to_string(right)
      <> ","
      <> service_key.to_string(key)
      <> ")"
    CommittedNotTotal(name, key) ->
      "CommittedNotTotal("
      <> instance_name.to_string(name)
      <> ","
      <> service_key.to_string(key)
      <> ")"
    CommittedTargetMissing(name, key, target) ->
      "CommittedTargetMissing("
      <> instance_name.to_string(name)
      <> ","
      <> service_key.to_string(key)
      <> ","
      <> instance_name.to_string(target)
      <> ")"
    CommittedTargetInactive(name, key, target) ->
      "CommittedTargetInactive("
      <> instance_name.to_string(name)
      <> ","
      <> service_key.to_string(key)
      <> ","
      <> instance_name.to_string(target)
      <> ")"
  }
}

fn describe_violations(violations: List(Violation)) -> String {
  violations
  |> list.map(describe_violation)
  |> string.join(";")
}

fn describe_kernel_error(error: KernelError) -> String {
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
    kernel_error.UnknownInstance(state.UnknownInstance(name: name)) ->
      "UnknownInstance(" <> instance_name.to_string(name) <> ")"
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
    kernel_error.UndeclaredKey(name, update.UndeclaredKey(key: key)) ->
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

fn panic_failure(ctx: ModelCtx, move: Move, detail: String) -> a {
  let move_text = describe_move(move)
  let trace_text =
    list.append(ctx.trace, [move_text])
    |> string.join(" -> ")
  let seed_text = case ctx.seed {
    Some(seed) -> " seed=" <> int.to_string(seed)
    None -> ""
  }
  panic as {
    "step_checked failed: "
    <> detail
    <> " | move="
    <> move_text
    <> " | trace=["
    <> trace_text
    <> "]"
    <> seed_text
  }
}

fn assert_well_formed(
  ctx: ModelCtx,
  move: Move,
  label: String,
  state: State,
) -> Nil {
  case invariant.violations(state) {
    [] -> Nil
    found ->
      panic_failure(
        ctx,
        move,
        label <> " violations=" <> describe_violations(found),
      )
  }
}

fn find_reject(actions: List(Action)) -> Option(KernelError) {
  case actions {
    [] -> None
    [Reject(error), ..] -> Some(error)
    [_, ..rest] -> find_reject(rest)
  }
}

fn is_reject_only(actions: List(Action)) -> Bool {
  case actions {
    [Reject(_)] -> True
    _ -> False
  }
}

pub fn step_checked(
  state: State,
  move: Move,
  ctx: ModelCtx,
) -> #(State, List(Action), ModelCtx) {
  assert_well_formed(ctx, move, "input", state)

  let #(next_state, actions) = run_move(state, move, ctx.fuel)
  assert_well_formed(ctx, move, "output", next_state)

  let #(replay_state, replay_actions) = run_move(state, move, ctx.fuel)
  case
    equiv.states_equiv(next_state, replay_state, ctx.probe, ctx.depth)
    && actions == replay_actions
  {
    False ->
      panic_failure(ctx, move, "non-deterministic result between two runs")
    True -> Nil
  }

  case find_reject(actions) {
    Some(error) ->
      case is_reject_only(actions) {
        False ->
          panic_failure(
            ctx,
            move,
            "Reject must be the only action; actions="
              <> describe_actions(actions)
              <> "; error="
              <> describe_kernel_error(error),
          )
        True ->
          case equiv.state_view(next_state) == equiv.state_view(state) {
            False ->
              panic_failure(
                ctx,
                move,
                "Reject changed state_view; error="
                  <> describe_kernel_error(error),
              )
            True ->
              case error {
                kernel_error.StepLimitExceeded ->
                  panic_failure(
                    ctx,
                    move,
                    "StepLimitExceeded: fuel too small or illegal path; fuel="
                      <> int.to_string(ctx.fuel),
                  )
                _ -> Nil
              }
          }
      }
    None -> Nil
  }

  let next_action_model = case
    model.action_model_check(ctx.action_model, state, next_state, actions)
  {
    Ok(updated) -> updated
    Error(error) ->
      panic_failure(
        ctx,
        move,
        "ActionModel: " <> model.action_model_error_to_string(error),
      )
  }

  let step_number = model.episode_tracker_step(ctx.episodes) + 1
  let approved = case find_reject(actions) {
    None -> True
    Some(_) -> False
  }
  let next_replay = case approved, move {
    True, ByRule(RAdvance(name, recorded_update, _, _)) ->
      model.replay_record(ctx.replay, step_number, name, recorded_update)
    True, ByRule(RDivert(name, Some(#(recorded_update, _)))) ->
      model.replay_record(ctx.replay, step_number, name, recorded_update)
    _, _ -> ctx.replay
  }
  let next_episodes =
    model.episode_tracker_record(ctx.episodes, state, next_state)
  let outcome_text = case approved {
    True -> " => ok(" <> int.to_string(list.length(actions)) <> " actions)"
    False -> " => reject"
  }
  let next_trace = list.append(ctx.trace, [describe_move(move) <> outcome_text])
  let next_ctx =
    ModelCtxCtor(
      ..ctx,
      action_model: next_action_model,
      episodes: next_episodes,
      replay: next_replay,
      trace: next_trace,
    )
  #(next_state, actions, next_ctx)
}
