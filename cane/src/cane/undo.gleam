import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}

/// h（Def 17 p15）：本步的撤回见证，也是 accumulator 栈的元素。
/// 用 `derivation.apply_undo` 按构造子撤销一步写入。
pub type Undo {
  /// σ ∖ k：撤回一次键写入。
  Withdraw(ServiceKey)
  /// σ[k ↦ v]：恢复键的旧值。
  Restore(ServiceKey, ServiceValue)
  /// 外壳自定义撤回；对 M0 的表恒等。
  Custom(String)
}

/// 本撤回会写到的键（`Withdraw` 删除即写缺席，`Restore` 写值；`Custom` 对表恒等、无键）。
pub fn written_keys(undo: Undo) -> List(ServiceKey) {
  case undo {
    Withdraw(key) -> [key]
    Restore(key, _) -> [key]
    Custom(_) -> []
  }
}
