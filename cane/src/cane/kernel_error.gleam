import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import cane/state
import cane/update

/// 内核拒绝一次事件或步骤的原因；所有错误都显式暴露给调用方。
pub type KernelError {
  DuplicateName(InstanceName)
  DuplicateKeyInComponent(ServiceKey)
  DuplicateProvider(ServiceKey, InstanceName)
  UnknownInstance(state.UnknownInstance)
  NotRetired(InstanceName)
  NotInactive(InstanceName)
  /// O-Remove 前提 σ_n=∅（p34）：仍有绑定时不能移除实例。
  BindingsNotEmpty(InstanceName)
  RemovingWithChildren(InstanceName)
  NotReloading(InstanceName)
  /// Def 48 p31：某实例写入了未在 provides 中声明的键。
  UndeclaredKey(InstanceName, update.UndeclaredKey)
  StepLimitExceeded
}
