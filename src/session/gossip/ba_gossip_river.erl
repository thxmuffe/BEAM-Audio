%% Records everyone keeps (delivery river), for ba_gossip: each goes over UDP
%% to every connected neighbour, the first copies at once. A neighbour that
%% already has a record is pruned for that author (ba_gossip_tree) and later
%% gets fingerprints instead, asking for any record that does not arrive in
%% time. One neighbour per tick compares digests, so missed records are
%% repaired; a new path is greeted with what this Device keeps. These
%% functions work on the gossip process's state; ba_gossip_send seals and sends.
-module(ba_gossip_river).
-export_type([repair_kind/0]).
-export([greet/2,should_forward/2,forward_river/4,push/5,prune_duplicate/4]).
-export([check_neighbour/1,inventory/1,digest/1,fingerprint/1,repair/4,repair_send/4,chunks/2]).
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

greet(Peer,#{id := Id,records := R}=S) ->
    [begin
        ba_gossip_heard:measure_gossip(greeting,atom_to_binary(Kind),T,P,1),
        ba_gossip_send:send_record(Peer,ba_gossip_send:frame(Kind,P),S)
     end
        || #{author := A,packet := P,topic := T}=Record <- maps:values(R),
           Definition <- [ba_gossip_record:topic(T)],
           Kind <- greeting(ba_gossip_record:delivery(Definition),A=:=Id),should_forward(Record,Definition)],
    S.
greeting(river,_) -> [river];
greeting(neighbours,true) -> [neighbour];
greeting(_,_) -> [].

should_forward(#{value := Value,revision := Rev}=Record,Definition) ->
    ba_gossip_record:live(Definition,Value,Rev,utc()) andalso
    case ba_gossip_record:forwarding(Definition) of
        always -> true;
        until_handled -> not ba_gossip_owners:handled(Record)
    end.

%% Compare one neighbour per tick. The Device missing a record can discover
%% it even with an empty inventory. Loss of any round needs no pending state.
check_neighbour(#{context := undefined}=S) -> S;
check_neighbour(#{banned := Banned}=S) ->
    Peers=lists:sort(ba_direct_path:connected()--maps:keys(Banned)),
    Last=maps:get(last_checked,S,undefined),
    case lists:dropwhile(fun(P) -> P=<Last end,Peers) ++ Peers of
        [] -> S;
        [Peer|_] ->
            repair_send(Peer,digest,digest(inventory(S)),S),
            S#{last_checked => Peer}
    end.

%% Only retained river state. Never revive commands or transient requests.
inventory(#{river_fp := Fps}=S) ->
    Now=utc(),
    maps:filter(fun(_,Packet) -> repairable(Packet,S,Now) end,Fps).

repairable(Packet,#{river_packets := Packets,records := Records,banned := Banned},Now) ->
    {Author,_,Topic}=Key=maps:get(Packet,Packets),
    #{value := Value,revision := Rev}=maps:get(Key,Records),
    Definition=ba_gossip_record:topic(Topic),
    not is_map_key(Author,Banned) andalso lazy_ok(Definition) andalso
        ba_gossip_record:live(Definition,Value,Rev,Now).

fingerprint(Data) -> binary:part(crypto:hash(sha256,Data),0,16).
digest(Index) -> fingerprint(lists:sort(maps:keys(Index))).

%% A random window avoids starving older records when the inventory exceeds
%% one datagram. Bound each exchange to 64 fingerprints and eight replays.
-type repair_kind() :: digest | offer | want | fold | announce | prune.
-spec repair(repair_kind(),binary(),binary(),map()) -> map().
repair(digest,Hash,Peer,S) when byte_size(Hash)=:=16 ->
    Index=inventory(S),
    case map_size(Index)>0 andalso digest(Index)=/=Hash of
        true ->
            Keys=maps:keys(Index),
            Start=rand:uniform(length(Keys)),
            %% All of it when it fits four datagrams (256 records), a random stretch of that size beyond.
            Offer=lists:sublist(Keys++Keys,Start,min(256,length(Keys))),
            [repair_send(Peer,offer,iolist_to_binary(Page),S) || Page <- chunks(Offer,64)];
        false -> ok
    end,
    S#{greeting := maps:remove(Peer,maps:get(greeting,S))};
repair(offer,Ids,Peer,#{river_fp := Index}=S) when byte_size(Ids)=<1024 ->
    Now=utc(),
    Missing=[Id || <<Id:16/binary>> <= Ids,
                   not (is_map_key(Id,Index) andalso repairable(maps:get(Id,Index),S,Now))],
    %% Ask for all of it, eight to a frame (the size every version takes), and compare again.
    [repair_send(Peer,want,iolist_to_binary(Want),S) || Want <- chunks(Missing,8)],
    [erlang:send_after(?RESYNC_MS,self(),{resync,Peer}) || Missing=/=[]],
    S;
%% A neighbour's delay summary (ba_fold), for the Watch this Device answered through it.
repair(fold,Data,Peer,S) when byte_size(Data)=<256 ->
    try ba_delay_watch:folded(Peer,ba_fold:from_wire(ba_cose:decode(Data))) catch _:_ -> ok end,S;
%% Whoever asks for a record is a neighbour its author's records must reach in full.
repair(want,Ids,Peer,#{tree := Tree,river_packets := Packets,river_fp := Index}=S) when byte_size(Ids)=<128 ->
    Now=utc(),
    Served=[P || Id <- lists:usort([I || <<I:16/binary>> <= Ids]),
                 {ok,P} <- [maps:find(Id,Index)],repairable(P,S,Now)],
    [repair_send(Peer,river,Packet,S) || Packet <- Served],
    S#{tree := lists:foldl(fun(Packet,Acc) ->
        {Author,_,_}=maps:get(Packet,Packets),ba_gossip_tree:graft(Author,Peer,Acc) end,Tree,Served)};
%% Fingerprints of records Peer has; those not here by the time the timer fires are asked for.
repair(announce,Ids,Peer,#{waiting := Waiting,river_fp := Known}=S) when byte_size(Ids)=<1024 ->
    Fresh=[Id || <<Id:16/binary>> <= Ids,not is_map_key(Id,Known),not is_map_key(Id,Waiting)],
    Room=lists:sublist(Fresh,max(0,?MAX_WAITING-map_size(Waiting))),
    [erlang:send_after(?GRAFT_MS,self(),{graft,Id}) || Id <- Room],
    S#{waiting := lists:foldl(fun(Id,Acc) -> Acc#{Id => Peer} end,Waiting,Room)};
%% Peer already has these authors' records another way: send it fingerprints only.
repair(prune,Authors,Peer,#{tree := Tree}=S) when byte_size(Authors) rem 32=:=0,byte_size(Authors)=<1024 ->
    S#{tree := lists:foldl(fun(Author,Acc) -> ba_gossip_tree:prune(binary:encode_hex(Author),Peer,Acc) end,
                           Tree,[Author || <<Author:32/binary>> <= Authors])}.

-spec repair_send(binary(),repair_kind() | river,binary(),map()) -> ok.
repair_send(Peer,Action,Data,S) ->
    Kind=atom_to_binary(Action),
    Sealed=ba_gossip_send:seal(ba_gossip_send:frame(Action,Data),S),
    case ba_gossip_send:send_datagram(Peer,Sealed) of
        ok -> ba_gossip_heard:kind_count(<<"repair">>,Kind,1,byte_size(Sealed)),
              ba_measurements:record(<<"gossip.repair">>,#{kind => Kind,bytes => byte_size(Sealed)});
        {error,_} -> ok
    end.

%% Send the first copies immediately. A duplicate during the short delay
%% proves that neighbour already has this exact signed record. Silent links
%% still get a copy, including a sole bridge to another part of the Session.
forward_river(From,#{author := Author,packet := Packet}=Record,Definition,S) ->
    %% A copy can arrive through a relay before the author's own copy.
    Peers=ba_direct_path:connected()--[From,Author],
    {Count,Delay}=case ba_gossip_record:priority(Definition) of
        immediate -> {length(Peers),0};
        staggered -> {2,20}
    end,
    case length(Peers)=<Count of
        true -> push(Definition,forwarded,Record,Peers,S);
        false ->
            Shuffled=[P || {_,P} <- lists:sort([{rand:uniform(),P} || P <- Peers])],
            {Now,Later}=lists:split(Count,Shuffled),
            ba_gossip_send:send_copies(river,forwarded,Record,Now,S),
            erlang:send_after(Delay+rand:uniform(Delay),self(),{forward,Packet}),
            Pending=maps:get(deferred,S,#{}),
            S#{deferred => Pending#{Packet => Later}}
    end.

%% The full record to the neighbours that need it; the others, which hear it from
%% elsewhere, get its fingerprint (ba_gossip_tree). The Device a record is about
%% always gets it in full: a banned Device could not ask for its ban, because
%% nobody answers it and its paths close.
push(Definition,Action,#{packet := Packet}=Record,Peers,#{tree := Tree}=S) ->
    Lazy=lazy(Definition,Record,Peers,Tree),
    ba_gossip_send:send_copies(river,Action,Record,Peers--Lazy,S),
    case Lazy of
        [] -> S;
        _ ->
            Fp=fingerprint(Packet),
            lists:foldl(fun(Peer,Acc) -> queue(announce,Peer,Fp,Acc) end,S,Lazy)
    end.

lazy(Definition,#{author := Author}=Record,Peers,Tree) ->
    Subject=maps:get(subject,Record,undefined),
    case lazy_ok(Definition) of
        true -> [P || P <- Peers,P=/=Subject,lists:member(P,ba_gossip_tree:lazy(Author,Tree))];
        false -> []
    end.

%% Only what a neighbour can ask for again (inventory/1).
lazy_ok(Definition) ->
    ba_gossip_record:delivery(Definition)=:=river andalso ba_gossip_record:retained(Definition) andalso
    ba_gossip_record:forwarding(Definition)=:=always andalso not maps:get(now_only,Definition,false).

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

