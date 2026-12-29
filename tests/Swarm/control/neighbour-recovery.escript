#!/usr/bin/env escript
%% Replay one lost neighbour. Only the candidate policy runs. Time is virtual.
-mode(compile).
-define(P,swarm_neighbour_policy).

main([]) ->
    Root=filename:dirname(filename:dirname(filename:dirname(filename:dirname(
        filename:absname(escript:script_name()))))),
    Source=filename:join(Root,"src/Swarm/session/swarm_neighbour_policy.erl"),
    {ok,?P,Bin}=compile:file(Source,[binary,report_errors]),
    {module,?P}=code:load_binary(?P,Source,Bin),
    io:format("clock_ms stale_contacts lookups probes replacement_ms~n"),
    [replay(Start,N) || Start <- [-1000000,1000000],N <- [0,1,3,7]],ok.

replay(Start,N) ->
    Stale=lists:seq(1,N),
    Stable=(?P:initial(7))#{active := maps:from_keys(lists:seq(11,17),true),
        startup := done,searched := true,primary => desk,receptions := #{desk => true},
        failed := maps:from_keys(Stale,Start+600000)},
    {Lost,search}=?P:path_down(11,Stable),
    search(Start,Start,Stale++[8],?P:start(repair,Start,Lost),0,0).

search(Start,At,Peers,S,Lookups,Probes) ->
    None=fun(_) -> false end,
    case ?P:advance(At,None,None,S) of
        {#{startup := Step}=Next,{lookup,desk}} ->
            Listed=?P:contacts(Peers,At,Next#{startup := Step#{lookup := undefined}}),
            search(Start,At,Peers,Listed,Lookups+1,Probes);
        {Next,{probe,8}} ->
            {Up,{introduce,repair}}=?P:path_up(8,At,Next),
            Live=fun(P) -> P=:=8 end,
            {Asked,[8]}=?P:offer(At,Live,?P:ready(8,Up)),
            {_,{activate,finish}}=?P:reply(8,repair,accepted,At,Live,Asked),
            io:format("~B ~B ~B ~B ~B~n",[Start,length(Peers)-1,Lookups,Probes+1,At-Start]);
        {Next,{probe,_}} -> search(Start,At+1000,Peers,Next,Lookups,Probes+1)
    end.
