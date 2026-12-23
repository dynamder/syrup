import cane/kernel/env.{type Env}
import cane/model/identity.{
  type InstanceId, id_name, id_namespace, name_to_string, namespace_to_string,
}
import cane/model/values.{contains_key}
import gleam/list
import gleam/string

fn id_key(id: InstanceId) -> String {
  namespace_to_string(id_namespace(id)) <> "/" <> name_to_string(id_name(id))
}

fn entry_provides(
  entries: List(#(InstanceId, env.Entry)),
  id: InstanceId,
) -> List(identity.ServiceKey) {
  case list.find(entries, fn(entry) { entry.0 == id }) {
    Ok(entry) -> env.entry_data(entry.1).provides
    Error(Nil) -> []
  }
}

fn entry_deps(
  entries: List(#(InstanceId, env.Entry)),
  id: InstanceId,
) -> List(identity.ServiceKey) {
  case list.find(entries, fn(entry) { entry.0 == id }) {
    Ok(entry) -> env.entry_data(entry.1).deps
    Error(Nil) -> []
  }
}

fn connected(
  entries: List(#(InstanceId, env.Entry)),
  left: InstanceId,
  right: InstanceId,
) -> Bool {
  case left == right || id_namespace(left) != id_namespace(right) {
    True -> False
    False -> {
      let left_deps = entry_deps(entries, left)
      let left_provides = entry_provides(entries, left)
      let right_deps = entry_deps(entries, right)
      let right_provides = entry_provides(entries, right)
      list.any(left_deps, fn(key) { contains_key(right_provides, key) })
      || list.any(right_deps, fn(key) { contains_key(left_provides, key) })
    }
  }
}

fn neighbors(
  entries: List(#(InstanceId, env.Entry)),
  current: InstanceId,
) -> List(InstanceId) {
  entries
  |> list.filter_map(fn(entry) {
    case connected(entries, current, entry.0) {
      True -> Ok(entry.0)
      False -> Error(Nil)
    }
  })
}

fn explore(
  entries: List(#(InstanceId, env.Entry)),
  frontier: List(InstanceId),
  seen: List(InstanceId),
) -> List(InstanceId) {
  case frontier {
    [] -> seen
    [current, ..rest] ->
      case list.contains(seen, current) {
        True -> explore(entries, rest, seen)
        False -> {
          let next = neighbors(entries, current)
          explore(entries, list.append(rest, next), [current, ..seen])
        }
      }
  }
}

pub fn component(env_state: Env, id: InstanceId) -> List(InstanceId) {
  let entries = env.all_entries(env_state)
  explore(entries, [id], [])
  |> list.sort(fn(left, right) { string.compare(id_key(left), id_key(right)) })
}
