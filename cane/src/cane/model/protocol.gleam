import cane/model/changes
import cane/model/effect.{type Component}
import cane/model/identity.{type InstanceId, type Namespace, type ServiceKey}
import cane/model/values

/// 内核输入事件。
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
  InvalidUndo(InstanceId)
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
  RunUndo(id: InstanceId, undo: changes.Undo)
  StopComponent(id: InstanceId)
  Reject(error: Error)
}
