%% This Device's contribution to one Session. The Session Device handler
%% owns it. A tab ID can change on rejoin, so disk uses the invitation ID.
-module(ba_session_audio).
-export([open/0,measured/3,peer/4,result/1,configure/2,alignment/0,settings/0]).
-export([valid/1,valid_loudness/1,arrivals/1,loudness/1,unmeasured/2]).
-ifdef(TEST).
-export([load/2,save/1,announcement/1,loudness_announcement/1]).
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
                         onboard,bluetooth,arrival_ms,ir_snr_db,reference_input,input_channel,level_db,volumes]) of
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

%% A new round has a new coordinate frame. Keep the chosen role, never
%% carry a position or a timing reference across frames.
measured(#{device := Self}=Result,Peers,#{device := Self}=Old) ->
    Profile=(maps:with([session,device,role],Old))#{measurement => portable(Result)},
    Next=align(Profile,Peers),
    save(Next),
    activate(Next),
    announce(Next),
    Next.

peer(Id,Author,Peers,#{measurement := #{round := Id,pairs := Pairs}}=Profile) ->
    case lists:any(fun(#{output_device := D}) -> D=:=Author end,Pairs) of
        false -> Profile;
        true ->
            case align(Profile,Peers) of
                Profile -> Profile;
                Next -> save(Next),activate(Next),Next
            end
    end;
peer(_,_,_,Profile) -> Profile.

%% Sweeps bypass correction. Subtract the hardware baseline once, so the
%% sum actually applied is the measured offset, even after repeated reports.
align(#{measurement := #{round := Id}=Result}=Profile,Peers) ->
    Members=lists:usort([D || #{output_device := D} <- maps:get(pairs,Result)]),
    Heard=maps:with(Members--[maps:get(device,Result)],proplists:get_value(Id,Peers,#{})),
    case lists:any(fun(A) -> is_list(A) andalso A=/=[] end,maps:values(Heard)) of
        false -> Profile;
        true ->
            try ba_session_calibration:correction({Result,#{Id => Heard}}) of
                {ok,Ms} -> Profile#{alignment => Ms-ba_audio_engine:output_correction_ms()};
                unknown -> Profile
            catch error:Reason ->
                logger:warning("Cannot calculate Session alignment: ~p",[Reason]),Profile
            end
    end.

activate(Profile) ->
    Ms=maps:get(alignment,Profile,0),
    Round=case Profile of #{alignment := _,measurement := #{round := Id}} -> Id;_ -> null end,
    ok=ba_published_state:publish(ba_session_alignment,#{ms => Ms,round => Round}),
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
round_heard(#{audio_profile := #{measurement := #{round := Id,device := Self,pairs := Pairs}=Result}=Profile}=S) ->
    Members=lists:usort([D || #{output_device := D} <- Pairs]),
    Others=maps:with(Members--[Self],ba_gossip:values(<<"spatial">>)),
    Same=maps:filter(fun(_,#{<<"round">> := R}) -> R=:=Id end,Others),
    Placements=maps:map(fun(_,V) -> maps:with([<<"role">>,<<"position">>],V) end,
                        Same#{Self => placement(Profile)}),
    Peers=proplists:get_value(Id,maps:get(calibration_peers,S,[]),#{}),
    Heard=maps:map(fun(_,V) -> arrivals(V) end,Same),
    {Result#{placements => Placements},#{Id => maps:merge(Heard,maps:with(Members--[Self],Peers))}};
round_heard(_) -> null.

configure(#{<<"round">> := Id}=Request,#{measurement := #{round := Id}}=Profile) ->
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
    end;
configure(_,_) -> {error,<<"Read the current calibration round before setting placement.">>}.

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
announcement(#{measurement := #{round := Id,pairs := Pairs}}=Profile) ->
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
