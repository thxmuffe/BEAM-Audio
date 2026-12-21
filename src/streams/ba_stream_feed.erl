%% Which connection plays one publication incarnation, when several carry it:
%% the playing one, held standbys, and failover when the playing one stalls.
%% Connections are authenticated inputs; their identifiers and route controls
%% are caller-owned (ba_stream_routing).
-module(ba_stream_feed).
-export([new/1,inputs/3,standby_inputs/4,stalled/3,observe/3,probe/2]).

-define(SAMPLES,16).
-define(WINDOW_NS,250000000).
-define(PROBE_MS,5000).

new(Ssrc) -> #{ssrc => Ssrc,inputs => #{},primary => undefined,held => #{},runs => #{},probe_at => undefined}.

%% Removing a failed connection clears its evidence. If it was the primary,
%% immediately reopen a standby, if one is still registered.
inputs(Inputs,_,#{inputs := Inputs}=S) -> {S,[]};
inputs(Inputs,Now,#{inputs := Old,primary := Primary,held := Held}=S) ->
    Same=maps:filter(fun(Conn,Binding) -> maps:get(Conn,Old,undefined)=:=Binding end,Inputs),
    Next0=S#{inputs := Inputs,runs := #{},held := maps:with(maps:keys(Same),Held)},
    Next=case maps:get(retry,Next0,undefined) of
        {Conn,_} when not is_map_key(Conn,Same) -> maps:remove(retry,Next0);
        _ -> Next0
    end,
    case maps:is_key(Primary,Same) of
        true -> {Next,[]};
        false -> resume(Next#{primary := undefined},Now)
    end.

%% Ordinary subscriptions have one sending route and one pre-held backup.
%% Hold follows the attempt if an ICE restart replaces its connection.
standby_inputs(Inputs,InitiallyHeld,Now,#{inputs := Old,held := Held}=S) ->
    Previous=maps:from_list([{Binding,maps:get(Conn,Held,undefined)} || {Conn,Binding} <- maps:to_list(Old)]),
    Updated=maps:from_list([{Conn,At} || {Conn,Binding} <- maps:to_list(Inputs),
        At <- [maps:get(Binding,Previous,maps:get(Conn,InitiallyHeld,undefined))],is_integer(At)]),
    Next0=S#{mode => standby,inputs := Inputs,held := Updated,probe_at := undefined},
    Next=case maps:get(retry,Next0,undefined) of
        {Conn,_} when not is_map_key(Conn,Inputs) -> maps:remove(retry,Next0);
        _ -> Next0
    end,
    case maps:keys(Inputs)--maps:keys(Updated) of
        [Primary|_] -> {Next#{primary := Primary},[]};
        [] -> switch_to_standby(Next#{primary := undefined},Now)
    end.

stalled(Conn,Now,#{mode := standby,primary := Conn}=S) when not is_map_key(retry,S) ->
    switch_to_standby(S,Now);
stalled(_,_,S) -> {S,[]}.

switch_to_standby(#{held := Held}=S,_) when map_size(Held)=:=0 -> {S,[]};
switch_to_standby(#{held := Held,inputs := Inputs,primary := Primary}=S,Now) ->
    [Next|_]=maps:keys(Held),
    Resume={resume,maps:get(Next,Inputs)},
    case maps:find(Primary,Inputs) of
        {ok,Old} ->
            {S#{primary := Next,held := (maps:remove(Next,Held))#{Primary => Now},retry => {Next,2}},
             [Resume,{hold,Old}]};
        error ->
            {S#{primary := Next,held := maps:remove(Next,Held),retry => {Next,2}},[Resume]}
    end.

observe(_,_,#{mode := standby}=S) -> {S,[]};
observe(Rows,Now,S) ->
    choose(lists:foldl(fun sample/2,S,Rows),Now).

%% Use consecutive copies of the same original packets. A gap or a different
%% winner breaks the evidence that the slower input adds no coverage.
sample(#{ssrc := Ssrc,conn := Other,first_conn := First,sequence := Seq,
         first_arrival_ns := At,first_timely := true,reason := <<"replay">>},
       #{ssrc := Ssrc,inputs := Inputs,held := Held,runs := Runs0}=S)
        when Other=/=First,is_map_key(Other,Inputs),is_map_key(First,Inputs),
             not is_map_key(Other,Held),not is_map_key(First,Held) ->
    Runs=maps:remove(First,Runs0),
    Run=case maps:get(Other,Runs,undefined) of
        {First,Prev,N,Start,Last} when Seq=:=((Prev+1) band 16#ffff),At>=Last,At-Start=< ?WINDOW_NS ->
            {First,Seq,N+1,Start,At};
        {First,Seq,_,_,_}=Existing -> Existing;
        _ -> {First,Seq,1,At,At}
    end,
    S#{runs := Runs#{Other => Run},latest_ns => max(At,maps:get(latest_ns,S,At))};
sample(_,S) -> S.

choose(#{primary := Primary,runs := Runs,latest_ns := Latest}=S,Now) ->
    Ready=lists:sort([{Other,First} || {Other,{First,_,N,_,Last}} <- maps:to_list(Runs),
                      N>= ?SAMPLES,Latest-Last=< ?WINDOW_NS]),
    case winner(Primary,Ready) of
        undefined -> {S,[]};
        Keep ->
            Hold=[Other || {Other,First} <- Ready,First=:=Keep,Other=/=Keep],
            freeze(Keep,Hold,S,Now)
    end;
choose(S,_) -> {S,[]}.

winner(undefined,[{_,First}|_]) -> First;
winner(Primary,Ready) ->
    case lists:keyfind(Primary,1,Ready) of {_,First} -> First;false -> Primary end.

freeze(_,[],S,_) -> {S,[]};
freeze(Keep,Hold,#{held := Held,inputs := Inputs}=S,Now) ->
    Next=lists:foldl(fun(Conn,Acc) -> Acc#{Conn => Now} end,Held,Hold),
    Chosen=case maps:get(retry,S,undefined) of
        {Conn,_} when Conn=:=Keep;is_map_key(Conn,Next) -> maps:remove(retry,S);
        _ -> S
    end,
    {Chosen#{primary := Keep,held := Next,runs := #{},probe_at := Now+?PROBE_MS},
     [{hold,maps:get(Conn,Inputs)} || Conn <- Hold]}.

probe(#{probe_at := At}=S,Now) when is_integer(At),Now>=At -> resume(S,Now);
probe(#{retry := {Conn,Left},inputs := Inputs}=S,_) ->
    Next=case Left of 1 -> maps:remove(retry,S);_ -> S#{retry := {Conn,Left-1}} end,
    {Next,[{resume,maps:get(Conn,Inputs)}]};
probe(S,_) -> {S,[]}.

resume(#{held := Held}=S,_) when map_size(Held)=:=0 ->
    {S#{probe_at := undefined},[]};
resume(#{held := Held,inputs := Inputs}=S,Now) ->
    [{_,Conn}|_]=lists:sort([{Since,C} || {C,Since} <- maps:to_list(Held)]),
    %% Addressed records can be lost. Retry a resume on the next two ticks;
    %% a later hold supersedes it and cancels these retries.
    {S#{held := maps:remove(Conn,Held),runs := #{},probe_at := Now+?PROBE_MS,retry => {Conn,2}},
     [{resume,maps:get(Conn,Inputs)}]}.
