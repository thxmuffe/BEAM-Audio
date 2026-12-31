%% The graph lane's gossip records (swarm_gossip_owners): Session-wide questions,
%% standing ones (Watches), and their answers. swarm_collection and swarm_watch hold
%% what they mean.
-module(swarm_graph_gossip).
-behaviour(swarm_gossip_owners).
-export([gossip_topic/1,gossip_event/1]).

%% Bounded session-wide requests and their signed, per-author answers.
gossip_topic(<<"collect_request:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=swarm_hex:valid(Id,32),
    {collect_request,question,swarm_collection:max_ms(),fun swarm_collection:valid_request/1};
%% A standing request for graph reports; each renewal is a new revision, so it picks the route again.
gossip_topic(<<"watch_graph:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=swarm_hex:valid(Id,32),
    {watch_graph,watch,swarm_collection:max_ms(),fun swarm_watch:valid/1};
gossip_topic(<<"collect_answer:",Id/binary>>) when byte_size(Id)=:=32 ->
    true=swarm_hex:valid(Id,32),
    {collect_answer,reply(Id),swarm_collection:max_ms(),fun valid_answer/1};
gossip_topic(<<"collect_answer:",Id:32/binary,":",N/binary>>) when byte_size(N)>0,byte_size(N)=<2 ->
    true=swarm_hex:valid(Id,32),Block=binary_to_integer(N),
    true=Block>=0 andalso Block<32 andalso N=:=integer_to_binary(Block),
    {collect_answer,reply(Id),swarm_collection:max_ms(),fun swarm_collection:valid_graph_block/1};
gossip_topic(_) -> undefined.

valid_answer(#{<<"health">> := _}=V) -> swarm_problem_watch:valid_report(V);
valid_answer(V) -> swarm_collection:valid_answer(V).

%% An answer goes back the way either request came.
reply(Id) -> {reply,[<<"collect_request:",Id/binary>>,<<"watch_graph:",Id/binary>>]}.

gossip_event({delivered,#{author := A,topic := <<"collect_request:",Id/binary>>,
                          value := #{<<"kind">> := Kind,<<"expires_ms">> := Until}}}) ->
    swarm_collection:request(A,Id,swarm_collection:decode_kind(Kind),Until);
gossip_event({delivered,#{author := A,topic := <<"watch_graph:",Id/binary>>,value := V}}) -> swarm_watch:watched(A,Id,V);
%% Whichever asked for the graph takes its blocks; the other ignores them.
gossip_event({delivered,#{author := A,topic := <<"collect_answer:",Id:32/binary,":",N/binary>>,value := V}}) ->
    Block=binary_to_integer(N),
    swarm_watch:answer(A,Id,Block,V),
    swarm_collection:graph_block(A,Id,Block,V);
gossip_event({delivered,#{author := A,topic := <<"collect_answer:",Id/binary>>,value := #{<<"health">> := _}=V}}) ->
    swarm_watch:problem(A,Id,V);
gossip_event({delivered,#{author := A,topic := <<"collect_answer:",Id/binary>>,value := V}}) -> swarm_collection:answer(A,Id,V);
gossip_event(_) -> ok.
