-module(cane_runtime_ffi).
-export([identity/1, guard/1, new_subject/0, send/2, call/3, receive_message/2,
         stop_supervisor/2, spawn_custom/2, register_undo/1, subject_pid/1,
         monitor_process/1, demonitor_process/1, link_process/1,
         safe_call/3, kill_process/1, actor_select_monitored/3, println/1]).

identity(Value) -> Value.
guard(Fun) -> try {ok, Fun()} catch C:R -> {error, detail(C, R)} end.
detail(C, R) -> iolist_to_binary(io_lib:format("~p:~p", [C, R])).
new_subject() -> 'gleam@erlang@process':new_subject().
send(S, M) -> 'gleam@erlang@process':send(S, M).
call(S, T, F) -> 'gleam@erlang@process':call(S, T, F).
receive_message(S, T) -> 'gleam@erlang@process':'receive'(S, T).
stop_supervisor(P, T) ->
    unlink(P),
    try gen_server:stop(P, shutdown, T) catch _:_ -> ok end,
    nil.
spawn_custom(Fun, Deliver) ->
    spawn(fun() -> coordinate_custom(Fun, Deliver) end),
    nil.
coordinate_custom(Fun, Deliver) ->
    Parent = self(),
    {Pid, Ref} = spawn_monitor(fun() ->
        Result = run_custom(Fun),
        Parent ! {cane_custom_result, Result}
    end),
    receive
        {cane_custom_result, Result} -> Deliver(Result);
        {'DOWN', Ref, process, Pid, Reason} ->
            Deliver({error, {detail(exit, Reason), []}})
    end.
run_custom(Fun) ->
    put(cane_custom_undos, []),
    try
        Value = Fun(),
        {ok, {Value, lists:reverse(get(cane_custom_undos))}}
    catch C:R ->
        {error, {detail(C, R), lists:reverse(get(cane_custom_undos))}}
    after
        erase(cane_custom_undos)
    end.
register_undo(Undo) ->
    case get(cane_custom_undos) of
        undefined -> put(cane_custom_undos, [Undo]);
        Undos -> put(cane_custom_undos, [Undo | Undos])
    end,
    nil.
subject_pid({subject, Pid, _}) -> Pid.
monitor_process(Pid) -> erlang:monitor(process, Pid).
link_process(Pid) ->
    erlang:link(Pid),
    nil.
demonitor_process(Ref) ->
    erlang:demonitor(Ref, [flush]),
    nil.
safe_call(Subject, Timeout, MakeRequest) ->
    case Subject of
        {subject, Pid, _} ->
            Tag = make_ref(),
            ReplySubject = {subject, self(), Tag},
            Monitor = erlang:monitor(process, Pid),
            try
                'gleam@erlang@process':send(Subject, MakeRequest(ReplySubject)),
                receive
                    {Tag, Reply} -> {ok, Reply};
                    {'DOWN', Monitor, process, Pid, Reason} ->
                        {error, callee_down_reason(Reason)}
                after Timeout ->
                    {error, <<"timeout">>}
                end
            after
                erlang:demonitor(Monitor, [flush])
            end;
        _ ->
            {error, <<"invalid subject">>}
    end.
kill_process(Pid) ->
    exit(Pid, kill),
    nil.
println(Text) ->
    io:format("~ts~n", [Text]),
    nil.
callee_down_reason(normal) -> <<"callee stopped normally">>;
callee_down_reason(killed) -> <<"callee killed">>;
callee_down_reason(Reason) ->
    iolist_to_binary(io_lib:format("callee exited: ~p", [Reason])).
actor_select_monitored(Initialised, Subject, OnDown) ->
    Selector0 = 'gleam@erlang@process':select(
        'gleam@erlang@process':new_selector(), Subject),
    Selector1 = 'gleam@erlang@process':select_monitors(Selector0, fun(Down) ->
        case Down of
            {process_down, Ref, Pid, ExitReason} ->
                OnDown(Pid, Ref, monitor_reason(ExitReason))
        end
    end),
    'gleam@otp@actor':selecting(Initialised, Selector1).
monitor_reason({abnormal, Reason}) ->
    iolist_to_binary(io_lib:format("~p", [Reason]));
monitor_reason(normal) -> <<"normal">>;
monitor_reason(killed) -> <<"killed">>.
