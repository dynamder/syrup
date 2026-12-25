//// Runtime service for compensating actions registered by Custom closures.

import cane/runtime/process

/// Registers a compensating action inside a Custom closure's worker process.
pub fn register_undo(run: fn() -> Nil) -> Nil {
  process.register_undo(run)
}
