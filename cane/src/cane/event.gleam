import cane/component.{type Component}
import cane/instance_name.{type InstanceName}

/// 内核输入事件。`InsertAnonymous` 的名字由内核按 `state.next_generated`
/// 取号并递增计数器，用户名字无法伪造该前缀。
pub type Event {
  Insert(name: InstanceName, component: Component)
  InsertAnonymous(component: Component)
  Retire(name: InstanceName)
  Remove(name: InstanceName)
}
