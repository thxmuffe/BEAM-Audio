%% Audio's processes in a Session: the engine controller, published sources, media
%% workers and analysis jobs. Started on demand in the Session runtime, after
%% streams (the stream host owns the media workers; they stop with it).
-module(ba_audio_sup).
-behaviour(supervisor).
-export([start_link/0, ensure_started/0, start_source/1, start_media/1, media/0, init/1]).
-export([start_analysis/3, analysis/1]).

start_link() -> supervisor:start_link(swarm_session_scope:registration(?MODULE), ?MODULE, []).

ensure_started() ->
    %% Audio carries streams: streams first (and no Session runtime, neither).
    case ba_streams_sup:ensure_started() of
        ok ->
            case supervisor:start_child(swarm_session_scope:ref(swarm_session_runtime_sup),
                    #{id => ?MODULE, start => {?MODULE, start_link, []},
                      type => supervisor, shutdown => infinity}) of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok;
                Error -> Error
            end;
        Error -> Error
    end.

start_source(Offer) -> start_child(source, ba_audio_source, [Offer]).
start_media(Args) ->
    %% Media workers use the Device's engine. Start it here, in the caller: a
    %% child's init must never ask this supervisor to start another child.
    case ba_audio_engine:ensure() of
        {ok,_} -> start_child(subscription,ba_media_session,[Args]);
        Error -> Error
    end.

%% An analysis job (ba_analysis), found again by its Id.
start_analysis(Id, Module, Args) ->
    case ensure_started() of
        ok -> supervisor:start_child(swarm_session_scope:ref(?MODULE), #{id => {analysis, Id},
                  start => {Module, start_link, Args}, restart => temporary});
        Error -> Error
    end.
analysis(Id) ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> undefined;
        _ -> case [Pid || {{analysis, I}, Pid, _, _} <- supervisor:which_children(swarm_session_scope:ref(?MODULE)), I =:= Id, is_pid(Pid)] of
                 [Pid] -> Pid;
                 [] -> undefined
             end
    end.

start_child(Kind, Module, Args) ->
    supervisor:start_child(swarm_session_scope:ref(?MODULE), #{id => {Kind, make_ref()},
        start => {Module, start_link, Args}, restart => temporary}).

media() ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> [];
        _ -> [Pid || {{subscription, _}, Pid, _, _} <- supervisor:which_children(swarm_session_scope:ref(?MODULE)), is_pid(Pid)]
    end.

%% Children start on demand; one that dies takes the ones started after it.
init([]) -> {ok, {#{strategy => rest_for_one, intensity => 5, period => 10}, []}}.
