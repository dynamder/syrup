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
