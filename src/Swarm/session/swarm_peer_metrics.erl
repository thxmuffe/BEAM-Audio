%% Local evidence only. A snapshot fixes the participants, not the readings.
-module(swarm_peer_metrics).
-export([sample/1,get/1]).

sample(Snapshot) -> swarm_group:map(fun ?MODULE:get/1,Snapshot).

get(Peer) ->
    Health=swarm_neighbour_health:get(Peer),
    {Route,RouteAge}=swarm_direct_path:route_sample(Peer),
    {Availability,RatingAge}=advertised(Peer),
    Health#{peer => Peer,availability => Availability,route => Route,
            availability_ms_ago => RatingAge,route_ms_ago => RouteAge,
            sample_ms_ago => maps:get(sample_ms_ago,Health,unknown)}.

%% The optional rating is published on change. Its revision is not the
%% local time of a measurement. Missing reports supply no evidence.
advertised(Peer) ->
    try ets:lookup(swarm_session_scope:table(swarm_gossip),{Peer,Peer,<<"rating">>}) of
        [{_,#{value := #{<<"availability">> := Code},received_ms := At}}] ->
            {lists:nth(Code+1,swarm_load:availability_codes()),erlang:monotonic_time(millisecond)-At};
        _ -> {unknown,unknown}
    catch error:badarg -> {unknown,unknown} end.
