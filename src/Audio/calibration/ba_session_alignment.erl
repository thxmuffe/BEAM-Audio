%% The delay in force in one Session: how much earlier this Device plays there,
%% beside the hardware's own correction. It is kept in the Device's settings
%% (output_delays in user.device.config) by the Session's invitation ID,
%% because a tab ID can change on rejoin. What a calibration
%% round measured is not its concern: anything that knows the delay sets it.
%%
%% Each output has its own: a Bluetooth speaker plays later than the built-in
%% one. The engine tells which output plays, and its delay applies at once. The
%% delays belong to the Session because a round measures them against its median
%% Device: in a Session with other Devices they would be wrong. An output without one plays with what the OS reports.
-module(ba_session_alignment).
-behaviour(gen_server).
-export([start_link/0,set/2,edit/1,edit/2,measured/2,output/2,ms/0,settings/0,problem_level/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
%% Until 2026-12-25 the delay was saved among a round's results. Reading that
%% record needs its atoms, and the module that wrote it may not be loaded yet.
-define(OLD_ATOMS,[session,device,role,position,alignment,alignment_round,measurement,map,heard,failed,
                   round,pairs,slot,detected,output_device,output_channel,onboard,bluetooth,arrival_ms,ir_snr_db,
                   reference_input,input_channel,level_db,volumes,clock_ms]).
%% Time for the audio engine to settle on a new output.
-define(SETTLE_MS,3000).

start_link() -> gen_server:start_link(swarm_scope:registration(?MODULE),?MODULE,[],[]).

-type output() :: #{id := binary() | unknown,name := binary()}.
%% Ms is all that this Device should correct by on that output (unknown: the
%% one playing); what the hardware correction already does is subtracted here,
%% once. Round tells where it came from. Other outputs keep theirs.
-spec set([{output(),number()}],binary()) -> ok.
set(Delays,Round) -> gen_server:call(swarm_scope:ref(?MODULE),{set,Delays,Round}).

%% A delay typed in by hand, for the output this Device plays on now.
-spec edit(number()) -> ok.
edit(Ms) -> gen_server:call(swarm_scope:ref(?MODULE),{edit,Ms}).

%% The same for the output of that name, playing or not.
-spec edit(number(),binary()) -> ok | {error,binary()}.
edit(Ms,Name) -> gen_server:call(swarm_scope:ref(?MODULE),{edit,Ms,Name}).

%% What a round measured, remembered without playing by it.
-spec measured([{output(),number()}],binary()) -> ok.
measured(Delays,Round) -> gen_server:call(swarm_scope:ref(?MODULE),{measured,Delays,Round}).

%% The output this Device plays on now, for every open Session.
-spec output(binary(),binary()) -> ok.
output(Id,Name) -> [gen_server:cast(Pid,{output,Id,Name}) || Pid <- swarm_scope:all(?MODULE)],ok.

ms() -> swarm_published_state:get(?MODULE,[ms],0).

%% How Chat shows a calibration problem: critical only while the output playing
%% has no delay at all. With an earlier one it plays about right.
problem_level() ->
    case lists:any(fun(#{playing := Playing}) -> Playing end,swarm_published_state:get(?MODULE,[outputs],[])) of
        true -> debug;
        false -> error
    end.
settings() ->
    Hardware=ba_audio_engine:output_correction_ms(),
    Relative=ms(),
    #{ms => Hardware+Relative,hardware_ms => Hardware,alignment_ms => Relative,
      round => swarm_published_state:get(?MODULE,[round],null),
      outputs => [O#{ms := Hardware+Ms} || #{ms := Ms}=O <- swarm_published_state:get(?MODULE,[outputs],[])]}.

init([]) ->
    _=swarm_published_state:open(?MODULE),
    S=case swarm_membership:published_status() of
        #{session := Session,id := Self} -> load(Session,Self);
        _ -> #{output => unknown,outputs => #{}}
    end,
    activate(S),
    {ok,S}.

handle_call({set,Delays,Round},_,#{output := Now,outputs := Old}=S) ->
    Hardware=ba_audio_engine:output_correction_ms(),
    New=#{case Id of unknown -> Now; _ -> Id end => #{name => Name,ms => Ms-Hardware,round => Round}
          || {#{id := Id,name := Name},Ms} <- Delays},
    remember(Delays,Round,S),
    tell_applied(Delays,Hardware,S),
    {reply,ok,change(S#{outputs := maps:merge(Old,New)},S)};
handle_call({measured,Delays,Round},_,S) -> {reply,remember(Delays,Round,S),S};
handle_call({edit,Ms},_,#{output := Now,outputs := Old}=S) ->
    Hardware=ba_audio_engine:output_correction_ms(),
    Output=maps:get(Now,Old,#{name => <<>>,round => null}),
    tell_applied([{#{id => Now,name => maps:get(name,Output,<<>>)},Ms}],Hardware,S),
    {reply,ok,change(S#{outputs := Old#{Now => Output#{ms => Ms-Hardware}}},S)};
handle_call({edit,Ms,Name},_,#{outputs := Old}=S) ->
    Hardware=ba_audio_engine:output_correction_ms(),
    case [Id || Id := #{name := N} <- Old,N=:=Name] of
        [Id|_] ->
            tell_applied([{#{id => Id,name => Name},Ms}],Hardware,S),
            #{Id := Output}=Old,
            {reply,ok,change(S#{outputs := Old#{Id := Output#{ms => Ms-Hardware}}},S)};
        [] -> {reply,{error,<<"That output has no offset here yet: play on it once.">>},S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
%% The delay saved before outputs had their own is taken to be of the first one seen.
handle_cast({output,Id,Name},#{output := unknown,outputs := #{unknown := Delay}=Outputs}=S) ->
    {noreply,change(S#{output := Id,outputs := maps:merge(#{Id => Delay#{name := Name}},maps:remove(unknown,Outputs))},S)};
handle_cast({output,Id,Name},#{output := Old,outputs := Outputs}=S) when Id=/=Old ->
    New=map_size(Outputs)>0 andalso not is_map_key(Id,Outputs),
    [swarm_chat:notice(calibration,maps:get(device,S,<<>>),
        <<"is now playing on ",Name/binary,", which is not calibrated in this Session, so it may be out of sync until the next calibration.">>,error)
     || New],
    Next=change(S#{output := Id},S),
    %% Once an output while this Device runs: a sweep that fails is not repeated.
    Tried=maps:get(tried,S,[]),
    case New andalso not lists:member(Id,Tried) of
        true -> erlang:send_after(?SETTLE_MS,self(),{recalibrate,Id}),{noreply,Next#{tried => [Id|Tried]}};
        false -> {noreply,Next}
    end;
handle_cast(_,S) -> {noreply,S}.
%% Still playing there: measure it against the built-in speakers. Refusals, a
%% platform that cannot and another calibration running leave the warning.
handle_info({recalibrate,Id},#{output := Id}=S) ->
    Hardware=ba_audio_engine:output_correction_ms(),
    _=ba_local_calibration:compare([#{id => O,ms => Ms+Hardware} || O := #{ms := Ms} <- maps:get(outputs,S)]),
    {noreply,S};
handle_info(_,S) -> {noreply,S}.

%% One Chat line for the delays that changed.
tell_applied(Delays,Hardware,#{output := Now,outputs := Old}=S) ->
    Changed=[change_text(Name,Ms,saved_ms(case Id of unknown -> Now; _ -> Id end,Old,Hardware))
             || {#{id := Id,name := Name},Ms} <- Delays],
    case [Text || Text <- Changed,Text=/=same] of
        [] -> ok;
        Texts -> swarm_chat:notice(calibration,maps:get(device,S,<<>>),
            unicode:characters_to_binary(["applied an offset: ",lists:join(", ",Texts),"."]),info)
    end.
saved_ms(Id,Outputs,Hardware) ->
    case Outputs of #{Id := #{ms := Ms}} -> Ms+Hardware; _ -> none end.
change_text(Name,Ms,Before) ->
    Output=case Name of <<>> -> <<"its speaker">>; _ -> Name end,
    Value=fun(V) -> io_lib:format("~.1f ms",[float(V)]) end,
    case Before of
        none -> [Output," ",Value(Ms)];
        _ when abs(Ms-Before)<0.05 -> same;
        _ -> [Output," ",Value(Ms)," (was ",Value(Before),")"]
    end.

remember(Delays,Round,#{output := Now}=S) ->
    ba_speaker_history:add([{Id,Name,Ms} || {#{id := Known,name := Name},Ms} <- Delays,
                                            Id <- [case Known of unknown -> Now;_ -> Known end],Id=/=unknown],
                           maps:get(session,S,none),Round,erlang:system_time(millisecond)).

change(S,S) -> S;
change(Next,_) -> _=save(Next),activate(Next),Next.

load(Session,Self) ->
    case swarm_settings:get(output_delays,#{}) of
        #{Session := #{output := Now,outputs := Outputs}} -> #{session => Session,device => Self,output => Now,outputs => Outputs};
        _ -> S=earlier(Session,Self),[save(S) || #{outputs := Outputs} <- [S],map_size(Outputs)>0],S
    end.
%% Until 2026-12-28 each Session had its own file.
earlier(Session,Self) ->
    Empty=#{session => Session,device => Self,output => unknown,outputs => #{}},
    One=fun(Ms,Round) -> Empty#{outputs := #{unknown => #{name => <<>>,ms => Ms,round => Round}}} end,
    case swarm_saved_sessions:load_profile(Session,session_alignment) of
        #{session := Session,device := Self,output := _,outputs := _}=Saved -> Saved;
        %% Until 2026-12-26 there was one delay, whichever output it was measured on.
        #{session := Session,device := Self,ms := Ms,round := Round} -> One(Ms,Round);
        _ ->
            true=lists:all(fun is_atom/1,?OLD_ATOMS),
            case swarm_saved_sessions:load_profile(Session,session_audio) of
                #{session := Session,device := Self,alignment := Ms}=Old -> One(Ms,old_round(Old));
                _ -> Empty
            end
    end.
%% Before it was saved by itself, the round was the latest one.
old_round(#{alignment_round := Id}) -> Id;
old_round(#{measurement := #{round := Id}}) -> Id;
old_round(_) -> null.

save(#{session := Session}=S) ->
    case swarm_saved_sessions:forgotten(Session) of
        true -> ok;
        false -> _=swarm_settings:update(output_delays,fun(All) -> All#{Session => maps:with([output,outputs],S)} end,#{}),ok
    end;
save(_) -> ok.

activate(#{output := Now,outputs := Outputs}) ->
    #{ms := Ms,round := Round}=maps:get(Now,Outputs,#{ms => 0,round => null}),
    ok=swarm_published_state:publish(?MODULE,#{ms => Ms,round => Round,
        outputs => [O#{id => Id,playing => Id=:=Now} || Id := O <- Outputs]}),
    case swarm_scope:whereis(ba_audio_engine) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid,{session_alignment,Ms})
    end.
