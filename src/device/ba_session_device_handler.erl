%% This Device's capabilities and its audio Worker. No network ingress,
%% arbitrary modules or hardware.
-module(ba_session_device_handler).
-behaviour(gen_server).
-export([start_link/0,capabilities/1,published_status/0,audio_changed/0,audio_input_changed/0,refresh/0]).
-export([init/1,handle_continue/2,handle_call/3,handle_cast/2,handle_info/2]).
-ifdef(TEST).
-export([no_worker_speaker/0]).
-endif.

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
%% Any part announces a change with ba_published_state:notify/1; this handler
%% subscribes (init/1): audio_changed (consent, broadcast, exclusions) makes
%% the audio Worker reconcile, audio_input_changed re-reads its inputs.
audio_changed() -> ba_published_state:notify(audio_changed).
%% The native host changed (an audio route, an extension): captures stop and the
%% engine restarts, then this Device reconciles its audio again.
refresh() ->
    %% Serialize with the worker that starts captures. Otherwise an input-change
    %% notification could restart a capture before the old controller is closed.
    Worker=case ba_session_scope:whereis(?MODULE) of
        undefined -> undefined;
        Handler -> gen_server:call(Handler,audio_worker,1000)
    end,
    Result=case Worker of
        undefined -> ba_audio_worker:restart_host();
        _ -> ba_audio_worker:refresh_engine(Worker)
    end,
    case Result of
        changed -> case ba_session_scope:whereis(?MODULE) of undefined -> ok;_ -> audio_changed() end;
        Other -> Other
    end.
%% The worker's runtime inputs changed, not the user's settings.
audio_input_changed() -> ba_published_state:notify(audio_input_changed).
%% Bounded, so a read cannot wait on a stuck handler; long enough that
%% ordinary load does not turn a read into "unavailable".
-define(READ_MS,1000).
capabilities() -> gen_server:call(ba_session_scope:ref(?MODULE),capabilities,?READ_MS).
capabilities(false) -> capabilities();
capabilities(true) -> gen_server:call(ba_session_scope:ref(?MODULE),capability_metrics,?READ_MS).
published_status() ->
    case ba_published_state:read(ba_audio_handler_state,ba_audio_observer) of
        {ok,#{value := #{audio := Rows}=Status,observed_at_ms := At}} ->
            Elapsed=max(0,erlang:monotonic_time(millisecond)-At),
            Status#{audio := maps:map(fun(_,Row) -> age_meter(Row,Elapsed) end,Rows),
                    audio_controls => ba_audio_controls:published()};
        unknown -> #{}
    end.

age_meter(#{meter := #{<<"meter_age_ms">> := Age}=Meter}=Row,Elapsed) when Age+Elapsed=<1000 ->
    Row#{meter := Meter#{<<"meter_age_ms">> := Age+Elapsed}};
age_meter(Row,_) -> maps:remove(meter,Row).

init([]) ->
    [_=ba_published_state:subscribe(K) || K <- [audio_changed,audio_input_changed,ba_exclusions_view]],
    _=ba_published_state:open(ba_audio_handler_state),
    _=ba_published_state:open(ba_audio_control_state),
    case ba_settings:app(audio_automation,false) of true -> self() ! audio_worker;false -> ok end,
    {ok,#{joined_ms => erlang:system_time(millisecond),audio_profile => ba_session_audio:open(),instance => fresh(),revision => 0,publishing => true},{continue,resolve_label}}.

%% Resolving the label's OS metadata (a registry query on Windows, plus first
%% module loads) can exceed the 100 ms capability call. Do it once at start,
%% so a peer's first capability read after authorization gets its answer.
handle_continue(resolve_label,#{instance := Instance}=S) ->
    _=ba_device_label:local(Instance),{noreply,publish(playback_seen(S))}.

handle_call(audio_worker,_,S) -> {reply,maps:get(audio_worker,S,undefined),S};
handle_call(capability_metrics,_,S0) -> S=playback_seen(S0),{reply,capability_metrics(S),S};
handle_call(capabilities,_,S0) -> S=playback_seen(S0),{reply,capability_snapshot(S),S};
handle_call(status,_,S0) ->
    S=playback_seen(S0),
    {reply,status_view(S),S};
handle_call({audio_control,Control,Desired,Id,Deadline},_,#{audio_worker := Worker}=S) ->
    case erlang:monotonic_time(millisecond)<Deadline of
        true -> accept_audio_control(Control,Desired,Id,Worker,S);
        false -> {reply,{error,audio_controls_unavailable},S}
    end;
handle_call({audio_control,_,_,_,_},_,S) -> {reply,{error,audio_controls_unavailable},S};
handle_call(calibration_result,_,S) -> {reply,{ba_session_audio:result(S),ba_session_audio:map_result(S)},S};
handle_call({set_spatial,Request},_,#{audio_profile := Profile}=S) ->
    case ba_session_audio:configure(Request,Profile) of
        {ok,Next} -> {reply,ok,S#{audio_profile := Next}};
        Error -> {reply,Error,S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% A calibration starter asks every Device to use its volume. Try until this
%% Device's knob is there: an iPhone moves it only while the app is in front.
%% Meanwhile the request shows under the bell. Once there, the knob is the
%% user's again. The engine may be slow, so another process asks it.
follow_volume(#{round := Round,from := From,volume := V}=R) ->
    Handler=self(),
    _=ba_session_scope:spawn(fun() ->
        Result=maybe
            ok ?= case R of #{asked := true} -> ok;_ -> ba_requests:approve(calibrate_speaker,From) end,
            {ok,E} ?= ba_audio_engine:ensure(),
            {ok,#{volume := Now}} ?= try ba_audio_engine:command(E,#{op => output_volume,volume => V/100})
                                     catch exit:_ -> {error,engine_unavailable} end,
            if Now<0 -> no_knob; abs(Now*100-V)=<4 -> set; true -> not_yet end
        end,
        Handler ! {volume_followed,Round,Result}
    end),ok.
volume_followed(Result,#{round := Round,from := From,volume := V,tries := Tries,until := Until}=R,S) ->
    Late=erlang:monotonic_time(millisecond)>=Until,
    Done=Late orelse not lists:member(Result,[not_yet,{error,engine_unavailable}]),
    [ba_stream_history:event(case R of #{asked := true} -> volume_request;_ -> calibration_volume end,
        case Result of A when is_atom(A) -> A;{error,A} when is_atom(A) -> A;_ -> failed end,
        #{round => Round,volume_pct => V}) || Done],
    case Result of
        _ when is_map_key(asked,R),(Result=:=set orelse Result=:=no_knob orelse Late) ->
            ba_config_request:report(From,{<<"volume">>,V},case Result of set -> done;no_knob -> no_volume_control;_ -> failed end),
            ba_device_config:volume_request(none),
            maps:remove(volume_request,S);
        _ when Result=:=set;Result=:=no_knob;Result=:={error,refused};Result=:={error,declined};Late ->
            [ba_chat:notice(calibration,maps:get(id,ba_session:published_status()),
                iolist_to_binary(["volume is ",integer_to_list(V),"%, as the calibration's starter asked."]),info) || Result=:=set],
            ba_device_config:volume_request(none),
            ok=ba_settings:put(calibration_volume_round,Round),
            maps:remove(volume_request,S);
        _ ->
            [ba_device_config:volume_request(#{from => From,volume => V}) || Result=:=not_yet,Tries>0],
            erlang:send_after(2000,self(),{follow_volume,Round}),
            S#{volume_request := R#{tries := Tries+1}}
    end.

%% Once per round, in Chat, with who was not measured: when every member has reported, or after 30 s with
%% those that have (an older build never does).
tell_loudness(Late,#{loudness_due := _,audio_profile := #{device := Self}}=S) ->
    {Missing,Loudness}=ba_session_audio:loudness(S),
    case Missing=:=[] orelse Late of
        false -> S;
        true ->
            [ba_chat:notice(calibration,D,iolist_to_binary(io_lib:format("loudness ~s dB, volume ~s.",
                [signed(Db),case V of null -> "unknown"; _ -> [integer_to_list(V),"%"] end])),info)
             || #{output_device := D,output_channel := 1,db := Db,volume := V} <- Loudness],
            [ba_chat:notice(calibration,Self,<<"cannot compare loudness: it takes at least 3 Devices in different places that hear each other.">>,info)
             || Loudness=:=[]],
            Here=maps:get(participants,ba_session:published_status(),[]),
            Playing=[D || D := #{playing := true} <- ba_response_time:playback_states(),lists:member(D,Here)],
            [ba_chat:notice(calibration,D,<<"was not measured in this calibration, so its speaker may be out of sync with the others. "
                                            "Get it ready, then run /calibrate again.">>,error)
             || D <- ba_session_audio:unmeasured(Playing,S)],
            maps:remove(loudness_due,S)
    end;
tell_loudness(_,S) -> S.
signed(Db) -> io_lib:format("~s~.1f",[case Db>0 of true -> "+";false -> "" end,float(Db)]).

accept_audio_control(Control,Desired,Id,Worker,S) ->
    case ba_audio_controls:accept(Control,Desired,Id,maps:get(audio_controls,S,#{})) of
        {new,Request,Controls} ->
            Next=publish_controls(Controls,S),
            ba_audio_worker:control(Worker,Control,Desired,Id),
            {reply,{ok,Request},Next};
        {known,Request} -> {reply,{ok,Request},S};
        Error -> {reply,Error,S}
    end.
handle_cast({calibration_result,Result},#{audio_profile := Profile}=S) ->
    Next=ba_session_audio:measured(Result,maps:get(calibration_peers,S,[]),Profile),
    erlang:send_after(30000,self(),{loudness_due,maps:get(round,Result)}),
    {noreply,tell_loudness(false,solve(S#{audio_profile := Next,loudness_due => maps:get(round,Result),
                                          calibration_over => maps:get(round,Result)}))};
handle_cast({calibration_over,Id},S) -> {noreply,S#{calibration_over => Id}};
%% The request outlives its round by up to an hour. One made before this Device
%% joined still sets the volume, but its round was never this Device's to miss.
handle_cast({calibration_volume,From,#{<<"round">> := Round,<<"volume">> := V},At},#{joined_ms := Joined}=S) ->
    case {ba_device_config:calibration_role(),ba_settings:get(calibration_volume_round,null)} of
        {skip,_} -> {noreply,S};
        {_,Round} -> {noreply,S};
        _ ->
            self() ! {follow_volume,Round},
            Heard=case At>=Joined of true -> S#{calibration_heard => Round};false -> S end,
            {noreply,Heard#{volume_request => #{round => Round,from => From,volume => V,tries => 0,
                                            until => erlang:monotonic_time(millisecond)+3600000}}}
    end;
%% The same for a host's /volume, which this Device's user has allowed.
handle_cast({asked_volume,From,V,Id},S) ->
    self() ! {follow_volume,Id},
    {noreply,S#{volume_request => #{round => Id,from => From,volume => V,tries => 0,asked => true,
                                    until => erlang:monotonic_time(millisecond)+3600000}}};
%% A result of a round this Device heard start. It has had 30 s to give its own.
handle_cast({calibration_loudness,Round},S) ->
    [erlang:send_after(30000,self(),{calibration_missed,Round}) || maps:get(calibration_heard,S,none)=:=Round],
    {noreply,tell_loudness(false,S)};
%% A member can finish before this Device. Keep recent rounds in memory.
handle_cast({calibration_peer,Id,Author,Arrivals},#{audio_profile := Profile}=S) ->
    Rounds=maps:get(calibration_peers,S,[]),
    Round=proplists:get_value(Id,Rounds,#{}),
    Peers=lists:sublist([{Id,Round#{Author => Arrivals}}|proplists:delete(Id,Rounds)],4),
    Next=ba_session_audio:peer(Id,Author,Peers,Profile),
    Heard=S#{calibration_peers => Peers,audio_profile := Next},
    {noreply,tell_loudness(false,case Next of Profile -> Heard;_ -> solve(Heard) end)};
handle_cast(_,S) -> {noreply,S}.

handle_info({published_state,_,Key,_},#{audio_worker := P}=S) when Key=:=audio_changed;Key=:=ba_exclusions_view ->
    ba_audio_worker:changed(P),{noreply,changed(S)};
handle_info({published_state,_,audio_input_changed,_},#{audio_worker := P}=S) ->
    ba_audio_worker:input_changed(P),{noreply,S};
handle_info({published_state,_,_,_},S) -> {noreply,S};
handle_info({audio_observation,P,View,{Diagnostics,Trace,DiagnosticsAt}},S) ->
    case P=:=ba_session_scope:whereis(ba_audio_observer) of
        true -> {noreply,publish(playback_seen(S#{audio_view => View,audio_diagnostics => Diagnostics,
            audio_trace => Trace,diagnostics_observed_at => DiagnosticsAt,
            audio_observed_at => erlang:monotonic_time(millisecond)}))};
        false -> {noreply,S}
    end;
handle_info({follow_volume,Round},#{volume_request := #{round := Round}=R}=S) -> follow_volume(R),{noreply,S};
handle_info({volume_followed,Round,Result},#{volume_request := #{round := Round}=R}=S) ->
    {noreply,volume_followed(Result,R,S)};
handle_info({calibration_missed,Round},#{calibration_heard := Round}=S) ->
    Speaker=maps:get(state,maps:get(speaker,maps:get(audio,S,#{}),#{}),none),
    [ba_chat:notice(calibration,maps:get(id,ba_session:published_status()),
        <<"missed the calibration, so its speaker may be out of sync with the others. Open AVOIN here, then run /calibrate again.">>,error)
     || Speaker=:=running,maps:get(calibration_over,S,none)=/=Round],
    {noreply,maps:remove(calibration_heard,S)};
handle_info({loudness_due,Round},#{loudness_due := Round}=S) -> {noreply,tell_loudness(true,S)};
handle_info(audio_worker,S) ->
    case ba_session_scope:whereis(ba_session_device_worker_sup) of
        undefined -> erlang:send_after(50,self(),audio_worker),{noreply,S};
        _ ->
            case supervisor:start_child(ba_session_scope:ref(ba_session_device_worker_sup),#{id => audio,start => {ba_audio_worker,start_link,[self()]},restart => temporary}) of
                {ok,P} -> monitor(process,P),{noreply,S#{audio_worker => P}};
                {error,{already_started,P}} -> {noreply,S#{audio_worker => P}};
                _ -> erlang:send_after(250,self(),audio_worker),{noreply,S}
            end
    end;
handle_info({audio_state,P,Audio},#{audio_worker := P}=S) ->
    Next=publish(changed(S#{audio => Audio})),
    {noreply,publish_controls(ba_audio_controls:observed(Audio,maps:get(audio_controls,S,#{})),Next)};
handle_info({audio_control_applied,P,Control,Id,Result},#{audio_worker := P}=S) ->
    {noreply,publish_controls(
        ba_audio_controls:applied(Control,Id,Result,maps:get(audio_controls,S,#{})),S)};
handle_info({audio_control_finished,P,Control,Id,Result},#{audio_worker := P}=S) ->
    {noreply,publish_controls(
        ba_audio_controls:finished(Control,Id,Result,maps:get(audio_controls,S,#{})),S)};
handle_info({'DOWN',_,process,P,_},#{audio_worker := P}=S) ->
    erlang:send_after(250,self(),audio_worker),
    Next=publish(maps:remove(audio_worker,S#{audio => #{},audio_diagnostics => #{}})),
    {noreply,publish_controls(ba_audio_controls:worker_down(maps:get(audio_controls,S,#{})),Next)};
%% Last: any other message may be the calibration provider's answer.
handle_info(Message,#{correction := {Round,Request},audio_profile := Profile}=S) ->
    case ba_calibration_provider:answer(Message,Request) of
        no_reply -> {noreply,S};
        Offsets -> {noreply,(maps:remove(correction,S))#{audio_profile := ba_session_audio:corrected(Round,Offsets,Profile)}}
    end;
handle_info(_,S) -> {noreply,S}.

%% Only the latest request counts: it holds every reading so far.
solve(#{audio_profile := Profile}=S) ->
    case ba_session_audio:unsolved(Profile) of
        none -> S;
        {Id,Round} -> S#{correction => {Id,ba_calibration_provider:request(Round)}}
    end.

changed(S) -> S#{revision := maps:get(revision,S)+1}.

publish_controls(Controls,S) ->
    case maps:get(audio_controls,S,#{}) of
        Controls -> S;
        _ ->
            ok=ba_published_state:publish(ba_audio_control_state,ba_audio_controls:view(Controls)),
            S#{audio_controls => Controls}
    end.

status_view(S) ->
    Audio=app_audio(S),
    MonitorAudio=maps:map(fun(_,Row) -> maps:remove(meter,Row) end,Audio),
    #{capabilities => capability_snapshot(S),monitor => capability_metrics(S,MonitorAudio),audio => Audio}.

publish(#{publishing := true}=S) ->
    #{audio := Audio,monitor := Monitor}=View=status_view(S),
    SemanticAudio=maps:map(fun
        (_,#{meter := Meter}=Row) -> Row#{meter := maps:remove(<<"meter_age_ms">>,Meter)};
        (_,Row) -> Row
    end,Audio),
    Comparable=View#{audio := SemanticAudio,monitor := maps:remove(<<"audio_diagnostics">>,Monitor)},
    ok=ba_published_state:publish(ba_audio_handler_state,View,Comparable),S;
publish(S) -> S.
%% Whether this Device takes playback requests (Previous, Play/pause, Next) and
%% how: always or ask. Peers read it on demand (ba_device_facts); the setting can
%% change by many routes (policy, preset, undo), so a change is noticed here.
playback_seen(S) ->
    Offer=case maps:is_key(<<"playback_control">>,ba_audio_controls:unavailable()) of
        true -> none;
        false -> try ba_device_config:policy(playback_control) of no -> none;Policy -> Policy catch _:_ -> none end
    end,
    case maps:get(playback,S,none) of Offer -> S;_ -> changed(S#{playback => Offer}) end.
capability_snapshot(#{instance := Instance,revision := Revision}=S0) ->
    Named=#{<<"device_name">> => ba_device_label:local(Instance),<<"instance">> => Instance,<<"revision">> => Revision},
    Base=case maps:get(playback,S0,none) of none -> Named;Offer -> Named#{<<"playback_control">> => atom_to_binary(Offer)} end,
    S=S0,
    case ba_settings:app(audio_automation,false) orelse maps:is_key(audio_view,S) of
        false -> Base;
        true -> Base#{<<"audio">> => maps:from_list([{atom_to_binary(K),
            #{<<"consent">> => B,<<"state">> => atom_to_binary(maps:get(state,maps:get(K,maps:get(audio,S,#{}),#{}),waiting)),
              <<"available">> => B andalso lists:member(maps:get(state,maps:get(K,maps:get(audio,S,#{}),#{}),waiting),[ready,running])}} || {K,B} <- maps:to_list(ba_audio_controls:consent()),
               %% The capabilities wire contract has exactly these three; local gates
               %% (calibration, DSP) are not part of what Devices tell each other.
               lists:member(K,[speaker,microphone,broadcast])])}
    end.

%% Without the audio automation Worker nothing subscribes or plays here (e.g.
%% a CLI Device). Say so instead of looking idle-but-ready.
no_worker_speaker() ->
    case maps:get(speaker,ba_audio_controls:consent(),false) of
        true -> #{state => unsupported,error => <<"Playback is not available on this Device yet.">>};
        false -> #{state => unsupported}
    end.
%% What the app window shows: the Worker's rows, or the explicit no-Worker speaker.
app_audio(S) ->
    Audio=maps:get(audio,S,#{}),
    Rows=case maps:is_key(speaker,Audio) orelse ba_settings:app(audio_automation,false) of
        true -> Audio;
        false -> Audio#{speaker => no_worker_speaker()}
    end,
    Levels=maps:get(levels,maps:get(audio_view,S,#{}),#{}),
    Now=erlang:monotonic_time(millisecond),
    Elapsed=max(0,Now-maps:get(audio_observed_at,S,Now)),
    maps:fold(fun(Key,Level,Acc) ->
        case Level of
            #{peak_db := Peak,rms_db := Rms,meter_age_ms := Age} when Age+Elapsed=<1000 ->
                Stage=case Key of speaker -> <<"output_submitted">>;_ -> <<"capture">> end,
                %% The output's volume knob, applied by the OS after this meter.
                Knob=maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(maps:with([volume_pct,volume_cdb,muted],Level))]),
                Meter=Knob#{<<"peak_db">> => Peak,<<"rms_db">> => Rms,<<"meter_age_ms">> => Age+Elapsed,<<"meter_stage">> => Stage},
                Default=#{state => running},
                Acc#{Key => (maps:get(Key,Acc,Default))#{meter => Meter}};
            _ -> Acc
        end
    end,Rows,Levels).
capability_metrics(S) -> capability_metrics(S,app_audio(S)).
capability_metrics(S,Audio) ->
    Named=capability_snapshot(S#{audio => Audio}),
    SampleAge=case maps:get(diagnostics_observed_at,S,undefined) of
        At when is_integer(At) -> #{<<"diagnostics.age_ms">> => max(0,erlang:monotonic_time(millisecond)-At)};
        undefined -> #{}
    end,
    Base=case ba_audio_diagnostics:enabled(analysis) of
        true -> Named#{<<"audio_diagnostics">> => maps:merge(maps:merge(maps:get(audio_diagnostics,S,#{}),SampleAge),diagnostic_flags())};
        false -> Named#{<<"audio_diagnostics">> => diagnostic_flags()}
    end,
    WithTrace=case ba_audio_diagnostics:enabled(analysis) of
        true -> Base#{<<"audio_trace">> => maps:get(audio_trace,S,#{})};false -> Base
    end,
    case maps:find(<<"audio">>,WithTrace) of
        error -> WithTrace;
        {ok,WireAudio} -> WithTrace#{<<"audio">> := maps:map(fun(K,Entry) ->
            %% K is one of the three audio capability keys.
            Key=binary_to_existing_atom(K),
            Row=maps:get(Key,Audio,#{}),
            EntryMeter=case ba_audio_diagnostics:enabled(meters) of true -> maps:get(meter,Row,#{});false -> #{} end,
            Counts=maps:from_list([{Wire,V} || {Field,Wire} <- [{blocks,<<"blocks">>},{frames,<<"frames">>},{dropped_callbacks,<<"dropped">>}],
                {ok,V} <- [maps:find(Field,Row)],is_integer(V),V>=0]),
            Error=case maps:get(error,Row,undefined) of
                Reason when is_atom(Reason),Reason=/=undefined -> #{<<"error">> => atom_to_binary(Reason)};
                TextError when is_binary(TextError),byte_size(TextError)=<256 -> #{<<"error">> => TextError};
                _ -> #{}
            end,
            maps:merge(maps:merge(Entry,Error),maps:merge(Counts,maps:with([<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"meter_stage">>],EntryMeter)))
        end,WireAudio)}
    end.

diagnostic_flags() -> #{<<"diagnostics.meters">> => ba_audio_diagnostics:enabled(meters),
    <<"diagnostics.analysis">> => ba_audio_diagnostics:enabled(analysis)}.
fresh() -> binary:encode_hex(crypto:strong_rand_bytes(16)).
