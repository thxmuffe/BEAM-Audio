%% Every speaker and microphone in the Session, one row per channel, in one form:
%% each Device answers for its own hardware (own/0) and the asking Device puts
%% the rows together (session/1). Reading never opens a speaker or microphone.
%% A value nobody knows is null, never zero.
-module(ba_audio_endpoints).
-export([own/0,session/1,validate/1]).
-ifdef(TEST).
-export([rows/2]).
-endif.
-define(MAX_ROWS,128).
-define(READ,#{<<"read">> => <<"endpoints">>}).

%% R: device, an ID or its unique start.
session(R) ->
    case swarm_session_report:ask(?READ,maps:get(<<"device">>,R,<<>>)) of
        {ok,_,Answers} ->
            {ok,#{devices => [case A of
                {ok,V} -> #{name => Name,id => Id,endpoints => V,error => null};
                {error,Reason} -> #{name => Name,id => Id,endpoints => null,error => Reason}
            end || {#{name := Name,id := Id},A} <- Answers]}};
        Error -> Error
    end.

own() ->
    case swarm_settings:app(session_observer,false) of
        true -> {ok,rows(#{},#{})}; % It only watches.
        false ->
            case devices() of
                {ok,Found} -> {ok,rows(Found,#{
                    audio => maps:get(audio,ba_session_device_handler:published_status(),#{}),
                    timing => ba_session_alignment:settings(),history => fun ba_speaker_history:values/1,
                    latest => fun(Id) -> ba_speaker_history:measured(Id,maps:get(session,swarm_membership:published_status(),none)) end,measured => measured()})};
                Error -> Error
            end
    end.
devices() ->
    maybe
        true ?= ba_audio_engine:available(),
        {ok,Engine} ?= ba_audio_engine:ensure(),
        {ok,Found} ?= try ba_audio_engine:command(Engine,#{op => audio_devices},3000) catch exit:_ -> failed end,
        {ok,Found}
    else _ -> {error,unavailable} end.
measured() ->
    case try ba_calibration:request(own_loudness) catch exit:_ -> none end of {ok,Rows} -> Rows;_ -> [] end.

%% The engine lists the output that plays, and the microphone it records, first.
rows(Found,Known) ->
    Audio=maps:get(audio,Known,#{}),
    #{<<"speakers">> => endpoints(speaker,maps:get(outputs,Found,[]),maps:get(speaker,Audio,#{}),Known),
      <<"microphones">> => endpoints(microphone,maps:get(microphones,Found,[]),maps:get(microphone,Audio,#{}),Known)}.
endpoints(Kind,List,Now,Known) ->
    Rows=[row(Kind,O,Ch,Now,Known,N=:=1) || {N,#{channels := Channels}=O} <- lists:enumerate(List),
          Ch <- lists:seq(1,max(1,Channels))],
    lists:sublist(Rows,?MAX_ROWS).

row(Kind,#{name := Name,channels := Channels}=O,Channel,Now,Known,First) ->
    Id=maps:get(id,O,<<>>),
    Meter=case First of true -> maps:get(meter,Now,#{});false -> #{} end,
    Base=#{<<"name">> => Name,<<"channel">> => channel(Channel,Channels),<<"in_use">> => First,
      <<"state">> => case First of true -> atom_to_binary(maps:get(state,Now,unknown));false -> <<"not_used">> end,
      <<"onboard">> => maps:get(onboard,O,null),
      <<"volume_pct">> => volume(Meter,maps:get(volume,O,-1)),
      <<"level_db">> => maps:get(<<"peak_db">>,Meter,null),
      %% What the OS says its path takes. It is compensated already, and an estimate.
      <<"delay_ms">> => case maps:get(latency_ms,O,-1) of Ms when Ms>=0 -> tenth(Ms);_ -> null end,
      %% No Device knows where it is on Earth yet: [latitude, longitude, altitude].
      <<"location">> => null},
    maps:merge(Base,measurements(Kind,Id,Channel,First,Known)).

%% The level is against the round's middle Device. An offset: how many ms earlier it plays.
measurements(speaker,Id,Channel,First,Known) ->
    #{ms := Applied,outputs := Saved}=maps:get(timing,Known,#{ms => 0,outputs => []}),
    #{<<"measured_level_db">> => first([Db || #{id := I,channel := C,db := Db} <- maps:get(measured,Known,[]),I=:=Id,C=:=Channel]),
      <<"measured_offset_ms">> => first(
          [tenth(Ms) || Ms <- [maps:get(latest,Known,fun(_) -> null end)(Id)],Ms=/=null]
          ++[tenth(Ms) || #{id := I,ms := Ms,round := R} <- Saved,I=:=Id,R=/=null]),
      <<"applied_offset_ms">> => case First of true -> tenth(Applied);false -> null end,
      <<"speaker_id">> => ba_speaker_history:shared_id(Id),
      %% [when, offset, round], newest first: compare speakers within a round.
      <<"history">> => [[At,tenth(Ms),R] || #{at := At,ms := Ms,round := R} <- maps:get(history,Known,fun(_) -> [] end)(Id)]};
%% A round measures speakers. A microphone's own error is not known apart from theirs.
measurements(microphone,_,_,_,_) ->
    #{<<"measured_level_db">> => null,<<"measured_offset_ms">> => null,<<"applied_offset_ms">> => null,
      <<"speaker_id">> => null,<<"history">> => []}.

volume(#{<<"muted">> := 1},_) -> 0;
volume(#{<<"volume_pct">> := V},_) -> V;
volume(_,V) when V>=0 -> round(100*V);
volume(_,_) -> null.
channel(_,N) when N<2 -> <<>>;
channel(1,_) -> <<"L">>;
channel(2,_) -> <<"R">>;
channel(N,_) -> integer_to_binary(N).
first([V|_]) -> V;
first([]) -> null.
tenth(N) -> round(N*10)/10.

%% What another Device sent. Fields this build does not know are left alone.
validate(#{<<"speakers">> := S,<<"microphones">> := M}=V) ->
    true=map_size(V)=:=2 andalso length(S)=<?MAX_ROWS andalso length(M)=<?MAX_ROWS,
    lists:foreach(fun(#{<<"name">> := N,<<"channel">> := C,<<"in_use">> := U,<<"state">> := State}=Row) ->
        true=lists:all(fun(B) -> is_binary(B) andalso is_list(unicode:characters_to_list(B)) end,[N,C,State]) andalso is_boolean(U),
        true=lists:all(fun(K) -> X=maps:get(K,Row,null),X=:=null orelse is_number(X) end,
            [<<"volume_pct">>,<<"level_db">>,<<"delay_ms">>,<<"measured_level_db">>,<<"measured_offset_ms">>,<<"applied_offset_ms">>]),
        true=lists:all(fun([At,Ms,Round]) -> is_integer(At) andalso is_number(Ms) andalso is_binary(Round) end,maps:get(<<"history">>,Row,[]))
    end,S++M),ok.
