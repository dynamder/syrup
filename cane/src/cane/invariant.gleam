import cane/derivation
import cane/instance.{
  type Instance, type Lifecycle, Active, Child, Inactive, Reloading, Root,
  Unloading,
}
import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import cane/state.{type State}
import cane/table.{type Resolution}
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

/// Def 63（p43）良构四条款的违反项；空列表即良构。
pub type Violation {
  /// ① π_n ∉ dom(F_γ) ∪ {root}：n 的父 p 不在注册表。
  ParentMissing(InstanceName, InstanceName)
  /// ② m≠n 且 p_m ∩ p_n ≠ ∅（含 Inactive/retired 条目）。
  ProvisionOverlap(InstanceName, InstanceName, ServiceKey)
  /// ③ installed_n 而 ω_n 在 d_n 上不全定义或含多余键。
  CommittedNotTotal(InstanceName, ServiceKey)
  /// ③ ω_n(k)=m 而 m ∉ dom(F_γ)。
  CommittedTargetMissing(InstanceName, ServiceKey, InstanceName)
  /// ④ ω_n(k)=m 且 m ∈ dom 而 m 未 installed。
  CommittedTargetInactive(InstanceName, ServiceKey, InstanceName)
}

fn sorted_entries(state: State) -> List(#(InstanceName, Instance)) {
  state.instances
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
  })
}

fn sorted_service_keys(keys: List(ServiceKey)) -> List(ServiceKey) {
  list.sort(keys, fn(a, b) {
    string.compare(service_key.to_string(a), service_key.to_string(b))
  })
}

fn contains_key(keys: List(ServiceKey), key: ServiceKey) -> Bool {
  list.any(keys, fn(candidate) { candidate == key })
}

fn resolution_of(lifecycle: Lifecycle) -> Option(Resolution) {
  case lifecycle {
    Reloading(_, _, resolution) -> Some(resolution)
    Active(_, resolution) -> Some(resolution)
    Unloading(_, resolution) -> Some(resolution)
    Inactive -> None
  }
}

fn parent_violations(
  state: State,
  entries: List(#(InstanceName, Instance)),
) -> List(Violation) {
  list.filter_map(entries, fn(entry) {
    case entry.1.parent {
      Root -> Error(Nil)
      Child(parent) ->
        case dict.has_key(state.instances, parent) {
          True -> Error(Nil)
          False -> Ok(ParentMissing(entry.0, parent))
        }
    }
  })
}

fn pairs(items: List(a)) -> List(#(a, a)) {
  case items {
    [] -> []
    [head, ..tail] ->
      list.append(list.map(tail, fn(other) { #(head, other) }), pairs(tail))
  }
}

fn overlap_violations(
  entries: List(#(InstanceName, Instance)),
) -> List(Violation) {
  pairs(entries)
  |> list.flat_map(fn(pair) {
    let #(left_name, left) = pair.0
    let #(right_name, right) = pair.1
    left.provides
    |> list.filter(fn(key) { contains_key(right.provides, key) })
    |> sorted_service_keys
    |> list.map(fn(key) { ProvisionOverlap(left_name, right_name, key) })
  })
}

fn sorted_resolution_entries(
  resolution: Resolution,
) -> List(#(ServiceKey, InstanceName)) {
  resolution
  |> dict.to_list
  |> list.sort(fn(a, b) {
    string.compare(service_key.to_string(a.0), service_key.to_string(b.0))
  })
}

fn committed_violations(
  state: State,
  entries: List(#(InstanceName, Instance)),
) -> List(Violation) {
  list.flat_map(entries, fn(entry) {
    let name = entry.0
    let inst = entry.1
    case
      case derivation.is_installed(inst) {
        False -> None
        True -> resolution_of(inst.state)
      }
    {
      None -> []
      Some(resolution) -> {
        let missing =
          inst.deps
          |> list.filter(fn(key) { !dict.has_key(resolution, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { CommittedNotTotal(name, key) })
        let extra =
          resolution
          |> dict.keys
          |> list.filter(fn(key) { !contains_key(inst.deps, key) })
          |> sorted_service_keys
          |> list.map(fn(key) { CommittedNotTotal(name, key) })
        let target_missing =
          sorted_resolution_entries(resolution)
          |> list.filter_map(fn(kv) {
            let key = kv.0
            let target = kv.1
            case dict.has_key(state.instances, target) {
              True -> Error(Nil)
              False -> Ok(CommittedTargetMissing(name, key, target))
            }
          })
        list.append(list.append(missing, extra), target_missing)
      }
    }
  })
}

fn target_inactive_violations(
  state: State,
  entries: List(#(InstanceName, Instance)),
) -> List(Violation) {
  list.flat_map(entries, fn(entry) {
    let name = entry.0
    let inst = entry.1
    case
      case derivation.is_installed(inst) {
        False -> None
        True -> resolution_of(inst.state)
      }
    {
      None -> []
      Some(resolution) ->
        sorted_resolution_entries(resolution)
        |> list.filter_map(fn(kv) {
          let key = kv.0
          let target = kv.1
          case dict.get(state.instances, target) {
            Error(Nil) -> Error(Nil)
            Ok(target_inst) ->
              case derivation.is_installed(target_inst) {
                True -> Error(Nil)
                False -> Ok(CommittedTargetInactive(name, key, target))
              }
          }
        })
    }
  })
}

/// Def 63（p43）四条款；按实例名字升序遍历，结果确定；[] 表示良构。
pub fn violations(state: State) -> List(Violation) {
  let entries = sorted_entries(state)
  list.append(
    list.append(parent_violations(state, entries), overlap_violations(entries)),
    list.append(
      committed_violations(state, entries),
      target_inactive_violations(state, entries),
    ),
  )
}
