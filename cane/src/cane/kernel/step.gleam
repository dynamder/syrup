import cane/kernel/env.{
  type Env, ActiveEntry, InactiveEntry, LoadingEntry, UnloadingEntry,
}
import cane/kernel/instance.{
  type Instance, type Loading, type PendingStep, active_parts, loading_parts,
  loading_pending, loading_steps,
}
import cane/kernel/operations
import cane/kernel/query
import cane/model/effect.{
  type Iterator, type IteratorError, Instantiate, IteratorNotBound,
  OwnerMismatch, Raise, Yield,
}
import cane/model/identity.{
  type InstanceId, type InstanceName, type Namespace, id_name, id_namespace,
  instance_id, key_to_string, name_to_string, namespace_to_string,
}
import cane/model/protocol.{
  type Action, type Error, type Event, Insert, InsertAnonymous, InsertChild,
  Remove, Retire,
}
import cane/model/values
import gleam/dict.{type Dict}
import gleam/dynamic.{type Dynamic}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type InterruptBranch {
  Land
  Abort
}

type ProbeFailureMode {
  RejectEvent
  FailInstance
}

fn iterator_error(id: InstanceId, error: IteratorError) -> Error {
  case error {
    IteratorNotBound -> protocol.IteratorNotBound(id)
    OwnerMismatch(expected, actual) ->
      protocol.IteratorOwnerMismatch(expected, actual)
  }
}

fn instance_detail(id: InstanceId) -> String {
  namespace_to_string(id_namespace(id)) <> "/" <> name_to_string(id_name(id))
}

fn error_detail(error: Error) -> String {
  case error {
    protocol.DuplicateName(id) -> "duplicate name: " <> instance_detail(id)
    protocol.DuplicateKeyInComponent(key) ->
      "duplicate key in component: " <> key_to_string(key)
    protocol.DuplicateProvider(key, id) ->
      "duplicate provider " <> key_to_string(key) <> ": " <> instance_detail(id)
    protocol.UnknownInstance(id) -> "unknown instance: " <> instance_detail(id)
    protocol.NotRetired(id) -> "not retired: " <> instance_detail(id)
    protocol.NotInactive(id) -> "not inactive: " <> instance_detail(id)
    protocol.ServiceTableNotEmpty(id) ->
      "service table not empty: " <> instance_detail(id)
    protocol.RemovingWithChildren(id) ->
      "removing with children: " <> instance_detail(id)
    protocol.UndeclaredKey(id, _) -> "undeclared key: " <> instance_detail(id)
    protocol.UndeclaredUndoKey(id, key) ->
      "undeclared undo key "
      <> key_to_string(key)
      <> ": "
      <> instance_detail(id)
    protocol.UndeclaredDependencyKey(id, key) ->
      "undeclared dependency key "
      <> key_to_string(key)
      <> ": "
      <> instance_detail(id)
    protocol.DependencyKeyRemoval(id, key) ->
      "dependency key removal "
      <> key_to_string(key)
      <> ": "
      <> instance_detail(id)
    protocol.UnboundDependency(id, key) ->
      "unbound dependency " <> key_to_string(key) <> ": " <> instance_detail(id)
    protocol.ProviderViewNotBound(id) ->
      "provider view not bound: " <> instance_detail(id)
    protocol.SelfDependency(id, key) ->
      "self dependency " <> key_to_string(key) <> ": " <> instance_detail(id)
    protocol.DependencyCycle(id, key) ->
      "dependency cycle " <> key_to_string(key) <> ": " <> instance_detail(id)
    protocol.StepLimitExceeded -> "step limit exceeded"
    protocol.TargetUnavailable(id) ->
      "target unavailable: " <> instance_detail(id)
    protocol.TargetDrifted(id) -> "target drifted: " <> instance_detail(id)
    protocol.TargetUnchanged(id) -> "target unchanged: " <> instance_detail(id)
    protocol.Failed(id) -> "failed: " <> instance_detail(id)
    protocol.ReliedOn(id) -> "relied on: " <> instance_detail(id)
    protocol.IteratorNotBound(id) ->
      "iterator not bound: " <> instance_detail(id)
    protocol.IteratorOwnerMismatch(expected, actual) ->
      "iterator owner mismatch: "
      <> instance_detail(expected)
      <> " vs "
      <> instance_detail(actual)
    protocol.ChildParentNotLoading(id) ->
      "child parent not loading: " <> instance_detail(id)
    protocol.ChildParentNotInStep(id) ->
      "child parent not in step: " <> instance_detail(id)
    protocol.ChildNameNotFresh(id) ->
      "child name not fresh: " <> instance_detail(id)
    protocol.AncestorReinstantiation(id, ancestor) ->
      "ancestor reinstantiation: "
      <> instance_detail(id)
      <> " -> "
      <> instance_detail(ancestor)
    protocol.NotAwaiting(id) -> "not awaiting: " <> instance_detail(id)
    protocol.ReservedName(id) -> "reserved name: " <> instance_detail(id)
    protocol.ResumeTokenMismatch(id, expected, actual) ->
      "resume token mismatch: "
      <> instance_detail(id)
      <> " expected "
      <> int.to_string(expected)
      <> " got "
      <> int.to_string(actual)
    protocol.RollbackFailed(id, cause, rollback) ->
      "rollback failed: "
      <> instance_detail(id)
      <> " after "
      <> cause_detail(cause)
      <> ": "
      <> error_detail(rollback)
  }
}

fn cause_detail(cause: protocol.FailureCause) -> String {
  case cause {
    protocol.FailureError(error) -> error_detail(error)
    protocol.FailureReason(reason) -> reason
  }
}

fn fail_loading_result(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  reason: String,
  cause: protocol.FailureCause,
  rejection: Option(Error),
) -> #(Env, List(Action)) {
  let #(failed_env, actions, rollback_errors) =
    operations.fail_loading(env, id, instance, reason)
  let next_actions = case rollback_errors {
    [] ->
      case rejection {
        Some(error) -> list.append(actions, [protocol.Reject(error)])
        None -> actions
      }
    _ ->
      list.append(
        actions,
        list.map(rollback_errors, fn(error) {
          protocol.Reject(protocol.RollbackFailed(id, cause, error))
        }),
      )
  }
  #(failed_env, next_actions)
}

fn fail_expected(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  error: Error,
) -> #(Env, List(Action)) {
  fail_loading_result(
    env,
    id,
    instance,
    error_detail(error),
    protocol.FailureError(error),
    Some(error),
  )
}

fn sorted_names(table: Dict(InstanceName, a)) -> List(InstanceName) {
  table
  |> dict.keys
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left), name_to_string(right))
  })
}

fn ids_in(namespace: Namespace, names: List(InstanceName)) -> List(InstanceId) {
  list.map(names, fn(name) { instance_id(namespace, name) })
}

fn active_ids(env: Env) -> List(InstanceId) {
  env.namespaces(env)
  |> list.flat_map(fn(namespace) {
    ids_in(namespace, sorted_names(env.node(env, namespace).active))
  })
}

fn loading_ids(env: Env) -> List(InstanceId) {
  env.namespaces(env)
  |> list.flat_map(fn(namespace) {
    ids_in(namespace, sorted_names(env.node(env, namespace).loading))
  })
}

fn unloading_ids(env: Env) -> List(InstanceId) {
  env.namespaces(env)
  |> list.flat_map(fn(namespace) {
    ids_in(namespace, sorted_names(env.node(env, namespace).unloading))
  })
}

fn inactive_ids(env: Env) -> List(InstanceId) {
  env.namespaces(env)
  |> list.flat_map(fn(namespace) {
    ids_in(namespace, sorted_names(env.node(env, namespace).inactive))
  })
}

fn apply_event(env: Env, event: Event) -> Result(Env, Error) {
  case event {
    Insert(id, component) -> operations.insert(env, id, component)
    InsertChild(_, parent, _) -> Error(protocol.ChildParentNotInStep(parent))
    InsertAnonymous(namespace, component) ->
      operations.insert_anonymous(env, namespace, component)
      |> result.map(fn(inserted) { inserted.0 })
    Retire(id) -> operations.retire(env, id)
    Remove(id) -> operations.remove(env, id)
  }
}

fn target_is_current(
  target: Option(values.Providers),
  required: values.Providers,
) -> Bool {
  case target {
    Some(current) -> values.same_providers(current, required)
    None -> False
  }
}

fn apply_names(
  ids: List(InstanceId),
  env: Env,
  apply_one: fn(Env, InstanceId) -> Result(#(Env, List(Action)), Error),
) -> Result(#(Env, List(Action)), Error) {
  use #(env, actions) <- result.try(
    list.try_fold(ids, #(env, []), fn(state, id) {
      let #(current, actions) = state
      use #(next, new_actions) <- result.try(apply_one(current, id))
      Ok(#(next, list.append(actions, new_actions)))
    }),
  )
  Ok(#(env, actions))
}

fn leave_one(env: Env, id: InstanceId) -> Result(#(Env, List(Action)), Error) {
  case env.find(env, id) {
    Some(ActiveEntry(instance)) -> {
      let #(_, required) = active_parts(instance)
      use target <- result.try(query.required_providers(env, id))
      case target_is_current(target, required) {
        True -> Ok(#(env, []))
        False -> operations.stop_providing(env, id, instance)
      }
    }
    _ -> Ok(#(env, []))
  }
}

fn unload_one(env: Env, id: InstanceId) -> Result(#(Env, List(Action)), Error) {
  case env.find(env, id) {
    Some(UnloadingEntry(instance)) ->
      case query.has_dependents(env, id) {
        True -> Ok(#(env, []))
        False -> operations.finish_unloading(env, id, instance)
      }
    _ -> Ok(#(env, []))
  }
}

fn begin_one(env: Env, id: InstanceId) -> Result(#(Env, List(Action)), Error) {
  case env.find(env, id) {
    Some(InactiveEntry(instance)) -> {
      use target <- result.try(query.required_providers(env, id))
      case instance.data.outcome, target {
        Some(_), _ -> Ok(#(env, []))
        None, None -> Ok(#(env, []))
        None, Some(_) -> {
          use next <- result.try(operations.start_loading(env, id, instance))
          Ok(#(next, []))
        }
      }
    }
    _ -> Ok(#(env, []))
  }
}

fn require_fuel(instance: Instance(Loading), fuel: Int) -> Result(Nil, Error) {
  case loading_steps(instance) < fuel {
    True -> Ok(Nil)
    False -> Error(protocol.StepLimitExceeded)
  }
}

fn probe_equal_target(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  remaining: Iterator,
  fuel: Int,
) -> Result(#(Env, List(Action)), Error) {
  let next_step =
    effect.next(remaining, id)
    |> result.map_error(fn(error) { iterator_error(id, error) })
  case next_step {
    Error(err) -> Error(err)
    Ok(None) -> operations.complete_loading(env, id, instance)
    Ok(Some(Raise(reason))) ->
      Ok(fail_loading_result(
        env,
        id,
        instance,
        reason,
        protocol.FailureReason(reason),
        None,
      ))
    Ok(Some(Yield(delta, side_effect, next))) ->
      case require_fuel(instance, fuel) {
        Error(err) -> Ok(fail_expected(env, id, instance, err))
        Ok(Nil) ->
          case
            operations.stage_step(
              env,
              id,
              instance,
              delta,
              side_effect,
              next,
              False,
            )
          {
            Ok(#(next_env, action)) -> Ok(#(next_env, [action]))
            Error(err) -> Error(err)
          }
      }
    Ok(Some(Instantiate(component, next))) ->
      case require_fuel(instance, fuel) {
        Error(err) -> Ok(fail_expected(env, id, instance, err))
        Ok(Nil) ->
          case
            operations.apply_instantiate(env, id, instance, component, next)
          {
            Ok(next_env) -> Ok(#(next_env, []))
            Error(err) -> Error(err)
          }
      }
  }
}

fn probe_interrupted_target(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  remaining: Iterator,
  branch: InterruptBranch,
  fuel: Int,
) -> Result(#(Env, List(Action)), Error) {
  case branch {
    Abort -> {
      use next_env <- result.try(operations.abort_loading(env, id, instance))
      Ok(#(next_env, []))
    }
    Land -> {
      let next_step =
        effect.next(remaining, id)
        |> result.map_error(fn(error) { iterator_error(id, error) })
      case next_step {
        Error(err) -> Ok(fail_expected(env, id, instance, err))
        Ok(None) ->
          case operations.interrupt_loading(env, id, instance, None) {
            Ok(next_env) -> Ok(#(next_env, []))
            Error(err) -> Ok(fail_expected(env, id, instance, err))
          }
        Ok(Some(Raise(reason))) ->
          Ok(fail_loading_result(
            env,
            id,
            instance,
            reason,
            protocol.FailureReason(reason),
            None,
          ))
        Ok(Some(Yield(delta, side_effect, next))) ->
          case require_fuel(instance, fuel) {
            Error(err) -> Ok(fail_expected(env, id, instance, err))
            Ok(Nil) ->
              case
                operations.stage_step(
                  env,
                  id,
                  instance,
                  delta,
                  side_effect,
                  next,
                  True,
                )
              {
                Ok(#(next_env, action)) -> Ok(#(next_env, [action]))
                Error(err) -> Ok(fail_expected(env, id, instance, err))
              }
          }
        Ok(Some(Instantiate(component, _))) ->
          case require_fuel(instance, fuel) {
            Error(err) -> Ok(fail_expected(env, id, instance, err))
            Ok(Nil) ->
              case
                operations.interrupt_instantiate(env, id, instance, component)
              {
                Ok(next_env) -> Ok(#(next_env, []))
                Error(err) -> Ok(fail_expected(env, id, instance, err))
              }
          }
      }
    }
  }
}

fn probe_one(
  env: Env,
  id: InstanceId,
  branch: InterruptBranch,
  fuel: Int,
  mode: ProbeFailureMode,
) -> Result(#(Env, List(Action)), Error) {
  case env.find(env, id) {
    Some(LoadingEntry(instance)) ->
      case loading_pending(instance) {
        Some(_) -> Ok(#(env, []))
        None -> {
          use target <- result.try(query.required_providers(env, id))
          let #(remaining, _, committed) = loading_parts(instance)
          case target_is_current(target, committed) {
            True ->
              case probe_equal_target(env, id, instance, remaining, fuel) {
                Ok(outcome) -> Ok(outcome)
                Error(err) ->
                  case mode {
                    RejectEvent -> Error(err)
                    FailInstance -> Ok(fail_expected(env, id, instance, err))
                  }
              }
            False ->
              probe_interrupted_target(
                env,
                id,
                instance,
                remaining,
                branch,
                fuel,
              )
          }
        }
      }
    _ -> Ok(#(env, []))
  }
}

fn leave_phase(env: Env) -> Result(#(Env, List(Action)), Error) {
  apply_names(active_ids(env), env, leave_one)
}

fn unload_phase(env: Env) -> Result(#(Env, List(Action)), Error) {
  apply_names(unloading_ids(env), env, unload_one)
}

fn begin_phase(env: Env) -> Result(#(Env, List(Action)), Error) {
  apply_names(inactive_ids(env), env, begin_one)
}

fn probe_phase(
  env: Env,
  branch: InterruptBranch,
  fuel: Int,
  mode: ProbeFailureMode,
) -> Result(#(Env, List(Action)), Error) {
  apply_names(loading_ids(env), env, fn(current, id) {
    probe_one(current, id, branch, fuel, mode)
  })
}

fn run_round(
  env: Env,
  branch: InterruptBranch,
  fuel: Int,
  mode: ProbeFailureMode,
) -> Result(#(Env, List(Action)), Error) {
  use #(after_leave, leave_actions) <- result.try(leave_phase(env))
  use #(after_unload, unload_actions) <- result.try(unload_phase(after_leave))
  use #(after_begin, begin_actions) <- result.try(begin_phase(after_unload))
  use #(after_probe, probe_actions) <- result.try(probe_phase(
    after_begin,
    branch,
    fuel,
    mode,
  ))
  Ok(#(
    after_probe,
    list.append(
      list.append(leave_actions, unload_actions),
      list.append(begin_actions, probe_actions),
    ),
  ))
}

fn settle_loop(
  env: Env,
  branch: InterruptBranch,
  fuel: Int,
  actions: List(Action),
  mode: ProbeFailureMode,
) -> Result(#(Env, List(Action)), Error) {
  case query.is_quiescent(env) {
    True -> Ok(#(env, actions))
    False -> {
      use #(next_env, round_actions) <- result.try(run_round(
        env,
        branch,
        fuel,
        mode,
      ))
      settle_loop(
        next_env,
        branch,
        fuel,
        list.append(actions, round_actions),
        mode,
      )
    }
  }
}

fn settle_from(
  env: Env,
  branch: InterruptBranch,
  fuel: Int,
  actions: List(Action),
  mode: ProbeFailureMode,
) -> Result(#(Env, List(Action)), Error) {
  settle_loop(env, branch, fuel, actions, mode)
}

/// fuel 是每实例一次激活允许的迭代步数（Yield / Instantiate）上界；
/// 终止（迭代器耗尽或 Raise）不消耗步数。
pub fn step_with(
  env: Env,
  event: Event,
  branch: InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  case apply_event(env, event) {
    Error(err) -> #(env, [protocol.Reject(err)])
    Ok(after_event) ->
      case settle_from(after_event, branch, fuel, [], RejectEvent) {
        Ok(#(stable_env, actions)) -> #(stable_env, actions)
        Error(err) -> #(env, [protocol.Reject(err)])
      }
  }
}

pub fn step(env: Env, event: Event, fuel: Int) -> #(Env, List(Action)) {
  step_with(env, event, Land, fuel)
}

fn resume_transition(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
  pending: PendingStep,
  value: Dynamic,
  branch: InterruptBranch,
) -> Result(#(Env, List(Action)), Error) {
  let #(_, _, committed) = loading_parts(instance)
  use target <- result.try(query.required_providers(env, id))
  case pending.landing || !target_is_current(target, committed) {
    True -> {
      let chosen = case pending.landing {
        True -> Land
        False -> branch
      }
      case chosen {
        Land ->
          case operations.land_loading(env, id, instance, pending.delta) {
            Ok(landed) -> Ok(#(landed, []))
            Error(err) -> Ok(fail_expected(env, id, instance, err))
          }
        Abort ->
          case operations.discard_loading(env, id, instance) {
            Ok(discarded) -> Ok(#(discarded, []))
            Error(err) -> Ok(fail_expected(env, id, instance, err))
          }
      }
    }
    False -> {
      let next_remaining = pending.next(value)
      case
        operations.apply_step(env, id, instance, pending.delta, next_remaining)
      {
        Ok(applied) -> Ok(#(applied, []))
        Error(err) -> Ok(fail_expected(env, id, instance, err))
      }
    }
  }
}

fn settle_after_failure(
  env: Env,
  actions: List(Action),
  branch: InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  case settle_from(env, branch, fuel, [], FailInstance) {
    Ok(#(stable, settle_actions)) -> #(
      stable,
      list.append(actions, settle_actions),
    )
    Error(err) -> #(env, list.append(actions, [protocol.Reject(err)]))
  }
}

/// runtime 把外部副作用结果（成功值或预期内失败原因）回传内核；
/// 按 target/base 守卫应用、落地或中止这一步，并继续推进至 quiescent。
/// 失败时回滚到本次恢复之前并按预期内失败处理，不留下半应用的 Env。
pub fn resume_effect_with(
  env: Env,
  id: InstanceId,
  token: Int,
  result: Result(Dynamic, String),
  branch: InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  case env.find(env, id) {
    None -> #(env, [protocol.Reject(protocol.UnknownInstance(id))])
    Some(LoadingEntry(instance)) ->
      case loading_pending(instance) {
        None -> #(env, [protocol.Reject(protocol.NotAwaiting(id))])
        Some(pending) ->
          case pending.token == token {
            False -> #(env, [
              protocol.Reject(protocol.ResumeTokenMismatch(
                id,
                pending.token,
                token,
              )),
            ])
            True ->
              case result {
                Error(reason) -> {
                  let #(failed_env, actions) =
                    fail_loading_result(
                      env,
                      id,
                      instance,
                      reason,
                      protocol.FailureReason(reason),
                      None,
                    )
                  settle_after_failure(failed_env, actions, branch, fuel)
                }
                Ok(value) ->
                  case
                    resume_transition(env, id, instance, pending, value, branch)
                  {
                    Error(err) -> {
                      let #(failed_env, actions) =
                        fail_loading_result(
                          env,
                          id,
                          instance,
                          error_detail(err),
                          protocol.FailureError(err),
                          Some(err),
                        )
                      #(failed_env, actions)
                    }
                    Ok(#(next_env, initial_actions)) ->
                      case
                        settle_from(next_env, branch, fuel, [], FailInstance)
                      {
                        Ok(#(stable, settle_actions)) -> #(
                          stable,
                          list.append(initial_actions, settle_actions),
                        )
                        Error(err) -> #(
                          next_env,
                          list.append(initial_actions, [
                            protocol.Reject(err),
                          ]),
                        )
                      }
                  }
              }
          }
      }
    Some(_) -> #(env, [protocol.Reject(protocol.NotAwaiting(id))])
  }
}

pub fn resume_effect(
  env: Env,
  id: InstanceId,
  token: Int,
  result: Result(Dynamic, String),
  fuel: Int,
) -> #(Env, List(Action)) {
  resume_effect_with(env, id, token, result, Land, fuel)
}

pub fn panic_instance(env: Env, id: InstanceId) -> #(Env, List(Action)) {
  case operations.panic_instance(env, id) {
    Ok(#(next_env, actions)) -> #(next_env, actions)
    Error(err) -> #(env, [protocol.Reject(err)])
  }
}
