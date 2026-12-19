%% One temporary worker per participant. The signed invitation's author alone
%% assigns output slots. Every participant keeps its own continuous recording.
-module(ba_session_calibration).
-behaviour(gen_server).
-export([start/1,receive_record/3,start_link/1]).
-export([init/1,handle_continue/2,handle_info/2,handle_call/3,handle_cast/2,terminate/2]).
-define(STRIDE,3500).
-define(SWEEP,4000).
-define(LEAD,3000).

start(Self) ->
    join(Self,Self,binary:encode_hex(crypto:strong_rand_bytes(16))).

receive_record(Author,_,#{<<"detected">> := Good,<<"total">> := Total,<<"clipped">> := Clips}) ->
    report(Author,Good,Total,Clips);
receive_record(Author,Id,<<"invite">>) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} when Author=/=Self ->
            case join(Self,Author,Id) of
                {error,Reason} when is_binary(Reason) -> notice(Self,Reason);
                _ -> ok
            end;
        _ -> ok
    end;
receive_record(Author,Id,Value) ->
    case ba_session_scope:whereis(ba_local_calibration) of
        undefined -> ok;
        Pid -> Pid ! {round,Id,Author,Value}
    end.

join(Self,Leader,Id) ->
    case {application:get_env(ba_device,session_observer,false),os:type(),ba_session_scope:whereis(ba_local_calibration)} of
        {true,_,_} -> {error,observer};
        {_,_,P} when is_pid(P) -> {error,<<"Calibration is already running.">>};
        {_,{unix,darwin},_} -> approve(Self,Leader,Id);
        _ -> {error,unsupported}
    end.

approve(Self,Leader,Id) ->
    From=case Leader of Self -> <<"local">>;_ -> Leader end,
    case [R || K <- [calibrate_microphone,calibrate_speaker],{error,R} <- [ba_requests:approve(K,From)]] of
        [] ->
            case ba_audio_sup:start_analysis(Id,?MODULE,[#{id => Id,self => Self,leader => Leader}]) of
                {ok,_} -> ok;
                _ -> {error,<<"Cannot start calibration.">>}
            end;
        _ -> {error,<<"Check calibration permissions in Requests and Settings, then retry /calibrate.">>}
    end.

%% Share the local calibration registration with the standalone CLI.
start_link(S) -> gen_server:start_link(ba_session_scope:registration(ba_local_calibration),?MODULE,S,[]).
init(S) ->
    process_flag(trap_exit,true),
    {ok,S,{continue,open}}.

handle_continue(open,#{self := Self}=S) ->
    maybe
        {ok,_} ?= ba_device_permission:enter(calibrate_microphone),
        {ok,_} ?= ba_device_permission:enter(calibrate_speaker),
        {ok,E} ?= ba_audio_engine:ensure(),
        monitor(process,E),
        notice(Self,<<"is preparing for Session calibration.">>),
        Ref=ba_audio_engine:send_command(E,#{op => local_open}),
        erlang:send_after(20000,self(),timeout),
        {noreply,S#{engine => E,opening => Ref}}
    else
        _ -> fail(S,<<"Cannot acquire the microphone and speakers.">>)
    end.

handle_info(timeout,#{path := _}=S) -> {noreply,S};
handle_info(timeout,S) -> fail(S,<<"Timed out waiting for calibration.">>);
handle_info({'DOWN',_,process,_,_},S) -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
handle_info(Msg,#{opening := Ref}=S) ->
    case gen_server:check_response(Msg,Ref) of
        {reply,{ok,#{output_channels := N}=Format}} ->
            ready(N,(maps:remove(opening,S))#{format => Format});
        {reply,{error,Reason}} -> fail(maps:remove(engine,S),Reason);
        {error,_} -> fail(maps:remove(engine,S),<<"Audio engine stopped.">>);
        no_reply -> {noreply,S}
    end;
handle_info({round,Id,A,N},#{id := Id,ready := Ready}=S) when is_integer(N),map_size(Ready)<8 ->
    {noreply,S#{ready := Ready#{A => N}}};
handle_info(schedule,#{ready := Outputs}=S) ->
    {ok,Now}=ba_clock:session_time(erlang:monotonic_time(nanosecond)),
    Plan=#{<<"start_ms">> => Now div 1000000+?LEAD,<<"outputs">> => Outputs},
    publish(S,Plan),
    arm(Plan,maps:remove(ready,S));
handle_info({round,Id,A,Plan},#{id := Id,leader := A,waiting := true}=S) when is_map(Plan) ->
    arm(Plan,maps:remove(waiting,S));
handle_info(stop,#{engine := E}=S) ->
    Result=ba_audio_engine:command(E,#{op => local_stop}),
    Closed=maps:remove(engine,S),
    case Result of
        {ok,Recording} ->
            erlang:send_after(30000,self(),analysis_timeout),
            self() ! analyse,
            {noreply,Closed#{analyser => E,recording => Recording}};
        {error,Reason} -> fail(Closed,Reason)
    end;
handle_info(analysis_timeout,S) -> fail(S,<<"Analysis timed out.">>);
handle_info(analyse,#{analyser := E}=S) ->
    case ba_audio_engine:command(E,#{op => local_result}) of
        {ok,#{pending := true}} -> erlang:send_after(150,self(),analyse),{noreply,S};
        {ok,#{pairs := Pairs}} -> complete(Pairs,S);
        {error,Reason} -> fail(S,Reason)
    end;
handle_info(_,S) -> {noreply,S}.

ready(N,#{self := Self,leader := Self}=S) ->
    publish(S,<<"invite">>),
    erlang:send_after(5000,self(),schedule),
    {noreply,S#{ready => #{Self => N}}};
ready(N,S) ->
    publish(S,N),
    {noreply,S#{waiting => true}}.

publish(#{id := Id},Value) -> ba_gossip:observe(session,<<"calibrate:",Id/binary>>,Value).

arm(#{<<"start_ms">> := Start,<<"outputs">> := Outputs},#{self := Self,engine := E,format := #{output_channels := N}}=S) ->
    Slots=[{Device,Channel} || {Device,Count} <- lists:sort(maps:to_list(Outputs)),Channel <- lists:seq(1,Count)],
    maybe
        {ok,N} ?= maps:find(Self,Outputs),
        {ok,#{internal_ns := Host,session_ns := Now}} ?= ba_audio_engine:command(E,#{op => clock}),
        true ?= is_integer(Now),
        Remaining=Start-Now div 1000000,
        true ?= (Remaining>300 andalso Remaining=<5000),
        First=Host+Start*1000000-Now,
        Offset=length(lists:takewhile(fun({D,_}) -> D=/=Self end,Slots)),
        Dir=filename:join(filename:basedir(user_cache,"beam-audio"),"round-"++binary_to_list(maps:get(id,S))++"-"++binary_to_list(Self)),
        ok ?= filelib:ensure_dir(Dir),
        ok ?= file:make_dir(Dir),
        ok ?= file:change_mode(Dir,8#700),
        Path=filename:join(Dir,"mic.wav"),
        Play=#{op => local_play,path => unicode:characters_to_binary(Path),ms => ?SWEEP,
               first_host_ns => First,count => length(Slots),start_host_ns => First+Offset*?STRIDE*1000000,stride_ms => ?STRIDE},
        case ba_audio_engine:command(E,Play) of
            {ok,_} ->
                Duration=Remaining+(length(Slots)-1)*?STRIDE+?SWEEP+750,
                erlang:send_after(Duration,self(),stop),
                notice(Self,io_lib:format("is recording ~B Devices, ~B mono outputs.",[map_size(Outputs),length(Slots)])),
                {noreply,S#{path => Path,slots => Slots,start => Start}};
            {error,Why} -> fail(S#{path => Path},Why)
        end
    else
        error -> fail(S,<<"No slot assigned.">>);
        false -> fail(S,<<"Clock unavailable or schedule outside the start window.">>);
        {error,Reason} when is_atom(Reason) -> fail(S,list_to_binary(file:format_error(Reason)));
        {error,Reason} -> fail(S,Reason);
        _ -> fail(S,<<"Output count changed.">>)
    end.

handle_call({revoke_permissions,_},_,S) -> {stop,normal,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.

terminate(_,S) ->
    case maps:find(engine,S) of
        {ok,E} -> try ba_audio_engine:command(E,#{op => local_stop},3000) catch exit:_ -> ok end;
        error -> ok
    end,
    case maps:find(path,S) of
        {ok,Path} -> file:del_dir_r(filename:dirname(Path));
        error -> ok
    end.

fail(#{self := Self}=S,Reason) ->
    Text=case is_binary(Reason) of true -> Reason;false -> <<"Audio unavailable.">> end,
    notice(Self,["Calibration failed. ",Text]),
    {stop,normal,S}.
notice(Self,Text) -> ba_chat:notice(calibration,Self,iolist_to_binary(Text),info).

complete(Pairs,#{self := Self,slots := Slots,format := Format,recording := Recording,id := Id,start := Start}=S) ->
    Results=[begin
        {Device,Ch}=lists:nth(Index,Slots),
        P#{output_device => Device,output_channel => Ch,detected => SNR>=20 andalso abs(Delay)<200}
    end || #{slot := Index,arrival_ms := Delay,ir_snr_db := SNR}=P <- Pairs],
    Snapshot=Format#{round => Id,device => Self,start_ms => Start,stride_ms => ?STRIDE,
                     recording => Recording,pairs => Results},
    File=filename:join([os:getenv("HOME"),".beamaudio","session-"++binary_to_list(Self)++".json"]),
    maybe
        ok ?= filelib:ensure_dir(File),
        ok ?= ba_device_store:replace_json(File,Snapshot),
        Good=length([ok || #{detected := true} <- Results]),
        Clips=maps:get(clipped,Recording),
        publish(S,#{<<"detected">> => Good,<<"total">> => length(Results),<<"clipped">> => Clips}),
        report(Self,Good,length(Results),Clips),
        {stop,normal,S}
    else
        _ -> fail(S,<<"Cannot save the Session measurement.">>)
    end.

report(Device,Good,Total,Clips) ->
    notice(Device,io_lib:format("finished Session calibration. ~B/~B paths detected, ~B clipped samples.",
                                [Good,Total,Clips])).
