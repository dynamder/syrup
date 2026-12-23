import cane/bindings
import cane/context.{type Context}
import cane/derivation
import cane/instance.{
  type Instance, type Lifecycle, type Parent, Active, Inactive, Reloading,
  Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/iterator.{type Iterator, type Step, Raise, Yield}
import cane/service_key.{type ServiceKey}
import cane/state.{type State}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo}
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// θ 的纯数据投影（不含 Iterator）。
pub type LifecycleView {
  ViewInactive
  ViewReloading(accumulator: List(Undo), resolution: Resolution)
  ViewActive(accumulator: List(Undo), resolution: Resolution)
  ViewUnloading(accumulator: List(Undo), resolution: Resolution)
}

/// 单个实例的纯数据投影（不含 effect / remaining）。
pub type InstanceView {
  InstanceView(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    parent: Parent,
    bindings: Table,
    bindings_provides: List(ServiceKey),
    retired: Bool,
    outcome: Option(String),
    lifecycle: LifecycleView,
  )
}

/// State 的纯数据投影；可按结构相等比较，不包含任何 Iterator。
pub type StateView {
  StateView(
    instances: List(#(InstanceName, InstanceView)),
    unowned: Table,
    next_generated: Int,
  )
}

/// 观察迭代器一步的函数；默认直接传 `iterator.next`。
pub type Probe =
  fn(Iterator, Context) -> Option(Step)

fn lifecycle_view(lifecycle: Lifecycle) -> LifecycleView {
  case lifecycle {
    Inactive -> ViewInactive
    Reloading(_, accumulator, resolution) ->
      ViewReloading(accumulator, resolution)
    Active(accumulator, resolution) -> ViewActive(accumulator, resolution)
    Unloading(accumulator, resolution) -> ViewUnloading(accumulator, resolution)
  }
}

fn instance_view(instance: Instance) -> InstanceView {
  InstanceView(
    deps: instance.deps,
    provides: instance.provides,
    parent: instance.parent,
    bindings: bindings.table(instance.bindings),
    bindings_provides: bindings.provides(instance.bindings),
    retired: instance.retired,
    outcome: instance.outcome,
    lifecycle: lifecycle_view(instance.state),
  )
}

fn sorted_instance_entries(state: State) -> List(#(InstanceName, Instance)) {
  state.instances
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
  })
}

/// 每次派生、不缓存；instances 按名字升序；不含任何 Iterator。
/// StateView 是纯数据，因此 `state_view(a) == state_view(b)` 是合法的等价比较。
pub fn state_view(state: State) -> StateView {
  StateView(
    instances: list.map(sorted_instance_entries(state), fn(entry) {
      #(entry.0, instance_view(entry.1))
    }),
    unowned: state.unowned,
    next_generated: state.next_generated,
  )
}

fn observation_resolution(lifecycle: Lifecycle) -> Resolution {
  case lifecycle {
    Reloading(_, _, resolution) -> resolution
    Active(_, resolution) -> resolution
    Unloading(_, resolution) -> resolution
    Inactive -> dict.new()
  }
}

fn compare_steps(
  left: Option(Step),
  right: Option(Step),
  name: InstanceName,
  ctx: context.Context,
  probe: Probe,
  depth: Int,
) -> Bool {
  case left, right {
    None, None -> True
    Some(Yield(left_update, left_undo, left_next)),
      Some(Yield(right_update, right_undo, right_next))
    ->
      update.table(left_update) == update.table(right_update)
      && update.provides(left_update) == update.provides(right_update)
      && left_undo == right_undo
      && compare_iterator(left_next, right_next, name, ctx, probe, depth)
    Some(Raise(left_reason)), Some(Raise(right_reason)) ->
      left_reason == right_reason
    _, _ -> False
  }
}

/// 有界观察：depth 是还能探测的步数；depth <= 0 时直接视为相同，不再调用 probe。
/// 每次探测前把迭代器重新绑定到该实例 owner，观察结果不写回任何状态。
fn compare_iterator(
  left: Iterator,
  right: Iterator,
  name: InstanceName,
  ctx: context.Context,
  probe: Probe,
  depth: Int,
) -> Bool {
  case depth <= 0 {
    True -> True
    False -> {
      let left_step = probe(iterator.owned_by(left, name), ctx)
      let right_step = probe(iterator.owned_by(right, name), ctx)
      compare_steps(left_step, right_step, name, ctx, probe, depth - 1)
    }
  }
}

/// 先比较 StateView，再按实例名字升序比较 effect 与 Reloading 的 remaining 的有界观察。
/// depth 是本轮最多观察的步数（每次 Yield 递归减一）；观察纯读，不修改传入状态。
pub fn states_equiv(a: State, b: State, probe: Probe, depth: Int) -> Bool {
  let view_a = state_view(a)
  case view_a == state_view(b) {
    False -> False
    True ->
      list.all(view_a.instances, fn(entry) {
        let name = entry.0
        case dict.get(a.instances, name), dict.get(b.instances, name) {
          Ok(instance_a), Ok(instance_b) ->
            case
              derivation.context_for(
                a,
                name,
                observation_resolution(instance_a.state),
              )
            {
              Error(_) -> False
              Ok(ctx) ->
                case
                  compare_iterator(
                    instance_a.effect,
                    instance_b.effect,
                    name,
                    ctx,
                    probe,
                    depth,
                  )
                {
                  False -> False
                  True ->
                    case instance_a.state, instance_b.state {
                      Reloading(left_remaining, _, _),
                        Reloading(right_remaining, _, _)
                      ->
                        compare_iterator(
                          left_remaining,
                          right_remaining,
                          name,
                          ctx,
                          probe,
                          depth,
                        )
                      _, _ -> True
                    }
                }
            }
          _, _ -> False
        }
      })
  }
}
