%% Records everyone keeps (delivery river), for swarm_gossip: each goes over UDP
%% to every connected neighbour, the first copies at once. A neighbour that
%% already has a record is pruned for that author (swarm_gossip_tree) and later
%% gets fingerprints instead, asking for any record that does not arrive in
%% time. One neighbour per tick compares digests, so missed records are
%% repaired; a new path is greeted with what this Device keeps. These
%% functions work on the gossip process's state; swarm_gossip_send seals and sends.
-module(swarm_gossip_river).
-export_type([repair_kind/0]).
-export([greet/3,should_forward/2,forward_river/4,push/5,prune_duplicate/4]).
-export([check_neighbour/1,inventory/1,digest/1,fingerprint/1,repair/4,repair_send/4,probe/2,resync/3,forget/2,synchronization/1]).
-ifdef(TEST).
-export([lazy/4]).
-endif.
%% Records sent to a lazy neighbour as fingerprints are batched this long, and
%% a Device that has not received an announced record by then asks for it.
-define(ANNOUNCE_MS,250).
-define(GRAFT_MS,750).
-define(RESYNC_MS,1000).
-define(MAX_WAITING,256).

utc() -> erlang:system_time(millisecond).

greet(Peer,What,#{id := Id,records := R}=S) ->
    [begin
        swarm_gossip_heard:measure_gossip(greeting,atom_to_binary(Kind),T,P,1),
        swarm_gossip_send:send_record(Peer,swarm_gossip_send:frame(Kind,P),S)
     end
        || #{author := A,packet := P,topic := T}=Record <- maps:values(R),
           Definition <- [swarm_gossip_record:topic(T)],
           Kind <- greeting(swarm_gossip_record:delivery(Definition),A=:=Id),should_forward(Record,Definition),
           What=:=everything orelse Kind=:=neighbour andalso swarm_gossip_record:stands(Definition)],
    S.
greeting(river,_) -> [river];
greeting(neighbours,true) -> [neighbour];
greeting(_,_) -> [].

should_forward(#{value := Value,revision := Rev}=Record,Definition) ->
    swarm_gossip_record:live(Definition,Value,Rev,utc()) andalso
    case swarm_gossip_record:forwarding(Definition) of
        always -> true;
        until_handled -> not swarm_gossip_owners:handled(Record)
    end.

%% Compare one neighbour per tick. The Device missing a record can discover
%% it even with an empty inventory. A pending retry already checks that
%% neighbour within ten seconds. Advance the rotation without probing twice.
check_neighbour(#{context := undefined}=S) -> S;
check_neighbour(#{banned := Banned}=S) ->
    Peers=lists:sort(swarm_direct_path:connected()--maps:keys(Banned)),
    Last=maps:get(last_checked,S,undefined),
    case lists:dropwhile(fun(P) -> P=<Last end,Peers) ++ Peers of
        [] -> S;
        [Peer|_] ->
            Next=S#{last_checked => Peer},
            case peer(Peer,S) of
                #{retry_timer := _} -> Next;
                _ -> probe(Peer,Next)
            end
    end.

%% Only retained river state. Never revive commands or transient requests.
inventory(#{river_fp := Fps}=S) ->
    Now=utc(),
    maps:filter(fun(_,Packet) -> repairable(Packet,S,Now) end,Fps).

repairable(Packet,#{river_packets := Packets,records := Records,banned := Banned},Now) ->
    {Author,_,Topic}=Key=maps:get(Packet,Packets),
    #{value := Value,revision := Rev}=maps:get(Key,Records),
    Definition=swarm_gossip_record:topic(Topic),
    not is_map_key(Author,Banned) andalso lazy_ok(Definition) andalso
        swarm_gossip_record:live(Definition,Value,Rev,Now).

fingerprint(Data) -> binary:part(crypto:hash(sha256,Data),0,16).
ordered(Index) -> lists:sort(maps:keys(Index)).
digest(Index) -> fingerprint(ordered(Index)).

%% Current Session settings lead each offer. Rotating state/history windows
%% retain bounded exchanges: 64 fingerprints per frame and eight replays.
-type repair_kind() :: digest | offer | want | fold | announce | prune.
-spec repair(repair_kind(),binary(),binary(),map()) -> map().
repair(digest,Hash,Peer,S) when byte_size(Hash)=:=16 ->
    Index=inventory(S),Keys=ordered(Index),Local=fingerprint(Keys),
    Compared=update(Peer,#{last_compared_ms => utc()},progress(Peer,Index,Local,S)),
    Next=case Local=:=Hash of
        true -> matched(Peer,Compared);
        false ->
            {Offer,Advanced}=offer(Peer,Index,Keys,update(Peer,#{status => repairing},Compared)),
            [repair_send(Peer,offer,iolist_to_binary(Page),Advanced) || Page <- chunks(Offer,64)],
            retry(Peer,Advanced)
    end,
    Next#{greeting := maps:remove(Peer,maps:get(greeting,Next))};
repair(offer,Ids,Peer,#{river_fp := Index}=S) when byte_size(Ids)=<1024 ->
    Now=utc(),
    Missing=[Id || <<Id:16/binary>> <= Ids,
                   not (is_map_key(Id,Index) andalso repairable(maps:get(Id,Index),S,Now))],
    %% Ask for all of it, eight to a frame (the size every version takes), and compare again.
    [repair_send(Peer,want,iolist_to_binary(Want),S) || Want <- chunks(Missing,8)],
    case Missing of
        [] -> S;
        _ -> retry(Peer,update(Peer,#{status => repairing,last_missing_count => length(Missing)},S))
    end;
%% A neighbour's delay summary (swarm_fold), for the Watch this Device answered through it.
repair(fold,Data,Peer,S) when byte_size(Data)=<256 ->
    try Policy=swarm_settings:component(session_policy),
        Policy:folded(Peer,swarm_fold:from_wire(swarm_cose:decode(Data))) catch _:_ -> ok end,S;
%% Whoever asks for a record is a neighbour its author's records must reach in full.
repair(want,Ids,Peer,#{tree := Tree,river_packets := Packets,river_fp := Index}=S) when byte_size(Ids)=<128 ->
    Now=utc(),
    Served=[P || Id <- lists:usort([I || <<I:16/binary>> <= Ids]),
                 {ok,P} <- [maps:find(Id,Index)],repairable(P,S,Now)],
    [repair_send(Peer,river,Packet,S) || Packet <- Served],
    S#{tree := lists:foldl(fun(Packet,Acc) ->
        {Author,_,_}=maps:get(Packet,Packets),swarm_gossip_tree:graft(Author,Peer,Acc) end,Tree,Served)};
%% Fingerprints of records Peer has; those not here by the time the timer fires are asked for.
repair(announce,Ids,Peer,#{waiting := Waiting,river_fp := Known}=S) when byte_size(Ids)=<1024 ->
    Fresh=[Id || <<Id:16/binary>> <= Ids,not is_map_key(Id,Known),not is_map_key(Id,Waiting)],
    Room=lists:sublist(Fresh,max(0,?MAX_WAITING-map_size(Waiting))),
    [erlang:send_after(?GRAFT_MS,self(),{graft,Id}) || Id <- Room],
    S#{waiting := lists:foldl(fun(Id,Acc) -> Acc#{Id => Peer} end,Waiting,Room)};
%% Peer already has these authors' records another way: send it fingerprints only.
repair(prune,Authors,Peer,#{tree := Tree}=S) when byte_size(Authors) rem 32=:=0,byte_size(Authors)=<1024 ->
    S#{tree := lists:foldl(fun(Author,Acc) -> swarm_gossip_tree:prune(binary:encode_hex(Author),Peer,Acc) end,
                           Tree,[Author || <<Author:32/binary>> <= Authors])}.

%% Always offer the newest Session-wide settings first. Other current durable
%% state and history each get a rotating share, so neither starves the other.
offer(Peer,Index,Keys,#{river_packets := Packets,records := Records}=S) ->
    Latest=maps:fold(fun(Fp,Packet,Acc) ->
        Key={_,Subject,Topic}=maps:get(Packet,Packets),R=maps:get(Key,Records),
        case swarm_gossip_record:topic(Topic) of
            #{lifetime := infinity} ->
                Rank={maps:get(revision,R),Fp},Group={Subject,Topic},
                maps:update_with(Group,fun(Old) -> max(Old,Rank) end,Rank,Acc);
            _ -> Acc
        end
    end,#{},Index),
    {SessionState,State}=lists:partition(fun(Fp) ->
        Packet=maps:get(Fp,Index),{_,Subject,_}=maps:get(Packet,Packets),
        Subject=:=maps:get(session,maps:get(context,S))
    end,lists:sort([Fp || {_,Fp} <- maps:values(Latest)])),
    Head=lists:sublist(SessionState,32),
    Others=Keys--(Head++State),
    P=peer(Peer,S),Room=256-length(Head),
    StateRoom=max(Room div 2,Room-min(Room div 2,length(Others))),
    {Current,StateCursor}=window(State,StateRoom,maps:get(state_cursor,P,0)),
    {Older,HistoryCursor}=window(Others,Room-length(Current),maps:get(history_cursor,P,0)),
    {Head++Current++Older,update(Peer,#{state_cursor => StateCursor,history_cursor => HistoryCursor},S)}.
window([],_,_) -> {[],0};
window(Keys,N,Cursor) ->
    Start=Cursor rem length(Keys),Count=min(N,length(Keys)),
    {lists:sublist(Keys++Keys,Start+1,Count),(Start+Count) rem length(Keys)}.
peer(Peer,S) -> maps:get(Peer,maps:get(repair_peers,S,#{}),#{}).
update(Peer,Changes,S) ->
    Peers=maps:get(repair_peers,S,#{}),S#{repair_peers => Peers#{Peer => maps:merge(peer(Peer,S),Changes)}}.
progress(Peer,Index,Hash,S) ->
    Old=peer(Peer,S),Now=utc(),
    Changes=#{local_records => map_size(Index),local_digest => Hash},
    update(Peer,case maps:get(local_digest,Old,undefined)=:=Hash of
        true -> Changes;false -> Changes#{last_inventory_change_ms => Now}
    end,S).
probe(Peer,S) ->
    Index=inventory(S),Hash=digest(Index),
    repair_send(Peer,digest,Hash,S),
    P=peer(Peer,S),
    Changes=case maps:get(status,P,undefined) of
        undefined -> #{status => comparing,rounds => 0};
        matching -> #{status => comparing,rounds => 0};
        _ -> #{}
    end,
    retry(Peer,update(Peer,Changes#{last_attempt_ms => utc()},progress(Peer,Index,Hash,S))).

retry(Peer,S) ->
    P=peer(Peer,S),
    case maps:get(retry_timer,P,undefined) of
        Ref when is_reference(Ref) -> S;
        _ ->
            Rounds=case maps:get(status,P,undefined) of matching -> 0;_ -> maps:get(rounds,P,0) end,
            Base=min(10000,?RESYNC_MS bsl min(Rounds,4)),
            Delay=Base*(80+rand:uniform(20)) div 100,
            Ref=erlang:start_timer(Delay,self(),{state_resync,Peer}),
            Status=case maps:get(status,P,undefined) of comparing -> comparing;_ -> repairing end,
            update(Peer,#{status => Status,rounds => Rounds,retry_timer => Ref,next_retry_ms => utc()+Delay},S)
    end.
matched(Peer,S) ->
    P=peer(Peer,S),cancel_retry(P),
    Peers=maps:get(repair_peers,S,#{}),
    S#{repair_peers => Peers#{Peer => (maps:without([retry_timer,next_retry_ms],P))#{status => matching,rounds => 0,last_missing_count => 0,last_match_ms => utc()}}}.
cancel_retry(P) ->
    case maps:get(retry_timer,P,undefined) of Ref when is_reference(Ref) -> erlang:cancel_timer(Ref);_ -> ok end.
resync(Peer,Ref,S) ->
    P=peer(Peer,S),
    case maps:get(retry_timer,P,undefined)=:=Ref of
        false -> S;
        true ->
            case lists:member(Peer,swarm_direct_path:connected()) andalso
                 not is_map_key(Peer,maps:get(banned,S)) of
                false -> forget(Peer,S);
                true ->
                    Peers=maps:get(repair_peers,S),
                    Ready=maps:remove(retry_timer,P#{rounds := maps:get(rounds,P)+1}),
                    probe(Peer,S#{repair_peers := Peers#{Peer := Ready}})
            end
    end.
forget(Peer,S) ->
    cancel_retry(peer(Peer,S)),S#{repair_peers => maps:remove(Peer,maps:get(repair_peers,S,#{}))}.
synchronization(S) ->
    Peers=maps:get(repair_peers,S,#{}),
    Rows=[maps:from_list([{atom_to_binary(K),case V of matching -> <<"matching">>;repairing -> <<"repairing">>;comparing -> <<"comparing">>;_ -> V end}
        || {K,V} <- maps:to_list((maps:with([status,local_records,last_compared_ms,last_inventory_change_ms,
            next_retry_ms,last_attempt_ms,last_match_ms,last_missing_count,rounds],P))#{peer => Id})])
        || {Id,P} <- lists:sublist(lists:sort(maps:to_list(Peers)),32)],
    #{<<"peers">> => Rows,<<"omitted">> => max(0,map_size(Peers)-32)}.

-spec repair_send(binary(),repair_kind() | river,binary(),map()) -> ok.
repair_send(Peer,Action,Data,S) ->
    Kind=atom_to_binary(Action),
    Sealed=swarm_gossip_send:seal(swarm_gossip_send:frame(Action,Data),S),
    case swarm_gossip_send:send_datagram(Peer,Sealed) of
        ok -> swarm_gossip_heard:kind_count(<<"repair">>,Kind,1,byte_size(Sealed)),
              swarm_measurements:record(<<"gossip.repair">>,#{kind => Kind,bytes => byte_size(Sealed)});
        {error,_} -> ok
    end.

%% Send the first copies immediately. A duplicate during the short delay
%% proves that neighbour already has this exact signed record. Silent links
%% still get a copy, including a sole bridge to another part of the Session.
forward_river(From,#{author := Author,packet := Packet}=Record,Definition,S) ->
    %% A copy can arrive through a relay before the author's own copy.
    Peers=swarm_direct_path:connected()--[From,Author],
    {Count,Delay}=case swarm_gossip_record:priority(Definition) of
        immediate -> {length(Peers),0};
        staggered -> {2,20}
    end,
    case length(Peers)=<Count of
        true -> push(Definition,forwarded,Record,Peers,S);
        false ->
            Shuffled=[P || {_,P} <- lists:sort([{rand:uniform(),P} || P <- Peers])],
            {Now,Later}=lists:split(Count,Shuffled),
            swarm_gossip_send:send_copies(river,forwarded,Record,Now,S),
            erlang:send_after(Delay+rand:uniform(Delay),self(),{forward,Packet}),
            Pending=maps:get(deferred,S,#{}),
            S#{deferred => Pending#{Packet => Later}}
    end.

%% The full record to the neighbours that need it; the others, which hear it from
%% elsewhere, get its fingerprint (swarm_gossip_tree). The Device a record is about
%% always gets it in full: a banned Device could not ask for its ban, because
%% nobody answers it and its paths close.
push(Definition,Action,#{packet := Packet}=Record,Peers,#{tree := Tree}=S) ->
    Lazy=lazy(Definition,Record,Peers,Tree),
    swarm_gossip_send:send_copies(river,Action,Record,Peers--Lazy,S),
    case Lazy of
        [] -> S;
        _ ->
            Fp=fingerprint(Packet),
            lists:foldl(fun(Peer,Acc) -> queue(announce,Peer,Fp,Acc) end,S,Lazy)
    end.

lazy(Definition,#{author := Author}=Record,Peers,Tree) ->
    Subject=maps:get(subject,Record,undefined),
    case lazy_ok(Definition) of
        true -> [P || P <- Peers,P=/=Subject,lists:member(P,swarm_gossip_tree:lazy(Author,Tree))];
        false -> []
    end.

%% Only what a neighbour can ask for again (inventory/1).
lazy_ok(Definition) ->
    swarm_gossip_record:delivery(Definition)=:=river andalso swarm_gossip_record:retained(Definition) andalso
    swarm_gossip_record:forwarding(Definition)=:=always andalso not maps:get(now_only,Definition,false).

%% Peer sent a record this Device already has: its author's records need not come in full.
prune_duplicate(Peer,#{author := Author},Definition,S) ->
    case lazy_ok(Definition) of
        true -> queue(prune,Peer,binary:decode_hex(Author),S);
        false -> S
    end.

%% Small messages to one neighbour wait a moment and go out together.
-spec queue(announce | prune,binary(),binary(),map()) -> map().
queue(Kind,Peer,Item,#{outbox := Box}=S) ->
    [erlang:send_after(?ANNOUNCE_MS,self(),flush_outbox) || map_size(Box)=:=0],
    S#{outbox := maps:update_with({Kind,Peer},fun(Items) -> lists:usort([Item|Items]) end,[Item],Box)}.

chunks([],_) -> [];
chunks(List,N) when length(List)=<N -> [List];
chunks(List,N) -> {Chunk,Rest}=lists:split(N,List),[Chunk|chunks(Rest,N)].

