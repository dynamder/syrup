import cane/model/changes.{type IterationDelta}
import cane/model/identity.{type InstanceId, type ServiceKey}
import gleam/option.{type Option, None, Some}

/// 一次迭代的结果。
pub type IterationStep {
  /// 本步构造的新状态数据（IterationDelta）、可选的 Custom 补偿与下一步迭代器
  /// （终止传 done()）。
  Yield(delta: IterationDelta, custom: Option(fn() -> Nil), next: Iterator)
  /// 实例化一个子组件（Def 52）：内核按 O-Insert 在新鲜名字上插入，parent 为
  /// 当前实例，并把抽到的身份交给 continuation；实例化子实例的撤销由内核推导为
  /// 对该子实例的退役（RetireInstance）。
  Instantiate(component: Component, next: fn(InstanceId) -> Iterator)
  /// 本步失败并携带原因。
  Raise(reason: String)
}

/// 组件 effect 的迭代器。带 owner 校验：next 只接受 owner 自身。
/// 常见坑：Yield.next 必须重新 owned_by 同一 owner，否则下一步 next 返回 OwnerMismatch。
pub opaque type Iterator {
  Iterator(owner: Option(InstanceId), next: fn() -> Option(IterationStep))
}

/// 由函数构造迭代器；此时尚未绑定 owner，必须先 owned_by 才能 next。
pub fn from_fn(next: fn() -> Option(IterationStep)) -> Iterator {
  Iterator(owner: None, next: next)
}

/// 恒返回 None 的终止迭代器。
pub fn done() -> Iterator {
  Iterator(owner: None, next: fn() { None })
}

/// 给迭代器绑定 owner 身份。
pub fn owned_by(iterator: Iterator, owner: InstanceId) -> Iterator {
  case iterator {
    Iterator(_, next) -> Iterator(owner: Some(owner), next: next)
  }
}

/// 迭代器无法在给定实例上继续时的原因。
pub type IteratorError {
  IteratorNotBound
  OwnerMismatch(expected: InstanceId, actual: InstanceId)
}

/// 用实例身份运行一步；未绑定 owner 或 owner 不匹配时返回错误。
pub fn next(
  iterator: Iterator,
  id: InstanceId,
) -> Result(Option(IterationStep), IteratorError) {
  case iterator {
    Iterator(Some(owner), next) -> run_next(owner, next, id)
    Iterator(None, _) -> Error(IteratorNotBound)
  }
}

fn run_next(
  owner: InstanceId,
  next: fn() -> Option(IterationStep),
  id: InstanceId,
) -> Result(Option(IterationStep), IteratorError) {
  case owner == id {
    True -> Ok(next())
    False -> Error(OwnerMismatch(expected: owner, actual: id))
  }
}

/// 组件声明的依赖、提供的服务键与 effect 迭代器。
pub type Component {
  Component(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
  )
}
