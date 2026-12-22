import cane/bindings
import cane/derivation
import cane/instance.{
  type Instance, type Lifecycle, Active, Inactive, Instance as InstanceCtor,
  Reloading, Root, Unloading,
}
import cane/instance_name
import cane/iterator
import cane/service_key
import cane/service_value
import cane/state
import cane/table.{type Resolution, type Table}
import cane/undo.{Custom, Restore, Withdraw}
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}

fn key(raw: String) -> service_key.ServiceKey {
  let assert Ok(k) = service_key.new(raw)
  k
}

fn keys(raws: List(String)) -> List(service_key.ServiceKey) {
  list.map(raws, key)
}

fn name(raw: String) -> instance_name.InstanceName {
  let assert Ok(n) = instance_name.new(raw)
  n
}

fn val(raw: String) -> service_value.ServiceValue {
  service_value.new(raw)
}

fn table(entries: List(#(String, String))) -> Table {
  dict.from_list(list.map(entries, fn(entry) { #(key(entry.0), val(entry.1)) }))
}

fn resolution(entries: List(#(String, String))) -> Resolution {
  dict.from_list(
    list.map(entries, fn(entry) { #(key(entry.0), name(entry.1)) }),
  )
}

fn bindings_for(
  provides: List(service_key.ServiceKey),
  t: Table,
) -> bindings.Bindings {
  let assert Ok(u) = update.new(provides, t)
  bindings.from_update(u)
}

fn make_instance(
  deps: List(String),
  provides: List(String),
  t: Table,
  retired: Bool,
  outcome: Option(String),
  lifecycle: Lifecycle,
) -> Instance {
  let provides_keys = keys(provides)
  InstanceCtor(
    deps: keys(deps),
    provides: provides_keys,
    effect: iterator.done(),
    parent: Root,
    bindings: bindings_for(provides_keys, t),
    retired: retired,
    outcome: outcome,
    state: lifecycle,
  )
}

fn make_state(instances: List(#(String, Instance))) -> state.State {
  state.State(
    instances: dict.from_list(
      list.map(instances, fn(entry) { #(name(entry.0), entry.1) }),
    ),
    unowned: dict.new(),
    next_generated: 0,
  )
}

fn empty_state() -> state.State {
  state.State(instances: dict.new(), unowned: dict.new(), next_generated: 0)
}

pub fn apply_undo_constructors_test() {
  let t = table([#("ns/a", "1"), #("ns/b", "2")])
  assert table([#("ns/b", "2")])
    == derivation.apply_undo(t, Withdraw(key("ns/a")))
  assert table([#("ns/a", "9"), #("ns/b", "2")])
    == derivation.apply_undo(t, Restore(key("ns/a"), val("9")))
  assert t == derivation.apply_undo(t, Custom("noop"))
}

pub fn apply_undos_lifo_test() {
  let t = table([#("ns/a", "9")])
  let stack = [
    Withdraw(key("ns/a")),
    Restore(key("ns/a"), val("1")),
  ]
  assert table([#("ns/a", "1")]) == derivation.apply_undos(t, stack)
  assert dict.new()
    == derivation.apply_undos(dict.new(), [
      Restore(key("ns/a"), val("1")),
      Withdraw(key("ns/a")),
    ])
  assert t == derivation.apply_undos(t, [])
}

pub fn visible_bindings_and_provider_test() {
  let s =
    make_state([
      #(
        "active",
        make_instance(
          ["ns/a"],
          ["ns/a", "ns/shared"],
          table([#("ns/a", "1"), #("ns/shared", "active")]),
          False,
          None,
          Active([], dict.new()),
        ),
      ),
      #(
        "reloading",
        make_instance(
          [],
          ["ns/b"],
          table([#("ns/b", "2")]),
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
      #(
        "unloading",
        make_instance(
          [],
          ["ns/c"],
          table([#("ns/c", "3")]),
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
      #(
        "inactive",
        make_instance(
          [],
          ["ns/d"],
          table([#("ns/d", "4")]),
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert table([#("ns/a", "1"), #("ns/shared", "active")])
    == derivation.visible_bindings(s)
  assert derivation.provider_of(s, key("ns/a")) == Some(name("active"))
  assert derivation.provider_of(s, key("ns/b")) == None
  assert derivation.deps_satisfied(s, keys(["ns/a", "ns/shared"]))
  assert !derivation.deps_satisfied(s, keys(["ns/b"]))
}

pub fn expected_resolution_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      table([#("ns/k", "v")]),
      False,
      None,
      Active([], dict.new()),
    )
  let consumer = make_instance(["ns/k"], [], dict.new(), False, None, Inactive)
  let retired = make_instance([], [], dict.new(), True, None, Inactive)
  let unsatisfied =
    make_instance(["ns/missing"], [], dict.new(), False, None, Inactive)
  let s =
    make_state([
      #("prov", provider),
      #("cons", consumer),
      #("retired", retired),
      #("unsat", unsatisfied),
    ])
  assert derivation.expected_resolution(s, name("missing"))
    == Error(state.UnknownInstance(name: name("missing")))
  assert derivation.expected_resolution(s, name("retired")) == Ok(None)
  assert derivation.expected_resolution(s, name("unsat")) == Ok(None)
  assert derivation.expected_resolution(s, name("cons"))
    == Ok(Some(resolution([#("ns/k", "prov")])))
  assert derivation.expected_resolution(s, name("prov")) == Ok(Some(dict.new()))
}

pub fn is_relied_on_test() {
  let self_only =
    make_state([
      #(
        "self",
        make_instance(
          ["ns/k"],
          ["ns/k"],
          dict.new(),
          False,
          None,
          Active([], resolution([#("ns/k", "self")])),
        ),
      ),
    ])
  assert !derivation.is_relied_on(self_only, name("self"))

  let prov =
    make_instance([], [], dict.new(), False, None, Active([], dict.new()))
  let cons_active =
    make_instance(
      ["ns/k"],
      [],
      dict.new(),
      False,
      None,
      Active([], resolution([#("ns/k", "prov")])),
    )
  let s_active = make_state([#("prov", prov), #("cons", cons_active)])
  assert derivation.is_relied_on(s_active, name("prov"))
  assert !derivation.is_relied_on(s_active, name("cons"))

  let cons_reloading =
    make_instance(
      ["ns/k"],
      [],
      dict.new(),
      False,
      None,
      Reloading(iterator.done(), [], resolution([#("ns/k", "prov")])),
    )
  let s_reloading = make_state([#("prov", prov), #("cons", cons_reloading)])
  assert derivation.is_relied_on(s_reloading, name("prov"))

  let cons_unloading =
    make_instance(
      ["ns/k"],
      [],
      dict.new(),
      False,
      None,
      Unloading([], resolution([#("ns/k", "prov")])),
    )
  let s_unloading = make_state([#("prov", prov), #("cons", cons_unloading)])
  assert derivation.is_relied_on(s_unloading, name("prov"))

  let cons_inactive =
    make_instance(["ns/k"], [], dict.new(), False, None, Inactive)
  let s_inactive = make_state([#("prov", prov), #("cons", cons_inactive)])
  assert !derivation.is_relied_on(s_inactive, name("prov"))
}

pub fn is_installed_test() {
  let mk = fn(lifecycle: Lifecycle) {
    make_instance([], [], dict.new(), False, None, lifecycle)
  }
  assert !derivation.is_installed(mk(Inactive))
  assert derivation.is_installed(mk(Reloading(iterator.done(), [], dict.new())))
  assert derivation.is_installed(mk(Active([], dict.new())))
  assert derivation.is_installed(mk(Unloading([], dict.new())))
}

pub fn is_settled_test() {
  assert derivation.is_settled(empty_state())

  let provider =
    make_instance(
      [],
      ["ns/k"],
      table([#("ns/k", "v")]),
      False,
      None,
      Active([], dict.new()),
    )
  let s_ok = make_state([#("prov", provider)])
  assert derivation.is_settled(s_ok)

  let cons_mismatch =
    make_instance(
      [],
      [],
      dict.new(),
      False,
      None,
      Active([], resolution([#("ns/k", "prov")])),
    )
  let s_bad = make_state([#("prov", provider), #("cons", cons_mismatch)])
  assert !derivation.is_settled(s_bad)

  let failed =
    make_instance(
      ["ns/missing"],
      [],
      dict.new(),
      False,
      Some("boom"),
      Active([], resolution([#("ns/missing", "x")])),
    )
  let s_failed = make_state([#("failed", failed)])
  assert derivation.is_settled(s_failed)

  let reloading =
    make_instance(
      [],
      [],
      dict.new(),
      False,
      None,
      Reloading(iterator.done(), [], dict.new()),
    )
  assert !derivation.is_settled(make_state([#("r", reloading)]))

  let unloading =
    make_instance([], [], dict.new(), False, None, Unloading([], dict.new()))
  assert !derivation.is_settled(make_state([#("u", unloading)]))

  let consumer = make_instance(["ns/k"], [], dict.new(), False, None, Inactive)
  let s_inactive_dep = make_state([#("prov", provider), #("cons", consumer)])
  assert !derivation.is_settled(s_inactive_dep)

  let lonely =
    make_instance(["ns/missing"], [], dict.new(), False, None, Inactive)
  assert derivation.is_settled(make_state([#("l", lonely)]))
}

pub fn is_settled_failed_theta_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      table([#("ns/k", "v")]),
      False,
      None,
      Active([], dict.new()),
    )

  let failed_unloading =
    make_instance(
      [],
      [],
      dict.new(),
      False,
      Some("boom"),
      Unloading([], dict.new()),
    )
  let s_unloading = make_state([#("fu", failed_unloading)])
  assert !derivation.is_settled(s_unloading)

  let failed_reloading =
    make_instance(
      [],
      [],
      dict.new(),
      False,
      Some("boom"),
      Reloading(iterator.done(), [], dict.new()),
    )
  let s_reloading = make_state([#("fr", failed_reloading)])
  assert !derivation.is_settled(s_reloading)

  let failed_inactive =
    make_instance(["ns/k"], [], dict.new(), False, Some("boom"), Inactive)
  let s_inactive = make_state([#("prov", provider), #("fi", failed_inactive)])
  assert derivation.is_settled(s_inactive)

  let failed_active =
    make_instance(
      ["ns/k"],
      [],
      dict.new(),
      False,
      Some("boom"),
      Active([], resolution([#("ns/k", "other")])),
    )
  let s_active = make_state([#("prov", provider), #("fa", failed_active)])
  assert derivation.is_settled(s_active)
}
