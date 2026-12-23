import cane/kernel/env
import cane/kernel/instance
import cane/kernel/step
import cane/model/changes
import cane/model/effect
import cane/model/identity
import cane/model/protocol
import cane/model/values

pub type InvalidName =
  identity.InvalidName

pub type InstanceName =
  identity.InstanceName

pub type InvalidNamespace =
  identity.InvalidNamespace

pub type Namespace =
  identity.Namespace

pub type InstanceId =
  identity.InstanceId

pub type InvalidKey =
  identity.InvalidKey

pub type ServiceKey =
  identity.ServiceKey

pub type Value =
  values.Value

pub type ServiceEntry =
  values.ServiceEntry

pub type RawServiceTable =
  values.RawServiceTable

pub type ServiceTable =
  values.ServiceTable

pub type Providers =
  values.Providers

pub type Undo =
  changes.Undo

pub type IterationDelta =
  changes.IterationDelta

pub type UndeclaredKey =
  values.UndeclaredKey

pub type EntryChange =
  values.EntryChange

pub type ReadError =
  protocol.ReadError

pub type IterationStep =
  effect.IterationStep

pub type SideEffect =
  effect.SideEffect

pub type Continuation =
  effect.Continuation

pub type Iterator =
  effect.Iterator

pub type Component =
  effect.Component

pub type Parent =
  instance.Parent

pub type PendingStep =
  instance.PendingStep

pub type InstanceData =
  instance.InstanceData

pub type Instance(phase) =
  instance.Instance(phase)

pub type Env =
  env.Env

pub type Event =
  protocol.Event

pub type Error =
  protocol.Error

pub type Action =
  protocol.Action

pub type InterruptBranch =
  step.InterruptBranch
