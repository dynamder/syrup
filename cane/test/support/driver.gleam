import cane/kernel/env.{type Env}
import cane/kernel/step as kernel_step
import cane/model/identity.{type InstanceId}
import cane/model/protocol.{type Action, type Event, RunEffect}
import gleam/dynamic.{type Dynamic}
import gleam/list

/// 测试侧模拟 runtime：执行内核交出的副作用，把结果喂回并继续驱动内核。
pub fn drain(
  env_state: Env,
  actions: List(Action),
  branch: kernel_step.InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  drain_loop(env_state, actions, [], branch, fuel)
}

fn drain_loop(
  env_state: Env,
  pending: List(Action),
  collected: List(Action),
  branch: kernel_step.InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  case pending {
    [] -> #(env_state, list.reverse(collected))
    [RunEffect(id, token, side_effect), ..rest] -> {
      let value = side_effect()
      let #(next_env, new_actions) =
        kernel_step.resume_effect_with(
          env_state,
          id,
          token,
          Ok(value),
          branch,
          fuel,
        )
      drain_loop(
        next_env,
        list.append(new_actions, rest),
        collected,
        branch,
        fuel,
      )
    }
    [action, ..rest] ->
      drain_loop(env_state, rest, [action, ..collected], branch, fuel)
  }
}

pub fn step(env_state: Env, event: Event, fuel: Int) -> #(Env, List(Action)) {
  let #(next_env, actions) = kernel_step.step(env_state, event, fuel)
  drain(next_env, actions, kernel_step.Land, fuel)
}

pub fn step_with(
  env_state: Env,
  event: Event,
  branch: kernel_step.InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  let #(next_env, actions) =
    kernel_step.step_with(env_state, event, branch, fuel)
  drain(next_env, actions, branch, fuel)
}

pub fn resume(
  env_state: Env,
  id: InstanceId,
  token: Int,
  result: Result(Dynamic, String),
  branch: kernel_step.InterruptBranch,
  fuel: Int,
) -> #(Env, List(Action)) {
  let #(next_env, actions) =
    kernel_step.resume_effect_with(env_state, id, token, result, branch, fuel)
  drain(next_env, actions, branch, fuel)
}
