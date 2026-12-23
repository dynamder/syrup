import cane/action.{
  ExposeService, Reject, RunUndo, StopComponent, UnexposeService,
}
import cane/bindings
import cane/component.{type Component, Component as ComponentCtor}
import cane/context
import cane/derivation
import cane/event.{Insert, Retire}
import cane/instance.{
  type Instance, type Lifecycle, type Parent, Active, Child, Inactive,
  Instance as InstanceCtor, Reloading, Root, Unloading,
}
import cane/instance_name
import cane/invariant.{
  CommittedNotTotal, CommittedTargetInactive, CommittedTargetMissing,
  ParentMissing, ProvisionOverlap,
}
import cane/iterator.{type Iterator, Yield}
import cane/kernel_error
import cane/rules
import cane/service_key
import cane/service_value
import cane/state
import cane/step
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/string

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

fn bindings_for(provides: List(String), t: Table) -> bindings.Bindings {
  let assert Ok(u) = update.new(keys(provides), t)
  bindings.from_update(u)
}

fn update_for(
  provides: List(String),
  entries: List(#(String, String)),
) -> update.Update {
  let assert Ok(u) = update.new(keys(provides), table(entries))
  u
}

fn make_component(
  deps: List(String),
  provides: List(String),
  effect: Iterator,
) -> Component {
  ComponentCtor(deps: keys(deps), provides: keys(provides), effect: effect)
}

fn make_instance(
  deps: List(String),
  provides: List(String),
  binds: bindings.Bindings,
  parent: Parent,
  retired: Bool,
  outcome: Option(String),
  lifecycle: Lifecycle,
) -> Instance {
  InstanceCtor(
    deps: keys(deps),
    provides: keys(provides),
    effect: iterator.done(),
    parent: parent,
    bindings: binds,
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

fn must_get(s: state.State, raw: String) -> Instance {
  let assert Ok(inst) = state.lookup(s, name(raw))
  inst
}

fn expect_error(
  result: Result(a, kernel_error.KernelError),
) -> kernel_error.KernelError {
  let assert Error(err) = result
  err
}

fn is_inactive(inst: Instance) -> Bool {
  case inst.state {
    Inactive -> True
    _ -> False
  }
}

fn is_active(inst: Instance) -> Bool {
  case inst.state {
    Active(_, _) -> True
    _ -> False
  }
}

fn is_reloading(inst: Instance) -> Bool {
  case inst.state {
    Reloading(_, _, _) -> True
    _ -> False
  }
}

fn is_unloading(inst: Instance) -> Bool {
  case inst.state {
    Unloading(_, _) -> True
    _ -> False
  }
}

fn active_parts(inst: Instance) -> #(List(Undo), Resolution) {
  let assert Active(accumulator, omega) = inst.state
  #(accumulator, omega)
}

fn reloading_parts(inst: Instance) -> #(List(Undo), Resolution) {
  let assert Reloading(_, accumulator, omega) = inst.state
  #(accumulator, omega)
}

fn unloading_parts(inst: Instance) -> #(List(Undo), Resolution) {
  let assert Unloading(accumulator, omega) = inst.state
  #(accumulator, omega)
}

type LifecycleData {
  DInactive
  DReloading(List(Undo), Resolution)
  DActive(List(Undo), Resolution)
  DUnloading(List(Undo), Resolution)
}

type InstanceData {
  InstanceData(
    deps: List(service_key.ServiceKey),
    provides: List(service_key.ServiceKey),
    parent: Parent,
    bindings_table: Table,
    bindings_provides: List(service_key.ServiceKey),
    retired: Bool,
    outcome: Option(String),
    lifecycle: LifecycleData,
  )
}

fn lifecycle_data(lifecycle: Lifecycle) -> LifecycleData {
  case lifecycle {
    Inactive -> DInactive
    Reloading(_, accumulator, omega) -> DReloading(accumulator, omega)
    Active(accumulator, omega) -> DActive(accumulator, omega)
    Unloading(accumulator, omega) -> DUnloading(accumulator, omega)
  }
}

fn instance_data(inst: Instance) -> InstanceData {
  InstanceData(
    deps: inst.deps,
    provides: inst.provides,
    parent: inst.parent,
    bindings_table: bindings.table(inst.bindings),
    bindings_provides: bindings.provides(inst.bindings),
    retired: inst.retired,
    outcome: inst.outcome,
    lifecycle: lifecycle_data(inst.state),
  )
}

fn state_data(s: state.State) -> #(List(#(String, InstanceData)), Table, Int) {
  let entries =
    dict.to_list(s.instances)
    |> list.sort(fn(a, b) {
      string.compare(instance_name.to_string(a.0), instance_name.to_string(b.0))
    })
    |> list.map(fn(entry) {
      #(instance_name.to_string(entry.0), instance_data(entry.1))
    })
  #(entries, s.unowned, s.next_generated)
}

fn repeat_list(item: a, count: Int) -> List(a) {
  case count <= 0 {
    True -> []
    False -> [item, ..repeat_list(item, count - 1)]
  }
}

fn script_iterator(steps: List(#(update.Update, Undo))) -> Iterator {
  case steps {
    [] -> iterator.done()
    [#(u, h), ..rest] ->
      iterator.from_fn(fn(_ctx) { Some(Yield(u, h, script_iterator(rest))) })
  }
}

fn one_yield(u: update.Update, undo: Undo) -> Iterator {
  iterator.from_fn(fn(_ctx) { Some(Yield(u, undo, iterator.done())) })
}

pub fn insert_success_and_failures_test() {
  let effect = iterator.from_fn(fn(_ctx) { None })
  let component = make_component(["ns/dep"], ["ns/a", "ns/b"], effect)
  let assert Ok(s1) = rules.insert(state.empty(), name("p"), component)
  let inst = must_get(s1, "p")
  assert is_inactive(inst)
  assert inst.retired == False
  assert inst.outcome == None
  assert bindings.table(inst.bindings) == dict.new()
  assert bindings.provides(inst.bindings) == keys(["ns/a", "ns/b"])
  let ctx = context.new(name("p"), inst.bindings, dict.new(), dict.new())
  assert iterator.next(inst.effect, ctx) == None

  assert expect_error(rules.insert(
      s1,
      name("p"),
      make_component([], [], iterator.done()),
    ))
    == kernel_error.DuplicateName(name("p"))

  assert expect_error(rules.insert(
      s1,
      name("q"),
      make_component([], ["ns/a"], iterator.done()),
    ))
    == kernel_error.DuplicateProvider(key("ns/a"), name("p"))

  assert expect_error(rules.insert(
      state.empty(),
      name("d"),
      make_component([], ["ns/a", "ns/a"], iterator.done()),
    ))
    == kernel_error.DuplicateKeyInComponent(key("ns/a"))

  assert expect_error(rules.insert(
      state.empty(),
      name("d2"),
      make_component(["ns/dep", "ns/dep"], [], iterator.done()),
    ))
    == kernel_error.DuplicateKeyInComponent(key("ns/dep"))
}

pub fn insert_anonymous_test() {
  let comp1 = make_component([], ["ns/a"], iterator.done())
  let assert Ok(#(s1, n1)) = rules.insert_anonymous(state.empty(), comp1)
  assert instance_name.to_string(n1) == "$0"
  assert s1.next_generated == 1
  let comp2 = make_component([], ["ns/b"], iterator.done())
  let assert Ok(#(s2, n2)) = rules.insert_anonymous(s1, comp2)
  assert instance_name.to_string(n2) == "$1"
  assert s2.next_generated == 2
  let assert Ok(_) = state.lookup(s2, n1)
  let assert Ok(_) = state.lookup(s2, n2)
}

pub fn retire_idempotent_no_cascade_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      bindings_for(["ns/k"], table([#("ns/k", "v")])),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let consumer =
    make_instance(
      ["ns/k"],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "prov")])),
    )
  let s = make_state([#("prov", provider), #("cons", consumer)])
  let assert Ok(s1) = rules.retire(s, name("prov"))
  let prov1 = must_get(s1, "prov")
  assert prov1.retired
  let cons1 = must_get(s1, "cons")
  assert is_active(cons1)
  assert active_parts(cons1) == #([], resolution([#("ns/k", "prov")]))
  let assert Ok(s2) = rules.retire(s1, name("prov"))
  let prov2 = must_get(s2, "prov")
  assert prov2.retired
  assert bindings.table(prov2.bindings) == table([#("ns/k", "v")])
  assert is_active(must_get(s2, "cons"))
  assert expect_error(rules.retire(s, name("missing")))
    == kernel_error.UnknownInstance(
      state.UnknownInstance(name: name("missing")),
    )
}

pub fn remove_premises_test() {
  let not_retired =
    make_state([
      #(
        "n",
        make_instance([], [], bindings.empty([]), Root, False, None, Inactive),
      ),
    ])
  assert expect_error(rules.remove(not_retired, name("n")))
    == kernel_error.NotRetired(name("n"))

  let not_inactive =
    make_state([
      #(
        "n",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          True,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert expect_error(rules.remove(not_inactive, name("n")))
    == kernel_error.NotInactive(name("n"))

  let not_empty =
    make_state([
      #(
        "n",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "v")])),
          Root,
          True,
          None,
          Inactive,
        ),
      ),
    ])
  assert expect_error(rules.remove(not_empty, name("n")))
    == kernel_error.BindingsNotEmpty(name("n"))

  let with_child =
    make_state([
      #(
        "p",
        make_instance([], [], bindings.empty([]), Root, True, None, Inactive),
      ),
      #(
        "c",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Child(name("p")),
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert expect_error(rules.remove(with_child, name("p")))
    == kernel_error.RemovingWithChildren(name("p"))

  let removable =
    make_state([
      #(
        "n",
        make_instance([], [], bindings.empty([]), Root, True, None, Inactive),
      ),
    ])
  let assert Ok(after) = rules.remove(removable, name("n"))
  assert !dict.has_key(after.instances, name("n"))
  let assert Error(missing) = state.lookup(after, name("n"))
  assert missing == state.UnknownInstance(name: name("n"))
  let assert Ok(reused) =
    rules.insert(after, name("n"), make_component([], [], iterator.done()))
  assert dict.has_key(reused.instances, name("n"))
}

pub fn begin_advance_finish_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      bindings_for(["ns/k"], table([#("ns/k", "v")])),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let consumer =
    make_instance(
      ["ns/k"],
      ["ns/b", "ns/a"],
      bindings.empty(keys(["ns/b", "ns/a"])),
      Root,
      False,
      None,
      Inactive,
    )
  let unavailable =
    make_instance(
      ["ns/missing"],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Inactive,
    )
  let s =
    make_state([
      #("prov", provider),
      #("cons", consumer),
      #("unavail", unavailable),
    ])
  assert expect_error(rules.begin(s, name("unavail")))
    == kernel_error.TargetUnavailable(name("unavail"))

  let assert Ok(s1) = rules.begin(s, name("cons"))
  let cons1 = must_get(s1, "cons")
  assert is_reloading(cons1)
  assert reloading_parts(cons1) == #([], resolution([#("ns/k", "prov")]))
  assert bindings.table(cons1.bindings) == dict.new()

  let u = update_for(["ns/b", "ns/a"], [#("ns/a", "a"), #("ns/b", "b")])
  let assert Ok(#(s2, actions2)) =
    rules.advance(s1, name("cons"), u, Custom("u1"), iterator.done())
  assert actions2 == []
  let cons2 = must_get(s2, "cons")
  assert is_reloading(cons2)
  assert reloading_parts(cons2)
    == #([Custom("u1")], resolution([#("ns/k", "prov")]))
  assert bindings.table(cons2.bindings)
    == table([#("ns/a", "a"), #("ns/b", "b")])

  let assert Ok(#(s3, actions3)) = rules.finish(s2, name("cons"))
  let cons3 = must_get(s3, "cons")
  assert is_active(cons3)
  assert active_parts(cons3)
    == #([Custom("u1")], resolution([#("ns/k", "prov")]))
  assert actions3
    == [
      ExposeService(key("ns/a"), name("cons")),
      ExposeService(key("ns/b"), name("cons")),
    ]
}

pub fn divert_land_and_abort_test() {
  let make_reloading = fn() {
    make_instance(
      ["ns/k"],
      ["ns/out"],
      bindings.empty(keys(["ns/out"])),
      Root,
      True,
      None,
      Reloading(
        iterator.done(),
        [Custom("old")],
        resolution([#("ns/k", "prov")]),
      ),
    )
  }
  let s = make_state([#("n", make_reloading())])
  let u = update_for(["ns/out"], [#("ns/out", "new")])
  let assert Ok(s1) = rules.divert(s, name("n"), Some(#(u, Custom("u2"))))
  let n1 = must_get(s1, "n")
  assert is_unloading(n1)
  assert unloading_parts(n1)
    == #([Custom("u2"), Custom("old")], resolution([#("ns/k", "prov")]))
  assert bindings.table(n1.bindings) == table([#("ns/out", "new")])

  let assert Ok(s2) = rules.divert_without_step(s, name("n"))
  let n2 = must_get(s2, "n")
  assert is_unloading(n2)
  assert unloading_parts(n2)
    == #([Custom("old")], resolution([#("ns/k", "prov")]))
  assert bindings.table(n2.bindings) == dict.new()

  let assert Ok(s3) = rules.divert(s, name("n"), None)
  let n3 = must_get(s3, "n")
  assert is_unloading(n3)
  assert unloading_parts(n3)
    == #([Custom("old")], resolution([#("ns/k", "prov")]))
  assert bindings.table(n3.bindings) == dict.new()

  let same_target =
    make_instance(
      [],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Reloading(iterator.done(), [], dict.new()),
    )
  assert expect_error(rules.divert(
      make_state([#("n", same_target)]),
      name("n"),
      None,
    ))
    == kernel_error.TargetUnchanged(name("n"))
}

pub fn leave_and_unload_test() {
  let active =
    make_instance(
      ["ns/k"],
      ["ns/b", "ns/a"],
      bindings_for(["ns/b", "ns/a"], table([#("ns/a", "1"), #("ns/b", "2")])),
      Root,
      True,
      None,
      Active([Custom("g")], resolution([#("ns/k", "prov")])),
    )
  let s = make_state([#("n", active)])
  let assert Ok(#(s1, leave_actions)) = rules.leave(s, name("n"))
  assert leave_actions
    == [
      UnexposeService(key("ns/a"), name("n")),
      UnexposeService(key("ns/b"), name("n")),
    ]
  let n1 = must_get(s1, "n")
  assert is_unloading(n1)
  assert unloading_parts(n1)
    == #([Custom("g")], resolution([#("ns/k", "prov")]))
  assert bindings.table(n1.bindings) == table([#("ns/a", "1"), #("ns/b", "2")])

  let prov =
    make_instance(
      [],
      ["ns/k"],
      bindings_for(["ns/k"], table([#("ns/k", "v")])),
      Root,
      False,
      None,
      Unloading([Withdraw(key("ns/k"))], dict.new()),
    )
  let cons =
    make_instance(
      ["ns/k"],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "prov")])),
    )
  let relied_state = make_state([#("prov", prov), #("cons", cons)])
  assert expect_error(rules.unload(relied_state, name("prov")))
    == kernel_error.ReliedOn(name("prov"))

  let unloadable =
    make_instance(
      [],
      ["ns/a"],
      bindings_for(["ns/a"], table([#("ns/a", "3")])),
      Root,
      False,
      None,
      Unloading(
        [Restore(key("ns/a"), val("2")), Restore(key("ns/a"), val("1"))],
        dict.new(),
      ),
    )
  let u_state = make_state([#("n", unloadable)])
  let assert Ok(#(s2, unload_actions)) = rules.unload(u_state, name("n"))
  let n2 = must_get(s2, "n")
  assert is_inactive(n2)
  assert bindings.table(n2.bindings) == table([#("ns/a", "1")])
  assert unload_actions
    == [
      RunUndo(name("n"), Restore(key("ns/a"), val("2"))),
      RunUndo(name("n"), Restore(key("ns/a"), val("1"))),
      StopComponent(name("n")),
    ]
}

pub fn fail_test() {
  let reloading =
    make_instance(
      [],
      ["ns/out"],
      bindings_for(["ns/out"], table([#("ns/out", "kept")])),
      Root,
      False,
      None,
      Reloading(iterator.done(), [Custom("old")], dict.new()),
    )
  let s = make_state([#("n", reloading)])
  let assert Ok(s1) = rules.fail(s, name("n"), "boom")
  let n1 = must_get(s1, "n")
  assert n1.outcome == Some("boom")
  assert is_unloading(n1)
  assert unloading_parts(n1) == #([Custom("old")], dict.new())
  assert bindings.table(n1.bindings) == table([#("ns/out", "kept")])

  let active =
    make_instance(
      [],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  assert expect_error(rules.fail(make_state([#("a", active)]), name("a"), "x"))
    == kernel_error.NotReloading(name("a"))

  let failed_inactive =
    make_instance(
      [],
      [],
      bindings.empty([]),
      Root,
      False,
      Some("boom"),
      Inactive,
    )
  assert expect_error(rules.begin(
      make_state([#("f", failed_inactive)]),
      name("f"),
    ))
    == kernel_error.Failed(name("f"))
}

pub fn violations_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      bindings_for(["ns/k"], table([#("ns/k", "v")])),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let consumer =
    make_instance(
      ["ns/k"],
      [],
      bindings.empty([]),
      Root,
      False,
      None,
      Active([], resolution([#("ns/k", "prov")])),
    )
  assert invariant.violations(
      make_state([#("prov", provider), #("cons", consumer)]),
    )
    == []

  let missing_parent =
    make_state([
      #(
        "child",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Child(name("ghost")),
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert invariant.violations(missing_parent)
    == [ParentMissing(name("child"), name("ghost"))]

  let overlap =
    make_state([
      #(
        "a",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "b",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert invariant.violations(overlap)
    == [ProvisionOverlap(name("a"), name("b"), key("ns/k"))]

  let not_total =
    make_state([
      #(
        "n",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert invariant.violations(not_total)
    == [CommittedNotTotal(name("n"), key("ns/k"))]

  let extra_total =
    make_state([
      #(
        "n",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "n")])),
        ),
      ),
    ])
  assert invariant.violations(extra_total)
    == [CommittedNotTotal(name("n"), key("ns/k"))]

  let target_missing =
    make_state([
      #(
        "n",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "ghost")])),
        ),
      ),
    ])
  assert invariant.violations(target_missing)
    == [CommittedTargetMissing(name("n"), key("ns/k"), name("ghost"))]

  let target_inactive =
    make_state([
      #(
        "n",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "m")])),
        ),
      ),
      #(
        "m",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert invariant.violations(target_inactive)
    == [CommittedTargetInactive(name("n"), key("ns/k"), name("m"))]
}

pub fn step_self_drive_test() {
  let provider_effect =
    one_yield(update_for(["ns/k"], [#("ns/k", "v")]), Withdraw(key("ns/k")))
  let provider_component = make_component([], ["ns/k"], provider_effect)
  let consumer_effect =
    one_yield(
      update_for(["ns/out"], [#("ns/out", "cv")]),
      Withdraw(key("ns/out")),
    )
  let consumer_component = make_component(["ns/k"], ["ns/out"], consumer_effect)

  let #(s1, actions1) =
    step.step(state.empty(), Insert(name("prov"), provider_component), 64)
  assert actions1 == [ExposeService(key("ns/k"), name("prov"))]
  assert derivation.is_settled(s1)
  let prov1 = must_get(s1, "prov")
  assert is_active(prov1)
  assert bindings.table(prov1.bindings) == table([#("ns/k", "v")])
  assert active_parts(prov1) == #([Withdraw(key("ns/k"))], dict.new())

  let #(s2, actions2) =
    step.step(s1, Insert(name("cons"), consumer_component), 64)
  assert actions2 == [ExposeService(key("ns/out"), name("cons"))]
  assert derivation.is_settled(s2)
  let cons2 = must_get(s2, "cons")
  assert is_active(cons2)
  assert active_parts(cons2)
    == #([Withdraw(key("ns/out"))], resolution([#("ns/k", "prov")]))

  let #(s3, actions3) = step.step(s2, Retire(name("prov")), 64)
  assert derivation.is_settled(s3)
  assert actions3
    == [
      UnexposeService(key("ns/k"), name("prov")),
      UnexposeService(key("ns/out"), name("cons")),
      RunUndo(name("cons"), Withdraw(key("ns/out"))),
      StopComponent(name("cons")),
      RunUndo(name("prov"), Withdraw(key("ns/k"))),
      StopComponent(name("prov")),
    ]
  let prov3 = must_get(s3, "prov")
  assert prov3.retired
  assert is_inactive(prov3)
  assert bindings.table(prov3.bindings) == dict.new()
  let cons3 = must_get(s3, "cons")
  assert is_inactive(cons3)
  assert bindings.table(cons3.bindings) == dict.new()

  let #(rejected_state, rejected_actions) =
    step.step(state.empty(), Retire(name("missing")), 64)
  assert rejected_actions
    == [
      Reject(
        kernel_error.UnknownInstance(
          state.UnknownInstance(name: name("missing")),
        ),
      ),
    ]
  assert dict.is_empty(rejected_state.instances)
  assert rejected_state.next_generated == 0
}

pub fn undo_key_validation_test() {
  let provider =
    make_instance(
      [],
      ["ns/k"],
      bindings_for(["ns/k"], table([#("ns/k", "v")])),
      Root,
      False,
      None,
      Active([], dict.new()),
    )
  let consumer_reloading =
    make_instance(
      ["ns/k"],
      ["ns/out"],
      bindings.empty(keys(["ns/out"])),
      Root,
      False,
      None,
      Reloading(iterator.done(), [], resolution([#("ns/k", "prov")])),
    )
  let advance_state =
    make_state([#("prov", provider), #("cons", consumer_reloading)])
  let before_advance = state_data(advance_state)
  let update = update_for(["ns/out"], [#("ns/out", "new")])
  let bad_undo = Restore(key("ns/escape"), val("x"))
  assert expect_error(rules.advance(
      advance_state,
      name("cons"),
      update,
      bad_undo,
      iterator.done(),
    ))
    == kernel_error.UndeclaredUndoKey(name("cons"), key("ns/escape"))
  assert state_data(advance_state) == before_advance

  let divert_reloading =
    make_instance(
      ["ns/missing"],
      ["ns/out"],
      bindings.empty(keys(["ns/out"])),
      Root,
      False,
      None,
      Reloading(iterator.done(), [], resolution([#("ns/missing", "prov")])),
    )
  let divert_state = make_state([#("d", divert_reloading)])
  let before_divert = state_data(divert_state)
  assert expect_error(rules.divert(
      divert_state,
      name("d"),
      Some(#(update, bad_undo)),
    ))
    == kernel_error.UndeclaredUndoKey(name("d"), key("ns/escape"))
  assert state_data(divert_state) == before_divert

  let bad_unloading =
    make_instance(
      [],
      ["ns/a"],
      bindings_for(["ns/a"], table([#("ns/a", "1")])),
      Root,
      False,
      None,
      Unloading([bad_undo], dict.new()),
    )
  let unload_state = make_state([#("u", bad_unloading)])
  let before_unload = state_data(unload_state)
  assert expect_error(rules.unload(unload_state, name("u")))
    == kernel_error.UndeclaredUndoKey(name("u"), key("ns/escape"))
  assert state_data(unload_state) == before_unload
}

pub fn fuel_explicit_test() {
  let update = update_for(["ns/out"], [#("ns/out", "v")])
  let steps = repeat_list(#(update, Withdraw(key("ns/out"))), 20)
  let component = make_component([], ["ns/out"], script_iterator(steps))
  let input_with_other =
    make_state([
      #(
        "other",
        make_instance([], [], bindings.empty([]), Root, False, None, Inactive),
      ),
    ])

  let #(rejected_state, rejected_actions) =
    step.step(input_with_other, Insert(name("long"), component), 12)
  assert rejected_actions == [Reject(kernel_error.StepLimitExceeded)]
  assert state_data(rejected_state) == state_data(input_with_other)

  let #(settled_state, actions) =
    step.step(input_with_other, Insert(name("long"), component), 64)
  assert derivation.is_settled(settled_state)
  assert actions == [ExposeService(key("ns/out"), name("long"))]
  let long = must_get(settled_state, "long")
  assert is_active(long)
  assert bindings.table(long.bindings) == table([#("ns/out", "v")])
}
