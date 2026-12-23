import cane/iterator.{type Iterator}
import cane/providers.{type Providers}
import cane/undo.{type Undo}

pub type Inactive {
  Inactive
}

pub type Loading {
  Loading(remaining: Iterator, undo: List(Undo), providers: Providers)
}

pub type Active {
  Active(undo: List(Undo), providers: Providers)
}

pub type Unloading {
  Unloading(undo: List(Undo), providers: Providers)
}
