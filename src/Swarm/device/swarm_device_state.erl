%% Network state is independent of the application's combined Device view.
-module(swarm_device_state).
-export([commands/0,command/2,snapshot/0,network/0,network/1,device_privileges/0,application_snapshot/0,configure/0,configure/1]).
-callback snapshot() -> map().
-callback configure() -> ok.
-callback configure(map()) -> ok.

commands() ->
    [{readiness,owner,read,<<"Swarm admission and clock status.">>,[]}].

command(readiness,_) ->
    #{session := #{state := State}}=swarm_join:published(),
    Clock=swarm_clock:status(),
    Synced=maps:get(state,Clock,idle)=:=synchronized,
    {ok,#{endpoint => true,admitted => State=:=authorized,membership_state => State,
          clock => Synced,ready => State=:=authorized andalso Synced,failures => []}}.

snapshot() -> network().
application_snapshot() -> (swarm_settings:component(device_state)):snapshot().
configure() -> (swarm_settings:component(device_state)):configure().
configure(Options) -> (swarm_settings:component(device_state)):configure(Options).

network() -> network(swarm_join:published()).
network(#{session := Session,connection := Connection}) ->
    Id=swarm_authentication:device_id(),
    Base=#{version => unicode:characters_to_binary(swarm_settings:app(build,"unknown")),
        device => Id,device_name => swarm_device_label:local(Id),
        device_label => swarm_device_label:display(swarm_device_label:name()),
        session => Session,connection => Connection,contacts => swarm_saved_sessions:view(),
        debug => swarm_settings:get(debug,false)=:=true,receptions => swarm_reception:status(),
        default_reception => swarm_invitation:default_reception(),excluded => swarm_exclusions:exclusions(),
        messages => [],devices => []},
    case maps:get(state,Session) of
        T when T=:=idle;T=:=joining;T=:=leaving;T=:=ending -> Base;
        _ -> connected(Id,Session,Base)
    end.

connected(Id,Session,Base) ->
    Privileges=device_privileges(),
    Paths=swarm_direct_path:published_status(),Heard=swarm_gossip_heard:heard(),Gossip=swarm_gossip_heard:connections(),
    Activity=swarm_gossip_heard:device_activity(),
    Peers=[P || P <- swarm_direct_path:connected(),lists:member(P,maps:get(participants,Session,[]))],
    Live=maps:from_keys(Peers,true),
    Connected=lists:usort(maps:keys(Live)++swarm_sessions:connected_peers(maps:get(session,Session,undefined))),
    Banned=lists:sort(swarm_gossip:banned()),
    History=maps:from_keys(Connected,true),
    Shown=[D || D <- lists:usort(Connected++maps:keys(Paths)++maps:get(members,Session,[])),not lists:member(D,Banned)],
    Devices=[#{id => D,
        local => D=:=Id,excluded => swarm_exclusions:excluded(D),
        gossip => maps:get(D,Gossip,#{state => not_yet_connected}),
        gossip_activity => maps:get(D,Activity,unknown),
        privileges => maps:get(D,Privileges,[]),
        requests => maps:get(D,maps:get(requests,Session,#{}),[]),
        %% The rows in this run's history use actual open links.
        state => case D=:=Id orelse is_map_key(D,Live) orelse
                (not is_map_key(D,History) andalso (maps:get(state,maps:get(D,Paths,#{}),none)=:=connected
                    orelse maps:get(D,Heard,infinity)<10000)) of
            true -> authorized;false -> disconnected end}
        || D <- Shown],
    Base#{devices := Devices,connected_neighbours => Peers,connected_this_run => Connected--Banned,
          avoided_neighbours => swarm_exclusions:avoided(),banned => Banned,direct => Paths,messages := swarm_chat:history()}.

device_privileges() ->
    maps:map(fun(_,Wires) -> swarm_privileges:names(Wires) end,swarm_session:published_privileges()).
