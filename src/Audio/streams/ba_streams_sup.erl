%% The streams part's processes in a Session: the stream host. Started on
%% demand in the Session runtime, before audio (ba_audio_sup starts it), so a
%% restart of audio leaves the streams' state standing: the host sees its
%% media workers stop and opens its connections again.
-module(ba_streams_sup).
-behaviour(supervisor).
-export([start_link/0,ensure_started/0,init/1]).

start_link() -> supervisor:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[]).

ensure_started() ->
    %% Stream setup travels as gossip: no Session runtime, no streams.
    case swarm_session_scope:whereis(swarm_gossip) of
        undefined -> {error,session_not_started};
        _ ->
            case supervisor:start_child(swarm_session_scope:ref(swarm_session_runtime_sup),
                    #{id => ?MODULE,start => {?MODULE,start_link,[]},type => supervisor,shutdown => infinity}) of
                {ok,_} -> ok;
                {error,{already_started,_}} -> ok;
                Error -> Error
            end
    end.

init([]) -> {ok,{#{strategy => one_for_one,intensity => 5,period => 10},
    [#{id => stream_history,start => {ba_stream_history,start_link,[]}},
     #{id => stream_host,start => {ba_stream_host,start_link,[]}}]}}.
