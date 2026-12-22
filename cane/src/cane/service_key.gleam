import gleam/list
import gleam/string

/// 服务键（`package/key`）。只能经 `new` 构造，保证格式与无空白。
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
pub fn new(raw: String) -> Result(ServiceKey, InvalidKey) {
  case string.split_once(raw, on: "/") {
    Ok(#(package, key)) ->
      case valid_segment(package) && valid_segment(key) {
        True -> Ok(ServiceKey(raw))
        False -> Error(InvalidKey(raw: raw))
      }
    Error(Nil) -> Error(InvalidKey(raw: raw))
  }
}

/// 取回原始字符串，用于排序与展示。
pub fn to_string(key: ServiceKey) -> String {
  case key {
    ServiceKey(raw) -> raw
  }
}
