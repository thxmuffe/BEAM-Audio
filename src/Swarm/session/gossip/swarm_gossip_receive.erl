%% What arrives: a sealed message from a neighbour (UDP) or through
%% Reception, opened, its record checked, kept if its topic is kept, handed to
%% the part that owns its meaning (swarm_gossip_events) and passed on as its
%% delivery says. Anything that fails a check is counted as rejected and
%% dropped. Runs inside the gossip process, on its state.
-module(swarm_gossip_receive).
-export([datagram/4,opened/4,rejected/1,forget_neighbour/2]).

%% The gossip state after one sealed message from Peer.
datagram(Via,Peer,Sealed,S) ->
    swarm_gossip_heard:transport_count(received,Sealed,Peer),
    decode_datagram(Via,Peer,Sealed,S).

decode_datagram(Via,Peer,Sealed,#{context := #{session := Session},envelope := Key}=S) ->
    try swarm_gossip_seal:open(Key,Session,Sealed) of
        Payload ->
            case swarm_gossip_work:payload(Payload) of
                immediate -> opened(Via,Peer,Payload,S);
                Class -> swarm_gossip_work:put(Class,{incoming,Via,Peer,Payload},S)
            end
    catch _:_ -> rejected(S) end;
decode_datagram(_,_,_,S) -> rejected(S).

%% Called after opening the Session seal, immediately or by the bounded queue.
opened(Via,Peer,Payload,S) ->
    try
        Next=swarm_stall:measure({?MODULE,receive_packet,4},fun() -> receive_packet(Via,Peer,Payload,S) end),
        %% A valid packet proves contact with its delivering peer.
        %% Forwarded records contribute separately to author activity.
        case maps:get(rejected,Next)=:=maps:get(rejected,S) of
            true ->
                Route=case Via of reception -> server;udp -> swarm_direct_path:route(Peer) end,
                swarm_gossip_heard:remember_message(Peer,Route);
            false -> ok
        end,
        Next
    catch _:_ -> rejected(S) end.

receive_packet(udp,Peer,#{<<"kind">> := Kind,<<"record">> := Data}=M,#{banned := B}=S)
        when map_size(M)=:=2,is_binary(Data),byte_size(Data)>0,(byte_size(Data) rem 16=:=0 orelse Kind=:= <<"fold">>),
             not is_map_key(Peer,B),
             ((Kind=:= <<"digest">> andalso byte_size(Data)=:=16) orelse
              (Kind=:= <<"offer">> andalso byte_size(Data)=<1024) orelse
              (Kind=:= <<"want">> andalso byte_size(Data)=<128) orelse
              (Kind=:= <<"fold">> andalso byte_size(Data)=<256) orelse
              (Kind=:= <<"announce">> andalso byte_size(Data)=<1024) orelse
              (Kind=:= <<"prune">> andalso byte_size(Data) rem 32=:=0 andalso byte_size(Data)=<1024)) ->
    case lists:member(Peer,swarm_direct_path:connected()) of
        %% A sealed check from a connected Device is hearing it, even when nothing else is published.
        %% The guard above admits only the six literal repair names.
        true -> heard_from(Peer,swarm_gossip_river:repair(binary_to_existing_atom(Kind),Data,Peer,S));
        false -> rejected(S)
    end;
receive_packet(udp,Peer,#{<<"kind">> := <<"river">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(river,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"introduce">>,<<"record">> := Packet,<<"hops">> := Hops}=M,S)
        when map_size(M)=:=3,is_integer(Hops),Hops>=0 ->
    accept({introduce,Hops},Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"neighbour">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(neighbour,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"group">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(group,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := Kind,<<"group">> := Group,<<"record">> := Data}=M,#{banned := B}=S)
        when map_size(M)=:=3,(Kind=:= <<"group_have">> orelse Kind=:= <<"group_want">>),
             is_binary(Data),byte_size(Data)=<1024,byte_size(Data) rem 16=:=0,not is_map_key(Peer,B) ->
    swarm_gossip_group:repair(Kind,Group,Data,Peer,S);
receive_packet(_,Peer,#{<<"kind">> := <<"control">>,<<"record">> := Packet}=M,S) when map_size(M)=:=2 ->
    accept(control,Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"relay">>,<<"to">> := Raw,
        <<"message">> := #{<<"kind">> := <<"control">>,<<"record">> := Packet}=Inner}=M,S)
        when map_size(M)=:=3,map_size(Inner)=:=2,is_binary(Raw),byte_size(Raw)=:=32 ->
    accept({relay,binary:encode_hex(Raw)},Peer,Packet,S);
receive_packet(udp,Peer,#{<<"kind">> := <<"route">>,<<"to">> := Raw,
        <<"message">> := #{<<"kind">> := <<"control">>,<<"record">> := Packet}=Inner}=M,S)
        when map_size(M)=:=3,map_size(Inner)=:=2,is_binary(Raw),byte_size(Raw)=:=32 ->
    accept({route,binary:encode_hex(Raw)},Peer,Packet,S);
receive_packet(_,_,_,S) -> rejected(S).

accept(Channel,Peer,Packet,#{context := C}=S) ->
    Now=utc(),
    case checked_record(Channel,Packet,C,Now,S) of
        %% A banned Device is heard by nobody: not its records, requests or path setup.
        {ok,#{author := Author}} when Author=/=map_get(id,S) andalso is_map_key(Author,map_get(banned,S)) ->
            rejected(S);
        {ok,#{topic := Topic}=Record} ->
            Definition=swarm_gossip_record:topic(Topic),
            case swarm_gossip_work:request(Peer,maps:get(kind,Definition),S) of
                {drop,Limited} -> Limited;
                {ok,Allowed} -> accepted(Channel,Peer,Packet,Record,Definition,Allowed)
            end;
        error -> rejected(S)
    end.

accepted(Channel,Peer,Packet,Record,Definition,S) ->
    Next=receive_record(Channel,swarm_gossip_record:delivery(Definition),Peer,Packet,Record,Definition,S),
    case maps:get(rejected,Next)=:=maps:get(rejected,S) of
        true ->
            %% The incoming hop of a read or collection reply just carried
            %% traffic from its author, including at intermediate relays.
            case map_get(kind,Definition)=:=answer orelse is_map_key(back,Definition) of
                true -> swarm_gossip_heard:learn_way(map_get(author,Record),Peer);
                false -> ok
            end,
            swarm_gossip_heard:measure_received(Channel,Record,Packet,S),
            case Definition of
                #{kind := request} -> ok; %% traced on first acceptance in keep/6
                _ -> swarm_gossip_heard:trace_received(Record,S)
            end;
        false -> ok
    end,
    Next.

%% The river delivers byte-identical copies through several neighbours.
%% Reuse verification only for the exact packet still retained in this Session.
checked_record(river,Packet,_,Now,#{river_packets := Packets,records := Records}) when is_map_key(Packet,Packets) ->
    Record=maps:get(maps:get(Packet,Packets),Records),
    case swarm_gossip_record:valid_time(Record,Now) of
        true -> {ok,Record};
        false -> error
    end;
checked_record(_,Packet,C,Now,_) -> swarm_gossip_record:check(Packet,C,Now).

receive_record(river,river,Peer,Packet,Record,Definition,S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record(control,setup,Peer,Packet,#{subject := Id,author := Peer}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,reception,S);
receive_record(control,path,Peer,Packet,#{subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record({relay,Id},path,Peer,Packet,#{subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record({route,Id},path,Peer,Packet,#{subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
receive_record({route,To},path,Peer,Packet,#{subject := To}=Record,#{kind := request}=Definition,S) ->
    relay_request(Peer,Packet,Record,Definition,routed,S);
%% Remember the first incoming hop before forwarding. Duplicate reads stop here.
receive_record({relay,To},path,Peer,Packet,#{subject := To}=Record,#{kind := request}=Definition,S) ->
    relay_request(Peer,Packet,Record,Definition,undefined,S);
receive_record({relay,To},path,_,Packet,#{subject := To,author := Author,topic := Topic,value := Value},Definition,S) ->
    _=case Definition of
        #{kind := answer} -> swarm_gossip_send:send_answer(To,Author,Topic,Packet,S);
        #{back := _} -> swarm_gossip_send:send_addressed(To,Topic,Value,Packet,S);
        _ -> swarm_gossip_send:try_direct(To,swarm_gossip_send:seal(swarm_gossip_send:control(Packet),S))
    end,S;
receive_record(neighbour,neighbours,Peer,_,#{author := Peer,subject := Id,value := Value},#{kind := protocol},#{id := Id}=S) ->
    case lists:member(Peer,swarm_direct_path:connected()) of
        true -> swarm_protocol:received(Peer,Value,S);
        false -> rejected(S)
    end;
receive_record(_,_,_,_,_,#{kind := protocol},S) -> rejected(S);
receive_record(neighbour,neighbours,Peer,Packet,#{author := Peer,subject := Id}=Record,Definition,#{id := Id}=S) ->
    receive_local(Peer,Packet,Record,Definition,undefined,S);
receive_record(_,_,_,_,_,#{kind := spares},S) -> rejected(S);
receive_record(neighbour,neighbours,Peer,Packet,#{author := Peer,subject := Peer}=Record,Definition,S) ->
    case swarm_direct_path:connected(Peer) of
        true -> receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
        false -> rejected(S)
    end;
%% Only between members of a group this Device is in.
receive_record(group,group,Peer,Packet,#{author := A,value := #{<<"group">> := Group}}=Record,Definition,S) ->
    Members=swarm_gossip_group:members(Group,S),
    case lists:member(Peer,Members) andalso lists:member(A,Members) andalso swarm_direct_path:connected(Peer) of
        true -> receive_local(Peer,Packet,Record,Definition,undefined,heard_from(Peer,S));
        false -> rejected(S)
    end;
receive_record({introduce,Hops},introduction,Peer,Packet,Record,_,S) ->
    case Hops=<swarm_gossip_introduction:max_hops() of
        true -> swarm_gossip_introduction:heard(Peer,Hops,Packet,Record,S);
        false -> rejected(S)
    end;
receive_record(_,_,_,_,_,_,S) -> rejected(S).

%% Only new transit requests. Replies still use their existing return hops.
relay_request(Peer,Packet,Record,Definition,Via,S) ->
    case swarm_load:busy() of
        true -> S;
        false -> keep(Peer,Packet,Record,Definition,Via,S)
    end.

receive_local(Peer,Packet,Record,Definition,Via,S) ->
    case swarm_gossip_record:retained(Definition) of
        true -> keep(Peer,Packet,Record,Definition,Via,S);
        false -> swarm_gossip_events:deliver(Record,Via),S
    end.

%% Store before delivery or forwarding so that duplicates do not act twice.
%% ETS mutates in place. Trace the accepted revision here, before the
%% ordinary post-delivery trace can confuse a duplicate with a first arrival.
keep(Peer,Packet,#{author := A,subject := C,topic := Topic,revision := Rev}=Record,
     #{kind := request,lifetime := Life}=Definition,Via,#{read_routes := Routes,id := Id}=S) when A=/=Id ->
    Key={A,C,Topic},
    #{<<"id">> := PayloadId}=maps:get(value,Record),
    case swarm_read_routes:accept(Routes,Key,Rev+Life,Peer,PayloadId) of
        duplicate -> S;
        {accepted,Next} ->
            swarm_gossip_heard:trace_received(Record,S),
            applied(Peer,Key,Packet,Record,Definition,Via,S#{read_routes := Next})
    end;
keep(Peer,Packet,#{author := A,subject := Subj,topic := Topic,revision := Rev}=Record,Definition,Via,#{records := R}=S) ->
    Key={A,Subj,Topic},
    case maps:find(Key,R) of
        {ok,#{packet := Packet}} when is_map_key(Packet,map_get(deferred,S)) ->
            Pending=maps:get(deferred,S),
            S#{deferred := Pending#{Packet := lists:delete(Peer,maps:get(Packet,Pending))}};
        {ok,#{revision := Rev}} -> swarm_gossip_river:prune_duplicate(Peer,Record,Definition,S);
        {ok,#{revision := Old}} when Old>Rev -> S;
        _ ->
            %% The first accepted request defines a loop-free reverse path.
            Routed=case maps:is_key(route,Definition) of true -> Record#{reply_via => Peer};false -> Record end,
            Stored=swarm_gossip_table:store(Key,Routed#{packet => Packet},S),
            learn(A,Peer,Definition),
            %% Another author's Session setting is kept here too.
            [swarm_gossip_store:maybe_save(Definition,Key,Packet,S) || is_map_key(copied,Definition)],
            applied(Peer,Key,Packet,Record,Definition,Via,Stored)
    end.

learn(Author,Peer,Definition) ->
    case swarm_gossip_record:delivery(Definition) of
        river -> swarm_gossip_heard:learn_way(Author,Peer);
        _ -> ok
    end.

applied(_,_,_,#{author := Id},_,_,#{id := Id}=S) -> S;
applied(Peer,Key,Packet,#{author := Author,subject := Subj,revision := Rev}=Record,Definition,Via,#{id := Id}=S) ->
    Delivery=swarm_gossip_record:delivery(Definition),
    [swarm_gossip_heard:remember_river_activity(Author,Rev) || Delivery=:=river],
    case {Delivery,swarm_gossip_record:forwarding(Definition)} of
        {river,until_handled} ->
            [swarm_gossip_owners:offer(Record,Peer) || swarm_gossip_river:should_forward(Record,Definition)],S;
        {_,_} ->
            Next=case Delivery of
                river ->
                    case swarm_gossip_river:should_forward(Record,Definition) of
                        true -> swarm_gossip_river:forward_river(Peer,Record#{packet => Packet},Definition,S);
                        false -> S
                    end;
                path when Subj=/=Id, map_get(kind,Definition)=:=request ->
                    How=case Record of
                        #{value := #{<<"read">> := <<"protocol">>}} -> discovery;
                        _ when Via=:=routed -> routed;
                        _ -> relayed
                    end,
                    swarm_gossip_send:forward_read(Peer,Subj,Packet,How,S),S;
                neighbours -> remember_neighbour(Peer,Key,S);
                group -> swarm_gossip_send:to_group(forwarded,Record#{packet => Packet},[Peer,Author],S),S;
                _ -> S
            end,
            [swarm_gossip_events:deliver(Record#{from => Peer},Via) ||
                (maps:get(subject,Definition)=/=device orelse Subj=:=Id),for_now(Definition,Rev,S)],
            Next
    end.

%% A request or playback step signed before this Session runtime began is
%% not for it.
for_now(Definition,Rev,S) ->
    case maps:get(now_only,Definition,false) of
        true -> Rev>=maps:get(started,S,0);
        false -> true
    end.

heard_from(Peer,S) ->
    case swarm_direct_path:connected(Peer) of true -> record_heard(Peer,S);false -> S end.
record_heard(Peer,#{heard := Heard}=S) ->
    ets:insert(swarm_gossip_table:table(),{{heard,Peer},mono()}),
    case maps:is_key(Peer,Heard) of
        true -> S;
        false ->
            gen_server:cast(swarm_session_scope:ref(swarm_session),{encountered,Peer,0}),
            S#{heard := Heard#{Peer => true}}
    end.

remember_neighbour(Peer,Key,#{neighbour_records := Neighbours}=S) ->
    Keys=ordsets:add_element(Key,maps:get(Peer,Neighbours,[])),
    S#{neighbour_records := Neighbours#{Peer => Keys}}.

forget_neighbour(Peer,#{neighbour_records := Neighbours,records := Records,heard := Heard}=S) ->
    Keys=maps:get(Peer,Neighbours,[]),
    Table=swarm_gossip_table:table(),
    [ets:delete(Table,Key) || Key <- [{heard,Peer}|Keys]],
    swarm_gossip_events:path_closed(Peer),
    S#{request_buckets => maps:remove(Peer,maps:get(request_buckets,S,#{})),
       neighbour_records := maps:remove(Peer,Neighbours),records := maps:without(Keys,Records),
       heard := maps:remove(Peer,Heard)}.
rejected(S) ->
    swarm_gossip_heard:count_rejected(),
    S#{rejected := maps:get(rejected,S)+1}.

mono() -> erlang:monotonic_time(millisecond).
utc() -> erlang:system_time(millisecond).
