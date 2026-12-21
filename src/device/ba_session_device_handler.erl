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
    {ok,#{instance => fresh(),revision => 0,publishing => true},{continue,resolve_label}}.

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
handle_call(calibration_result,_,S) ->
    {reply,case maps:get(calibration_result,S,null) of null -> null;R -> {R,maps:from_list(maps:get(calibration_peers,S,[]))} end,S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

accept_audio_control(Control,Desired,Id,Worker,S) ->
    case ba_audio_controls:accept(Control,Desired,Id,maps:get(audio_controls,S,#{})) of
        {new,Request,Controls} ->
            Next=publish_controls(Controls,S),
            ba_audio_worker:control(Worker,Control,Desired,Id),
            {reply,{ok,Request},Next};
        {known,Request} -> {reply,{ok,Request},S};
        Error -> {reply,Error,S}
    end.
handle_cast({calibration,Author,Id,Value},S) ->
    ba_session_calibration:receive_record(Author,Id,Value),
    {noreply,S};
%% The latest Session calibration round, in memory for this run only.
%% Each change corrects this Device's playback output from the round so far.
handle_cast({calibration_result,Result},S) -> {noreply,correct_output(S#{calibration_result => Result})};
%% Other members' arrivals, by round; a member's record may come before or
%% after this Device's own result. Only the last few rounds are kept.
handle_cast({calibration_peer,Id,Author,Arrivals},S) ->
    Rounds=maps:get(calibration_peers,S,[]),
    Round=proplists:get_value(Id,Rounds,#{}),
    {noreply,correct_output(S#{calibration_peers => lists:sublist([{Id,Round#{Author => Arrivals}}|proplists:delete(Id,Rounds)],4)})};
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
handle_info(_,S) -> {noreply,S}.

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
                Meter=#{<<"peak_db">> => Peak,<<"rms_db">> => Rms,<<"meter_age_ms">> => Age+Elapsed,<<"meter_stage">> => Stage},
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

correct_output(#{calibration_result := Result}=S) ->
    try ba_session_calibration:apply_offsets({Result,maps:from_list(maps:get(calibration_peers,S,[]))})
    catch C:R -> logger:notice("Output correction not applied: ~p:~p",[C,R]) end,
    S;
correct_output(S) -> S.
