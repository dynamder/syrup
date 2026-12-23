import cane/kernel/env
import cane/kernel/instance
import cane/kernel/invariant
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

pub type InvalidKey =
  identity.InvalidKey

pub type ServiceKey =
  identity.ServiceKey

pub type ServiceValue =
  values.ServiceValue

pub type RawServiceTable =
  values.RawServiceTable

pub type ServiceTable =
  values.ServiceTable

pub type ServiceTableView =
  values.ServiceTableView

pub type Providers =
  values.Providers

pub type Undo =
  changes.Undo

pub type IterationDelta =
  changes.IterationDelta

pub type UndeclaredKey =
  values.UndeclaredKey

pub type Context =
  effect.Context

pub type IterationStep =
  effect.IterationStep

pub type Iterator =
  effect.Iterator

pub type Component =
  effect.Component

pub type Parent =
  instance.Parent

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

pub type Violation =
  invariant.Violation

pub type InterruptBranch =
  step.InterruptBranch
