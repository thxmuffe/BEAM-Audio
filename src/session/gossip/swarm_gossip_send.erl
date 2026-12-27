%% How a sealed gossip message reaches other Devices, for ba_gossip: to one
%% neighbour, to all connected neighbours, through a neighbour that relays
%% it, or through Reception when there is no direct path. Collection answers
%% go back the way their request came. Sealing is ba_gossip_seal's; every
%% send is counted (ba_gossip_heard).
-module(swarm_gossip_send).
-export([forward_read/4,send_answer/5]).
-export([frame/2,control/1,seal/2]).
-export([send_datagram/2,try_direct/2,send_record/3,send_copies/5,broadcast/4,send_addressed/5,send_path/4,send_setup/3]).

utc() -> erlang:system_time(millisecond).

send_datagram(Peer,Packet) ->
    counted_send(ba_direct_path:send(Peer,Packet),Packet,Peer).
%% A direct attempt whose failure is expected, because a fallback follows (a relay
%% asked for a Device that is not this one's neighbour): only success is counted.
try_direct(Peer,Packet) ->
    case ba_direct_path:send(Peer,Packet) of
        ok -> ba_gossip_heard:transport_count(sent,Packet,Peer),ok;
        {error,_}=Error -> Error
    end.
counted_send(ok,Packet,Peer) -> ba_gossip_heard:transport_count(sent,Packet,Peer),ok;
counted_send({error,_}=Error,_,_) -> ba_gossip_heard:count_send_error(),Error.

%% An answer that names its requests (kind reply) goes back the way the first
%% of them this Device holds came. Unlike general addressed control, there is
%% no neighbour fanout or Reception fallback for bulk answers: a lost route is
%% a missing answer this round.
send_addressed(To,<<"answer:",_/binary>>=Topic,_,Packet,#{id := Author}=S) ->
    send_answer(To,Author,Topic,Packet,S);
send_addressed(To,Topic,Value,Packet,S) ->
    case ba_gossip_record:topic(Topic) of
        #{back := Requests} -> send_back(To,Requests,Value,Packet,S);
        _ -> send_target(To,control(Packet),S)
    end.

%% Only the small question can branch. Never send a relay back to its sender
%% or through Reception when an intermediate Device reaches a dead end.
forward_read(From,To,Packet,#{peers := Peers}=S) ->
    case try_direct(To,seal(control(Packet),S)) of
        ok -> ok;
        {error,_} ->
            Wire=seal(relay(To,Packet),S),
            [send_datagram(P,Wire) || P <- Peers,P=/=From,P=/=To,ba_direct_path:connected(P)]
    end.

-ifdef(TEST).
-define(READ_ROUTE(Key,Records,S),fixture_route(Key,Records,S)).
fixture_route(Key,_,#{read_routes := Routes}) ->
    case swarm_read_routes:lookup(Routes,Key,utc()) of
        {ok,Via} -> {ok,#{reply_via => Via}};
        legacy -> error;
        missing -> no_route
    end;
fixture_route(Key,Records,_) -> maps:find(Key,Records).
-else.
-define(READ_ROUTE(Key,Records,S),maps:find(Key,Records)).
-endif.

%% Match both endpoints as well as the random read ID. Older requesters used
%% an unrelated topic ID, so retain their original addressed delivery.
send_answer(To,Author,<<"answer:",Id:32/binary,":",_/binary>>,Packet,#{records := Records}=S) ->
    case ?READ_ROUTE({To,Author,<<"request:",Id/binary>>},Records,S) of
        {ok,#{reply_via := Via}} when is_binary(Via) -> return_hop(Via,To,Packet,S);
        no_route -> {error,no_read_route};
        _ when Author=:=map_get(id,S) -> send_target(To,control(Packet),S);
        _ -> try_direct(To,seal(control(Packet),S))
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
    #{subject := Kind}=Definition=ba_gossip_record:topic(Topic),
    Subject=case Kind of self -> To;session -> Session end,
    case {maps:find({To,Subject,Topic},Records),Definition} of
        {{ok,#{reply_via := Via,value := #{<<"expires_ms">> := Held}}},#{now_only := true}} when is_binary(Via) -> [Via || Held=:=Expires];
        {{ok,#{reply_via := Via}},#{news := true}} when is_binary(Via) -> [Via];
        _ -> []
    end.

broadcast(Kind,From,Record,S) ->
    Action=case From of undefined -> published;_ -> forwarded end,
    send_copies(Kind,Action,Record,ba_direct_path:connected()--[From],S).

send_copies(_,_,_,[],_) -> ok;
send_copies(Kind,Action,#{topic := Topic,packet := Packet},Peers,S) ->
    Sealed=seal(frame(Kind,Packet),S),
    ba_gossip_heard:measure_gossip(Action,atom_to_binary(Kind),Topic,Packet,length(Peers)),
    [send_datagram(Peer,Sealed) || Peer <- Peers],ok.

%% Requests, media signalling and answers retain their addressed path.
control(Packet) -> frame(control,Packet).
-type frame_kind() :: river | control | introduce | neighbour | ba_gossip_river:repair_kind().
-spec frame(frame_kind(),binary()) -> map().
frame(Kind,Packet) -> #{<<"kind">> => atom_to_binary(Kind),<<"record">> => {bytes,Packet}}.
send_record(Peer,Frame,S) -> send_datagram(Peer,seal(Frame,S)).
seal(Payload,#{context := #{session := Session},envelope := Key}) -> ba_gossip_seal:seal(Key,Session,Payload).
send_reception(To,Payload,S) ->
    Sealed=seal(Payload,S),
    counted_send(ba_reception:send(To,<<"session_gossip">>,base64:encode(Sealed)),Sealed,To).

send_path(reception,Peer,Packet,S) -> send_setup(Peer,Packet,S);
send_path(callback,Peer,Packet,S) ->
    case send_record(Peer,control(Packet),S) of
        ok -> S;
        {error,_} -> send_setup(Peer,Packet,S)
    end.
%% An ICE offer generated while the signalling socket is unavailable has
%% not been sent. Hand off only the latest offer when the socket reopens.
send_setup(To,Packet,S) ->
    Pending=maps:get(setup_pending,S,#{}),
    Next=case send_reception(To,control(Packet),S) of
        ok -> maps:remove(To,Pending);
        {error,_} -> Pending#{To => Packet}
    end,
    S#{setup_pending => Next}.
send_target(To,Payload,#{peers := Peers}=S) ->
    Sealed=seal(Payload,S),
    case try_direct(To,Sealed) of
        ok -> ok;
        {error,_} ->
            Relays=[P || P <- Peers,P=/=To,ba_direct_path:connected(P)],
            case ba_direct_path:setting_up(To) orelse Relays=:=[] of
                true -> send_reception(To,Payload,S);
                false ->
                    Wrapped=seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(To)},<<"message">> => Payload},S),
                    case [send_datagram(P,Wrapped) || P <- Relays] of
                        [{error,too_large}|_] -> send_reception(To,Payload,S);
                        _ -> ok
                    end
            end
    end.

