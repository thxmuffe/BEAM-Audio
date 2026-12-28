-module(swarm_device_sup).
-behaviour(supervisor).
-export([start/1,start_link/0,start_link/2,init/1]).

start(Reporter) ->
    case ba_local_ip:configure() of
        ok -> start_device(Reporter);
        {error,_}=Error -> Error
    end.

start_device(Reporter) ->
    %% ex_ice starts Elixir's logger, which adds primary filters that translate
    %% OTP reports and drop supervisor reports; the core's crash notices are
    %% built from those reports, so Erlang's logger keeps its own configuration.
    [logger:remove_primary_filter(F) || F <- [logger_translator,logger_process_level]],
    %% It also leaves the primary level at debug, whatever its `level` setting
    %% said: ex_ice then formats a large debug line for every failed check, up
    %% to 100 a second while a network is gone (Mac log, 2026-11-29). Info.
    ok=logger:set_primary_config(level,info),
    %% Configure the platform before restoring participation.
    swarm_device_state:configure(),
    %% The application supplies the periodic summary.
    ok=ba_trace:sink(fun ba_chat:incident/2),
    ok=ba_trace:reporter(Reporter),
    case start_link() of
        {ok,_}=Started -> Started;
        Error -> ba_trace:reset(),Error
    end.

start_link() -> supervisor:start_link({local, ba_device_sup}, ?MODULE, []).

%% supervisor:start_child/2 returns the handle as extra start information.
start_link(Name,Dir) ->
    Ref=make_ref(),
    case supervisor:start_link(?MODULE,{self(),Ref,Name,Dir}) of
        {ok,Pid} -> receive {Ref,Device} -> {ok,Pid,Device} end;
        Error -> receive {Ref,_} -> ok after 0 -> ok end,Error
    end.

init({Parent,Ref,Name,Dir}) ->
    Device=swarm_device_scope:new(Name,Dir),
    Parent ! {Ref,Device},
    %% The host owns pg. Session and Reception trees are still single-Device.
    tree(#{});
init([]) ->
    ok=ba_session_scope:init(),
    Children=ba_settings:component(runtime_children),
    tree(#{
        groups => [#{id => ba_permission_pg,start => {pg,start_link,[ba_permission_pg]}},
                   #{id => ba_published_state,start => {pg,start_link,[ba_published_state]}}],
        reception => [#{id => ba_reception_sup,start => {ba_reception_sup,start_link,[]},
                        type => supervisor,shutdown => infinity}],
        after_reception => maps:get(after_reception,Children,[]),
        runtime => [#{id => ba_sessions_sup,start => {ba_sessions_sup,start_link,[swarm_device_api]},
                      type => supervisor,shutdown => infinity},
                    #{id => ba_stall,start => {swarm_stall,start_link,[]}}]}).

tree(Children) ->
    {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},
         [#{id => ba_settings,start => {ba_settings,start_link,[]}}]
         ++ maps:get(groups,Children,[]) ++
         [#{id => ba_local_graph,start => {ba_local_graph,start_link,[]}},
          #{id => ba_device_config,start => {ba_device_config,start_link,[]}},
          #{id => swarm_saved_sessions,start => {swarm_saved_sessions,start_link,[]}}]
         ++ maps:get(reception,Children,[]) ++ maps:get(after_reception,Children,[]) ++
         [#{id => ba_join_history,start => {ba_join_history,start_link,[]}},
          #{id => ba_collection_limits,start => {ba_collection_limits,start_link,[]}}]
         ++ maps:get(runtime,Children,[])}}.
