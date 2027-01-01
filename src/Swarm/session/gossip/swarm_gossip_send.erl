%% How a sealed gossip message reaches other Devices, for swarm_gossip: to one
%% neighbour, to all connected neighbours, through a neighbour that relays
%% it, or through Reception when there is no direct path. Collection answers
%% go back the way their request came. Sealing is swarm_gossip_seal's; every
%% send is counted (swarm_gossip_heard).
-module(swarm_gossip_send).
-export([forward_read/5,send_answer/5,reroute/2]).
-export([frame/2,control/1,seal/2]).
-export([to_group/4]).
-export([send_datagram/2,try_direct/2,send_record/3,send_copies/5,broadcast/4,send_addressed/5,send_path/4,send_setup/3]).

utc() -> erlang:system_time(millisecond).

send_datagram(Peer,Packet) ->
    counted_send(swarm_direct_path:send(Peer,Packet),Packet,Peer).
%% A direct attempt whose failure is expected, because a fallback follows (a relay
%% asked for a Device that is not this one's neighbour): only success is counted.
try_direct(Peer,Packet) ->
    case swarm_direct_path:send(Peer,Packet) of
        ok -> swarm_gossip_heard:transport_count(sent,Packet,Peer),ok;
        {error,_}=Error -> Error
    end.
counted_send(ok,Packet,Peer) -> swarm_gossip_heard:transport_count(sent,Packet,Peer),ok;
counted_send({error,_}=Error,_,_) -> swarm_gossip_heard:count_send_error(),Error.

%% An answer that names its requests (kind reply) goes back the way the first
%% of them this Device holds came. Unlike general addressed control, there is
%% no neighbour fanout or Reception fallback for bulk answers: a lost route is
%% a missing answer this round.
send_addressed(To,<<"answer:",_/binary>>=Topic,_,Packet,#{id := Author}=S) ->
    send_answer(To,Author,Topic,Packet,S);
send_addressed(To,<<"request:",_/binary>>,#{<<"kind">> := <<"read">>}=Read,Packet,S) ->
    case try_direct(To,seal(control(Packet),S)) of
        ok -> ok;
        {error,_} ->
            case next_hop(To,To) of
                {ok,Via} -> routed(Via,To,Packet,S);
                none when map_get(<<"read">>,Read)=:= <<"protocol">> -> ok;
                none ->
                    swarm_gossip_heard:kind_count(<<"relay">>,<<"no_route">>,1,0),
                    send_target(To,control(Packet),S)
            end
    end;
send_addressed(To,Topic,Value,Packet,S) ->
    case swarm_gossip_record:topic(Topic) of
        #{back := Requests} -> send_back(To,Requests,Value,Packet,S);
        _ -> send_target(To,control(Packet),S)
    end.

%% Only the small question can branch. Never send a relay back to its sender
%% or through Reception when an intermediate Device reaches a dead end.
%% Keep a routed read on one path even at a dead end. A new neighbour
%% may know the way. The request store suppresses loops. Only an explicit
%% fallback from the origin branches.
forward_read(From,To,Packet,How,#{peers := Peers}=S) ->
    case try_direct(To,seal(control(Packet),S)) of
        ok -> ok;
        {error,_} ->
            Hop=case How of relayed -> none;_ -> next_hop(To,From) end,
            case Hop of
                {ok,Via} -> routed(Via,To,Packet,S);
                none when How=:=discovery -> ok;
                none when How=:=routed ->
                    swarm_gossip_heard:kind_count(<<"relay">>,<<"dead_end">>,1,0),
                    case detours(Peers,From,To) of
                        [] -> ok;
                        Choices -> routed(any(Choices),To,Packet,S)
                    end;
                none ->
                    Wire=seal(relay(To,Packet),S),
                    swarm_gossip_heard:kind_count(<<"relay">>,<<"passed_on">>,1,0),
                    relay_copies(Wire,[P || P <- Peers,P=/=From,P=/=To,swarm_direct_path:connected(P)])
            end
    end.

%% An unanswered read says little about why: the target may only be busy. So
%% the way is not forgotten, which would flood the Session, but turned to another
%% neighbour, which knows its own way. Without a way there is nothing to turn.
reroute(To,#{peers := Peers}) ->
    case swarm_gossip_heard:way(To) of
        {ok,Way} -> turn(To,detours(Peers,Way,To));
        none -> ok
    end.

detours(Peers,Exclude,To) ->
    Others=[P || P <- Peers,P=/=Exclude,P=/=To,swarm_direct_path:connected(P)],
    case [P || P <- Others,preferred({ok,P})] of [] -> Others;Good -> Good end.

turn(_,[]) -> ok;
turn(To,Choices) ->
    Next=case swarm_gossip_heard:alternate(To) of
        {ok,Alternate} ->
            case lists:member(Alternate,Choices) of true -> Alternate;false -> any(Choices) end;
        none -> any(Choices)
    end,
    swarm_gossip_heard:learn_way(To,Next).
any(List) -> lists:nth(rand:uniform(length(List)),List).

%% The neighbour through which To's records first arrive (swarm_gossip_receive).
next_hop(To,From) ->
    First=usable(swarm_gossip_heard:way(To),From),
    case preferred(First) of
        true -> First;
        false ->
            Other=usable(swarm_gossip_heard:alternate(To),From),
            case First=:=none orelse preferred(Other) of true -> Other;false -> First end
    end.

usable({ok,Via}=Hop,From) when Via=/=From ->
    case swarm_direct_path:connected(Via) of true -> Hop;false -> none end;
usable(_,_) -> none.

preferred({ok,Via}) -> not swarm_topology:defer(swarm_peer_metrics:get(Via));
preferred(none) -> false.
routed(Via,To,Packet,S) ->
    Wire=seal((relay(To,Packet))#{<<"kind">> := <<"route">>},S),
    swarm_gossip_heard:kind_count(<<"relay">>,<<"routed">>,1,byte_size(Wire)),
    send_datagram(Via,Wire).

%% Only a verified ID mismatch on a live request permits legacy fallback.
send_answer(To,Author,<<"answer:",Id:32/binary,":",_/binary>>,Packet,#{read_routes := Routes}=S) ->
    case swarm_read_routes:lookup(Routes,{To,Author,<<"request:",Id/binary>>},utc()) of
        {ok,Via} -> return_hop(Via,To,Packet,S);
        missing -> {error,no_read_route};
        legacy when Author=:=map_get(id,S) -> send_target(To,control(Packet),S);
        legacy -> try_direct(To,seal(control(Packet),S))
    end.

relay(To,Packet) ->
    #{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},<<"message">> => control(Packet)}.
return_hop(To,To,Packet,S) -> send_record(To,control(Packet),S);
return_hop(Via,To,Packet,S) -> send_record(Via,relay(To,Packet),S).

send_back(To,Requests,#{<<"expires_ms">> := Expires},Packet,#{context := #{session := Session},records := Records}=S) ->
    case [Via || Topic <- Requests,Via <- route(To,Session,Topic,Expires,Records)] of
        [Via|_] ->
            case utc()<Expires of
                false -> {error,expired_collection};
                true -> return_hop(Via,To,Packet,S)
            end;
        [] -> {error,no_collection_route}
    end.

%% A question asked once is answered within its own deadline; a Watch is
%% renewed, so its answers need not name the revision this Device holds.
route(To,Session,Topic,Expires,Records) ->
    #{subject := Kind}=Definition=swarm_gossip_record:topic(Topic),
    Subject=case Kind of self -> To;session -> Session end,
    case {maps:find({To,Subject,Topic},Records),Definition} of
        {{ok,#{reply_via := Via,value := #{<<"expires_ms">> := Held}}},#{now_only := true}} when is_binary(Via) -> [Via || Held=:=Expires];
        {{ok,#{reply_via := Via}},#{news := true}} when is_binary(Via) -> [Via];
        _ -> []
    end.

%% To the connected neighbours in the record's group, less those who have it.
to_group(Action,#{value := #{<<"group">> := Group}}=Record,Have,S) ->
    Members=swarm_gossip_group:members(Group,S),
    send_copies(group,Action,Record,[P || P <- swarm_direct_path:connected(),lists:member(P,Members),
                                          not lists:member(P,Have)],S).

broadcast(Kind,From,Record,S) ->
    Action=case From of undefined -> published;_ -> forwarded end,
    send_copies(Kind,Action,Record,swarm_direct_path:connected()--[From],S).

send_copies(_,_,_,[],_) -> ok;
send_copies(Kind,Action,#{topic := Topic,packet := Packet},Peers,S) ->
    Sealed=seal(frame(Kind,Packet),S),
    swarm_gossip_heard:measure_gossip(Action,atom_to_binary(Kind),Topic,Packet,length(Peers)),
    [send_datagram(Peer,Sealed) || Peer <- Peers],ok.

%% Copies of one addressed message, counted with the other kinds: a read of a Device
%% that is no neighbour passes through the whole Session.
relay_copies(Wire,Peers) ->
    swarm_gossip_heard:kind_count(<<"relay">>,<<"copies">>,length(Peers),byte_size(Wire)*length(Peers)),
    [send_datagram(P,Wire) || P <- Peers].

%% Requests, media signalling and answers retain their addressed path.
control(Packet) -> frame(control,Packet).
-type frame_kind() :: river | control | introduce | neighbour | group | swarm_gossip_river:repair_kind().
-spec frame(frame_kind(),binary()) -> map().
frame(Kind,Packet) -> #{<<"kind">> => atom_to_binary(Kind),<<"record">> => {bytes,Packet}}.
send_record(Peer,Frame,S) -> send_datagram(Peer,seal(Frame,S)).
seal(Payload,#{context := #{session := Session},envelope := Key}) -> swarm_gossip_seal:seal(Key,Session,Payload).
send_reception(To,Payload,S) ->
    Sealed=seal(Payload,S),
    counted_send(swarm_reception:send(To,<<"session_gossip">>,base64:encode(Sealed)),Sealed,To).

send_path(reception,Peer,Packet,S) -> send_setup(Peer,Packet,S);
send_path(callback,Peer,Packet,S) ->
    case send_record(Peer,control(Packet),S) of
        ok -> log_setup_sent(Peer,"sent through the Session"),S;
        {error,_} -> send_setup(Peer,Packet,S)
    end.
log_setup_sent(To,Outcome) ->
    logger:notice("Direct path setup for ~ts ~ts",[binary:part(To,0,min(12,byte_size(To))),Outcome]).

%% An ICE offer generated while the signalling socket is unavailable has
%% not been sent. Hand off only the latest offer when the socket reopens.
send_setup(To,Packet,S) ->
    Pending=maps:get(setup_pending,S,#{}),
    Next=case send_reception(To,control(Packet),S) of
        ok -> log_setup_sent(To,"handed to Reception"),maps:remove(To,Pending);
        {error,Reason} ->
            log_setup_sent(To,io_lib:format("not sent, kept for later: ~0p",[Reason])),
            Pending#{To => Packet}
    end,
    S#{setup_pending => Next}.
send_target(To,Payload,#{peers := Peers}=S) ->
    Sealed=seal(Payload,S),
    case try_direct(To,Sealed) of
        ok -> ok;
        {error,_} ->
            Relays=[P || P <- Peers,P=/=To,swarm_direct_path:connected(P)],
            case swarm_direct_path:setting_up(To) orelse Relays=:=[] of
                true -> send_reception(To,Payload,S);
                false ->
                    Wrapped=seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},<<"message">> => Payload},S),
                    case relay_copies(Wrapped,Relays) of
                        [{error,too_large}|_] -> send_reception(To,Payload,S);
                        _ -> ok
                    end
            end
    end.

