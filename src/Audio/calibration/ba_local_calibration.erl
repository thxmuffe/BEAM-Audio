%% One local round. Native programs share a private directory.
%% The only audio crossing a device boundary is the sound in the room.
%% compare/1 is the other kind: it measures the output playing now against this
%% Device's built-in speakers and gives it a delay (ba_session_alignment).
-module(ba_local_calibration).
-behaviour(gen_server).
-export([start/0,start/1,compare/1,start_link/3]).
-ifdef(TEST).
-export([compared/3]).
-endif.
-export_type([event/0]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).

-type event() :: opening | {playing,pos_integer(),pos_integer()} | {ok,map()} | {error,term()}.
-type delivery() :: collect | {compare,[map()]} | fun((event()) -> ok).
-type started() :: {ok,#{id := binary()}} | {error,term()}.

-define(SWEEP,{sweep,20,20000,4000}).
-define(PERMISSIONS,[calibrate_speaker,calibrate_microphone]).
%% Compare's sweeps are a round's: 4 s long, the next starting 3.5 s after.
-define(NEXT_MS,3500).
-define(SWEEP_MS,4000).

%% The CLI collects the result by id. An interactive caller can instead
%% receive progress and the final result without holding its request open.
-spec start() -> started().
start() -> start(collect).

-spec start(delivery()) -> started().
start(Delivery) ->
    maybe
        ok ?= available(),
        ok ?= case ba_audio_policy:calibration_role() of
            measure -> permissions(Delivery);
            _ -> {error,<<"Local measurement requires calibration and microphone access.">>}
        end,
        {ok,Engine} ?= ba_audio_engine:ensure(),
        Id=swarm_hex:random(8),
        case ba_audio_sup:start_analysis(Id,?MODULE,[Engine,Id,Delivery]) of
            {ok,_} -> {ok,#{id => Id}};
            {error,{already_started,_}} -> {error,<<"Local calibration is already running.">>};
            {error,{{already_started,_},_}} -> {error,<<"Local calibration is already running.">>};
            Error -> Error
        end
    end.

%% Starts itself, so only with permission already given: nothing is asked.
%% Delays: this Device's saved outputs, #{id := Id, ms := Ms}.
-spec compare([map()]) -> started().
compare(Delays) -> start({compare,Delays}).

available() ->
    case {os:type(),swarm_settings:env("BA_PLATFORM")} of
        {{unix,darwin},Platform} when Platform=/="ios" ->
            case filelib:is_regular(ba_synth:executable()) andalso filelib:is_regular(ba_analysis:executable()) of
                true -> ok;
                false -> {error,<<"Rebuild with the calibration helpers ba_synth and ba_analysis.">>}
            end;
        _ -> {error,<<"Local acoustic calibration is available on macOS only.">>}
    end.

permissions(Delivery) when Delivery=:=collect; element(1,Delivery)=:=compare ->
    case lists:all(fun ba_audio_policy:allowed/1,?PERMISSIONS) of
        true -> ok;
        false -> {error,<<"Allow both speaker and microphone calibration on this Device.">>}
    end;
permissions(_) ->
    %% Ask for both resources together. Approval never starts sound by itself.
    case [Reason || Key <- ?PERMISSIONS, {error,Reason} <- [swarm_requests:approve(Key,<<"local">>)]] of
        [] -> ok;
        [waiting_for_approval] -> {error,waiting_for_approval};
        [waiting_for_approval,waiting_for_approval] -> {error,waiting_for_approval};
        _ -> {error,<<"Check Calibration under Settings before trying again.">>}
    end.

-spec start_link(pid(),binary(),delivery()) -> gen_server:start_ret().
start_link(Engine,Id,Notify) ->
    gen_server:start_link(swarm_scope:registration(?MODULE),?MODULE,{Engine,Id,Notify},[]).

init({Engine,Id,Notify}) ->
    process_flag(trap_exit,true),
    monitor(process,Engine),
    Dir=filename:join(filename:basedir(user_cache,"beam-audio"),"measurement-"++binary_to_list(Id)),
    ok=filelib:ensure_dir(Dir),
    ok=file:make_dir(Dir),
    ok=file:change_mode(Dir,8#700),
    {ok,#{engine => Engine,dir => Dir,notify => Notify,waiting => []},{continue,open}}.

handle_continue(open,#{engine := Engine,notify := Notify}=S) ->
    case [ba_audio_policy:enter(K) || K <- ?PERMISSIONS] of
        [{ok,_},{ok,_}] ->
            %% macOS may still be asking for permission. Never block the supervisor.
            notify(S,opening),
            All=case Notify of {compare,_} -> #{all_outputs => true};_ -> #{} end,
            Request=ba_audio_engine:send_command(Engine,All#{op => local_open}),
            erlang:send_after(100000,self(),timeout),
            {noreply,S#{opening => Request}};
        _ -> finish({error,<<"Calibration permission is off.">>},S)
    end.

handle_call(result,_,#{result := Result}=S) -> {stop,normal,Result,S};
handle_call(result,From,#{waiting := Waiting}=S) -> {noreply,S#{waiting := [From|Waiting]}};
handle_call({revoke_permissions,_},_,S) ->
    notify(S,{error,<<"Calibration permission was revoked.">>}),
    {stop,normal,ok,S};
handle_call(_,_,S) -> {reply,{error,unknown_call},S}.
handle_cast(_,S) -> {noreply,S}.

handle_info(unclaimed,S) -> {stop,normal,S};
handle_info(_,#{result := _}=S) -> {noreply,S};
handle_info(timeout,S) -> finish({error,<<"Local calibration timed out.">>},S);
handle_info({'DOWN',_,process,_,_},S) -> finish({error,<<"Audio engine stopped.">>},maps:remove(engine,S));
handle_info(Msg,#{opening := Request,dir := Dir,notify := Notify}=S) ->
    case gen_server:check_response(Msg,Request) of
        {reply,{ok,Format}} when element(1,Notify)=:=compare -> play_all(Format,maps:remove(opening,S));
        {reply,{ok,#{output_rate := Rate}=Format}} ->
            {sweep,F1,F2,Ms}=?SWEEP,
            Args=["--render-sweep",filename:join(Dir,"clip")|[integer_to_list(N) || N <- [Rate,F1,F2,Ms]]],
            Port=open_port({spawn_executable,ba_synth:executable()},[{args,Args},exit_status,hide]),
            {noreply,(maps:remove(opening,S))#{synth => Port,format => Format}};
        {reply,Error} -> finish(Error,maps:remove(engine,S));
        {error,_} -> finish({error,<<"Audio engine stopped.">>},maps:remove(engine,S));
        no_reply -> {noreply,S}
    end;
handle_info({Port,{exit_status,0}},#{synth := Port,engine := Engine,dir := Dir,
                                    format := #{input_channels := Inputs,output_channels := Outputs}}=S) ->
    {sweep,_,_,Ms}=?SWEEP,
    Path=filename:join(Dir,"mic.wav"),
    case ba_audio_engine:command(Engine,#{op => local_play,ms => Ms,path => unicode:characters_to_binary(Path),
                                         clip => unicode:characters_to_binary(filename:join(Dir,"clip"))}) of
        {ok,#{duration_ms := Duration}} ->
            notify(S,{playing,Outputs,Inputs}),
            erlang:send_after(Duration+500,self(),stop),
            {noreply,S#{path => Path}};
        Error -> finish(Error,S)
    end;
handle_info({Port,{exit_status,_}},#{synth := Port}=S) -> finish({error,<<"Cannot render the sweep.">>},S);
handle_info(stop,#{engine := Engine,notify := {compare,_}}=S) ->
    case ba_audio_engine:command(Engine,#{op => local_stop}) of
        {ok,_} -> self() ! analysed,{noreply,S};
        Error -> finish(Error,maps:remove(engine,S))
    end;
handle_info(analysed,#{engine := Engine,notify := {compare,Delays},format := #{outputs := Outputs}}=S) ->
    case ba_audio_engine:command(Engine,#{op => local_result}) of
        {ok,#{pending := true}} -> erlang:send_after(500,self(),analysed),{noreply,S};
        {ok,#{pairs := Pairs}} -> finish(apply_compared(compared(Outputs,Pairs,Delays)),maps:remove(engine,S));
        Error -> finish(Error,maps:remove(engine,S))
    end;
handle_info(stop,#{engine := Engine,path := Path,format := Format}=S) ->
    Result=case ba_audio_engine:command(Engine,#{op => local_stop}) of
        {ok,Recording} -> analyse(Path,Format,Recording);
        Error -> Error
    end,
    finish(Result,maps:remove(engine,S));
handle_info(_,S) -> {noreply,S}.

%% Every output in turn, one sweep a channel, heard by this Device's microphone.
play_all(#{output_channels := N,outputs := [_,_|_]}=Format,#{engine := Engine,dir := Dir}=S) ->
    Volume=case ba_session_volume:current() of none -> 100;V -> V end,
    Starts=lists:seq(0,N*?NEXT_MS,?NEXT_MS),
    maybe
        {ok,#{internal_ns := Now}} ?= ba_audio_engine:command(Engine,#{op => clock}),
        {ok,_} ?= ba_audio_engine:command(Engine,#{op => local_play,starts_ms => Starts,own_slot => 0,channels => N,
            first_host_ns => Now+1000000000,gain => Volume*Volume/10000,
            path => unicode:characters_to_binary(filename:join(Dir,"mic.wav"))}),
        %% The last start listed is where the last sweep's window ends.
        erlang:send_after(1000+lists:last(Starts)+?SWEEP_MS+500,self(),stop),
        {noreply,S#{format => Format}}
    else
        Error -> finish(Error,S)
    end;
play_all(_,S) -> finish({error,<<"There is no built-in speaker to compare with.">>},S).

%% The output playing is listed first. It gets a built-in speaker's delay, plus
%% how much later its sweeps reached the microphone. That includes the longer
%% way through the air, about 3 ms a metre.
compared([#{id := Id,name := Name,onboard := false,channels := Channels}|Others],Pairs,Delays) ->
    Saved=maps:from_list([{O,Ms} || #{id := O,ms := Ms} <- Delays]),
    Known=[O || #{id := O,onboard := true} <- Others,is_map_key(O,Saved)],
    case Known of
        [Ref|_] ->
            Before=lists:takewhile(fun(#{id := O}) -> O=/=Ref end,Others),
            First=Channels+lists:sum([C || #{channels := C} <- Before]),
            [#{channels := RefChannels}|_]=lists:nthtail(length(Before),Others),
            maybe
                {ok,New} ?= arrival(Pairs,0,Channels),
                {ok,Old} ?= arrival(Pairs,First,RefChannels),
                Ms=maps:get(Ref,Saved)+New-Old,
                true ?= Ms>-50 andalso Ms<1000,
                {ok,#{id => Id,name => Name},Ms}
            else
                _ -> {error,<<"The microphone did not hear both speakers well enough.">>}
            end;
        [] -> {error,<<"No built-in speaker has been calibrated in this Session.">>}
    end;
compared(_,_,_) -> {error,<<"Only a separate speaker is compared with the built-in ones.">>}.
%% The middle arrival of an output's channels, of those clearly heard.
arrival(Pairs,First,Channels) ->
    case lists:sort([A || #{slot := C,arrival_ms := A,ir_snr_db := SNR}=P <- Pairs,C>First,C=<First+Channels,
                          SNR>=20,maps:get(reference_input,P,true)]) of
        [] -> none;
        Heard -> {ok,(lists:nth((length(Heard)+1) div 2,Heard)+lists:nth(length(Heard) div 2+1,Heard))/2}
    end.

apply_compared({ok,#{id := Id}=Output,Ms}) ->
    ok=ba_session_alignment:set([{Output,Ms}],swarm_hex:random(16)),
    {ok,#{output => Id,ms => Ms}};
apply_compared(Error) -> Error.

analyse(Path,#{input_channels := Inputs,input_rate := Rate}=Format,
        #{first_host_ns := First,output_host_ns := Starts,clipped := Clipped}) ->
    try
        Pairs=[pair(Path,Rate,First,Start,Output,Input) || {Output,Start} <- lists:enumerate(Starts),
                                                         Input <- lists:seq(1,Inputs)],
        save(Format#{pairs => Pairs,clipped => Clipped})
    catch throw:Error -> Error end.

%% Preserve the last usable round if no path could be measured.
save(#{pairs := Pairs,clipped := Clipped}=Result) ->
    case Clipped=:=0 andalso lists:any(fun(#{detected := D}) -> D end,Pairs) of
        false -> {ok,Result#{saved => false}};
        true ->
            Id=swarm_authentication:device_id(),
            Now=calendar:system_time_to_rfc3339(erlang:system_time(millisecond),[{unit,millisecond},{offset,"Z"}]),
            Snapshot=Result#{version => 1,device => Id,device_name => swarm_device_label:local(Id),
                              measured_at => list_to_binary(Now)},
            Path=filename:join([os:getenv("HOME"),".beamaudio","calibration.json"]),
            maybe
                ok ?= filelib:ensure_dir(Path),
                ok ?= swarm_device_store:replace_json(Path,Snapshot),
                {ok,Snapshot#{saved => true}}
            else
                {error,Reason} -> {error,iolist_to_binary(["Cannot save calibration. ",file:format_error(Reason)])}
            end
    end.

pair(Path,Rate,First,Start,Output,Input) ->
    %% Keep 300 ms either side, leaving the neighbouring sweep outside this window.
    {sweep,_,_,Ms}=?SWEEP,
    From=round((Start-First)*Rate/1.0e9)-Rate*3 div 10,
    Signal={window,?SWEEP,Input,max(0,From),Rate*(Ms+600) div 1000},
    {ok,Id}=ba_analysis:start(Path,Signal,{host,First,Start}),
    case ba_analysis:result(Id,30000) of
        {ok,#{<<"arrival_ms">> := Delay,<<"ir_snr_db">> := SNR,<<"onset_frame">> := Onset,
              <<"strongest_after_ms">> := Echo,<<"bands">> := Bands}} ->
            #{output_channel => Output,input_channel => Input,rate => Rate,onset_frame => Onset,
              arrival_ms => Delay,ir_snr_db => SNR,strongest_after_ms => Echo,bands => Bands,
              detected => SNR>=20 andalso abs(Delay)<200};
        Error -> throw(Error)
    end.

-spec notify(map(),event()) -> ok.
notify(#{notify := Fun},Event) when is_function(Fun,1) -> Fun(Event);
notify(_,_) -> ok.

finish(Result,#{notify := {compare,_}}=S) ->
    cleanup(S),
    %% Success is told by ba_session_alignment. A failure keeps the warning's word.
    [swarm_chat:notice(calibration,swarm_authentication:device_id(),
        <<"could not set the new speaker's delay by itself: ",Reason/binary," Calibrate to set it.">>,info)
     || {error,Reason} <- [Result],is_binary(Reason)],
    {stop,normal,maps:without([engine,dir],S)};
finish(Result,#{waiting := Waiting,notify := Notify}=S) ->
    cleanup(S),
    notify(S,Result),
    case {Notify,Waiting} of
        {collect,[]} -> erlang:send_after(300000,self(),unclaimed),{noreply,#{result => Result}};
        _ -> lists:foreach(fun(From) -> gen_server:reply(From,Result) end,Waiting),{stop,normal,#{}}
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
