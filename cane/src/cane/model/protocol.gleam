import cane/model/changes
import cane/model/effect.{type Component}
import cane/model/identity.{type InstanceName, type ServiceKey}
import cane/model/values

/// 内核输入事件。
pub type Event {
  Insert(name: InstanceName, component: Component)
  InsertChild(name: InstanceName, parent: InstanceName, component: Component)
  InsertAnonymous(component: Component)
  Retire(name: InstanceName)
  Remove(name: InstanceName)
}

/// 内核操作被拒绝的原因。
pub type Error {
  DuplicateName(InstanceName)
  DuplicateKeyInComponent(ServiceKey)
  DuplicateProvider(ServiceKey, InstanceName)
  UnknownInstance(InstanceName)
  NotRetired(InstanceName)
  NotInactive(InstanceName)
  ServiceTableNotEmpty(InstanceName)
  RemovingWithChildren(InstanceName)
  UndeclaredKey(InstanceName, values.UndeclaredKey)
  UndeclaredUndoKey(InstanceName, ServiceKey)
  UndeclaredDependencyKey(InstanceName, ServiceKey)
  UnboundDependency(InstanceName, ServiceKey)
  InvalidUndo(InstanceName)
  StepLimitExceeded
  TargetUnavailable(InstanceName)
  TargetDrifted(InstanceName)
  TargetUnchanged(InstanceName)
  Failed(InstanceName)
  ReliedOn(InstanceName)
  IteratorNotBound(InstanceName)
  IteratorContextMismatch(InstanceName, InstanceName)
}

/// 内核对外发出的动作；Reject 携带拒绝原因。
pub type Action {
  ExposeService(key: ServiceKey, provider: InstanceName)
  UnexposeService(key: ServiceKey, provider: InstanceName)
  RunUndo(name: InstanceName, undo: changes.Undo)
  StopComponent(name: InstanceName)
  Reject(error: Error)
}
