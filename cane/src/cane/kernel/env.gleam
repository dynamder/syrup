import cane/kernel/instance.{
  type Active, type Inactive, type Instance, type InstanceData, type Loading,
  type Unloading, Child, Instance as InstanceCtor,
  InstanceData as InstanceDataCtor, Root,
}
import cane/model/identity.{
  type InstanceId, type InstanceName, type Namespace, generated, global, id_name,
  id_namespace, instance_id, is_global, name_to_string, namespace_to_string,
}
import cane/model/values.{type ServiceTable}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/string

/// 一个命名空间节点的四张相位表与匿名名字计数器。
pub type Node {
  Node(
    inactive: Dict(InstanceName, Instance(Inactive)),
    loading: Dict(InstanceName, Instance(Loading)),
    active: Dict(InstanceName, Instance(Active)),
    unloading: Dict(InstanceName, Instance(Unloading)),
    next_generated: Int,
  )
}

/// 两层树：根是全局命名空间节点，其余命名空间各是一个叶子节点。
pub opaque type Env {
  Env(root: Node, namespaces: Dict(Namespace, Node), next_token: Int)
}

pub type Entry {
  InactiveEntry(Instance(Inactive))
  LoadingEntry(Instance(Loading))
  ActiveEntry(Instance(Active))
  UnloadingEntry(Instance(Unloading))
}

fn empty_node() -> Node {
  Node(
    inactive: dict.new(),
    loading: dict.new(),
    active: dict.new(),
    unloading: dict.new(),
    next_generated: 0,
  )
}

pub fn empty() -> Env {
  Env(root: empty_node(), namespaces: dict.new(), next_token: 0)
}

/// 命名空间节点不存在时返回空节点（惰性创建）；键只在所在节点解析、不向上回退。
pub fn node(env: Env, namespace: Namespace) -> Node {
  case is_global(namespace) {
    True -> env.root
    False ->
      case dict.get(env.namespaces, namespace) {
        Ok(found) -> found
        Error(Nil) -> empty_node()
      }
  }
}

pub fn namespaces(env: Env) -> List(Namespace) {
  let named =
    env.namespaces
    |> dict.keys
    |> list.sort(fn(left, right) {
      string.compare(namespace_to_string(left), namespace_to_string(right))
    })
  [global(), ..named]
}

pub fn entry_data(entry: Entry) -> InstanceData {
  case entry {
    InactiveEntry(instance) -> instance.data
    LoadingEntry(instance) -> instance.data
    ActiveEntry(instance) -> instance.data
    UnloadingEntry(instance) -> instance.data
  }
}

fn compare_ids(left: InstanceId, right: InstanceId) -> order.Order {
  case
    string.compare(
      namespace_to_string(id_namespace(left)),
      namespace_to_string(id_namespace(right)),
    )
  {
    order.Eq ->
      string.compare(
        name_to_string(id_name(left)),
        name_to_string(id_name(right)),
      )
    other -> other
  }
}

fn entries_of(
  namespace: Namespace,
  table: Dict(InstanceName, a),
  wrap: fn(a) -> Entry,
) -> List(#(InstanceId, Entry)) {
  table
  |> dict.to_list
  |> list.sort(fn(left, right) {
    string.compare(name_to_string(left.0), name_to_string(right.0))
  })
  |> list.map(fn(entry) { #(instance_id(namespace, entry.0), wrap(entry.1)) })
}

pub fn entries_in(
  env: Env,
  namespace: Namespace,
) -> List(#(InstanceId, Entry)) {
  let current = node(env, namespace)
  list.append(
    entries_of(namespace, current.inactive, InactiveEntry),
    list.append(
      entries_of(namespace, current.loading, LoadingEntry),
      list.append(
        entries_of(namespace, current.active, ActiveEntry),
        entries_of(namespace, current.unloading, UnloadingEntry),
      ),
    ),
  )
  |> list.sort(fn(left, right) { compare_ids(left.0, right.0) })
}

pub fn all_entries(env: Env) -> List(#(InstanceId, Entry)) {
  namespaces(env)
  |> list.flat_map(fn(namespace) { entries_in(env, namespace) })
}

fn find_inactive(node: Node, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(node.inactive, name) {
    Ok(instance) -> Ok(InactiveEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_loading(node: Node, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(node.loading, name) {
    Ok(instance) -> Ok(LoadingEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_active(node: Node, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(node.active, name) {
    Ok(instance) -> Ok(ActiveEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

fn find_unloading(node: Node, name: InstanceName) -> Result(Entry, Nil) {
  case dict.get(node.unloading, name) {
    Ok(instance) -> Ok(UnloadingEntry(instance))
    Error(Nil) -> Error(Nil)
  }
}

pub fn find(env: Env, id: InstanceId) -> Option(Entry) {
  let current = node(env, id_namespace(id))
  let name = id_name(id)
  case
    list.find_map(
      [
        fn() { find_inactive(current, name) },
        fn() { find_loading(current, name) },
        fn() { find_active(current, name) },
        fn() { find_unloading(current, name) },
      ],
      fn(lookup) { lookup() },
    )
  {
    Ok(entry) -> Some(entry)
    Error(Nil) -> None
  }
}

pub fn has_instance(env: Env, id: InstanceId) -> Bool {
  case find(env, id) {
    Some(_) -> True
    None -> False
  }
}

pub fn has_child(env: Env, parent: InstanceId) -> Bool {
  list.any(all_entries(env), fn(entry) {
    case entry_data(entry.1).parent {
      Child(found) -> found == parent
      Root -> False
    }
  })
}

fn update_node(
  env: Env,
  namespace: Namespace,
  update: fn(Node) -> Node,
) -> Env {
  case is_global(namespace) {
    True -> Env(..env, root: update(env.root))
    False ->
      Env(
        ..env,
        namespaces: dict.insert(
          env.namespaces,
          namespace,
          update(node(env, namespace)),
        ),
      )
  }
}

pub fn put_inactive(
  env: Env,
  id: InstanceId,
  instance: Instance(Inactive),
) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(
      ..current,
      inactive: dict.insert(current.inactive, id_name(id), instance),
    )
  })
}

pub fn put_loading(
  env: Env,
  id: InstanceId,
  instance: Instance(Loading),
) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(
      ..current,
      loading: dict.insert(current.loading, id_name(id), instance),
    )
  })
}

pub fn put_active(env: Env, id: InstanceId, instance: Instance(Active)) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(..current, active: dict.insert(current.active, id_name(id), instance))
  })
}

pub fn put_unloading(
  env: Env,
  id: InstanceId,
  instance: Instance(Unloading),
) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(
      ..current,
      unloading: dict.insert(current.unloading, id_name(id), instance),
    )
  })
}

pub fn remove_inactive(env: Env, id: InstanceId) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(..current, inactive: dict.delete(current.inactive, id_name(id)))
  })
}

pub fn remove_loading(env: Env, id: InstanceId) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(..current, loading: dict.delete(current.loading, id_name(id)))
  })
}

pub fn remove_active(env: Env, id: InstanceId) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(..current, active: dict.delete(current.active, id_name(id)))
  })
}

pub fn remove_unloading(env: Env, id: InstanceId) -> Env {
  update_node(env, id_namespace(id), fn(current) {
    Node(..current, unloading: dict.delete(current.unloading, id_name(id)))
  })
}

fn with_service_table(
  instance: Instance(phase),
  service_table: ServiceTable,
) -> Instance(phase) {
  case instance {
    InstanceCtor(data, phase) ->
      InstanceCtor(
        InstanceDataCtor(..data, service_table: service_table),
        phase,
      )
  }
}

/// 替换指定实例的 ServiceTable，保持其生命周期阶段不变。
pub fn set_service_table(
  env: Env,
  id: InstanceId,
  service_table: ServiceTable,
) -> Result(Env, Nil) {
  case find(env, id) {
    None -> Error(Nil)
    Some(entry) ->
      case entry {
        InactiveEntry(instance) ->
          Ok(put_inactive(env, id, with_service_table(instance, service_table)))
        LoadingEntry(instance) ->
          Ok(put_loading(env, id, with_service_table(instance, service_table)))
        ActiveEntry(instance) ->
          Ok(put_active(env, id, with_service_table(instance, service_table)))
        UnloadingEntry(instance) ->
          Ok(put_unloading(env, id, with_service_table(instance, service_table)))
      }
  }
}

/// 为一次 pending 步分配全局唯一的 resume 令牌。
pub fn allocate_token(env: Env) -> #(Env, Int) {
  let token = env.next_token
  #(Env(..env, next_token: token + 1), token)
}

pub fn next_name(env: Env, namespace: Namespace) -> #(Env, InstanceName) {
  let current = node(env, namespace)
  let name = generated(current.next_generated)
  let updated =
    update_node(env, namespace, fn(entry) {
      Node(..entry, next_generated: entry.next_generated + 1)
    })
  #(updated, name)
}
