%% The streams part's gossip records (swarm_gossip_owners): a Device's
%% publications, and stream setup sent straight between two Devices.
-module(ba_stream_gossip).
-behaviour(swarm_gossip_owners).
-export([send/3,gossip_topic/1,gossip_event/1]).
-define(SOURCE(S),byte_size(S)>0,byte_size(S)=<161).

%% What a Device offers to the Session, one record per source.
gossip_topic(<<"publication:",Source/binary>>) when byte_size(Source)>0,byte_size(Source)=<128 ->
    {publication,promise,infinity,fun(V) -> publication(Source,V) end};
%% Stream setup (ba_stream_format): a listener's endpoint for one attempt at a
%% publisher's source, and the publisher's answer; null means the listener stopped.
gossip_topic(<<"listen:",S/binary>>) when ?SOURCE(S) -> {listen,addressed,infinity,fun ba_stream_format:check_listen/1};
gossip_topic(<<"stream:",S/binary>>) when ?SOURCE(S) -> {stream,addressed,infinity,fun ba_stream_format:check_stream/1};
gossip_topic(<<"flow:",S/binary>>) when ?SOURCE(S) -> {flow,addressed,60000,fun ba_stream_format:check_flow/1};
gossip_topic(<<"observation:",S/binary>>) when ?SOURCE(S) -> {observation,addressed,60000,fun ba_stream_format:check_observation/1};
gossip_topic(<<"seek:",S/binary>>) when ?SOURCE(S) -> {seek,addressed,60000,fun ba_stream_format:check_seek/1};
gossip_topic(<<"feed:",S/binary>>) when ?SOURCE(S) -> {feed,addressed,60000,fun ba_stream_format:check_feed/1};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := A,topic := <<"publication:",Source/binary>>,value := V,revision := R}}) ->
    receiver({publication,A,V#{<<"source">> => Source,<<"revision">> => R}});
%% Whether a publication was kept: seen by a listener, or not kept as promised.
gossip_event({stored,#{subject := Peer,topic := <<"kept:publication:",Source/binary>>}}) ->
    receiver({publication_observed,Peer,Source});
gossip_event({delivered,#{topic := <<"kept:publication:",Source/binary>>,value := #{<<"revision">> := Seen}}}) ->
    receiver({not_kept,Source,Seen});
gossip_event({delivered,#{author := A,topic := Topic,value := V,revision := R}}) ->
    case binary:split(Topic,<<":">>) of
        [Kind,Source] when Kind=:= <<"listen">>;Kind=:= <<"stream">>;Kind=:= <<"flow">>;
                           Kind=:= <<"observation">>;Kind=:= <<"seek">>;Kind=:= <<"feed">> ->
            receiver({stream_setup,A,R,{binary_to_existing_atom(Kind),Source,V}});
        _ -> ok
    end;
gossip_event(_) -> ok.

publication(Source,#{<<"offer">> := Offer,<<"refresh_levels">> := Refresh}=V) when map_size(V)=:=2,is_boolean(Refresh) ->
    case Offer of
        null when not Refresh -> ok;
        #{<<"source">> := Source,<<"kind">> := <<"catalog.offer">>} -> ba_stream_format:validate(Offer)
    end.

receiver(Message) ->
    case swarm_session_scope:whereis(ba_stream_host) of
        undefined -> ok;
        Pid -> Pid ! Message,ok
    end.

%% A stream setup message to one Device: the value sent, or undefined when it
%% cannot be built (an endpoint without usable candidates): logged, and the
%% attempt times out.
send(Peer,Topic,Value) ->
    try V=Value(),swarm_gossip:direct(Peer,Topic,V),V
    catch _:Why -> logger:warning("Stream setup ~ts not sent: ~p",[Topic,Why]),undefined end.
