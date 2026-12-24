%% The graph lane's gossip records (ba_gossip_owners): Session-wide questions,
%% standing ones (Watches), and their answers. ba_quiescence and ba_watch hold
%% what they mean.
-module(ba_graph_gossip).
-behaviour(ba_gossip_owners).
-export([gossip_topic/1,gossip_event/1]).

%% Bounded session-wide requests and their signed, per-author answers.
gossip_topic(<<"collect_request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    {collect_request,question,ba_quiescence:max_ms(),fun ba_quiescence:valid_request/1};
%% A standing request for graph reports; each renewal is a new revision, so it picks the route again.
gossip_topic(<<"watch_graph:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    {watch_graph,watch,ba_quiescence:max_ms(),fun ba_watch:valid/1};
gossip_topic(<<"collect_answer:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=ba_hex:valid(Id,32),
    {collect_answer,reply(Id),ba_quiescence:max_ms(),fun ba_quiescence:valid_answer/1};
gossip_topic(<<"collect_answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=ba_hex:valid(Id,32),Block=binary_to_integer(N),
    true=Block>=0 andalso Block<32 andalso N=:=integer_to_binary(Block),
    {collect_answer,reply(Id),ba_quiescence:max_ms(),fun ba_quiescence:valid_graph_block/1};
gossip_topic(_) -> undefined.

%% An answer goes back the way either request came.
reply(Id) -> {reply,[<<"collect_request:",Id/binary>>,<<"watch_graph:",Id/binary>>]}.

gossip_event({delivered,#{author := A,topic := <<"collect_request:",Id/binary>>,
                          value := #{<<"kind">> := Kind,<<"expires_ms">> := Until}}}) ->
    ba_quiescence:request(A,Id,ba_quiescence:decode_kind(Kind),Until);
gossip_event({delivered,#{author := A,topic := <<"watch_graph:",Id/binary>>,value := V}}) -> ba_watch:watched(A,Id,V);
%% Whichever asked for the graph takes its blocks; the other ignores them.
gossip_event({delivered,#{author := A,topic := <<"collect_answer:",Id:32/binary,":",N/binary>>,value := V}}) ->
    Block=binary_to_integer(N),
    ba_watch:answer(A,Id,Block,V),
    ba_quiescence:graph_block(A,Id,Block,V);
gossip_event({delivered,#{author := A,topic := <<"collect_answer:",Id/binary>>,value := V}}) -> ba_quiescence:answer(A,Id,V);
gossip_event(_) -> ok.
