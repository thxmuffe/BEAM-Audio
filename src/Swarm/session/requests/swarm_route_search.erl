%% One local search table per caller. Keys and candidate order belong to the
%% application. Swarm plans one-hop sends and never interprets the payload.
-module(swarm_route_search).
-export([ensure/4,forward/8,due/4,processed/3,deadlines/1,valid_path/4,limits/0]).

-define(FANOUT,4).
-define(MAX_DEPTH,4).
-define(MAX_SEEN,256).
-define(RETRY_MS,2000).
-define(INTERVAL_MS,500).

limits() -> #{max_depth => ?MAX_DEPTH,interval_ms => ?INTERVAL_MS,retry_ms => ?RETRY_MS}.

valid_path(Origin,Peer,[Origin|_]=Path,Self) ->
    length(Path)=<8 andalso lists:last(Path)=:=Peer andalso
        length(Path)=:=length(lists:usort(Path)) andalso not lists:member(Self,Path);
valid_path(_,_,_,_) -> false.

%% Refresh a local search without resetting the pace when neighbours change.
ensure(Key,Peers,Now,S) ->
    Jobs=maps:get(jobs,S,#{}),
    case maps:get(Key,Jobs,undefined) of
        #{depth := 0,pending := Pending,next := Next}=R ->
            Unsent=[P || P <- Pending,lists:member(P,Peers)]++((Peers--Pending)--maps:get(sent,R)),
            case {Unsent,Peers,maps:get(retry,R,Now)} of
                {[],[_|_],At} when is_integer(Next),At=<Now -> start(Key,Peers,Now,S);
                {[],[],_} -> S#{jobs := Jobs#{Key := maps:remove(retry,R#{pending := []})}};
                _ -> S#{jobs := Jobs#{Key := R#{pending := Unsent}}}
            end;
        _ when Peers=:=[] -> S;
        _ -> start(Key,Peers,Now,S)
    end.

start(Key,Peers,Now,S) ->
    Id=swarm_hex:random(16),
    schedule(Key,Id,0,Peers,Now,remember(Id,S)).

forward(Key,Id,Depth,From,Origin,Peers,Now,S) when Depth<?MAX_DEPTH ->
    case maps:is_key(Id,maps:get(seen,S,#{})) of
        true -> S;
        false ->
            Seen=remember(Id,S),
            Targets=lists:sublist([P || P <- Peers,P=/=From,P=/=Origin],?FANOUT),
            case maps:get(Key,maps:get(jobs,S,#{}),undefined) of
                _ when Targets=:=[] -> Seen;
                undefined -> schedule(Key,Id,Depth+1,Targets,Now,Seen);
                %% A completed relay only holds the pacing deadline.
                #{depth := D,pending := [],next := At} when D>0,is_integer(At) ->
                    schedule(Key,Id,Depth+1,Targets,Now,Seen);
                _ -> Seen
            end
    end;
forward(_,_,_,_,_,_,_,S) -> S.

remember(Id,S) ->
    Seen=maps:get(seen,S,#{}),
    Trimmed=case map_size(Seen)>=?MAX_SEEN of
        true -> maps:from_list(lists:sublist(maps:to_list(Seen),?MAX_SEEN div 2));
        false -> Seen
    end,
    S#{seen => Trimmed#{Id => true}}.

schedule(Key,Id,Depth,Peers,Now,S) ->
    Jobs=maps:get(jobs,S,#{}),
    Next=maps:get(next,maps:get(Key,Jobs,#{}),Now),
    S#{jobs => Jobs#{Key => #{id => Id,depth => Depth,pending => Peers,sent => [],next => Next}}}.

%% Drop cancelled local searches. A relay needs no local subscription.
due(Live,Peers,Now,#{jobs := Jobs}=S) ->
    {Keep,Sends}=maps:fold(fun
        (Key,#{depth := 0},Acc) when not is_map_key(Key,Live) -> Acc;
        (Key,#{next := At}=R,{K,A}) when is_integer(At),At=<Now ->
            case [P || P <- maps:get(pending,R),lists:member(P,Peers)] of
                [Peer|Rest] ->
                    Ref=make_ref(),
                    Send={Key,Peer,maps:get(id,R),maps:get(depth,R),Ref},
                    Next=maps:remove(retry,R#{pending := Rest,sent := [Peer|maps:get(sent,R)],next := {awaiting,Ref}}),
                    {K#{Key => Next},[Send|A]};
                [] when map_get(depth,R)>0 -> {K,A};
                [] -> {K#{Key => R#{pending := []}},A}
            end;
        (Key,R,{K,A}) -> {K#{Key => R},A}
    end,{#{},[]},Jobs),
    {lists:reverse(Sends),S#{jobs := Keep}};
due(_,_,_,S) -> {[],S}.

%% Pace from actual processing so a busy mailbox cannot release a burst.
processed({Key,Ref},At,#{jobs := Jobs}=S) ->
    case maps:get(Key,Jobs,undefined) of
        #{next := {awaiting,Ref},depth := Depth,pending := Pending}=R ->
            Next=R#{next := At+?INTERVAL_MS},
            Job=case {Depth,Pending} of {0,[]} -> Next#{retry => At+?RETRY_MS};_ -> Next end,
            S#{jobs := Jobs#{Key := Job}};
        _ -> S
    end;
processed(_,_,S) -> S.

deadlines(S) ->
    Jobs=maps:values(maps:get(jobs,S,#{})),
    [At || #{pending := Ps,next := At,depth := D} <- Jobs,is_integer(At),Ps=/=[] orelse D>0]++
    [At || #{pending := [],retry := At} <- Jobs].
