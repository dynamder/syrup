import cane/action
import cane/context
import cane/derivation
import cane/event.{type Event, Insert, InsertAnonymous, Remove, Retire}
import cane/instance.{type Instance, Active, Inactive, Reloading, Unloading}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/kernel_error
import cane/rules
import cane/state.{type State, lookup}
import cane/table.{type Resolution}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

pub type DivertBranch {
  Land
  Abort
}

fn sorted_names(state: State) -> List(InstanceName) {
  state.instances
  |> dict.keys
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a), instance_name.to_string(b))
  })
}

fn apply_event(
  state: State,
  event: Event,
) -> Result(State, kernel_error.KernelError) {
  case event {
    Insert(name, component) -> rules.insert(state, name, component)
    InsertAnonymous(component) ->
      case rules.insert_anonymous(state, component) {
        Ok(#(new_state, _name)) -> Ok(new_state)
        Error(err) -> Error(err)
      }
    Retire(name) -> rules.retire(state, name)
    Remove(name) -> rules.remove(state, name)
  }
}

fn target_matches(expected: Option(Resolution), omega: Resolution) -> Bool {
  case expected {
    Some(target) -> derivation.same_resolution(target, omega)
    None -> False
  }
}

fn target_is_omega(
  state: State,
  name: InstanceName,
  omega: Resolution,
) -> Result(Bool, kernel_error.KernelError) {
  case derivation.expected_resolution(state, name) {
    Error(err) -> Error(kernel_error.UnknownInstance(err))
    Ok(None) -> Ok(False)
    Ok(Some(target)) -> Ok(derivation.same_resolution(target, omega))
  }
}

fn apply_names(
  names: List(InstanceName),
  state: State,
  actions: List(action.Action),
  apply_one: fn(State, InstanceName) ->
    Result(#(State, List(action.Action)), kernel_error.KernelError),
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  case names {
    [] -> Ok(#(state, actions))
    [name, ..rest] ->
      case apply_one(state, name) {
        Error(err) -> Error(err)
        Ok(#(next_state, new_actions)) ->
          apply_names(
            rest,
            next_state,
            list.append(actions, new_actions),
            apply_one,
          )
      }
  }
}

fn leave_phase(
  state: State,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  let names = sorted_names(state)
  apply_names(names, state, [], fn(current, name) {
    case lookup(current, name) {
      Error(_) -> Ok(#(current, []))
      Ok(inst) ->
        case inst.state {
          Active(_, omega) ->
            case target_is_omega(current, name, omega) {
              Error(err) -> Error(err)
              Ok(True) -> Ok(#(current, []))
              Ok(False) -> rules.leave(current, name)
            }
          _ -> Ok(#(current, []))
        }
    }
  })
}

fn unload_phase(
  state: State,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  let names = sorted_names(state)
  apply_names(names, state, [], fn(current, name) {
    case lookup(current, name) {
      Error(_) -> Ok(#(current, []))
      Ok(inst) ->
        case inst.state {
          Unloading(_, _) ->
            case derivation.is_relied_on(current, name) {
              True -> Ok(#(current, []))
              False -> rules.unload(current, name)
            }
          _ -> Ok(#(current, []))
        }
    }
  })
}

fn begin_phase(
  state: State,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  let names = sorted_names(state)
  apply_names(names, state, [], fn(current, name) {
    case lookup(current, name) {
      Error(_) -> Ok(#(current, []))
      Ok(inst) ->
        case inst.state {
          Inactive ->
            case inst.outcome {
              Some(_) -> Ok(#(current, []))
              None ->
                case derivation.expected_resolution(current, name) {
                  Error(err) -> Error(kernel_error.UnknownInstance(err))
                  Ok(None) -> Ok(#(current, []))
                  Ok(Some(_)) ->
                    case rules.begin(current, name) {
                      Ok(next_state) -> Ok(#(next_state, []))
                      Error(err) -> Error(err)
                    }
                }
            }
          _ -> Ok(#(current, []))
        }
    }
  })
}

fn reloading_names(state: State) -> List(InstanceName) {
  sorted_names(state)
  |> list.filter(fn(name) {
    case lookup(state, name) {
      Ok(inst) ->
        case inst.state {
          Reloading(_, _, _) -> True
          _ -> False
        }
      Error(_) -> False
    }
  })
}

fn probe_equal_target(
  state: State,
  name: InstanceName,
  inst: Instance,
  remaining: Iterator,
  omega: Resolution,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  let ctx = context.new(name, inst.bindings, omega)
  case iterator.next(remaining, ctx) {
    None ->
      case rules.finish(state, name) {
        Ok(#(next_state, actions)) -> Ok(#(next_state, actions))
        Error(err) -> Error(err)
      }
    Some(Yield(update, undo, next)) ->
      rules.advance(state, name, update, undo, next)
    Some(Raise(reason)) ->
      case rules.fail(state, name, reason) {
        Ok(next_state) -> Ok(#(next_state, []))
        Error(err) -> Error(err)
      }
  }
}

fn probe_diverted_target(
  state: State,
  name: InstanceName,
  inst: Instance,
  remaining: Iterator,
  omega: Resolution,
  branch: DivertBranch,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  case branch {
    Abort ->
      case rules.divert_without_step(state, name) {
        Ok(next_state) -> Ok(#(next_state, []))
        Error(err) -> Error(err)
      }
    Land -> {
      let ctx = context.new(name, inst.bindings, omega)
      case iterator.next(remaining, ctx) {
        Some(Yield(update, undo, _next)) ->
          case rules.divert(state, name, Some(#(update, undo))) {
            Ok(next_state) -> Ok(#(next_state, []))
            Error(err) -> Error(err)
          }
        None ->
          case rules.divert(state, name, None) {
            Ok(next_state) -> Ok(#(next_state, []))
            Error(err) -> Error(err)
          }
        Some(Raise(reason)) ->
          case rules.fail(state, name, reason) {
            Ok(next_state) -> Ok(#(next_state, []))
            Error(err) -> Error(err)
          }
      }
    }
  }
}

fn probe_one(
  state: State,
  name: InstanceName,
  branch: DivertBranch,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  case lookup(state, name) {
    Error(_) -> Ok(#(state, []))
    Ok(inst) ->
      case inst.state {
        Reloading(remaining, _, omega) ->
          case derivation.expected_resolution(state, name) {
            Error(err) -> Error(kernel_error.UnknownInstance(err))
            Ok(expected) ->
              case target_matches(expected, omega) {
                True -> probe_equal_target(state, name, inst, remaining, omega)
                False ->
                  probe_diverted_target(
                    state,
                    name,
                    inst,
                    remaining,
                    omega,
                    branch,
                  )
              }
          }
        _ -> Ok(#(state, []))
      }
  }
}

fn probe_phase(
  state: State,
  branch: DivertBranch,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  let names = reloading_names(state)
  apply_names(names, state, [], fn(current, name) {
    probe_one(current, name, branch)
  })
}

fn run_round(
  state: State,
  branch: DivertBranch,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  case leave_phase(state) {
    Error(err) -> Error(err)
    Ok(#(after_leave, leave_actions)) ->
      case unload_phase(after_leave) {
        Error(err) -> Error(err)
        Ok(#(after_unload, unload_actions)) ->
          case begin_phase(after_unload) {
            Error(err) -> Error(err)
            Ok(#(after_begin, begin_actions)) ->
              case probe_phase(after_begin, branch) {
                Error(err) -> Error(err)
                Ok(#(after_probe, probe_actions)) ->
                  Ok(#(
                    after_probe,
                    list.append(
                      list.append(leave_actions, unload_actions),
                      list.append(begin_actions, probe_actions),
                    ),
                  ))
              }
          }
      }
  }
}

fn settle_loop(
  state: State,
  branch: DivertBranch,
  fuel: Int,
  rounds: Int,
  actions: List(action.Action),
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  case derivation.is_settled(state) {
    True -> Ok(#(state, actions))
    False ->
      case rounds < fuel {
        False -> Error(kernel_error.StepLimitExceeded)
        True ->
          case run_round(state, branch) {
            Error(err) -> Error(err)
            Ok(#(next_state, round_actions)) ->
              settle_loop(
                next_state,
                branch,
                fuel,
                rounds + 1,
                list.append(actions, round_actions),
              )
          }
      }
  }
}

fn stabilize_checked(
  state: State,
  branch: DivertBranch,
  fuel: Int,
) -> Result(#(State, List(action.Action)), kernel_error.KernelError) {
  settle_loop(state, branch, fuel, 0, [])
}

/// 施加一次事件并自驱到静默；事件或稳定化失败时回退到输入 state 并只返回 Reject。
/// `fuel` 单位为轮（一轮 = L-Leave → L-Unload → L-Begin → Reloading 探测各扫一遍），
/// 每轮每个实例至多前进一个生命周期步。内核不检查迭代器闭包长度（论文把
/// `len(e_n) ≤ K` 当作组件假设），因此 fuel 必须由调用方按自己的脚本长度显式给出；
/// 不提供默认值，以免误拒产出次数更多的合法长脚本。
pub fn step_with(
  state: State,
  event: Event,
  branch: DivertBranch,
  fuel: Int,
) -> #(State, List(action.Action)) {
  case apply_event(state, event) {
    Error(err) -> #(state, [action.Reject(err)])
    Ok(after_event) ->
      case stabilize_checked(after_event, branch, fuel) {
        Ok(#(stable_state, actions)) -> #(stable_state, actions)
        Error(err) -> #(state, [action.Reject(err)])
      }
  }
}

/// 默认按 Land 分支施加事件并自驱；`fuel` 语义同 `step_with`（单位为轮）。
pub fn step(
  state: State,
  event: Event,
  fuel: Int,
) -> #(State, List(action.Action)) {
  step_with(state, event, Land, fuel)
}

/// 从给定 state 自驱到静默；`fuel` 单位为轮（语义同 `step_with`）；
/// 失败（如燃料耗尽）时回退到输入 state 并只返回 Reject。
pub fn stabilize(
  state: State,
  branch: DivertBranch,
  fuel: Int,
) -> #(State, List(action.Action)) {
  case stabilize_checked(state, branch, fuel) {
    Ok(#(new_state, actions)) -> #(new_state, actions)
    Error(err) -> #(state, [action.Reject(err)])
  }
}
