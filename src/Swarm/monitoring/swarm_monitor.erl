%% Network observations are available without starting application workers.
-module(swarm_monitor).
-export([network/2,peers/6,snapshot/1,configure/2]).
-callback problem() -> {binary(),map()}.
-optional_callbacks([problem/0]).
-callback snapshot(map()) -> map().
-callback configure(binary(),map()) -> term().

%% The configured report provider assembles the application view.
snapshot(Options) -> (swarm_settings:component(session_reports)):snapshot(Options).
configure(Device,Options) -> (swarm_settings:component(session_reports)):configure(Device,Options).

network(Session,CollectionError) ->
    #{recent_gossip => swarm_gossip_heard:recent_trace(),gossip_stats => swarm_gossip_heard:trace_stats(),
      collection_limits => swarm_collection_limits:status(),collection_error => CollectionError,
      gossip_transport => swarm_gossip_heard:transport_stats(),state => maps:get(state,Session),
      observed_at_ms => erlang:system_time(millisecond)}.

%% Limit the displayed rows, but keep all names when collecting a full graph.
peers(Session,Self,Idle,Max,Limit,GraphRead) ->
    case maps:get(state,Session) of
        authorized ->
            case swarm:ask(monitor,#{idle_ms => Idle,timeout_ms => Max,
                until => case GraphRead of undefined -> reply_limit(Limit);_ -> infinity end}) of
                {ok,Replies} ->
                    Heard=#{swarm:peer_id(Peer) => Row#{id => swarm:peer_id(Peer),state => ok} || {Peer,Row} <- Replies},
                    Peers=lists:sort(maps:keys(Heard))--[Self],
                    Names=maps:map(fun(_,#{name := Name}) -> Name end,Heard),
                    {[maps:get(Id,Heard) || Id <- take(Limit,Peers)],Names,null};
                {error,Why} -> {[],#{},Why}
            end;
        _ -> {[],#{},null}
    end.

reply_limit(infinity) -> infinity;
reply_limit(Limit) -> Limit+1.

take(infinity,Rows) -> Rows;
take(Limit,Rows) -> lists:sublist(Rows,Limit).
