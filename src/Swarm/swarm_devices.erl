%% VM bootstrap and host supervision. The default application and the
%% optional host for additional Devices can coexist in one VM.
-module(swarm_devices).
-behaviour(supervisor).
-export([start/1,reset/0,start_link/0,init/1,components/0,vm_children/0]).

%% Launchers call this once after starting the VM's dependencies.
%% Embedded hosts can still use start_link/0 without changing VM settings.
start(Mode) ->
    case swarm_local_ip:configure() of
        ok -> ok=configure_logger(),launch(Mode);
        {error,_}=Error -> Error
    end.

launch(shared) -> start_link();
launch({default,Reporter}) ->
    swarm_device_state:configure(),
    ok=swarm_trace:sink(fun swarm_chat:incident/2),
    ok=swarm_trace:reporter(Reporter),
    case swarm_device_sup:start_link() of
        {ok,_}=Started -> Started;
        Error -> reset(),Error
    end.

%% Only the application that installed the VM callbacks clears them.
reset() -> swarm_trace:reset().

%% For every VM that starts ex_ice, before its first Device.
configure_logger() ->
    %% ex_ice starts Elixir's logger, which adds primary filters that translate
    %% OTP reports and drop supervisor reports; the core's crash notices are
    %% built from those reports, so Erlang's logger keeps its own configuration.
    [logger:remove_primary_filter(F) || F <- [logger_translator,logger_process_level]],
    %% It also leaves the primary level at debug, whatever its `level` setting
    %% said: ex_ice then formats a large debug line for every failed check, up
    %% to 100 a second while a network is gone (Mac log, 2026-11-29). Info.
    logger:set_primary_config(level,info).

start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).

%% The host supplies networking services even when the Audio app is loaded.
components() ->
    #{protocols => [],runtime_children => #{},stop_before_runtime => [],command_api => swarm_device_api,device_apis => [swarm_device_state],
      session_policy => swarm_session_policy,resource_policy => swarm_device_config,device_state => swarm_device_state,measurement_sources => swarm_measurement_sources,
      network_events => swarm_network_events,
      gossip_lanes => [{swarm_gossip,none,[swarm_requests]},
                       {swarm_chat_lane,none,[swarm_chat]},
                       {swarm_session_lane,none,[swarm_session_records,swarm_privileges]},
                       {swarm_graph_lane,none,[swarm_graph_gossip]}]}.

%% The dedicated host keeps one rest_for_one chain. Its two pg scopes
%% follow settings, and the VM monitor follows Sessions. A second supervisor
%% here would change both the restart boundary and reverse shutdown order.
init(default) ->
    Groups=[pg_child(swarm_permission_pg),pg_child(swarm_published_state)],
    {ok,{Flags,Children}}=swarm_device_sup:tree(Groups),
    {ok,{Flags,Children++[#{id => swarm_stall,start => {swarm_stall,start_link,[]}}]}};
init([]) ->
    %% If pg dies, discard its dependent Devices and their permission tokens.
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [pg_child(swarm_devices_pg)|vm_children()]}}.

%% Workers the application runs once in a VM, for all its Devices. Each is
%% registered by its id: whichever of the default Device and this host starts
%% first runs it, and the other uses it.
vm_children() -> [C || #{id := Id}=C <- application:get_env(ba_device,vm_children,[]),whereis(Id)=:=undefined].

pg_child(Name) -> #{id => Name,start => {pg,start_link,[Name]}}.
