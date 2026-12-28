%% Which connection plays one publication incarnation, when several carry it:
%% the playing one, held standbys, and failover when the playing one stalls.
%% Connections are authenticated inputs; their identifiers and route controls
%% are caller-owned (ba_stream_routing).
-module(ba_stream_route).
-export([valid_path/4,path_usable/3,new/1,inputs/3,standby_inputs/4,stalled/3,observe/3,probe/2]).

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
        false -> resume(Next#{primary := undefined},Now,input_removed)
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
    case swarm_settings:app(stream_routing_optimizer,true) andalso
         code:ensure_loaded(ba_stream_routing_optimizer) =:= {module,ba_stream_routing_optimizer} of
        true ->
            {Sampled,Keep,Hold}=ba_stream_routing_optimizer:suggest(Rows,S),
            freeze(Keep,Hold,Sampled,Now);
        false -> {S#{runs := #{}},[]}
    end.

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

%% Path vectors are bounded signalling metadata. A held backup must already
%% have a source path which does not include this Device.
valid_path(Origin,Peer,[Origin|_]=Path,Self) ->
    length(Path)=<8 andalso lists:last(Path)=:=Peer andalso
        length(Path)=:=length(lists:usort(Path)) andalso not lists:member(Self,Path);
valid_path(_,_,_,_) -> false.
path_usable({Origin,_,_}=Pub,Peer,S) ->
    Known=maps:get(Pub,maps:get(peer_paths,S,#{}),#{}),
    Path=maps:get(Peer,Known,case Peer=:=Origin of true -> [Origin];false -> [] end),
    valid_path(Origin,Peer,Path,maps:get(self_id,S,undefined)).
