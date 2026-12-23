import cane/bindings.{type Bindings}
import cane/instance_name.{type InstanceName}
import cane/providers.{type Providers}
import cane/service_key.{type ServiceKey}
import cane/service_value.{type ServiceValue}
import cane/table.{type Table}
import gleam/dict
import gleam/option.{type Option, None, Some}

/// i(γ) 读取的上下文：当前实例名字、其绑定表、已解析的依赖提供者，
/// 以及按 committed ω 从提供者表读出的依赖值投影 σ_m | d_n（Def 55(2)）。
pub opaque type Context {
  Context(
    name: InstanceName,
    bindings: Bindings,
    providers: Providers,
    dep_values: Table,
  )
}

/// 构造一次迭代的上下文。内核在调用 `iterator.next` 前组装；
/// 手里有 State 时请改用 `derivation.context_for`，本函数保留给无 State 的合成场景。
pub fn new(
  name: InstanceName,
  bindings: Bindings,
  providers: Providers,
  dep_values: Table,
) -> Context {
  Context(
    name: name,
    bindings: bindings,
    providers: providers,
    dep_values: dep_values,
  )
}

/// 当前实例名字（同时是 `iterator.next` 的 ctx 注入校验依据）。
pub fn name(ctx: Context) -> InstanceName {
  case ctx {
    Context(name, _, _, _) -> name
  }
}

/// 当前实例的绑定表。
pub fn bindings(ctx: Context) -> Bindings {
  case ctx {
    Context(_, bindings, _, _) -> bindings
  }
}

/// 已解析的依赖提供者。
pub fn providers(ctx: Context) -> Providers {
  case ctx {
    Context(_, _, providers, _) -> providers
  }
}

/// 依赖值投影 σ_m | d_n：键域恰为该实例声明的依赖键；缺席是合法常态。
pub fn dep_values(ctx: Context) -> Table {
  case ctx {
    Context(_, _, _, dep_values) -> dep_values
  }
}

/// 单键读取依赖值投影；未声明、未解析或提供者缺席时返回 `None`。
pub fn dep_value(ctx: Context, key: ServiceKey) -> Option(ServiceValue) {
  case dict.get(dep_values(ctx), key) {
    Ok(value) -> Some(value)
    Error(Nil) -> None
  }
}
