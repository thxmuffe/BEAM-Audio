%% One local, owner-initiated round. Native programs share a private directory.
%% The only audio crossing a device boundary is the sound in the room.
-module(ba_local_calibration).
-behaviour(gen_server).
-export([start/0,start_link/2]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).

-define(SWEEP,{sweep,20,20000,4000}).
-define(PERMISSIONS,[calibrate_speaker,calibrate_microphone]).

start() ->
    case lists:all(fun ba_device_permission:allowed/1,?PERMISSIONS) of
        false -> {error,<<"Allow both speaker and microphone calibration on this Device.">>};
        true ->
            {ok,Engine}=ba_audio_engine:ensure(),
            Id=binary:encode_hex(crypto:strong_rand_bytes(8)),
            case ba_audio_sup:start_analysis(Id,?MODULE,[Engine,Id]) of
                {ok,_} -> {ok,#{id => Id}};
                {error,{already_started,_}} -> {error,<<"Local calibration is already running.">>};
                Error -> Error
            end
    end.

start_link(Engine,Id) ->
    gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,{Engine,Id},[]).

init({Engine,Id}) ->
    process_flag(trap_exit,true),
    monitor(process,Engine),
    Dir=filename:join(filename:basedir(user_cache,"beam-audio"),"measurement-"++binary_to_list(Id)),
    ok=filelib:ensure_dir(Dir),
    ok=file:make_dir(Dir),
    ok=file:change_mode(Dir,8#700),
    {ok,#{engine => Engine,dir => Dir,waiting => []},{continue,open}}.

handle_continue(open,#{engine := Engine}=S) ->
    case [ba_device_permission:enter(K) || K <- ?PERMISSIONS] of
        [{ok,_},{ok,_}] ->
            %% macOS may still be asking for permission. Never block the supervisor.
            Request=ba_audio_engine:send_command(Engine,#{op => local_open}),
            erlang:send_after(100000,self(),timeout),
            {noreply,S#{opening => Request}};
        _ -> finish({error,<<"Calibration permission is off.">>},S)
    end.

handle_call(result,_,#{result := Result}=S) -> {stop,normal,Result,S};
handle_call(result,From,#{waiting := Waiting}=S) -> {noreply,S#{waiting := [From|Waiting]}};
handle_call({revoke_permissions,_},_,S) -> {stop,normal,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info(unclaimed,S) -> {stop,normal,S};
handle_info(_,#{result := _}=S) -> {noreply,S};
handle_info(timeout,S) -> finish({error,<<"Local calibration timed out.">>},S);
handle_info({'DOWN',_,process,_,_},S) -> finish({error,<<"Audio engine stopped.">>},maps:remove(engine,S));
handle_info(Msg,#{opening := Request,dir := Dir}=S) ->
    case gen_server:check_response(Msg,Request) of
        {reply,{ok,#{output_rate := Rate}=Format}} ->
            {sweep,F1,F2,Ms}=?SWEEP,
            Args=["--render-sweep",filename:join(Dir,"clip")|[integer_to_list(N) || N <- [Rate,F1,F2,Ms]]],
            Port=open_port({spawn_executable,ba_synth:executable()},[{args,Args},exit_status,hide]),
            {noreply,(maps:remove(opening,S))#{synth => Port,format => Format}};
        {reply,Error} -> finish(Error,maps:remove(engine,S));
        {error,_} -> finish({error,<<"Audio engine stopped.">>},maps:remove(engine,S));
        no_reply -> {noreply,S}
    end;
handle_info({Port,{exit_status,0}},#{synth := Port,engine := Engine,dir := Dir}=S) ->
    {sweep,_,_,Ms}=?SWEEP,
    Path=filename:join(Dir,"mic.wav"),
    case ba_audio_engine:command(Engine,#{op => local_play,ms => Ms,path => unicode:characters_to_binary(Path),
                                         clip => unicode:characters_to_binary(filename:join(Dir,"clip"))}) of
        {ok,#{duration_ms := Duration}} ->
            erlang:send_after(Duration+500,self(),stop),
            {noreply,S#{path => Path}};
        Error -> finish(Error,S)
    end;
handle_info({Port,{exit_status,_}},#{synth := Port}=S) -> finish({error,<<"Cannot render the sweep.">>},S);
handle_info(stop,#{engine := Engine,path := Path,format := Format}=S) ->
    Result=case ba_audio_engine:command(Engine,#{op => local_stop}) of
        {ok,Recording} -> analyse(Path,Format,Recording);
        Error -> Error
    end,
    finish(Result,maps:remove(engine,S));
handle_info(_,S) -> {noreply,S}.

analyse(Path,#{input_channels := Inputs,input_rate := Rate}=Format,
        #{first_host_ns := First,output_host_ns := Starts,clipped := Clipped}) ->
    try
        Pairs=[pair(Path,Rate,First,Start,Output,Input) || {Output,Start} <- lists:enumerate(Starts),
                                                         Input <- lists:seq(1,Inputs)],
        {ok,Format#{pairs => Pairs,clipped => Clipped}}
    catch throw:Error -> Error end.

pair(Path,Rate,First,Start,Output,Input) ->
    %% Keep 300 ms either side, leaving the neighbouring sweep outside this window.
    {sweep,_,_,Ms}=?SWEEP,
    From=round((Start-First)*Rate/1.0e9)-Rate*3 div 10,
    Signal={window,?SWEEP,Input,max(0,From),Rate*(Ms+600) div 1000},
    {ok,Id}=ba_analysis:start(Path,Signal,{host,First,Start}),
    case ba_analysis:result(Id,30000) of
        {ok,Found} ->
            Found#{output_channel => Output,input_channel => Input,
                   detected => maps:get(<<"ir_snr_db">>,Found)>=20 andalso abs(maps:get(<<"arrival_ms">>,Found))<200};
        Error -> throw(Error)
    end.

finish(Result,#{waiting := Waiting}=S) ->
    cleanup(S),
    case Waiting of
        [] -> erlang:send_after(300000,self(),unclaimed),{noreply,#{result => Result}};
        _ -> [gen_server:reply(From,Result) || From <- Waiting],{stop,normal,#{}}
    end.

terminate(_,S) -> cleanup(S).
cleanup(S) ->
    case maps:find(engine,S) of
        {ok,Engine} -> try ba_audio_engine:command(Engine,#{op => local_stop},3000) catch exit:_ -> ok end;
        error -> ok
    end,
    case maps:find(dir,S) of
        {ok,Dir} -> file:del_dir_r(Dir);
        error -> ok
    end.
