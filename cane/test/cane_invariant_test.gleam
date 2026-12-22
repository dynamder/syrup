import cane/action.{
  type Action, ExposeService, Reject, RunUndo, StopComponent, UnexposeService,
}
import cane/bindings
import cane/component.{type Component, Component as ComponentCtor}
import cane/equiv
import cane/event.{Insert, Retire}
import cane/instance.{
  type Instance, type Lifecycle, type Parent, Active, Child, Inactive,
  Instance as InstanceCtor, Reloading, Root, Unloading,
}
import cane/instance_name
import cane/invariant.{
  CommittedNotTotal, CommittedTargetInactive, CommittedTargetMissing,
  ParentMissing, ProvisionOverlap, violations,
}
import cane/iterator.{type Iterator, Raise, Yield}
import cane/kernel_error
import cane/service_key
import cane/service_value
import cane/state
import cane/step.{Abort, Land}
import cane/table.{type Resolution, type Table}
import cane/undo.{type Undo, Custom, Restore, Withdraw}
import cane/update
import gleam/dict
import gleam/list
import gleam/option.{type Option, None, Some}
import support/harness.{
  ByEvent, ByRule, RAdvance, RBegin, RFinish, RInsert, RLeave, RRetire, RUnload,
  fuel_for, step_checked,
}
import support/model

fn key(raw: String) -> service_key.ServiceKey {
  let assert Ok(parsed) = service_key.new(raw)
  parsed
}

fn keys(raws: List(String)) -> List(service_key.ServiceKey) {
  list.map(raws, key)
}

fn name(raw: String) -> instance_name.InstanceName {
  let assert Ok(parsed) = instance_name.new(raw)
  parsed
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

fn bindings_for(provides: List(String), bound: Table) -> bindings.Bindings {
  let assert Ok(update_value) = update.new(keys(provides), bound)
  bindings.from_update(update_value)
}

fn update_for(
  provides: List(String),
  entries: List(#(String, String)),
) -> update.Update {
  let assert Ok(update_value) = update.new(keys(provides), table(entries))
  update_value
}

fn make_component(
  deps: List(String),
  provides: List(String),
  effect: Iterator,
) -> Component {
  ComponentCtor(deps: keys(deps), provides: keys(provides), effect: effect)
}

fn make_instance_full(
  deps: List(String),
  provides: List(String),
  effect: Iterator,
  binds: bindings.Bindings,
  parent: Parent,
  retired: Bool,
  outcome: Option(String),
  lifecycle: Lifecycle,
) -> Instance {
  InstanceCtor(
    deps: keys(deps),
    provides: keys(provides),
    effect: effect,
    parent: parent,
    bindings: binds,
    retired: retired,
    outcome: outcome,
    state: lifecycle,
  )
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
  make_instance_full(
    deps,
    provides,
    iterator.done(),
    binds,
    parent,
    retired,
    outcome,
    lifecycle,
  )
}

fn make_state_with(
  instances: List(#(String, Instance)),
  unowned: Table,
  next_generated: Int,
) -> state.State {
  state.State(
    instances: dict.from_list(
      list.map(instances, fn(entry) { #(name(entry.0), entry.1) }),
    ),
    unowned: unowned,
    next_generated: next_generated,
  )
}

fn make_state(instances: List(#(String, Instance))) -> state.State {
  make_state_with(instances, dict.new(), 0)
}

fn must_get(s: state.State, raw: String) -> Instance {
  let assert Ok(instance) = state.lookup(s, name(raw))
  instance
}

fn is_inactive(instance: Instance) -> Bool {
  case instance.state {
    Inactive -> True
    _ -> False
  }
}

fn is_active(instance: Instance) -> Bool {
  case instance.state {
    Active(_, _) -> True
    _ -> False
  }
}

fn is_reloading(instance: Instance) -> Bool {
  case instance.state {
    Reloading(_, _, _) -> True
    _ -> False
  }
}

fn is_unloading(instance: Instance) -> Bool {
  case instance.state {
    Unloading(_, _) -> True
    _ -> False
  }
}

fn script_iterator(steps: List(#(update.Update, Undo))) -> Iterator {
  case steps {
    [] -> iterator.done()
    [#(recorded_update, undo), ..rest] ->
      iterator.from_fn(fn(_ctx) {
        Some(Yield(recorded_update, undo, script_iterator(rest)))
      })
  }
}

fn one_yield(recorded_update: update.Update, undo: Undo) -> Iterator {
  script_iterator([#(recorded_update, undo)])
}

fn sentinel_raise() -> Iterator {
  iterator.from_fn(fn(_ctx) { Some(Raise("SENTINEL")) })
}

fn expect_model_error(
  old_state: state.State,
  new_state: state.State,
  actions: List(Action),
) -> model.ActionModelError {
  let action_model = model.action_model_from_state(old_state)
  let assert Error(error) =
    model.action_model_check(action_model, old_state, new_state, actions)
  error
}

pub fn def63_parent_missing_test() {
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
  assert violations(missing_parent)
    == [ParentMissing(name("child"), name("ghost"))]

  let existing_parent =
    make_state([
      #(
        "parent",
        make_instance([], [], bindings.empty([]), Root, False, None, Inactive),
      ),
      #(
        "child",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Child(name("parent")),
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert violations(existing_parent) == []
}

pub fn def63_provision_overlap_test() {
  let inactive_overlap =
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
  assert violations(inactive_overlap)
    == [ProvisionOverlap(name("a"), name("b"), key("ns/k"))]

  let retired_overlap =
    make_state([
      #(
        "a",
        make_instance(
          [],
          ["ns/k"],
          bindings_for(["ns/k"], table([#("ns/k", "v")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
      #(
        "b",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          True,
          None,
          Inactive,
        ),
      ),
    ])
  assert violations(retired_overlap)
    == [ProvisionOverlap(name("a"), name("b"), key("ns/k"))]

  let disjoint =
    make_state([
      #(
        "a",
        make_instance(
          [],
          ["ns/a"],
          bindings.empty(keys(["ns/a"])),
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
          ["ns/b"],
          bindings.empty(keys(["ns/b"])),
          Root,
          True,
          None,
          Inactive,
        ),
      ),
    ])
  assert violations(disjoint) == []
}

pub fn def63_committed_total_test() {
  let missing_key =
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
  assert violations(missing_key) == [CommittedNotTotal(name("n"), key("ns/k"))]

  let extra_key =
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
          Active([], dict.new()),
        ),
      ),
    ])
  assert violations(extra_key) == [CommittedNotTotal(name("n"), key("ns/k"))]

  let total =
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
          Active([], dict.new()),
        ),
      ),
    ])
  assert violations(total) == []
}

pub fn def63_committed_target_missing_test() {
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
  assert violations(target_missing)
    == [CommittedTargetMissing(name("n"), key("ns/k"), name("ghost"))]

  let target_present =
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
          Unloading([], dict.new()),
        ),
      ),
    ])
  assert violations(target_present) == []
}

pub fn def63_committed_target_inactive_test() {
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
  assert violations(target_inactive)
    == [CommittedTargetInactive(name("n"), key("ns/k"), name("m"))]

  let target_reloading =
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
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
    ])
  assert violations(target_reloading) == []

  let target_active =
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
          Active([], dict.new()),
        ),
      ),
    ])
  assert violations(target_active) == []
}

pub fn def63_well_formed_and_non_clauses_test() {
  assert violations(state.empty()) == []

  let committed_differs_from_target =
    make_state([
      #(
        "prov",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
      #(
        "cons",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "prov")])),
        ),
      ),
    ])
  assert violations(committed_differs_from_target) == []

  let provider_reloading =
    make_state([
      #(
        "prov",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
      #(
        "cons",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "prov")])),
        ),
      ),
    ])
  assert violations(provider_reloading) == []

  let failed_active =
    make_state([
      #(
        "n",
        make_instance(
          [],
          ["ns/a"],
          bindings.empty(keys(["ns/a"])),
          Root,
          False,
          Some("boom"),
          Active([], dict.new()),
        ),
      ),
    ])
  assert violations(failed_active) == []

  let empty_sigma =
    make_state([
      #(
        "n",
        make_instance(
          [],
          ["ns/a"],
          bindings.empty(keys(["ns/a"])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert violations(empty_sigma) == []
}

pub fn equiv_state_view_and_bounded_observation_test() {
  let provides = ["ns/a"]
  let u1 = update_for(provides, [#("ns/a", "1")])
  let u2 = update_for(provides, [#("ns/a", "2")])
  let effect_state = fn(effect: Iterator) -> state.State {
    make_state([
      #(
        "n",
        make_instance_full(
          [],
          provides,
          effect,
          bindings.empty(keys(provides)),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
    ])
  }
  let done_state = effect_state(iterator.done())
  let one_state = effect_state(script_iterator([#(u1, Withdraw(key("ns/a")))]))
  let two_state =
    effect_state(
      script_iterator([
        #(u1, Withdraw(key("ns/a"))),
        #(u2, Restore(key("ns/a"), val("1"))),
      ]),
    )

  assert equiv.state_view(done_state) == equiv.state_view(one_state)
  assert equiv.state_view(one_state) == equiv.state_view(two_state)

  assert equiv.states_equiv(done_state, one_state, iterator.next, 0)
  assert !equiv.states_equiv(done_state, one_state, iterator.next, 1)
  assert equiv.states_equiv(one_state, two_state, iterator.next, 1)
  assert !equiv.states_equiv(one_state, two_state, iterator.next, 2)
  assert equiv.states_equiv(one_state, one_state, iterator.next, 3)

  let raise_state = fn(reason: String) -> state.State {
    effect_state(iterator.from_fn(fn(_ctx) { Some(Raise(reason)) }))
  }
  assert equiv.state_view(raise_state("boom")) == equiv.state_view(done_state)
  assert equiv.states_equiv(
    raise_state("boom"),
    raise_state("boom"),
    iterator.next,
    1,
  )
  assert !equiv.states_equiv(
    raise_state("boom"),
    raise_state("bang"),
    iterator.next,
    1,
  )

  let done_before = equiv.state_view(done_state)
  let outcome = equiv.states_equiv(done_state, one_state, iterator.next, 3)
  assert !outcome
  assert equiv.state_view(done_state) == done_before

  let with_meta =
    make_state_with(
      [
        #(
          "n",
          make_instance_full(
            [],
            provides,
            iterator.done(),
            bindings.empty(keys(provides)),
            Root,
            False,
            None,
            Inactive,
          ),
        ),
      ],
      table([#("ns/u", "v")]),
      7,
    )
  assert equiv.state_view(with_meta) != equiv.state_view(done_state)
  assert !equiv.states_equiv(with_meta, done_state, iterator.next, 1)

  let reloading_state = fn(remaining: Iterator) -> state.State {
    make_state([
      #(
        "n",
        make_instance_full(
          [],
          [],
          iterator.done(),
          bindings.empty([]),
          Root,
          False,
          None,
          Reloading(remaining, [], dict.new()),
        ),
      ),
    ])
  }
  let remaining_done = reloading_state(iterator.done())
  let remaining_yield =
    reloading_state(script_iterator([#(update_for([], []), Custom("x"))]))
  assert equiv.state_view(remaining_done) == equiv.state_view(remaining_yield)
  assert equiv.states_equiv(remaining_done, remaining_yield, iterator.next, 0)
  assert !equiv.states_equiv(remaining_done, remaining_yield, iterator.next, 1)
}

pub fn support_set_test() {
  assert model.support_set(state.empty()) == []

  let declarations =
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
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "ghost")])),
        ),
      ),
      #(
        "c",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          True,
          None,
          Inactive,
        ),
      ),
      #(
        "d",
        make_instance(
          ["ns/missing"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "e",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Child(name("a")),
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "f",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Child(name("d")),
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "g",
        make_instance(
          ["ns/g"],
          ["ns/g"],
          bindings.empty(keys(["ns/g"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "h",
        make_instance(
          [],
          ["ns/h"],
          bindings.empty(keys(["ns/h"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
      #(
        "i",
        make_instance(
          ["ns/h"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
    ])
  assert model.support_set(declarations)
    == [name("a"), name("b"), name("e"), name("h"), name("i")]
}

pub fn step_checked_event_script_test() {
  let ctx0 =
    model.model_ctx_new(state.empty(), iterator.next, 4, fuel_for(8, 8), None)
  let prov_component =
    make_component(
      [],
      ["ns/k"],
      one_yield(update_for(["ns/k"], [#("ns/k", "v")]), Withdraw(key("ns/k"))),
    )
  let cons_component =
    make_component(
      ["ns/k"],
      ["ns/out"],
      one_yield(
        update_for(["ns/out"], [#("ns/out", "cv")]),
        Withdraw(key("ns/out")),
      ),
    )
  let #(s1, actions1, ctx1) =
    step_checked(
      state.empty(),
      ByEvent(Insert(name("prov"), prov_component), Land),
      ctx0,
    )
  assert actions1 == [ExposeService(key("ns/k"), name("prov"))]
  assert is_active(must_get(s1, "prov"))

  let #(s2, actions2, ctx2) =
    step_checked(s1, ByEvent(Insert(name("cons"), cons_component), Land), ctx1)
  assert actions2 == [ExposeService(key("ns/out"), name("cons"))]

  let #(s3, actions3, ctx3) =
    step_checked(s2, ByEvent(Retire(name("prov")), Land), ctx2)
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
  let cons3 = must_get(s3, "cons")
  assert is_inactive(prov3)
  assert is_inactive(cons3)
  assert bindings.table(prov3.bindings) == dict.new()
  assert bindings.table(cons3.bindings) == dict.new()

  let #(s4, actions4, _ctx4) =
    step_checked(s3, ByEvent(Retire(name("missing")), Land), ctx3)
  assert actions4
    == [
      Reject(
        kernel_error.UnknownInstance(
          state.UnknownInstance(name: name("missing")),
        ),
      ),
    ]
  assert equiv.state_view(s4) == equiv.state_view(s3)
}

pub fn step_checked_rule_script_and_models_test() {
  let ctx0 =
    model.model_ctx_new(state.empty(), iterator.next, 4, fuel_for(8, 8), None)
  let component = make_component([], ["ns/a", "ns/b"], iterator.done())
  let #(s1, actions1, ctx1) =
    step_checked(state.empty(), ByRule(RInsert(name("p"), component)), ctx0)
  assert actions1 == []
  assert is_inactive(must_get(s1, "p"))

  let #(s2, actions2, ctx2) = step_checked(s1, ByRule(RBegin(name("p"))), ctx1)
  assert actions2 == []
  assert is_reloading(must_get(s2, "p"))

  let u1 = update_for(["ns/a", "ns/b"], [#("ns/a", "1")])
  let #(s3, actions3, ctx3) =
    step_checked(
      s2,
      ByRule(RAdvance(name("p"), u1, Withdraw(key("ns/a")), iterator.done())),
      ctx2,
    )
  assert actions3 == []

  let u2 = update_for(["ns/a", "ns/b"], [#("ns/a", "1"), #("ns/b", "2")])
  let #(s4, actions4, ctx4) =
    step_checked(
      s3,
      ByRule(RAdvance(name("p"), u2, Withdraw(key("ns/b")), iterator.done())),
      ctx3,
    )
  assert actions4 == []

  let #(s5, actions5, ctx5) = step_checked(s4, ByRule(RFinish(name("p"))), ctx4)
  assert actions5
    == [
      ExposeService(key("ns/a"), name("p")),
      ExposeService(key("ns/b"), name("p")),
    ]
  assert is_active(must_get(s5, "p"))

  let #(s6, actions6, ctx6) = step_checked(s5, ByRule(RRetire(name("p"))), ctx5)
  assert actions6 == []

  let #(s7, actions7, ctx7) = step_checked(s6, ByRule(RLeave(name("p"))), ctx6)
  assert actions7
    == [
      UnexposeService(key("ns/a"), name("p")),
      UnexposeService(key("ns/b"), name("p")),
    ]
  assert is_unloading(must_get(s7, "p"))

  let #(s8, actions8, ctx8) = step_checked(s7, ByRule(RUnload(name("p"))), ctx7)
  assert actions8
    == [
      RunUndo(name("p"), Withdraw(key("ns/b"))),
      RunUndo(name("p"), Withdraw(key("ns/a"))),
      StopComponent(name("p")),
    ]
  let p8 = must_get(s8, "p")
  assert is_inactive(p8)
  assert bindings.table(p8.bindings) == dict.new()

  assert model.episodes_of(ctx8.episodes, name("p"))
    == [model.Episode(name: name("p"), begin_step: 2, end_step: Some(8))]
  let replay_entries = model.replay_entries(ctx8.replay)
  assert list.length(replay_entries) == 2
  assert list.length(model.replay_entries_between(replay_entries, 3, 4)) == 1
  assert model.replay_tables(dict.new(), replay_entries)
    == dict.from_list([
      #(name("p"), table([#("ns/a", "1"), #("ns/b", "2")])),
    ])
}

pub fn sentinel_iterator_branch_test() {
  let provides = ["ns/k"]
  let abort_base =
    make_instance_full(
      [],
      provides,
      iterator.done(),
      bindings.empty(keys(provides)),
      Root,
      True,
      None,
      Reloading(
        iterator.owned_by(sentinel_raise(), name("n")),
        [Custom("old")],
        dict.new(),
      ),
    )
  let abort_state = make_state([#("n", abort_base)])
  let abort_ctx0 =
    model.model_ctx_new(abort_state, iterator.next, 4, fuel_for(2, 4), None)
  let #(after_abort, _abort_actions, _abort_ctx) =
    step_checked(abort_state, ByEvent(Retire(name("n")), Abort), abort_ctx0)
  let n_abort = must_get(after_abort, "n")
  assert is_inactive(n_abort)
  assert n_abort.outcome == None
  assert bindings.table(n_abort.bindings) == dict.new()

  let landing_update = update_for(provides, [#("ns/k", "landed")])
  let land_base =
    make_instance_full(
      [],
      provides,
      iterator.done(),
      bindings.empty(keys(provides)),
      Root,
      True,
      None,
      Reloading(
        iterator.owned_by(
          one_yield(landing_update, Custom("SENTINEL")),
          name("n"),
        ),
        [Custom("old")],
        dict.new(),
      ),
    )
  let land_state = make_state([#("n", land_base)])
  let ctx0 =
    model.model_ctx_new(land_state, iterator.next, 4, fuel_for(4, 4), None)
  let #(after_land, land_actions, _ctx1) =
    step_checked(land_state, ByEvent(Retire(name("n")), Land), ctx0)
  let n_land = must_get(after_land, "n")
  assert is_inactive(n_land)
  assert n_land.outcome == None
  assert bindings.table(n_land.bindings) == table([#("ns/k", "landed")])
  assert land_actions
    == [
      RunUndo(name("n"), Custom("SENTINEL")),
      RunUndo(name("n"), Custom("old")),
      StopComponent(name("n")),
    ]
}

pub fn action_model_expose_errors_test() {
  let reloading =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(reloading, reloading, [
      ExposeService(key("ns/k"), name("p")),
    ])
    == model.ExposeNotActive(name("p"), key("ns/k"))

  let old_inactive =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings.empty(keys(["ns/a", "ns/b"])),
          Root,
          False,
          None,
          Inactive,
        ),
      ),
    ])
  let active_partial =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(["ns/a", "ns/b"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(old_inactive, active_partial, [
      ExposeService(key("ns/b"), name("p")),
    ])
    == model.ExposeKeyUnbound(name("p"), key("ns/b"))

  let active_a =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(active_a, active_a, [
      ExposeService(key("ns/a"), name("p")),
      ExposeService(key("ns/a"), name("p")),
    ])
    == model.ExposeDuplicate(name("p"), key("ns/a"))

  let active_both =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(
            ["ns/a", "ns/b"],
            table([#("ns/a", "1"), #("ns/b", "2")]),
          ),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(active_a, active_both, [
      ExposeService(key("ns/b"), name("p")),
    ])
    == model.ExposeWhileActive(name("p"), key("ns/b"))

  assert expect_model_error(old_inactive, active_both, [
      ExposeService(key("ns/b"), name("p")),
      ExposeService(key("ns/a"), name("p")),
    ])
    == model.ExposeItemsMismatch(name("p"))

  assert expect_model_error(old_inactive, active_both, [])
    == model.VisibilityMismatch
}

pub fn action_model_unexpose_errors_test() {
  let reloading =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/k"],
          bindings.empty(keys(["ns/k"])),
          Root,
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(reloading, reloading, [
      UnexposeService(key("ns/k"), name("p")),
    ])
    == model.UnexposeNotActive(name("p"), key("ns/k"))

  let active_partial =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(["ns/a", "ns/b"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  let unloading_partial =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(["ns/a", "ns/b"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(active_partial, unloading_partial, [
      UnexposeService(key("ns/b"), name("p")),
    ])
    == model.UnexposeKeyUnbound(name("p"), key("ns/b"))

  assert expect_model_error(active_partial, unloading_partial, [])
    == model.VisibilityMismatch

  let active_both =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(
            ["ns/a", "ns/b"],
            table([#("ns/a", "1"), #("ns/b", "2")]),
          ),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  let unloading_both =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a", "ns/b"],
          bindings_for(
            ["ns/a", "ns/b"],
            table([#("ns/a", "1"), #("ns/b", "2")]),
          ),
          Root,
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(active_both, unloading_both, [
      UnexposeService(key("ns/b"), name("p")),
      UnexposeService(key("ns/a"), name("p")),
    ])
    == model.UnexposeItemsMismatch(name("p"))

  let overlapping =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
      #(
        "q",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "2")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(overlapping, overlapping, [
      UnexposeService(key("ns/a"), name("p")),
    ])
    == model.UnexposeNotVisible(name("p"), key("ns/a"))
}

pub fn action_model_unload_errors_test() {
  let prov_old =
    make_state([
      #(
        "prov",
        make_instance(
          [],
          ["ns/k"],
          bindings_for(["ns/k"], table([#("ns/k", "v")])),
          Root,
          False,
          None,
          Unloading([Withdraw(key("ns/k"))], dict.new()),
        ),
      ),
      #(
        "cons",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "prov")])),
        ),
      ),
    ])
  let prov_new =
    make_state([
      #(
        "prov",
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
        "cons",
        make_instance(
          ["ns/k"],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Active([], resolution([#("ns/k", "prov")])),
        ),
      ),
    ])
  assert expect_model_error(prov_old, prov_new, [
      RunUndo(name("prov"), Withdraw(key("ns/k"))),
      StopComponent(name("prov")),
    ])
    == model.UnloadWhileReliedOn(name("prov"), name("cons"))

  let stack_old = fn(stack: List(Undo)) -> state.State {
    make_state([
      #(
        "p",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Unloading(stack, dict.new()),
        ),
      ),
    ])
  }
  let stack_new =
    make_state([
      #(
        "p",
        make_instance([], [], bindings.empty([]), Root, False, None, Inactive),
      ),
    ])
  let two_stack_old = stack_old([Custom("a"), Custom("b")])
  assert expect_model_error(two_stack_old, stack_new, [
      RunUndo(name("p"), Custom("b")),
      RunUndo(name("p"), Custom("a")),
      StopComponent(name("p")),
    ])
    == model.UndoStackMismatch(name("p"))
  assert expect_model_error(two_stack_old, stack_new, [
      RunUndo(name("p"), Custom("a")),
      StopComponent(name("p")),
    ])
    == model.UndoStackMismatch(name("p"))
  assert expect_model_error(two_stack_old, stack_new, [
      RunUndo(name("p"), Custom("a")),
      RunUndo(name("p"), Custom("a")),
      RunUndo(name("p"), Custom("b")),
      StopComponent(name("p")),
    ])
    == model.UndoStackMismatch(name("p"))

  let one_old = stack_old([Custom("a")])
  assert expect_model_error(one_old, stack_new, [
      RunUndo(name("p"), Custom("a")),
    ])
    == model.UnloadWithoutStop(name("p"))
  assert expect_model_error(one_old, stack_new, [
      StopComponent(name("p")),
      RunUndo(name("p"), Custom("a")),
    ])
    == model.UndoAfterStop(name("p"))
  assert expect_model_error(one_old, stack_new, [
      StopComponent(name("p")),
      StopComponent(name("p")),
    ])
    == model.DuplicateStop(name("p"))

  let ghost_stop =
    expect_model_error(state.empty(), state.empty(), [
      StopComponent(name("ghost")),
    ])
  assert ghost_stop == model.UnloadWhileInactive(name("ghost"))

  let divert_old =
    make_state([
      #(
        "p",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
    ])
  let divert_new =
    make_state([
      #(
        "p",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(divert_old, divert_new, [
      RunUndo(name("p"), Custom("x")),
      StopComponent(name("p")),
    ])
    == model.UnexpectedUnload(name("p"))

  let end_reloading =
    make_state([
      #(
        "p",
        make_instance(
          [],
          [],
          bindings.empty([]),
          Root,
          False,
          None,
          Reloading(iterator.done(), [], dict.new()),
        ),
      ),
    ])
  assert expect_model_error(one_old, end_reloading, [
      RunUndo(name("p"), Custom("a")),
      StopComponent(name("p")),
    ])
    == model.UnloadWhileUnsettled(name("p"))
}

pub fn action_model_reject_errors_test() {
  let active =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Active([], dict.new()),
        ),
      ),
    ])
  let unexpose_expected =
    make_state([
      #(
        "p",
        make_instance(
          [],
          ["ns/a"],
          bindings_for(["ns/a"], table([#("ns/a", "1")])),
          Root,
          False,
          None,
          Unloading([], dict.new()),
        ),
      ),
    ])
  let error = kernel_error.NotRetired(name("p"))
  assert expect_model_error(active, active, [
      Reject(error),
      ExposeService(key("ns/a"), name("p")),
    ])
    == model.RejectWithExtraActions
  assert expect_model_error(active, unexpose_expected, [Reject(error)])
    == model.RejectChangedVisibility
}
