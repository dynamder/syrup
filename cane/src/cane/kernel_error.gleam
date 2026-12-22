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
  /// Def 48 p31：该错误覆盖「`update` 记录的 provides 与实例声明不一致」，
  /// `key` 为首个不一致键，不保证是「未声明」的那个。
  UndeclaredKey(InstanceName, update.UndeclaredKey)
  /// Def 55(1) p38：撤回见证写出了实例 provides 之外的键（破坏 dom(σ_n) ⊆ p_n）。
  UndeclaredUndoKey(InstanceName, ServiceKey)
  StepLimitExceeded
  /// L-Leave 前提 θ_n = Active（p37）：非 Active 实例不能离开。
  NotActive(InstanceName)
  /// L-Unload 前提 θ_n = Unloading（p37）。
  NotUnloading(InstanceName)
  /// L-Begin 前提 target_n(γ) ≠ ⊥（p36）：实例已退役或依赖未满足。
  TargetUnavailable(InstanceName)
  /// L-Iter/L-Finish 前提 target_n(γ) = ω（p36）：当前 target 已偏离已提交解析。
  TargetDrifted(InstanceName)
  /// L-Divert/L-Leave 前提 target_n(γ) ≠ ω（p37）：当前 target 仍等于已提交解析。
  TargetUnchanged(InstanceName)
  /// §4.4 Failure（p56）：L-Begin 要求 error-free；retry 需重新 Insert 新名字。
  Failed(InstanceName)
  /// L-Unload 前提 ¬relied_n(γ)（Def 54 式 50 p36）。
  ReliedOn(InstanceName)
}
