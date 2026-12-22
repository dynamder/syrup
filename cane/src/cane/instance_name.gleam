import gleam/int
import gleam/string

/// 实例名字（论文名字集 𝔑；注册表 F_γ 的键，不是 Instance 的字段）。
/// 只能经 `new`（用户输入）或 `generated`（内核匿名）构造。
pub opaque type InstanceName {
  InstanceName(String)
}

/// 用户提供的名字不合法：空串，或以保留前缀 `$` 开头。
pub type InvalidName {
  InvalidName(raw: String)
}

/// 校验并构造用户可见名字。`$` 前缀保留给 `generated`，用于区分内核匿名实例；
/// 空串也被拒收。
pub fn new(raw: String) -> Result(InstanceName, InvalidName) {
  case raw == "" || string.starts_with(raw, "$") {
    True -> Error(InvalidName(raw: raw))
    False -> Ok(InstanceName(raw))
  }
}

/// 由 `State.next_generated` 生成匿名实例名字（`"$" <> index`）。仅内核应调用；
/// 生成的名字必带 `$` 前缀，与 `new` 接受的名字不可能重合。
pub fn generated(index: Int) -> InstanceName {
  InstanceName("$" <> int.to_string(index))
}

/// 取回原始字符串，用于排序、日志与字典键展示。
pub fn to_string(name: InstanceName) -> String {
  case name {
    InstanceName(raw) -> raw
  }
}
