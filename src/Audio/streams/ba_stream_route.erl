%% Which connection plays one publication incarnation, when several carry it:
%% the playing one, held standbys, and failover when the playing one stalls.
%% Connections are authenticated inputs; their identifiers and route controls
%% are caller-owned (ba_stream_routing).
-module(ba_stream_route).
-export([path_usable/3,new/1,inputs/3,standby_inputs/4,stalled/3,starved/1,prefer/3,observe/3,probe/2]).

-define(PROBE_MS,5000).
%% A local copy this soon after the first is in time. It need not win: a local
%% neighbour fed from the same far source always comes a little after it.
-define(CLOSE_NS,50000000).
-define(CLOSE_COPIES,16).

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
        false -> resume(Next#{primary := undefined},Now,input_removed)
    end.

%% Ordinary subscriptions have one sending route and one pre-held backup.
%% Hold follows the attempt if an ICE restart replaces its connection.
standby_inputs(Inputs,InitiallyHeld,Now,#{inputs := Old,held := Held,primary := _}=S) ->
    Previous=maps:from_list([{Binding,maps:get(Conn,Held,undefined)} || {Conn,Binding} <- maps:to_list(Old)]),
    Updated=maps:from_list([{Conn,At} || {Conn,Binding} <- maps:to_list(Inputs),
        At <- [maps:get(Binding,Previous,maps:get(Conn,InitiallyHeld,undefined))],is_integer(At)]),
    Base=case Inputs=:=Old of true -> S;false -> maps:without([trial,preferred_since],S) end,
    Next0=Base#{mode => standby,inputs := Inputs,held := Updated,probe_at := undefined},
    Next=case maps:get(retry,Next0,undefined) of
        {Conn,_} when not is_map_key(Conn,Inputs) -> maps:remove(retry,Next0);
        _ -> Next0
    end,
    Added=[Conn || {Conn,Binding} <- maps:to_list(Inputs),not maps:is_key(Binding,Previous)],
    case {maps:is_key(starved,Next),Added,maps:keys(Inputs)--maps:keys(Updated)} of
        {true,[Fresh|_],_} -> take(Fresh,Now,maps:without([starved],Next),S);
        {_,_,[Primary|_]} -> {Next#{primary := Primary},[]};
        {_,_,[]} -> switch_to_standby(Next#{primary := undefined},Now)
    end.

%% Every route here is silent: play the next one that appears, at once.
starved(S) -> maps:without([retry,trial],S#{starved => true}).

take(Conn,Now,#{inputs := Inputs,held := Held}=S,#{primary := Old}) ->
    Next=S#{primary := Conn,held := maps:remove(Conn,Held),retry => {Conn,2}},
    Resume={resume,maps:get(Conn,Inputs)},
    case maps:find(Old,Inputs) of
        {ok,Binding} when Old=/=Conn ->
            {Next#{held := (maps:get(held,Next))#{Old => Now}},[Resume,{hold,Binding}]};
        _ -> {Next,[Resume]}
    end.

stalled(Conn,Now,#{mode := standby,primary := Conn}=S) when not is_map_key(retry,S) ->
    switch_to_standby(maps:without([trial,preferred_since],S),Now);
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

%% Probe a better standby alongside the playing input. Keep the primary
%% until native duplicate reports prove the alternate wins on time.
prefer(#{trial := {_,Until,_}}=S,Now,_) when Now<Until -> {S,[]};
prefer(#{trial := {Other,_,_},inputs := Inputs}=S,_,_) ->
    {maps:remove(trial,S),[{hold,maps:get(Other,Inputs)}]};
prefer(#{mode := standby,primary := Primary,inputs := Inputs,held := Held}=S,Now,Rank)
        when map_size(Inputs)=:=2,map_size(Held)=:=1,not is_map_key(retry,S) ->
    [Other]=maps:keys(Held),
    {Current,_,_}=maps:get(Primary,Inputs),
    {Candidate,_,_}=maps:get(Other,Inputs),
    Ready=Now>=maps:get(prefer_after,S,Now) andalso Rank(Candidate)<Rank(Current)
          andalso optimizer_enabled(),
    case {Ready,maps:get(preferred_since,S,Now)} of
        {false,_} -> {maps:remove(preferred_since,S),[]};
        {true,Since} when Now-Since<5000 -> {S#{preferred_since => Since},[]};
        _ ->
            Sample=(new(maps:get(ssrc,S)))#{inputs := Inputs},
            Next0=maps:without([preferred_since,close_copies],S),
            Next=case Rank(Candidate) of 0 -> Next0#{close_copies => 0};_ -> Next0 end,
            {Next#{trial => {Other,Now+1500,Sample},prefer_after => Now+30000},
             [{resume,maps:get(Other,Inputs)}]}
    end;
prefer(S,_,_) -> {S,[]}.

observe(Rows,Now,#{trial := {Other,Until,Sample},primary := Primary}=S) when Now<Until ->
    case ba_stream_routing_optimizer:suggest(Rows,Sample) of
        {_,Other,[Primary]} -> switch_to_standby(maps:remove(trial,S),Now);
        {Next,_,_} ->
            Trying=S#{trial := {Other,Until,Next}},
            case Trying of
                #{close_copies := Seen} ->
                    Ssrc=maps:get(ssrc,S),
                    case Seen+length([ok || #{ssrc := I,conn := C,first_conn := F,arrival_ns := A,first_arrival_ns := B,
                                              first_timely := true} <- Rows,I=:=Ssrc,C=:=Other,F=:=Primary,A-B=<?CLOSE_NS]) of
                        N when N>=?CLOSE_COPIES -> switch_to_standby(maps:without([trial,close_copies],S),Now);
                        N -> {Trying#{close_copies := N},[]}
                    end;
                _ -> {Trying,[]}
            end
    end;
observe(_,_,#{mode := standby}=S) -> {S,[]};
observe(Rows,Now,S) ->
    case optimizer_enabled() of
        true ->
            {Sampled,Keep,Hold}=ba_stream_routing_optimizer:suggest(Rows,S),
            freeze(Keep,Hold,Sampled,Now);
        false -> {S#{runs := #{}},[]}
    end.

optimizer_enabled() ->
    swarm_settings:app(stream_routing_optimizer,true) andalso
    code:ensure_loaded(ba_stream_routing_optimizer) =:= {module,ba_stream_routing_optimizer}.

freeze(_,[],S,_) -> {S,[]};
freeze(Keep,Hold,#{held := Held,inputs := Inputs}=S,Now) ->
    Next=lists:foldl(fun(Conn,Acc) -> Acc#{Conn => Now} end,Held,Hold),
    Chosen=case maps:get(retry,S,undefined) of
        {Conn,_} when Conn=:=Keep;is_map_key(Conn,Next) -> maps:remove(retry,S);
        _ -> S
    end,
    {Chosen#{primary := Keep,held := Next,runs := #{},probe_at := Now+?PROBE_MS},
     [{hold,maps:get(Conn,Inputs)} || Conn <- Hold]}.

probe(#{probe_at := At}=S,Now) when is_integer(At),Now>=At -> resume(S,Now,probe_due);
probe(#{retry := {Conn,Left},inputs := Inputs}=S,_) ->
    ba_stream_history:event(resume,retry,#{ssrc => maps:get(ssrc,S),conn => Conn,retries_left => Left}),
    Next=case Left of 1 -> maps:remove(retry,S);_ -> S#{retry := {Conn,Left-1}} end,
    {Next,[{resume,maps:get(Conn,Inputs)}]};
probe(S,_) -> {S,[]}.

resume(#{held := Held}=S,_,_) when map_size(Held)=:=0 ->
    {S#{probe_at := undefined},[]};
resume(#{held := Held,inputs := Inputs}=S,Now,Why) ->
    [{Since,Conn}|_]=lists:sort([{Since,C} || {C,Since} <- maps:to_list(Held)]),
    ba_stream_history:event(resume,Why,
        #{ssrc => maps:get(ssrc,S),conn => Conn,held_ms => Now-Since,probe_interval_ms => ?PROBE_MS}),
    %% Addressed records can be lost. Retry a resume on the next two ticks;
    %% a later hold supersedes it and cancels these retries.
    {S#{held := maps:remove(Conn,Held),runs := #{},probe_at := Now+?PROBE_MS,retry => {Conn,2}},
     [{resume,maps:get(Conn,Inputs)}]}.

path_usable({Origin,_,_}=Pub,Peer,S) ->
    Known=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
    Path=maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end),
    swarm_route_search:valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)).
