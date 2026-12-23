import gleam/int
import gleam/list
import gleam/string

/// 实例名字；用户构造拒绝空串与 `$` 前缀，后者保留给内核匿名实例。
pub opaque type InstanceName {
  InstanceName(String)
}

/// 用户提供的实例名字不合法。
pub type InvalidName {
  InvalidName(raw: String)
}

/// 校验并构造用户可见名字。
pub fn name(raw: String) -> Result(InstanceName, InvalidName) {
  case raw == "" || string.starts_with(raw, "$") {
    True -> Error(InvalidName(raw: raw))
    False -> Ok(InstanceName(raw))
  }
}

/// 生成匿名实例名字（`"$" <> index`）。
pub fn generated(index: Int) -> InstanceName {
  InstanceName("$" <> int.to_string(index))
}

/// 取回实例名字的原始字符串。
pub fn name_to_string(name: InstanceName) -> String {
  case name {
    InstanceName(raw) -> raw
  }
}

/// 是否为内核生成的匿名名字（`$` 前缀）。
pub fn is_generated(name: InstanceName) -> Bool {
  string.starts_with(name_to_string(name), "$")
}

/// 命名空间；`global()` 是 Env 根节点，其余为叶子节点。
pub opaque type Namespace {
  Global
  Named(String)
}

/// 用户提供的命名空间名不合法。
pub type InvalidNamespace {
  InvalidNamespace(raw: String)
}

/// 全局命名空间（Env 根节点）。
pub fn global() -> Namespace {
  Global
}

/// 校验并构造命名空间。
pub fn namespace(raw: String) -> Result(Namespace, InvalidNamespace) {
  case raw == "" || string.starts_with(raw, "$") {
    True -> Error(InvalidNamespace(raw: raw))
    False -> Ok(Named(raw))
  }
}

/// 取回命名空间的原始字符串。
pub fn namespace_to_string(namespace: Namespace) -> String {
  case namespace {
    Global -> "$global"
    Named(raw) -> raw
  }
}

/// 命名空间是否为全局根节点。
pub fn is_global(namespace: Namespace) -> Bool {
  case namespace {
    Global -> True
    Named(_) -> False
  }
}

/// 实例身份 = 命名空间 + 名字；名字只在命名空间内唯一。
pub opaque type InstanceId {
  InstanceId(namespace: Namespace, name: InstanceName)
}

/// 构造实例身份。
pub fn instance_id(namespace: Namespace, name: InstanceName) -> InstanceId {
  InstanceId(namespace: namespace, name: name)
}

/// 取回实例身份的命名空间。
pub fn id_namespace(id: InstanceId) -> Namespace {
  case id {
    InstanceId(namespace, _) -> namespace
  }
}

/// 取回实例身份的名字。
pub fn id_name(id: InstanceId) -> InstanceName {
  case id {
    InstanceId(_, name) -> name
  }
}

/// 服务键（`package/key`），只能经 `key` 构造。
pub opaque type ServiceKey {
  ServiceKey(String)
}

/// 原始字符串不是合法服务键。
pub type InvalidKey {
  InvalidKey(raw: String)
}

fn valid_segment(segment: String) -> Bool {
  let non_empty = segment != ""
  let no_whitespace =
    string.to_graphemes(segment)
    |> list.all(fn(grapheme) { string.trim(grapheme) == grapheme })
  non_empty && no_whitespace
}

/// 校验 `package/key`：按第一个 `/` 切分，两侧非空且不含空白。
pub fn key(raw: String) -> Result(ServiceKey, InvalidKey) {
  case string.split_once(raw, on: "/") {
    Ok(#(package, key)) ->
      case valid_segment(package) && valid_segment(key) {
        True -> Ok(ServiceKey(raw))
        False -> Error(InvalidKey(raw: raw))
      }
    Error(Nil) -> Error(InvalidKey(raw: raw))
  }
}

/// 取回服务键的原始字符串。
pub fn key_to_string(key: ServiceKey) -> String {
  case key {
    ServiceKey(raw) -> raw
  }
}
