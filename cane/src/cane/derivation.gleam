import cane/bindings
import cane/context.{type Context}
import cane/instance.{
  type Instance, type Lifecycle, Active, Inactive, Reloading, Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import cane/state.{type State, type UnknownInstance, lookup}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

fn sorted_instances(state: State) -> List(#(InstanceName, Instance)) {
  state.instances
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
  })
}

/// σ_γ（式 46 p33）：只并 Active 实例的 σ_n；每次派生、不缓存。
/// 键冲突只可能出现在非良构状态（Def 63(2) 要求各实例 provides 两两不交），
/// 此时结果仍确定（按名字升序合并）。
pub fn visible_bindings(state: State) -> Table {
  list.fold(sorted_instances(state), dict.new(), fn(acc, entry) {
    let instance = entry.1
    case instance.state {
      Active(_, _) -> dict.merge(acc, bindings.table(instance.bindings))
      _ -> acc
    }
  })
}

/// 在 Active 实例中按名字升序找持有 key 的提供者（Def 63(2) 保证唯一）。
pub fn provider_of(state: State, key: ServiceKey) -> Option(InstanceName) {
  case
    list.find(sorted_instances(state), fn(entry) {
      let instance = entry.1
      case instance.state {
        Active(_, _) -> dict.has_key(bindings.table(instance.bindings), key)
        _ -> False
      }
    })
  {
    Ok(entry) -> Some(entry.0)
    Error(Nil) -> None
  }
}

/// γ ⊧ d（p33）：每个声明键都在 σ_γ 中（σ_γ 只并 Active 实例）。
pub fn deps_satisfied(state: State, deps: List(ServiceKey)) -> Bool {
  let sigma = visible_bindings(state)
  list.all(deps, fn(key) { dict.has_key(sigma, key) })
}

fn expected_resolution_of(
  state: State,
  instance: Instance,
) -> Option(Resolution) {
  case instance.retired || !deps_satisfied(state, instance.deps) {
    True -> None
    False ->
      Some(
        list.fold(instance.deps, dict.new(), fn(acc, key) {
          case provider_of(state, key) {
            Some(provider) -> dict.insert(acc, key, provider)
            None -> acc
          }
        }),
      )
  }
}

/// target_n（Def 53 式 48 p35）：retired 或 ¬(γ ⊧ d) → None (⊥)；
/// 否则 Some(ω)，其中 ω 把每个依赖键映射到当前提供者名字。
/// 未知名字返回 `Error(UnknownInstance)`，不存在静默 None 路径。
pub fn expected_resolution(
  state: State,
  name: InstanceName,
) -> Result(Option(Resolution), UnknownInstance) {
  case lookup(state, name) {
    Ok(instance) -> Ok(expected_resolution_of(state, instance))
    Error(error) -> Error(error)
  }
}

/// installed_n（式 44 p32）：θ ≠ Inactive（含 Reloading/Active/Unloading）。
pub fn is_installed(instance: Instance) -> Bool {
  case instance.state {
    Inactive -> False
    _ -> True
  }
}

fn resolution_of(lifecycle: Lifecycle) -> Option(Resolution) {
  case lifecycle {
    Reloading(_, _, resolution) -> Some(resolution)
    Active(_, resolution) -> Some(resolution)
    Unloading(_, resolution) -> Some(resolution)
    Inactive -> None
  }
}

/// relied_n（Def 54 式 50 p36）：存在 m ≠ name、installed_m、k ∈ d_m 且 ω_m(k)=name。
/// Def 54 的量词不要求 n ∈ dom(F_γ)，且 Def 63(3) 保证 installed 实例的 ω 值域在 dom 内，
/// 所以良构状态下未知名字必为 False——这是数学结论，不是逃生口。
pub fn is_relied_on(state: State, name: InstanceName) -> Bool {
  list.any(sorted_instances(state), fn(entry) {
    let other_name = entry.0
    let other = entry.1
    case other_name != name && is_installed(other) {
      False -> False
      True ->
        case resolution_of(other.state) {
          None -> False
          Some(resolution) ->
            list.any(other.deps, fn(key) {
              case dict.get(resolution, key) {
                Ok(provider) -> provider == name
                Error(Nil) -> False
              }
            })
        }
    }
  })
}

/// 两个解析（ω 与 target）是否逐键相同；论文 L-Iter/L-Finish 前提
/// `target_n(γ)=ω` 与 L-Divert/L-Leave 前提 `target_n(γ)≠ω` 的判定依据。
pub fn same_resolution(a: Resolution, b: Resolution) -> Bool {
  case dict.size(a) == dict.size(b) {
    False -> False
    True ->
      dict.fold(a, True, fn(ok, key, value) {
        case ok {
          False -> False
          True ->
            case dict.get(b, key) {
              Ok(other) -> other == value
              Error(Nil) -> False
            }
        }
      })
  }
}

/// quiet（Def 53 式 49 p35 + §4.4 p56）：先判 θ——Reloading/Unloading 恒为 False
/// （要求每个 fiber 均 settled，θ ∈ {Inactive, Active}）；再判 target。
/// §4.4 p56 的 failed 容忍只放宽 target 判定：outcome=Some(_) 时 Inactive/Active
/// 均视为满足，但不放宽 settled 检查（Reloading/Unloading 仍为 False）。
pub fn is_settled(state: State) -> Bool {
  list.all(sorted_instances(state), fn(entry) {
    let instance = entry.1
    case instance.state {
      Reloading(_, _, _) -> False
      Unloading(_, _) -> False
      Inactive ->
        case instance.outcome {
          Some(_) -> True
          None ->
            case expected_resolution_of(state, instance) {
              None -> True
              Some(_) -> False
            }
        }
      Active(_, resolution) ->
        case instance.outcome {
          Some(_) -> True
          None ->
            case expected_resolution_of(state, instance) {
              Some(current) -> same_resolution(current, resolution)
              None -> False
            }
        }
    }
  })
}

/// 应用单条撤回：Withdraw 删除键，Restore 恢复旧值，Custom 对表恒等。
pub fn apply_undo(table: Table, undo: Undo) -> Table {
  case undo {
    Withdraw(key) -> dict.delete(table, key)
    Restore(key, value) -> dict.insert(table, key, value)
    Custom(_) -> table
  }
}

/// g 的 LIFO 应用（p36）：栈头是最新 Undo，从左到右 fold 即栈头先执行。
pub fn apply_undos(table: Table, stack: List(Undo)) -> Table {
  list.fold(stack, table, apply_undo)
}

/// 读依赖值投影 σ_m | d_n（Def 55(2) p38）：键域恰为 `deps`；
/// 对每个 k ∈ deps，经传入的 committed resolution 取提供者 m，再读 m 自己表里的 k。
/// 未解析、提供者不在注册表或提供者表中无 k → 该键缺席（不 panic、不报错）。
/// 重复的 deps 只算一次；纯读，不写状态。
pub fn dep_values(
  state: State,
  deps: List(ServiceKey),
  resolution: Resolution,
) -> Table {
  list.fold(deps, dict.new(), fn(acc, dep_key) {
    case dict.get(resolution, dep_key) {
      Error(Nil) -> acc
      Ok(provider_name) ->
        case lookup(state, provider_name) {
          Error(_) -> acc
          Ok(provider) ->
            case dict.get(bindings.table(provider.bindings), dep_key) {
              Ok(value) -> dict.insert(acc, dep_key, value)
              Error(Nil) -> acc
            }
        }
    }
  })
}

/// 内核/探测唯一的 Context 装配入口：按名字取实例（未知名字返回
/// `Error(UnknownInstance)`，不静默），用其 bindings、deps 与 committed resolution
/// 组装含依赖值投影的 Context。没有 State 的合成场景才用 `context.new`。
pub fn context_for(
  state: State,
  name: InstanceName,
  resolution: Resolution,
) -> Result(Context, UnknownInstance) {
  case lookup(state, name) {
    Error(error) -> Error(error)
    Ok(instance) ->
      Ok(context.new(
        name,
        instance.bindings,
        resolution,
        dep_values(state, instance.deps, resolution),
      ))
  }
}
