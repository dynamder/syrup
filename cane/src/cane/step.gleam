import cane/action
import cane/env.{type Env}
import cane/error.{type Error}
import cane/event.{type Event, Insert, InsertAnonymous, Remove, Retire}
import cane/instance.{type Instance, active_parts, loading_parts}
import cane/instance_name.{type InstanceName}
import cane/instance_phase.{type Loading}
import cane/iterator.{Raise, Yield}
import cane/operations
import cane/providers
import cane/query
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type DivertBranch {
  Land
  Abort
}

fn sorted_names(table: Dict(InstanceName, a)) -> List(InstanceName) {
  table
  |> dict.keys
  |> list.sort(fn(left, right) {
    string.compare(
      instance_name.to_string(left),
      instance_name.to_string(right),
    )
  })
}

fn apply_event(env: Env, event: Event) -> Result(Env, Error) {
  case event {
    Insert(name, component) -> operations.insert(env, name, component)
    InsertAnonymous(component) ->
      operations.insert_anonymous(env, component)
      |> result.map(fn(inserted) { inserted.0 })
    Retire(name) -> operations.retire(env, name)
    Remove(name) -> operations.remove(env, name)
  }
}

fn target_is_current(
  target: Option(providers.Providers),
  required: providers.Providers,
) -> Bool {
  case target {
    Some(current) -> providers.same(current, required)
    None -> False
  }
}

fn apply_names(
  names: List(InstanceName),
  env: Env,
  apply_one: fn(Env, InstanceName) -> Result(#(Env, List(action.Action)), Error),
) -> Result(#(Env, List(action.Action)), Error) {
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
) -> Result(#(Env, List(action.Action)), Error) {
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
) -> Result(#(Env, List(action.Action)), Error) {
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
) -> Result(#(Env, List(action.Action)), Error) {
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
  remaining: iterator.Iterator,
  required: providers.Providers,
) -> Result(#(Env, List(action.Action)), Error) {
  use ctx <- result.try(query.context_for(env, name, required))
  case iterator.next(remaining, ctx) {
    None -> operations.complete_loading(env, name, instance)
    Some(Yield(update, undo, next)) -> {
      use next_env <- result.try(operations.apply_step(
        env,
        name,
        instance,
        update,
        undo,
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

fn probe_diverted_target(
  env: Env,
  name: InstanceName,
  instance: Instance(Loading),
  remaining: iterator.Iterator,
  required: providers.Providers,
  branch: DivertBranch,
) -> Result(#(Env, List(action.Action)), Error) {
  case branch {
    Abort -> {
      use next_env <- result.try(operations.abort_loading(env, name, instance))
      Ok(#(next_env, []))
    }
    Land -> {
      use ctx <- result.try(query.context_for(env, name, required))
      case iterator.next(remaining, ctx) {
        None -> {
          use next_env <- result.try(operations.interrupt_loading(
            env,
            name,
            instance,
            None,
          ))
          Ok(#(next_env, []))
        }
        Some(Yield(update, undo, _)) -> {
          use next_env <- result.try(operations.interrupt_loading(
            env,
            name,
            instance,
            Some(#(update, undo)),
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
  branch: DivertBranch,
) -> Result(#(Env, List(action.Action)), Error) {
  case dict.get(env.loading, name) {
    Error(Nil) -> Ok(#(env, []))
    Ok(instance) -> {
      let #(remaining, _, required) = loading_parts(instance)
      use target <- result.try(query.required_providers(env, name))
      case target_is_current(target, required) {
        True -> probe_equal_target(env, name, instance, remaining, required)
        False ->
          probe_diverted_target(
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

fn leave_phase(env: Env) -> Result(#(Env, List(action.Action)), Error) {
  apply_names(sorted_names(env.active), env, leave_one)
}

fn unload_phase(env: Env) -> Result(#(Env, List(action.Action)), Error) {
  apply_names(sorted_names(env.unloading), env, unload_one)
}

fn begin_phase(env: Env) -> Result(#(Env, List(action.Action)), Error) {
  apply_names(sorted_names(env.inactive), env, begin_one)
}

fn probe_phase(
  env: Env,
  branch: DivertBranch,
) -> Result(#(Env, List(action.Action)), Error) {
  apply_names(sorted_names(env.loading), env, fn(current, name) {
    probe_one(current, name, branch)
  })
}

fn run_round(
  env: Env,
  branch: DivertBranch,
) -> Result(#(Env, List(action.Action)), Error) {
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
  branch: DivertBranch,
  fuel: Int,
  rounds: Int,
  actions: List(action.Action),
) -> Result(#(Env, List(action.Action)), Error) {
  case query.is_settled(env) {
    True -> Ok(#(env, actions))
    False -> {
      use #(next_env, round_actions) <- result.try(case rounds < fuel {
        False -> Error(error.StepLimitExceeded)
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

fn stabilize_checked(
  env: Env,
  branch: DivertBranch,
  fuel: Int,
) -> Result(#(Env, List(action.Action)), Error) {
  settle_loop(env, branch, fuel, 0, [])
}

pub fn step_with(
  env: Env,
  event: Event,
  branch: DivertBranch,
  fuel: Int,
) -> #(Env, List(action.Action)) {
  case apply_event(env, event) {
    Error(err) -> #(env, [action.Reject(err)])
    Ok(after_event) ->
      case stabilize_checked(after_event, branch, fuel) {
        Ok(#(stable_env, actions)) -> #(stable_env, actions)
        Error(err) -> #(env, [action.Reject(err)])
      }
  }
}

pub fn step(env: Env, event: Event, fuel: Int) -> #(Env, List(action.Action)) {
  step_with(env, event, Land, fuel)
}

pub fn stabilize(
  env: Env,
  branch: DivertBranch,
  fuel: Int,
) -> #(Env, List(action.Action)) {
  case stabilize_checked(env, branch, fuel) {
    Ok(#(new_env, actions)) -> #(new_env, actions)
    Error(err) -> #(env, [action.Reject(err)])
  }
}
