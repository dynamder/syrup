-module(cane_runtime_ffi).

-export([
    spawn_monitor/1,
    spawn_linked_monitor/1,
    await/4,
    demonitor/1,
    kill/1,
    trap_exits/0,
    send/2,
    send_tagged/3,
    receive_message/1,
    request/3,
    send_call/2
]).

spawn_monitor(Fun) ->
    Parent = self(),
    Tag = make_ref(),
    {Pid, Ref} = erlang:spawn_monitor(fun() ->
        Value = Fun(self()),
        Parent ! {task_result, Tag, Value},
        ok
    end),
    {Pid, Ref, Tag}.

spawn_linked_monitor(Fun) ->
    Parent = self(),
    Tag = make_ref(),
    {Pid, Ref} = erlang:spawn_opt(fun() ->
        Value = Fun(self()),
        Parent ! {task_result, Tag, Value},
        ok
    end, [link, monitor]),
    {Pid, Ref, Tag}.

await(Pid, Ref, Tag, Timeout) ->
    receive
        {task_result, Tag, Value} ->
            erlang:demonitor(Ref, [flush]),
            {task_returned, Value};
        {'DOWN', Ref, process, Pid, Reason} ->
            {task_crashed, Reason}
    after Timeout ->
        erlang:demonitor(Ref, [flush]),
        exit(Pid, kill),
        task_timed_out
    end.

demonitor(Ref) ->
    erlang:demonitor(Ref, [flush]),
    nil.

kill(Pid) ->
    exit(Pid, kill),
    nil.

trap_exits() ->
    process_flag(trap_exit, true),
    nil.

send(Pid, Message) ->
    Pid ! Message,
    nil.

send_tagged(Pid, Tag, Value) ->
    Pid ! {Tag, Value},
    nil.

receive_message(Timeout) ->
    receive
        Message -> {some, Message}
    after Timeout ->
        none
    end.

request(Pid, Message, Timeout) ->
    Self = self(),
    Tag = make_ref(),
    Pid ! {call, Self, Tag, Message},
    receive
        {Tag, Reply} -> {replied, Reply}
    after Timeout ->
        timed_out
    end.

send_call(Pid, Message) ->
    Pid ! {call, self(), make_ref(), Message},
    nil.
