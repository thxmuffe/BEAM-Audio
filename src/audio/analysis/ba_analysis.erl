%% Owner of the native analysis (native/analysis/analysis.cpp), as ba_synth
%% owns the synth. Each request is its own process under ba_audio_sup that
%% runs the native analysis once, beside the engine, so heavy work never
%% competes with playback and several run at once; no samples cross here.
%% start/3 returns at once; result/2 waits for the answer, which ends the job.
-module(ba_analysis).
-behaviour(gen_server).
-export([start/3,result/2,executable/0,start_link/3]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-define(RUN_MS,30000).        %% the native analysis may take this long
-define(UNCLAIMED_MS,300000). %% a result nobody asks for is dropped after this

%% Finds a synth Signal ({tones,[{Hz,Ms}]} or {sweep,F1,F2,Ms}), scheduled at
%% Session time StartNs, in a recording the engine's recorder wrote (Path, and
%% its Path.json). The result (result/2) is the native analysis's (see
%% analysis.cpp) plus arrival_ms: where the signal (for a sweep, its direct
%% sound) starts after StartNs, by the recording's Session time.
start(Path,Signal,StartNs) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(8)),
    case ba_audio_sup:start_analysis(Id,?MODULE,[Path,Signal,StartNs]) of
        {ok,_} -> {ok,Id};
        Error -> Error
    end.

%% Waits up to TimeoutMs for analysis Id; a result can be taken once.
result(Id,TimeoutMs) ->
    case ba_audio_sup:analysis(Id) of
        undefined -> {error,<<"No such analysis.">>};
        Pid -> try gen_server:call(Pid,result,TimeoutMs) catch exit:{timeout,_} -> {error,<<"The analysis is still running.">>} end
    end.

%% Built beside the engine (builds/CLI/ba_analysis, .exe on Windows).
executable() ->
    Engine=ba_audio_engine:executable(),
    filename:join(filename:dirname(Engine),"ba_analysis"++filename:extension(Engine)).

start_link(Path,Signal,StartNs) -> gen_server:start_link(?MODULE,{Path,Signal,StartNs},[]).

init({Path,Signal,StartNs}) ->
    case recording_start(Path,StartNs) of
        {ok,First,Start} ->
            Args=case Signal of
                {tones,Tones} -> ["--tones",lists:flatten(lists:join(" ",[io_lib:format("~b:~b",[Hz,Ms]) || {Hz,Ms} <- Tones]))];
                {sweep,_,_,_} -> sweep_args(Signal);
                {window,Sweep,Channel,From,Frames} ->
                    sweep_args(Sweep)++["--channel",integer_to_list(Channel),"--from-frame",integer_to_list(From),
                                        "--frames",integer_to_list(Frames)]
            end,
            Port=open_port({spawn_executable,executable()},
                [{args,["--wav",Path|Args]},exit_status,binary,stderr_to_stdout,hide]),
            erlang:send_after(?RUN_MS,self(),too_long),
            {ok,#{port => Port,out => [],first => First,start => Start,waiting => []}};
        Error -> {ok,done(Error,#{waiting => []})}
    end.

handle_call(result,_,#{result := Result}=S) -> {stop,normal,Result,S};
handle_call(result,From,#{waiting := Waiting}=S) -> {noreply,S#{waiting := [From|Waiting]}};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info({Port,{data,Data}},#{port := Port,out := Out}=S) -> {noreply,S#{out := [Out,Data]}};
handle_info({Port,{exit_status,0}},#{port := Port,out := Out,first := First,start := StartNs}=S) ->
    Result=case json:decode(iolist_to_binary(Out)) of
        #{<<"rate">> := Rate,<<"onset_frame">> := Onset}=Found ->
            {ok,Found#{<<"arrival_ms">> => (First+Onset*1.0e9/Rate-StartNs)/1.0e6}};
        _ -> {error,<<"The analysis gave no result.">>}
    end,
    finish(Result,S);
handle_info({Port,{exit_status,_}},#{port := Port,out := Out}=S) -> finish({error,string:trim(iolist_to_binary(Out))},S);
handle_info(too_long,#{port := Port}=S) -> port_close(Port),finish({error,<<"The analysis took too long.">>},S);
handle_info(unclaimed,S) -> {stop,normal,S};
handle_info(_,S) -> {noreply,S}.

%% Answer whoever waits (the job ends), or keep the result for a while.
finish(Result,#{waiting := []}=S) -> {noreply,done(Result,S)};
finish(Result,#{waiting := Waiting}=S) -> [gen_server:reply(W,Result) || W <- Waiting],{stop,normal,S}.
done(Result,S) ->
    erlang:send_after(?UNCLAIMED_MS,self(),unclaimed),
    (maps:without([port],S))#{result => Result}.

sweep_args({sweep,F1,F2,Ms}) -> ["--sweep",lists:flatten(io_lib:format("~b:~b:~b",[F1,F2,Ms]))].

%% Local input and output already share one host clock.
recording_start(_Path,{host,First,Start}) -> {ok,First,Start};
recording_start(Path,Start) ->
    case file:read_file(Path++".json") of
        {ok,Json} ->
            case json:decode(Json) of
                #{<<"first_session_ns">> := First} when is_integer(First) -> {ok,First,Start};
                _ -> {error,<<"The recording has no Session time.">>}
            end;
        _ -> {error,<<"No recording at that path.">>}
    end.
