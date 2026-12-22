import cane/bindings.{type Bindings}
import cane/instance_name.{type InstanceName}
import cane/table.{type Resolution}

/// i(γ) 读取的上下文：当前实例名字、其绑定表与已解析的依赖提供者。
pub opaque type Context {
  Context(name: InstanceName, bindings: Bindings, resolution: Resolution)
}

/// 构造一次迭代的上下文。内核在调用 `iterator.next` 前组装；名字必须与迭代器 owner 一致。
pub fn new(
  name: InstanceName,
  bindings: Bindings,
  resolution: Resolution,
) -> Context {
  Context(name: name, bindings: bindings, resolution: resolution)
}

/// 当前实例名字（同时是 `iterator.next` 的 ctx 注入校验依据）。
pub fn name(ctx: Context) -> InstanceName {
  case ctx {
    Context(name, _, _) -> name
  }
}

/// 当前实例的绑定表。
pub fn bindings(ctx: Context) -> Bindings {
  case ctx {
    Context(_, bindings, _) -> bindings
  }
}

/// 已解析的依赖提供者 ω（只记身份）。
pub fn resolution(ctx: Context) -> Resolution {
  case ctx {
    Context(_, _, resolution) -> resolution
  }
}
