import cane/model/effect.{type Component}
import cane/model/identity.{type InstanceId, type Namespace, type ServiceKey}
import cane/model/values
import gleam/dynamic.{type Dynamic}

/// 内核输入事件。InsertChild 只能由迭代器步内的 fresh-name 实例化触发，
/// 不接受外部编排直接提供。
pub type Event {
  Insert(id: InstanceId, component: Component)
  InsertChild(id: InstanceId, parent: InstanceId, component: Component)
  InsertAnonymous(namespace: Namespace, component: Component)
  Retire(id: InstanceId)
  Remove(id: InstanceId)
}

/// 内核操作被拒绝的原因。
pub type Error {
  DuplicateName(InstanceId)
  DuplicateKeyInComponent(ServiceKey)
  DuplicateProvider(ServiceKey, InstanceId)
  UnknownInstance(InstanceId)
  NotRetired(InstanceId)
  NotInactive(InstanceId)
  ServiceTableNotEmpty(InstanceId)
  RemovingWithChildren(InstanceId)
  UndeclaredKey(InstanceId, values.UndeclaredKey)
  UndeclaredUndoKey(InstanceId, ServiceKey)
  UndeclaredDependencyKey(InstanceId, ServiceKey)
  DependencyKeyRemoval(InstanceId, ServiceKey)
  UnboundDependency(InstanceId, ServiceKey)
  ProviderViewNotBound(InstanceId)
  SelfDependency(InstanceId, ServiceKey)
  DependencyCycle(InstanceId, ServiceKey)
  StepLimitExceeded
  TargetUnavailable(InstanceId)
  TargetDrifted(InstanceId)
  TargetUnchanged(InstanceId)
  Failed(InstanceId)
  ReliedOn(InstanceId)
  IteratorNotBound(InstanceId)
  IteratorOwnerMismatch(InstanceId, InstanceId)
  ChildParentNotLoading(InstanceId)
  ChildParentNotInStep(InstanceId)
  ChildNameNotFresh(InstanceId)
  AncestorReinstantiation(InstanceId, InstanceId)
  NotAwaiting(InstanceId)
  ReservedName(InstanceId)
  ResumeTokenMismatch(InstanceId, Int, Int)
  RollbackFailed(InstanceId, FailureCause, Error)
}

/// 失败路径回滚自身失败时的原始原因：协议错误或字符串原因。
pub type FailureCause {
  FailureError(Error)
  FailureReason(String)
}

/// 读请求越出实例当前可读范围的原因。
pub type ReadError {
  MissingInstance(InstanceId)
  UndeclaredAccess(InstanceId, ServiceKey)
  InactiveAccess(InstanceId, ServiceKey)
}

/// 内核对外发出的动作；Reject 携带拒绝原因。
pub type Action {
  ExposeService(key: ServiceKey, provider: InstanceId)
  UnexposeService(key: ServiceKey, provider: InstanceId)
  /// kernel 把迭代器步的外部副作用交给 runtime 执行，结果带同一 token 回传 resume_effect。
  RunEffect(id: InstanceId, token: Int, effect: fn() -> Dynamic)
  RunCustom(id: InstanceId, callback: fn() -> Nil)
  /// panic 路径的 Custom：runtime 尽力执行，失败记录后继续，不阻塞 Remove。
  RunCustomBestEffort(id: InstanceId, callback: fn() -> Nil)
  StopComponent(id: InstanceId)
  Reject(error: Error)
}
