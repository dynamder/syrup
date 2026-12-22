import cane/instance_name.{type InstanceName}
import cane/kernel_error.{type KernelError}
import cane/service_key.{type ServiceKey}
import cane/undo.{type Undo}

/// 内核对外发出的动作；Reject 携带拒绝原因。
pub type Action {
  ExposeService(key: ServiceKey, provider: InstanceName)
  UnexposeService(key: ServiceKey, provider: InstanceName)
  /// L-Unload 逐个发出逆操作（p37）。
  RunUndo(name: InstanceName, undo: Undo)
  StopComponent(name: InstanceName)
  Reject(error: KernelError)
}
