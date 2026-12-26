//// Narrow capability for calling another component's declared operation.
////
//// A `Peer` is a supported entry point, not a security boundary: BEAM offers
//// no private/public isolation, and `new` is public so the kernel can build
//// peers from provider handles.

import cane/component/symbol_table.{type OperationArg, type OperationOutcome}
import cane/key.{type Key}

pub opaque type Peer {
  Peer(call: fn(Key, String, OperationArg) -> Result(OperationOutcome, String))
}

pub fn new(
  call: fn(Key, String, OperationArg) -> Result(OperationOutcome, String),
) -> Peer {
  Peer(call)
}

pub fn call(
  peer: Peer,
  key: Key,
  op: String,
  arg: OperationArg,
) -> Result(OperationOutcome, String) {
  let Peer(run) = peer
  run(key, op, arg)
}

pub type Event {
  DependencyAdded(key: Key, peer: Peer)
  DependencyRemoved(key: Key)
}
