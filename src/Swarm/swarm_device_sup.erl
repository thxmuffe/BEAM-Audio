-module(swarm_device_sup).
-behaviour(supervisor).
-export([start/1,configure_logger/0,start_link/0,start_link/3,init/1]).

start(Reporter) ->
    case swarm_local_ip:configure() of
        ok -> start_device(Reporter);
        {error,_}=Error -> Error
    end.

start_device(Reporter) ->
    ok=configure_logger(),
    %% Configure the platform before restoring participation.
    swarm_device_state:configure(),
    %% The application supplies the periodic summary.
    ok=swarm_trace:sink(fun swarm_chat:incident/2),
    ok=swarm_trace:reporter(Reporter),
    case start_link() of
        {ok,_}=Started -> Started;
        Error -> swarm_trace:reset(),Error
    end.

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

start_link() ->
    case validate(swarm_settings:component(command_api),swarm_settings:component(device_apis)) of
        ok -> supervisor:start_link({local, swarm_device_sup}, ?MODULE, []);
        Error -> Error
    end.

%% supervisor:start_child/2 returns the handle as extra start information.
start_link(Name,Dir,Providers) ->
    Components=maps:merge(swarm_devices:components(),Providers),
    case validate(maps:get(command_api,Components),maps:get(device_apis,Components)) of
        ok -> start_scoped(Name,Dir,Components);
        Error -> Error
    end.

%% The standalone Swarm handler has no extension table.
validate(swarm_device_api,[swarm_device_state]) -> ok;
validate(swarm_device_api,_) -> {error,invalid_components};
validate(Api,Providers) -> Api:validate(Providers).

start_scoped(Name,Dir,Providers) ->
    Ref=make_ref(),
    case supervisor:start_link(?MODULE,{self(),Ref,Name,Dir,Providers}) of
        {ok,Pid} -> receive {Ref,Device} -> {ok,Pid,Device} end;
        Error -> receive {Ref,_} -> ok after 0 -> ok end,Error
    end.

init({Parent,Ref,Name,Dir,Providers}) ->
    Device=swarm_device_scope:new(Name,Dir,Providers),
    Parent ! {Ref,Device},
    %% The host owns pg. Each Device owns its Session and Reception trees.
    tree(#{});
init([]) ->
    tree(#{
        groups => [#{id => swarm_permission_pg,start => {pg,start_link,[swarm_permission_pg]}},
                   #{id => swarm_published_state,start => {pg,start_link,[swarm_published_state]}}],
        runtime => [#{id => swarm_stall,start => {swarm_stall,start_link,[]}}]}).

tree(Host) ->
    Children=swarm_settings:component(runtime_children),
    Providers=swarm_settings:component(device_apis),
    Workers=lists:append([M:children() || M <- Providers,erlang:function_exported(M,children,0)]),
    ok=swarm_session_scope:init(),
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => swarm_settings,start => {swarm_settings,start_link,[]}}]
         ++ maps:get(groups,Host,[]) ++
         [#{id => swarm_local_graph,start => {swarm_local_graph,start_link,[]}},
          #{id => swarm_device_config,start => {swarm_device_config,start_link,[]}},
          #{id => swarm_saved_sessions,start => {swarm_saved_sessions,start_link,[]}},
          #{id => swarm_reception_sup,start => {swarm_reception_sup,start_link,[]},type => supervisor,shutdown => infinity}]
         ++ maps:get(after_reception,Children,[]) ++ Workers ++
         [#{id => swarm_join_history,start => {swarm_join_history,start_link,[]}},
          #{id => swarm_collection_limits,start => {swarm_collection_limits,start_link,[]}},
          #{id => swarm_sessions_sup,start => {swarm_sessions_sup,start_link,[swarm_settings:component(command_api)]},
            type => supervisor,shutdown => infinity}]
         ++ maps:get(runtime,Host,[])}}.
