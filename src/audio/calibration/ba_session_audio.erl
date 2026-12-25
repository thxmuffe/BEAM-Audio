%% This Device's contribution to one Session. The Session Device handler
%% owns it. A tab ID can change on rejoin, so disk uses the invitation ID.
-module(ba_session_audio).
-export([open/0,measured/3,peer/4,unsolved/1,corrected/3,result/1,map_result/1,configure/2,alignment/0,settings/0]).
-export([valid/1,valid_loudness/1,arrivals/1,loudness/1,unmeasured/2]).
-ifdef(TEST).
-export([load/2,save/1,remap/2,announcement/1,loudness_announcement/1]).
-endif.

open() ->
    _=ba_published_state:open(ba_session_alignment),
    case ba_session:published_status() of
        #{session := Session,id := Self} ->
            Profile=load(Session,Self),
            activate(Profile),
            announce(Profile),
            Profile;
        _ -> #{}
    end.

load(Session,Self) ->
    Empty=#{session => Session,device => Self},
    try ba_session_scope:run(Session,fun() -> ba_device_store:load(session_audio,undefined) end) of
        #{session := Session,device := Self}=Profile -> Profile;
        _ -> Empty
    catch error:Reason -> logger:warning("Cannot read Session audio: ~p",[Reason]),Empty end.

%% Native result metadata can have keys that are unknown atoms on a cold
%% start. Store those as binary keys. Keep only the keys used by the solver.
portable(Map) when is_map(Map) -> maps:from_list([{key(K),portable(V)} || K := V <- Map]);
portable(List) when is_list(List) -> lists:map(fun portable/1,List);
portable(V) -> V.
key(K) when is_atom(K) ->
    case lists:member(K,[device,round,pairs,slot,detected,output_device,output_channel,
                         onboard,bluetooth,arrival_ms,ir_snr_db,reference_input,input_channel,level_db,volumes,clock_ms]) of
        true -> K;
        false -> atom_to_binary(K)
    end;
key(K) -> K.

save(#{session := Session}=Profile) ->
    case ba_saved_sessions:forgotten(Session) of
        true -> {error,<<"Session was forgotten.">>};
        false ->
            try ba_session_scope:run(Session,fun() -> ba_device_store:save(session_audio,Profile) end)
            catch error:Reason ->
                logger:warning("Cannot save Session audio: ~p",[Reason]),
                {error,<<"Cannot save Session placement.">>}
            end
    end.

%% The latest round sets this Device's timing, once the calibration provider has
%% answered (corrected/3); until then the earlier correction applies. The map, where everything is, is
%% the last round that measured at least the Devices the one before did, of those
%% still here: a partial round must not lose their places (remap/2).
measured(#{device := Self}=Result,Peers,#{device := Self}=Old) ->
    Profile=(maps:with([session,device,role,position,alignment],Old))#{
        alignment_round => aligned_round(Old),measurement => portable(Result),map => map(Old)},
    Next=remap(present(),heard(Peers,Profile)),
    save(Next),
    activate(Next),
    announce(Next),
    Next.

peer(Id,Author,Peers,#{measurement := #{round := Id,pairs := Pairs}}=Profile) ->
    case lists:any(fun(#{output_device := D}) -> D=:=Author end,Pairs) of
        false -> Profile;
        true ->
            case remap(present(),heard(Peers,Profile)) of
                Profile -> Profile;
                Next ->
                    save(Next),
                    [announce(Next) || maps:with([measurement],map(Next))=/=maps:with([measurement],map(Profile))],
                    Next
            end
    end;
peer(_,_,_,Profile) -> Profile.

%% What the neighbours heard in this round, saved with it: their own records
%% move on to later rounds, and this Device's map must outlive a restart.
heard(Peers,#{measurement := #{round := Id}}=Profile) ->
    Profile#{heard => maps:merge(maps:get(heard,Profile,#{}),proplists:get_value(Id,Peers,#{}))}.

%% The map's round and what the neighbours heard in it. A profile saved before
%% maps were kept apart has one round for both.
map(#{map := Map}) -> Map;
map(Profile) -> maps:with([measurement,heard],Profile).
%% A new round has a new coordinate frame: a chosen position does not carry over.
remap(Present,Profile) ->
    Old=map(Profile),New=maps:with([measurement,heard],Profile),
    Id=fun(#{measurement := #{round := R}}) -> R;(_) -> none end,
    case {Id(Old)=:=Id(New),[D || D <- mapped(Old),lists:member(D,Present)]--mapped(New)} of
        {true,_} -> Profile#{map => New};
        {false,[]} -> maps:remove(position,Profile#{map => New});
        _ -> Profile
    end.
%% A Device has a place once it said what it heard.
mapped(#{measurement := _}=Map) -> [D || D := [_|_] <- maps:get(heard,Map,#{})];
mapped(_) -> [].
present() -> maps:get(participants,ba_session:published_status(),[]).

%% The round for the calibration provider: none until another member has said
%% what it heard. Alone, this Device cannot know its timing against the others.
unsolved(#{measurement := #{round := Id}=Result,heard := All}) ->
    Members=lists:usort([D || #{output_device := D} <- maps:get(pairs,Result)]),
    Heard=maps:with(Members--[maps:get(device,Result)],All),
    case lists:any(fun(A) -> is_list(A) andalso A=/=[] end,maps:values(Heard)) of
        false -> none;
        true -> {Id,ba_session_calibration:with_peers({Result,#{Id => Heard}})}
    end;
unsolved(_) -> none.

%% Sweeps bypass correction. Subtract the hardware baseline once, so the
%% sum actually applied is the measured offset, even after repeated reports.
%% The sweeps played by this Device's clock; music follows its sender's, so their
%% difference (ba_calibration_clock) is not lateness.
corrected(Id,Offsets,#{device := Self,measurement := #{round := Id}=Measured}=Profile) ->
    case ba_calibration_provider:correction(Self,Offsets) of
        {ok,Late} ->
            Clock=maps:get(clock_ms,Measured,0),
            Ms=Late-Clock,
            Next=Profile#{alignment => Ms-ba_audio_engine:output_correction_ms(),alignment_round => Id},
            Before=maps:get(ms,settings()),
            _=save(Next),
            activate(Next),
            %% Only a range is known when too few microphones heard a separate speaker.
            Range=case Offsets of #{Self := #{min := Lo,max := Hi}} -> #{min_us => us(Lo-Clock),max_us => us(Hi-Clock)};_ -> #{} end,
            ba_stream_history:event(calibration_correction,applied,Range#{round => Id,before_us => us(Before),after_us => us(Ms)}),
            Next;
        unknown ->
            ba_stream_history:event(calibration_correction,not_solved,#{round => Id,after_us => us(maps:get(ms,settings()))}),
            Profile
    end;
corrected(_,_,Profile) -> Profile.

us(Ms) -> round(Ms*1000).

%% A profile saved before alignment_round had it from its latest round.
aligned_round(#{alignment_round := Id}) -> Id;
aligned_round(#{alignment := _,measurement := #{round := Id}}) -> Id;
aligned_round(_) -> null.

activate(Profile) ->
    Ms=maps:get(alignment,Profile,0),
    ok=ba_published_state:publish(ba_session_alignment,#{ms => Ms,round => aligned_round(Profile)}),
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> ok;
        Pid -> gen_server:cast(Pid,{session_alignment,Ms})
    end.

alignment() -> ba_published_state:get(ba_session_alignment,[ms],0).
settings() ->
    Hardware=ba_audio_engine:output_correction_ms(),
    Relative=alignment(),
    #{ms => Hardware+Relative,hardware_ms => Hardware,alignment_ms => Relative,
      round => ba_published_state:get(ba_session_alignment,[round],null)}.

result(S) ->
    case round_heard(S) of
        null -> null;
        {Result,Peers} -> {_,Loudness}=loudness(S),{Result#{loudness => Loudness},Peers}
    end.
%% The map, when it is not the latest round.
map_result(#{audio_profile := Profile}=S) ->
    case {map(Profile),Profile} of
        {#{measurement := #{round := R}},#{measurement := #{round := R}}} -> null;
        {Map,_} -> round_heard(S#{audio_profile := maps:merge(Profile#{heard => #{}},Map)})
    end;
map_result(_) -> null.
round_heard(#{audio_profile := #{measurement := #{round := Id,device := Self,pairs := Pairs}=Result}=Profile}=S) ->
    Members=lists:usort([D || #{output_device := D} <- Pairs]),
    Others=maps:with(Members--[Self],ba_gossip:values(<<"spatial">>)),
    Same=maps:filter(fun(_,#{<<"round">> := R}) -> R=:=Id end,Others),
    Placements=maps:map(fun(_,V) -> maps:with([<<"role">>,<<"position">>],V) end,
                        Same#{Self => placement(Profile)}),
    Peers=maps:merge(maps:get(heard,Profile,#{}),proplists:get_value(Id,maps:get(calibration_peers,S,[]),#{})),
    Heard=maps:map(fun(_,V) -> arrivals(V) end,Same),
    {Result#{placements => Placements},#{Id => maps:merge(Heard,maps:with(Members--[Self],Peers))}};
round_heard(_) -> null.

configure(#{<<"round">> := Id}=Request,Profile) ->
    case map(Profile) of
        #{measurement := #{round := Id}} -> place(Request,Profile);
        _ -> {error,<<"Read the current calibration round before setting placement.">>}
    end.
place(Request,Profile) ->
    Role=maps:get(<<"role">>,Request,maps:get(role,Profile,<<>>)),
    Position=maps:get(<<"position">>,Request,maps:get(position,Profile,[])),
    case valid_placement(Role,Position) of
        true ->
            Next=Profile#{role => Role,position => Position},
            case save(Next) of
                ok -> announce(Next),{ok,Next};
                Error -> Error
            end;
        false -> {error,<<"Expected a role and an XYZ position in metres or [].">>}
    end.

valid_placement(Role,Position) ->
    is_binary(Role) andalso byte_size(Role)=<32 andalso is_list(unicode:characters_to_list(Role))
    andalso (Position=:=[] orelse (is_list(Position) andalso length(Position)=:=3
        andalso lists:all(fun(X) -> is_number(X) andalso abs(X)=<10000 end,Position))).

placement(P) -> #{<<"role">> => maps:get(role,P,<<>>),<<"position">> => maps:get(position,P,[])}.
announce(#{measurement := _}=Profile) ->
    ba_gossip:promise(<<"spatial">>,announcement(Profile)),
    ba_gossip:promise(<<"loudness">>,loudness_announcement(Profile));
announce(_) -> ok.

%% One reading per mono output. Five bytes per slot keeps even 128 slots
%% inside a signed gossip datagram. No waveform or frequency bands leave here.
announcement(Profile) ->
    #{measurement := #{round := Id,pairs := Pairs}}=map(Profile),
    Readings=ba_session_calibration:reference(Pairs),
    (placement(Profile))#{<<"round">> => Id,<<"heard">> =>
        << <<Slot:8,Us:24/signed,SNR:8>> || [Slot,Us,SNR] <- Readings >>}.

arrivals(#{<<"heard">> := B}) -> [[Slot,Us,SNR] || <<Slot:8,Us:24/signed,SNR:8>> <= B].

valid(#{<<"round">> := Id,<<"heard">> := B,<<"role">> := Role,<<"position">> := Position}=V)
        when map_size(V)=:=4,is_binary(B),byte_size(B)=<640,byte_size(B) rem 5=:=0 ->
    true=ba_hex:valid(Id,32) andalso valid_placement(Role,Position),
    true=lists:all(fun([Slot,Us,SNR]) -> Slot>=1 andalso Slot=<128 andalso abs(Us)<1200000 andalso SNR=<200 end,arrivals(V)),
    ok.

%% How loud this Device's reference microphone heard each mono output (tenths
%% of a dB), and this Device's own system volumes (percent, 255: unknown).
%% Its own record, so a Device that does not know it still takes "spatial".
loudness_announcement(#{measurement := #{round := Id,pairs := Pairs}=Result}) ->
    Levels=#{S => max(-3000,min(3000,round(Db*10)))
             || #{slot := S,detected := true,level_db := Db}=P <- Pairs,
                maps:get(reference_input,P,true),maps:get(input_channel,P,1)=:=1},
    #{<<"round">> => Id,<<"levels">> => << <<S:8,Db:16/signed>> || {S,Db} <- lists:sort(maps:to_list(Levels)) >>,
      <<"volumes">> => << <<(case V of null -> 255; _ -> V end):8>> || V <- lists:sublist(maps:get(volumes,Result,[]),16) >>}.

valid_loudness(#{<<"round">> := Id,<<"levels">> := L,<<"volumes">> := V}=R)
        when map_size(R)=:=3,is_binary(L),byte_size(L)=<384,byte_size(L) rem 3=:=0,is_binary(V),byte_size(V)=<16 ->
    true=ba_hex:valid(Id,32),
    true=lists:all(fun({S,Db}) -> S>=1 andalso S=<128 andalso abs(Db)=<3000 end,[{S,Db} || <<S:8,Db:16/signed>> <= L]),
    true=lists:all(fun(P) -> P=<100 orelse P=:=255 end,binary_to_list(V)),ok.

%% Devices without a correction from this Device's round: members that failed
%% it, and playing Devices that were not in it.
unmeasured(Playing,#{audio_profile := #{measurement := #{round := Id,pairs := Pairs}}}=S) ->
    Failed=[D || D := failed <- proplists:get_value(Id,maps:get(calibration_peers,S,[]),#{})],
    lists:usort(Failed++Playing)--(lists:usort([D || #{output_device := D} <- Pairs])--Failed).

%% {Members that have not reported, each output's loudness}: one calculation
%% from the members' records of this Device's round. A failed member is not
%% waited for, and nothing counts as heard from it.
loudness(#{audio_profile := #{measurement := #{round := Id,device := Self,pairs := Pairs}}=Profile}=S) ->
    Failed=[D || D := failed <- proplists:get_value(Id,maps:get(calibration_peers,S,[]),#{})],
    Members=lists:usort([D || #{output_device := D} <- Pairs])--Failed,
    Others=maps:filter(fun(_,#{<<"round">> := R}) -> R=:=Id end,ba_gossip:values(<<"loudness">>)),
    Records=maps:with(Members,Others#{Self => loudness_announcement(Profile)}),
    Played=lists:usort([Slot || #{slot := Slot,output_device := D} <- Pairs,lists:member(D,Members)]),
    Levels=[{Slot,M,Db/10} || M := #{<<"levels">> := L} <- Records,<<Slot:8,Db:16/signed>> <= L,lists:member(Slot,Played)],
    Volumes=#{D => [case V of 255 -> null; _ -> V end || <<V:8>> <= Vs] || D := #{<<"volumes">> := Vs} <- Records},
    Round=ba_session_calibration:with_peers(round_heard(S)),
    {Members--maps:keys(Records),ba_session_calibration:loudness(Round,Levels,Volumes)}.
