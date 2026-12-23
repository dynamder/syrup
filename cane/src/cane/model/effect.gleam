import cane/model/changes.{type IterationDelta, type Undo}
import cane/model/identity.{type InstanceName, type ServiceKey}
import cane/model/values.{
  type Providers, type ServiceTableView, type ServiceValue,
}
import gleam/option.{type Option, None, Some}

/// 一次迭代的上下文：实例名、当前服务表的只读视图、已解析的依赖提供者，
/// 以及按 committed providers 从提供者服务表读出的依赖值投影。
pub opaque type Context {
  Context(
    name: InstanceName,
    service_table: ServiceTableView,
    providers: Providers,
    dep_values: ServiceTableView,
  )
}

/// 构造一次迭代的上下文。
pub fn new(
  name: InstanceName,
  service_table: ServiceTableView,
  providers: Providers,
  dep_values: ServiceTableView,
) -> Context {
  Context(
    name: name,
    service_table: service_table,
    providers: providers,
    dep_values: dep_values,
  )
}

/// 当前实例名字（同时是 `effect.next` 的 ctx 注入校验依据）。
pub fn name(ctx: Context) -> InstanceName {
  case ctx {
    Context(name, _, _, _) -> name
  }
}

/// 当前实例自身服务表的只读视图。
pub fn service_table(ctx: Context) -> ServiceTableView {
  case ctx {
    Context(_, service_table, _, _) -> service_table
  }
}

/// 依赖值投影的只读视图：键域恰为该实例声明的依赖键；缺席是合法常态。
pub fn dep_values(ctx: Context) -> ServiceTableView {
  case ctx {
    Context(_, _, _, dep_values) -> dep_values
  }
}

/// 单键读取依赖值投影；未声明、未解析或提供者缺席时返回 `None`。
pub fn dep_value(ctx: Context, key: ServiceKey) -> Option(ServiceValue) {
  values.get(dep_values(ctx), key)
}

/// 一次迭代的结果。
pub type IterationStep {
  /// 本步构造的新状态数据（IterationDelta）、撤回见证与下一步迭代器
  /// （终止传 `done()`）。
  Yield(delta: IterationDelta, undo: Undo, next: Iterator)
  /// 实例化一个子组件（Def 52）：内核按 O-Insert 在新鲜名字上插入，parent 为
  /// 当前实例，并把抽到的名字交给 continuation；撤回见证固定为对子实例的 O-Retire。
  Instantiate(component: Component, next: fn(InstanceName) -> Iterator)
  /// 本步失败并携带原因。
  Raise(reason: String)
}

/// 组件 effect 的迭代器。带 owner 校验上下文注入：
/// `next` 只接受与 owner 同名的 Context。
/// 常见坑：`Yield.next` 必须重新 `owned_by` 同一 owner，否则下一步 `next` 返回 `ContextMismatch`。
pub opaque type Iterator {
  Iterator(
    owner: Option(InstanceName),
    next: fn(Context) -> Option(IterationStep),
  )
}

/// 由函数构造迭代器；此时尚未绑定 owner，必须先 `owned_by` 才能 `next`。
pub fn from_fn(next: fn(Context) -> Option(IterationStep)) -> Iterator {
  Iterator(owner: None, next: next)
}

/// 恒返回 `None` 的终止迭代器。
pub fn done() -> Iterator {
  Iterator(owner: None, next: fn(_) { None })
}

/// 给迭代器绑定 owner 名字。
pub fn owned_by(iterator: Iterator, owner: InstanceName) -> Iterator {
  case iterator {
    Iterator(_, next) -> Iterator(owner: Some(owner), next: next)
  }
}

/// 迭代器无法在给定上下文上继续时的原因。
pub type IteratorError {
  IteratorNotBound
  ContextMismatch(expected: InstanceName, actual: InstanceName)
}

/// 用上下文运行一步；未绑定 owner 或 owner 不匹配时返回错误。
pub fn next(
  iterator: Iterator,
  ctx: Context,
) -> Result(Option(IterationStep), IteratorError) {
  case iterator {
    Iterator(Some(owner), next) -> run_next(owner, next, ctx)
    Iterator(None, _) -> Error(IteratorNotBound)
  }
}

fn run_next(
  owner: InstanceName,
  next: fn(Context) -> Option(IterationStep),
  ctx: Context,
) -> Result(Option(IterationStep), IteratorError) {
  case owner == name(ctx) {
    True -> Ok(next(ctx))
    False -> Error(ContextMismatch(expected: owner, actual: name(ctx)))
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
