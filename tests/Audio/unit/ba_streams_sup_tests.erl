%% Streams and audio have their own supervisors in the Session runtime, so
%% one restarting leaves the other standing. (Before, the stream host was
%% the first child of ba_audio_sup: a host restart stopped all of audio.)
-module(ba_streams_sup_tests).
-behaviour(supervisor).
-include_lib("eunit/include/eunit.hrl").
-export([init/1]).

%% Stands in for swarm_session_runtime_sup: the same strategy, no fixed children.
init(runtime) -> {ok,{#{strategy => rest_for_one,intensity => 5,period => 10},[]}}.

audio_restart_leaves_streams_test() ->
    OldSeed=os:getenv("BA_IDENTITY_SEED"),os:putenv("BA_IDENTITY_SEED",lists:duplicate(64,$C)),
    {ok,Graph}=swarm_local_graph:start_link(),
    Pg=case pg:start(swarm_published_state) of {ok,P} -> P;{error,{already_started,_}} -> undefined end,
    Gossip=spawn(fun Loop() -> receive _ -> Loop() end end),true=register(swarm_gossip,Gossip),
    {ok,Runtime}=supervisor:start_link({local,swarm_session_runtime_sup},?MODULE,runtime),
    try
        ok=ba_audio_sup:ensure_started(),
        Host=whereis(ba_stream_host),Streams=whereis(ba_streams_sup),Audio=whereis(ba_audio_sup),
        ?assert(is_pid(Host)),
        %% Streams start first: audio comes after them in the runtime.
        ?assertMatch([{ba_streams_sup,Streams,_,_},{ba_audio_sup,Audio,_,_}],
                     lists:reverse(supervisor:which_children(Runtime))),
        exit(Audio,kill),
        NewAudio=wait_new(ba_audio_sup,Audio),
        ?assertNotEqual(Audio,NewAudio),
        ?assertEqual(Host,whereis(ba_stream_host)),
        exit(Host,kill),
        ?assertNotEqual(Host,wait_new(ba_stream_host,Host)),
        ?assertEqual(Streams,whereis(ba_streams_sup)),
        ?assertEqual(NewAudio,whereis(ba_audio_sup))
    after
        unlink(Runtime),exit(Runtime,shutdown),wait_gone(Runtime),
        unregister(swarm_gossip),exit(Gossip,kill),
        unlink(Graph),exit(Graph,shutdown),[gen_server:stop(Pg) || is_pid(Pg)],
        case OldSeed of false -> os:unsetenv("BA_IDENTITY_SEED");_ -> os:putenv("BA_IDENTITY_SEED",OldSeed) end
    end.

wait_new(Name,Old) -> wait_new(Name,Old,100).
wait_new(Name,_,0) -> error({not_restarted,Name});
wait_new(Name,Old,N) ->
    case whereis(Name) of
        P when is_pid(P),P=/=Old -> P;
        _ -> timer:sleep(10),wait_new(Name,Old,N-1)
    end.
wait_gone(Pid) ->
    Ref=monitor(process,Pid),
    receive {'DOWN',Ref,_,_,_} -> ok after 2000 -> error(runtime_not_stopped) end.
