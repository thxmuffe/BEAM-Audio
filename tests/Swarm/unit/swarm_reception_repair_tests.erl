-module(swarm_reception_repair_tests).
-include_lib("eunit/include/eunit.hrl").

%% A live worker never needs a repair timer. DOWN clears its view at once.
%% If the supervisor cannot supply a replacement yet, the retry is armed;
%% after binding the replacement there is no further periodic work.
repair_only_while_unbound_test() ->
    URL= <<"ws://127.0.0.1:7777/reception">>,Parent=self(),
    First=spawn(fun worker/0),
    Replacement=spawn(fun worker/0),
    Sup=spawn(fun() -> supervisor_stub(Parent,URL,First) end),
    true=register(swarm_reception_sup,Sup),
    {ok,Graph}=swarm_local_graph:start_link(),
    _=swarm_published_state:open(swarm_reception_state),
    try
        Initial=#{id => <<"device">>,rejected => 0,session => <<"session">>,urls => [URL],mailbox => <<"mailbox">>,
                  aliases => [<<"alias">>],routes => #{},bound => #{},views => #{},retry => undefined},
        {noreply,Bound}=swarm_reception:handle_continue(bind,Initial),
        ?assertMatch(#{bound := #{URL := First},retry := undefined},Bound),
        First ! {check,self()},
        receive {opened,First,[<<"mailbox">>,<<"alias">>]} -> ok after 1000 -> error(mailboxes_not_opened) end,
        set_worker(Sup,undefined),
        exit(First,kill),
        Down=receive {{connection_down,URL},_,process,First,_}=D -> D after 1000 -> error(no_worker_monitor) end,
        {noreply,Missing}=swarm_reception:handle_info(Down,Bound),
        #{bound := Empty,retry := Timer,views := #{URL := #{connected := false}}}=Missing,
        ?assertEqual(#{},Empty),
        ?assert(is_reference(Timer)),
        receive ensure_attempt -> ok after 1000 -> error(no_immediate_repair) end,
        set_worker(Sup,Replacement),
        Timeout=receive {timeout,Timer,repair}=T -> T after 1500 -> error(no_repair_retry) end,
        {noreply,Repaired}=swarm_reception:handle_info(Timeout,Missing),
        ?assertMatch(#{bound := #{URL := Replacement},retry := undefined},Repaired),
        Replacement ! {check,self()},
        receive {opened,Replacement,[<<"mailbox">>,<<"alias">>]} -> ok after 1000 -> error(mailboxes_not_restored) end,
        ?assertEqual({noreply,Repaired},swarm_reception:handle_info(Timeout,Repaired))
    after gen_server:stop(Graph),[exit(P,kill) || P <- [Sup,First,Replacement]] end.

worker() -> worker([]).
worker(Opened) ->
    receive
        {'$gen_cast',{open,_,Mailbox,_}} -> worker(Opened++[Mailbox]);
        {check,From} -> From ! {opened,self(),Opened},worker(Opened);
        _ -> worker(Opened)
    end.

set_worker(Sup,Pid) ->
    Sup ! {set_worker,Pid},
    receive worker_set -> ok after 1000 -> error(supervisor_stub_timeout) end.

supervisor_stub(Parent,URL,Pid) ->
    receive
        {set_worker,Next} -> Parent ! worker_set,supervisor_stub(Parent,URL,Next);
        {'$gen_call',From,which_children} ->
            Children=case Pid of undefined -> [];_ -> [{URL,Pid,worker,[]}] end,
            gen_server:reply(From,Children),supervisor_stub(Parent,URL,Pid);
        {'$gen_call',From,{start_child,_}} ->
            Parent ! ensure_attempt,gen_server:reply(From,{error,restarting}),supervisor_stub(Parent,URL,Pid)
    end.
