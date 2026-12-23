import cane/context.{type Context}
import cane/instance_name.{type InstanceName}
import cane/undo.{type Undo}
import cane/update.{type Update}
import gleam/option.{type Option, None, Some}

/// 一次迭代的结果。`Yield` 是论文一次 i(γ) = (δ, h, Just i')；
/// `Raise` 表示失败（§4.4 raise）。要终止时 `Yield.next` 传 `done()`。
pub type Step {
  /// 论文一次 i(γ) = (δ, h, Just i')：δ 是本步完整新 bindings，h 是撤回见证，
  /// next 是下一步迭代器（要终止传 `done()`）。
  Yield(update: Update, undo: Undo, next: Iterator)
  /// §4.4 raise：本步失败并携带原因。
  Raise(reason: String)
}

/// 组件 effect 的迭代器。带 owner 校验上下文注入：`next` 只接受与 owner 同名的 Context。
/// 常见坑：`Yield.next` 必须重新 `owned_by` 同一 owner，否则下一步 `next` 会 panic。
pub opaque type Iterator {
  Iterator(owner: Option(InstanceName), next: fn(Context) -> Option(Step))
}

/// 由函数构造迭代器；此时尚未绑定 owner，必须先 `owned_by` 才能 `next`。
pub fn from_fn(next: fn(Context) -> Option(Step)) -> Iterator {
  Iterator(owner: None, next: next)
}

/// 恒返回 None 的终止迭代器（论文 o = Nothing）。
pub fn done() -> Iterator {
  Iterator(owner: None, next: fn(_) { None })
}

/// 给迭代器绑定 owner 名字（内核在 Insert 与每步重新包装 `Yield.next` 时调用）。
pub fn owned_by(iterator: Iterator, owner: InstanceName) -> Iterator {
  case iterator {
    Iterator(_, next) -> Iterator(owner: Some(owner), next: next)
  }
}

/// 用上下文运行一步。前置条件：迭代器已 `owned_by`，且 owner == context.name(ctx)；
/// 违反是内核不变量破坏，直接 panic 让误用在测试期暴露，而不是静默错配。
pub fn next(iterator: Iterator, ctx: Context) -> Option(Step) {
  case iterator {
    Iterator(Some(owner), next) -> run_next(owner, next, ctx)
    Iterator(None, _) ->
      panic as "iterator.next: iterator has no owner bound; call owned_by first"
  }
}

fn run_next(
  owner: InstanceName,
  next: fn(Context) -> Option(Step),
  ctx: Context,
) -> Option(Step) {
  case owner == context.name(ctx) {
    True -> next(ctx)
    False -> panic as "iterator.next: context name does not match iterator owner"
  }
}
