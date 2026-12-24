-module(cane_runtime_ffi).
-export([identity/1, guard/1, new_subject/0, send/2, call/3, receive_message/2,
         stop_supervisor/2, spawn_custom/2, register_undo/1]).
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
