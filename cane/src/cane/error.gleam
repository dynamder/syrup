import cane/instance_name.{type InstanceName}
import cane/service_key.{type ServiceKey}
import cane/update

pub type Error {
  DuplicateName(InstanceName)
  DuplicateKeyInComponent(ServiceKey)
  DuplicateProvider(ServiceKey, InstanceName)
  UnknownInstance(InstanceName)
  NotRetired(InstanceName)
  NotInactive(InstanceName)
  BindingsNotEmpty(InstanceName)
  RemovingWithChildren(InstanceName)
  UndeclaredKey(InstanceName, update.UndeclaredKey)
  UndeclaredUndoKey(InstanceName, ServiceKey)
  StepLimitExceeded
  TargetUnavailable(InstanceName)
  TargetDrifted(InstanceName)
  TargetUnchanged(InstanceName)
  Failed(InstanceName)
  ReliedOn(InstanceName)
}
