import cane/model/changes.{type IterationDelta, type Undo}
import cane/model/identity.{type InstanceId, type ServiceKey}
import cane/model/values.{
  type Providers, type RawServiceTable, type ServiceEntry,
}
import gleam/option.{type Option, None, Some}

/// 一次迭代的上下文：实例身份、当前服务表的原始表、已解析的依赖提供者，
/// 以及按 committed providers 从提供者服务表取出的依赖条目投影。
pub opaque type Context {
  Context(
    id: InstanceId,
    service_table: RawServiceTable,
    providers: Providers,
    dep_entries: RawServiceTable,
  )
}

/// 构造一次迭代的上下文。
pub fn new(
  id: InstanceId,
  service_table: RawServiceTable,
  providers: Providers,
  dep_entries: RawServiceTable,
) -> Context {
  Context(
    id: id,
    service_table: service_table,
    providers: providers,
    dep_entries: dep_entries,
  )
}

/// 当前实例身份（同时是 effect.next 的 ctx 注入校验依据）。
pub fn id(ctx: Context) -> InstanceId {
  case ctx {
    Context(id, _, _, _) -> id
  }
}

/// 当前实例自身服务表的原始表。
pub fn service_table(ctx: Context) -> RawServiceTable {
  case ctx {
    Context(_, service_table, _, _) -> service_table
  }
}

/// 依赖条目投影的原始表：键域恰为该实例声明的依赖键；缺席是合法常态。
pub fn dep_entries(ctx: Context) -> RawServiceTable {
  case ctx {
    Context(_, _, _, dep_entries) -> dep_entries
  }
}

/// 单键取依赖条目；未声明、未解析或提供者缺席时返回 None。
pub fn dep_entry(ctx: Context, key: ServiceKey) -> Option(ServiceEntry) {
  values.lookup(dep_entries(ctx), key)
}

/// 一次迭代的结果。
pub type IterationStep {
  /// 本步构造的新状态数据（IterationDelta）、撤回见证与下一步迭代器
  /// （终止传 done()）。
  Yield(delta: IterationDelta, undo: Undo, next: Iterator)
  /// 实例化一个子组件（Def 52）：内核按 O-Insert 在新鲜名字上插入，parent 为
  /// 当前实例，并把抽到的身份交给 continuation；撤回见证固定为对子实例的 O-Retire。
  Instantiate(component: Component, next: fn(InstanceId) -> Iterator)
  /// 本步失败并携带原因。
  Raise(reason: String)
}

/// 组件 effect 的迭代器。带 owner 校验上下文注入：
/// next 只接受与 owner 同身份的 Context。
/// 常见坑：Yield.next 必须重新 owned_by 同一 owner，否则下一步 next 返回 ContextMismatch。
pub opaque type Iterator {
  Iterator(
    owner: Option(InstanceId),
    next: fn(Context) -> Option(IterationStep),
  )
}

/// 由函数构造迭代器；此时尚未绑定 owner，必须先 owned_by 才能 next。
pub fn from_fn(next: fn(Context) -> Option(IterationStep)) -> Iterator {
  Iterator(owner: None, next: next)
}

/// 恒返回 None 的终止迭代器。
pub fn done() -> Iterator {
  Iterator(owner: None, next: fn(_) { None })
}

/// 给迭代器绑定 owner 身份。
pub fn owned_by(iterator: Iterator, owner: InstanceId) -> Iterator {
  case iterator {
    Iterator(_, next) -> Iterator(owner: Some(owner), next: next)
  }
}

/// 迭代器无法在给定上下文上继续时的原因。
pub type IteratorError {
  IteratorNotBound
  ContextMismatch(expected: InstanceId, actual: InstanceId)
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
  owner: InstanceId,
  next: fn(Context) -> Option(IterationStep),
  ctx: Context,
) -> Result(Option(IterationStep), IteratorError) {
  case owner == id(ctx) {
    True -> Ok(next(ctx))
    False -> Error(ContextMismatch(expected: owner, actual: id(ctx)))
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
