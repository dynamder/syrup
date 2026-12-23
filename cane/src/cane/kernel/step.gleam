import cane/kernel/env.{type Env}
import cane/kernel/instance.{
  type Instance, type Loading, active_parts, loading_parts,
}
import cane/kernel/operations
import cane/kernel/query
import cane/model/effect.{
  type IteratorError, ContextMismatch, Instantiate, IteratorNotBound, Raise,
  Yield,
}
import cane/model/identity.{type InstanceName, name_to_string}
import cane/model/protocol.{
  type Error, type Event, Insert, InsertAnonymous, InsertChild, Remove, Retire,
}
import cane/model/values
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type InterruptBranch {
  Land
  Abort
}

fn iterator_error(name: InstanceName, error: IteratorError) -> Error {
  case error {
    IteratorNotBound -> protocol.IteratorNotBound(name)
    ContextMismatch(expected, actual) ->
      protocol.IteratorContextMismatch(expected, actual)
  }
}

fn sorted_names(table: Dict(InstanceName, a)) -> List(InstanceName) {
  table
  |> dict.keys
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left), name_to_string(right))
  })
}

fn apply_event(env: Env, event: Event) -> Result(Env, Error) {
  case event {
    Insert(name, component) -> operations.insert(env, name, component)
    InsertChild(name, parent, component) ->
      operations.insert_child(env, parent, name, component)
    InsertAnonymous(component) ->
      operations.insert_anonymous(env, component)
      |> result.map(fn(inserted) { inserted.0 })
    Retire(name) -> operations.retire(env, name)
    Remove(name) -> operations.remove(env, name)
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
  names: List(InstanceName),
  env: Env,
  apply_one: fn(Env, InstanceName) ->
    Result(#(Env, List(protocol.Action)), Error),
) -> Result(#(Env, List(protocol.Action)), Error) {
  use #(env, actions) <- result.try(
    list.try_fold(names, #(env, []), fn(state, name) {
      let #(current, actions) = state
      use #(next, new_actions) <- result.try(apply_one(current, name))
      Ok(#(next, list.append(actions, new_actions)))
    }),
  )
  Ok(#(env, actions))
}

fn leave_one(
  env: Env,
  name: InstanceName,
) -> Result(#(Env, List(protocol.Action)), Error) {
  case dict.get(env.active, name) {
    Error(Nil) -> Ok(#(env, []))
    Ok(instance) -> {
      let #(_, required) = active_parts(instance)
      use target <- result.try(query.required_providers(env, name))
      case target_is_current(target, required) {
        True -> Ok(#(env, []))
        False -> operations.stop_providing(env, name, instance)
      }
    }
  }
}

fn unload_one(
  env: Env,
  name: InstanceName,
) -> Result(#(Env, List(protocol.Action)), Error) {
  case dict.get(env.unloading, name) {
    Error(Nil) -> Ok(#(env, []))
    Ok(instance) ->
      case query.has_dependents(env, name) {
        True -> Ok(#(env, []))
        False -> operations.finish_unloading(env, name, instance)
      }
  }
}

fn begin_one(
  env: Env,
  name: InstanceName,
) -> Result(#(Env, List(protocol.Action)), Error) {
  case dict.get(env.inactive, name) {
    Error(Nil) -> Ok(#(env, []))
    Ok(instance) -> {
      use target <- result.try(query.required_providers(env, name))
      case instance.data.failure, target {
        Some(_), _ -> Ok(#(env, []))
        None, None -> Ok(#(env, []))
        None, Some(_) -> {
          use next <- result.try(operations.start_loading(env, name, instance))
          Ok(#(next, []))
        }
      }
    }
  }
}

fn probe_equal_target(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  remaining: effect.Iterator,
  required: values.Providers,
) -> Result(#(Env, List(protocol.Action)), Error) {
  use ctx <- result.try(query.context_for(env, name, required))
  use next_step <- result.try(
    effect.next(remaining, ctx)
    |> result.map_error(fn(error) { iterator_error(name, error) }),
  )
  case next_step {
    None -> operations.complete_loading(env, name, instance)
    Some(Yield(delta, undo, next)) -> {
      use next_env <- result.try(operations.apply_step(
        env,
        name,
        instance,
        delta,
        undo,
        next,
      ))
      Ok(#(next_env, []))
    }
    Some(Instantiate(component, next)) -> {
      use next_env <- result.try(operations.apply_instantiate(
        env,
        name,
        instance,
        component,
        next,
      ))
      Ok(#(next_env, []))
    }
    Some(Raise(reason)) -> {
      use next_env <- result.try(operations.fail_loading(
        env,
        name,
        instance,
        reason,
      ))
      Ok(#(next_env, []))
    }
  }
}

fn probe_interrupted_target(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  remaining: effect.Iterator,
  required: values.Providers,
  branch: InterruptBranch,
) -> Result(#(Env, List(protocol.Action)), Error) {
  case branch {
    Abort -> {
      use next_env <- result.try(operations.abort_loading(env, name, instance))
      Ok(#(next_env, []))
    }
    Land -> {
      use ctx <- result.try(query.context_for(env, name, required))
      use next_step <- result.try(
        effect.next(remaining, ctx)
        |> result.map_error(fn(error) { iterator_error(name, error) }),
      )
      case next_step {
        None -> {
          use next_env <- result.try(operations.interrupt_loading(
            env,
            name,
            instance,
            None,
          ))
          Ok(#(next_env, []))
        }
        Some(Yield(delta, undo, _)) -> {
          use next_env <- result.try(operations.interrupt_loading(
            env,
            name,
            instance,
            Some(#(delta, undo)),
          ))
          Ok(#(next_env, []))
        }
        Some(Instantiate(component, _)) -> {
          use next_env <- result.try(operations.interrupt_instantiate(
            env,
            name,
            instance,
            component,
          ))
          Ok(#(next_env, []))
        }
        Some(Raise(reason)) -> {
          use next_env <- result.try(operations.fail_loading(
            env,
            name,
            instance,
            reason,
          ))
          Ok(#(next_env, []))
        }
      }
    }
  }
}

fn probe_one(
  env: Env,
  name: InstanceName,
  branch: InterruptBranch,
) -> Result(#(Env, List(protocol.Action)), Error) {
  case dict.get(env.loading, name) {
    Error(Nil) -> Ok(#(env, []))
    Ok(instance) -> {
      let #(remaining, _, required) = loading_parts(instance)
      use target <- result.try(query.required_providers(env, name))
      case target_is_current(target, required) {
        True -> probe_equal_target(env, name, instance, remaining, required)
        False ->
          probe_interrupted_target(
            env,
            name,
            instance,
            remaining,
            required,
            branch,
          )
      }
    }
  }
}

fn leave_phase(env: Env) -> Result(#(Env, List(protocol.Action)), Error) {
  apply_names(sorted_names(env.active), env, leave_one)
}

fn unload_phase(env: Env) -> Result(#(Env, List(protocol.Action)), Error) {
  apply_names(sorted_names(env.unloading), env, unload_one)
}

fn begin_phase(env: Env) -> Result(#(Env, List(protocol.Action)), Error) {
  apply_names(sorted_names(env.inactive), env, begin_one)
}

fn probe_phase(
  env: Env,
  branch: InterruptBranch,
) -> Result(#(Env, List(protocol.Action)), Error) {
  apply_names(sorted_names(env.loading), env, fn(current, name) {
    probe_one(current, name, branch)
  })
}

fn run_round(
  env: Env,
  branch: InterruptBranch,
) -> Result(#(Env, List(protocol.Action)), Error) {
  use #(after_leave, leave_actions) <- result.try(leave_phase(env))
  use #(after_unload, unload_actions) <- result.try(unload_phase(after_leave))
  use #(after_begin, begin_actions) <- result.try(begin_phase(after_unload))
  use #(after_probe, probe_actions) <- result.try(probe_phase(
    after_begin,
    branch,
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
  rounds: Int,
  actions: List(protocol.Action),
) -> Result(#(Env, List(protocol.Action)), Error) {
  case query.is_settled(env) {
    True -> Ok(#(env, actions))
    False -> {
      use #(next_env, round_actions) <- result.try(case rounds < fuel {
        False -> Error(protocol.StepLimitExceeded)
        True -> run_round(env, branch)
      })
      settle_loop(
        next_env,
        branch,
        fuel,
        rounds + 1,
        list.append(actions, round_actions),
      )
    }
  }
}

pub fn step_with(
  env: Env,
  event: Event,
  branch: InterruptBranch,
  fuel: Int,
) -> #(Env, List(protocol.Action)) {
  case apply_event(env, event) {
    Error(err) -> #(env, [protocol.Reject(err)])
    Ok(after_event) ->
      case settle_loop(after_event, branch, fuel, 0, []) {
        Ok(#(stable_env, actions)) -> #(stable_env, actions)
        Error(err) -> #(env, [protocol.Reject(err)])
      }
  }
}

pub fn step(
  env: Env,
  event: Event,
  fuel: Int,
) -> #(Env, List(protocol.Action)) {
  step_with(env, event, Land, fuel)
}
