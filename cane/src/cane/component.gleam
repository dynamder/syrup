import cane/iterator.{type Iterator}
import cane/service_key.{type ServiceKey}

/// 论文 (d, p, e)，Def 48 p31：组件声明的依赖、提供的服务键与 effect 迭代器。
pub type Component {
  Component(
    deps: List(ServiceKey),
    provides: List(ServiceKey),
    effect: Iterator,
  )
}
