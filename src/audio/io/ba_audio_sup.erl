%% On demand after the clock in the dependency-ordered runtime branch.
-module(ba_audio_sup).
-behaviour(supervisor).
-export([start_link/0, ensure_started/0, start_source/1, start_media/1, media/0, init/1]).
-export([start_analysis/3, analysis/1]).

start_link() -> supervisor:start_link(ba_session_scope:registration(?MODULE), ?MODULE, []).

ensure_started() ->
    %% Stream setup travels as gossip: no Session runtime, no audio.
    case ba_session_scope:whereis(ba_gossip) of
        undefined -> {error, session_not_started};
        _ ->
            case supervisor:start_child(ba_session_scope:ref(ba_session_runtime_sup),
                    #{id => ?MODULE, start => {?MODULE, start_link, []},
                      type => supervisor, shutdown => infinity}) of
                {ok, _} -> ok;
                {error, {already_started, _}} -> ok;
                Error -> Error
            end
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
        ok -> supervisor:start_child(ba_session_scope:ref(?MODULE), #{id => {analysis, Id},
                  start => {Module, start_link, Args}, restart => temporary});
        Error -> Error
    end.
analysis(Id) ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> undefined;
        _ -> case [Pid || {{analysis, I}, Pid, _, _} <- supervisor:which_children(ba_session_scope:ref(?MODULE)), I =:= Id, is_pid(Pid)] of
                 [Pid] -> Pid;
                 [] -> undefined
             end
    end.

start_child(Kind, Module, Args) ->
    supervisor:start_child(ba_session_scope:ref(?MODULE), #{id => {Kind, make_ref()},
        start => {Module, start_link, Args}, restart => temporary}).

media() ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> [];
        _ -> [Pid || {{subscription, _}, Pid, _, _} <- supervisor:which_children(ba_session_scope:ref(?MODULE)), is_pid(Pid)]
    end.

init([]) -> {ok, {#{strategy => rest_for_one, intensity => 5, period => 10},
    [#{id => audio_receiver,start => {ba_audio_receiver,start_link,[]}}]}}.
