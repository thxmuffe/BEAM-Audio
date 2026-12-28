%% Calibration in one Session, between its rounds: what this Device measured,
%% what the others heard, solving that into a delay, comparing loudness, and
%% saying who was missed. A round (ba_session_calibration) lives only while it
%% runs and reports here. Last in its supervisor, so nothing restarts with it.
-module(ba_calibration_results).
-behaviour(gen_server).
-export([start_link/0,tell/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

start_link() -> gen_server:start_link(ba_session_scope:registration(ba_calibration),?MODULE,[],[]).

%% From this Device's round: {result, Snapshot}, {over, Round}: why it has no
%% result was said already. From the others' records: {peer, Round, Device,
%% Arrivals | failed}, {loudness, Round}, {began, Round, Revision}.
tell(Event) -> gen_server:cast(ba_session_scope:ref(ba_calibration),Event).

init([]) ->
    {ok,#{joined_ms => erlang:system_time(millisecond),audio_profile => ba_session_audio:open()}}.

handle_call({start,Self},_,S) -> {reply,ba_session_calibration:start(Self,true),S};
handle_call({measure,Self},_,S) -> {reply,ba_session_calibration:start(Self,false),S};
%% Everyone in this Device's latest round applies what it measured there.
handle_call(apply,_,#{audio_profile := Profile}=S) ->
    case {ba_session_audio:unsolved(Profile),whereis(ba_calibration_provider)} of
        {none,_} -> {reply,{error,<<"Nothing to apply: no round here was heard by another Device. Run `measure output_sync` first.">>},S};
        {_,undefined} -> {reply,{error,<<"This Device has no calibration provider, so it cannot work out delays.">>},S};
        {{Id,_},_} -> {reply,{ok,#{round => Id}},apply_round(Id,S)}
    end;
handle_call(results,From,S) ->
    %% A slow solver must not delay incoming round records.
    Latest=ba_session_audio:result(S),
    Map=ba_session_audio:map_result(S),
    ba_session_scope:spawn(fun() -> gen_server:reply(From,{ok,ba_session_calibration:results(Latest,Map)}) end),
    {noreply,S};
%% How loud each channel of this Device's own outputs was in the latest round.
handle_call(own_loudness,_,S) -> {reply,{ok,ba_session_audio:own_loudness(S)},S};
handle_call({place,Request},_,#{audio_profile := Profile}=S) ->
    case ba_session_audio:configure(Request,Profile) of
        {ok,Next} -> {reply,ok,S#{audio_profile := Next}};
        Error -> {reply,Error,S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({record,Author,Id,V},S) ->
    ba_session_calibration:receive_record(Author,Id,V),
    {noreply,S};
handle_cast({result,#{round := Id}=Result},#{audio_profile := Profile}=S) ->
    Next=ba_session_audio:measured(Result,maps:get(calibration_peers,S,[]),Profile),
    erlang:send_after(30000,self(),{loudness_due,Id}),
    {noreply,tell_loudness(false,solve(S#{audio_profile := Next,loudness_due => Id,over => Id}))};
handle_cast({apply,Id},#{audio_profile := #{measurement := #{round := Id}}=Profile}=S) ->
    %% Once: this Device's own word makes its neighbours repeat it.
    case ba_session_audio:held(Profile) andalso ba_device_config:calibration_role()=/=skip of
        true -> {noreply,apply_round(Id,S)};
        false -> {noreply,S}
    end;
handle_cast({over,Id},S) -> {noreply,S#{over => Id}};
%% The record outlives its round by up to an hour. A round from before this
%% Device joined was never this Device's to miss.
handle_cast({began,Round,At},#{joined_ms := Joined}=S) ->
    case At>=Joined andalso ba_device_config:calibration_role()=/=skip of
        true -> {noreply,S#{heard => Round}};
        false -> {noreply,S}
    end;
%% A result of a round this Device heard start. It has had 30 s to give its own.
handle_cast({loudness,Round},S) ->
    [erlang:send_after(30000,self(),{missed,Round}) || maps:get(heard,S,none)=:=Round],
    {noreply,tell_loudness(false,S)};
%% A member can finish before this Device. Keep recent rounds in memory.
handle_cast({peer,Id,Author,Arrivals},#{audio_profile := Profile}=S) ->
    Rounds=maps:get(calibration_peers,S,[]),
    Round=proplists:get_value(Id,Rounds,#{}),
    Peers=lists:sublist([{Id,Round#{Author => Arrivals}}|proplists:delete(Id,Rounds)],4),
    Next=ba_session_audio:peer(Id,Author,Peers,Profile),
    Heard=S#{calibration_peers => Peers,audio_profile := Next},
    {noreply,tell_loudness(false,case Next of Profile -> Heard;_ -> solve(Heard) end)};
handle_cast(_,S) -> {noreply,S}.

handle_info({missed,Round},#{heard := Round}=S) ->
    Speaker=ba_published_state:get(ba_audio_handler_state,[audio,speaker,state],none),
    [ba_chat:notice(calibration,maps:get(id,ba_session:published_status()),
        <<"missed the calibration, so its speaker may be out of sync with the others. Open AVOIN here, then run /calibrate again.">>,error)
     || Speaker=:=running,maps:get(over,S,none)=/=Round],
    {noreply,maps:remove(heard,S)};
handle_info({loudness_due,Round},#{loudness_due := Round}=S) -> {noreply,tell_loudness(true,S)};
%% Last: any other message may be the calibration provider's answer.
handle_info(Message,#{correction := {Round,Request},audio_profile := Profile}=S) ->
    case ba_calibration_provider:answer(Message,Request) of
        no_reply -> {noreply,S};
        Offsets -> ba_session_audio:corrected(Round,Offsets,Profile),{noreply,maps:remove(correction,S)}
    end;
handle_info(_,S) -> {noreply,S}.

%% Repeated by every member: not all of them are each other's neighbours.
apply_round(Id,#{audio_profile := Profile}=S) ->
    ba_calibration_player:publish(Id,#{<<"apply">> => true}),
    solve(S#{audio_profile := ba_session_audio:release(Profile)}).

%% Only the latest request counts: it holds every reading so far.
solve(#{audio_profile := Profile}=S) ->
    case ba_session_audio:unsolved(Profile) of
        none -> S;
        {Id,Round} -> S#{correction => {Id,ba_calibration_provider:request(Round)}}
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
