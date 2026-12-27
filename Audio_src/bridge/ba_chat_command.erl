%% Only the local Device API submits text here. Incoming and replayed chat
%% records go directly to ba_chat and cannot execute commands.
-module(ba_chat_command).
-behaviour(swarm_chat_command).
-export([command/1]).
-ifdef(TEST).
-export([decode/1]).
-endif.

-type command() :: calibrate | {offset,float()} | ai | {ask,{binary(),term()}} | {usage,binary()} | {message,binary()}.
-type reply() :: ok | {error,term()}.

-spec command(binary()) -> reply() | unhandled.
command(Text) ->
    case decode(Text) of
        {message,_} -> unhandled;
        Command -> execute(Command)
    end.

%% The wire vocabulary is closed. Keep all other text, including whitespace.
-spec decode(binary()) -> command().
decode(Text) ->
    case string:trim(Text) of
        <<"/calibrate">> -> calibrate;
        <<"/calbirate">> -> calibrate;
        %% Never gossip an AI prompt or a credential pasted after /ai.
        <<"/",A,I,Rest/binary>> when (A=:=$a orelse A=:=$A),(I=:=$i orelse I=:=$I) ->
            case Rest=:= <<>> orelse string:trim(Rest,leading)=/=Rest of
                true -> ai;
                false -> {message,Text}
            end;
        Trimmed -> request(string:lowercase(Trimmed),Text)
    end.

%% A request to every Device (ba_config_request). A slip in one is explained,
%% never posted as a message.
request(<<"/friendly">>,_) -> {ask,{<<"preset">>,<<"friendly">>}};
request(<<"/volume",Rest/binary>>,_) when Rest=:= <<>>;binary_part(Rest,0,1)=:= <<" ">> ->
    case re:run(Rest,"^ +([0-9]{1,3}) *%?$",[{capture,all_but_first,binary}]) of
        {match,[N]} -> case binary_to_integer(N) of V when V>=1,V=<100 -> {ask,{<<"volume">>,V}};_ -> volume_usage() end;
        nomatch -> volume_usage()
    end;
request(<<"/speaker",Rest/binary>>,_) when Rest=:= <<>>;binary_part(Rest,0,1)=:= <<" ">> ->
    case string:trim(Rest) of
        To when To=:= <<"external">>;To=:= <<"system">> -> {ask,{<<"speaker">>,To}};
        _ -> {usage,<<"Use /speaker external, or /speaker system to follow each Device's own default again.">>}
    end;
request(<<"/config",Rest/binary>>,_) when Rest=:= <<>>;binary_part(Rest,0,1)=:= <<" ">> ->
    Known=[N || {N,_} <- ba_config_request:approvals()],
    Names=case re:run(Rest,"^ +auto-approve *:(.*)$",[{capture,all_but_first,binary}]) of
        {match,[List]} -> [string:trim(N) || N <- binary:split(List,<<",">>,[global])];
        nomatch -> []
    end,
    case Names=/=[] andalso Names--Known=:=[] of
        true -> {ask,{<<"approve">>,Names}};
        false -> {usage,iolist_to_binary(["Use /config auto-approve: followed by any of ",lists:join(", ",Known),
                                          ". Each user decides about the microphone themselves."])}
    end;
%% Only this Device: how much later (negative: earlier) it plays than it does now.
request(<<"/offset",Rest/binary>>,_) when Rest=:= <<>>;binary_part(Rest,0,1)=:= <<" ">> ->
    case re:run(Rest,"^ +([+-]?)([0-9]{1,3})(?:[.,]([0-9]{1,2}))? *(?:ms)?$",[{capture,all_but_first,binary}]) of
        {match,[Sign,Whole|Decimals]} ->
            Ms=binary_to_float(iolist_to_binary([Whole,".",case Decimals of [] -> "0";_ -> Decimals end])),
            case Ms>0 andalso Ms=<200 of
                true -> {offset,case Sign of <<"-">> -> -Ms;_ -> Ms end};
                false -> offset_usage()
            end;
        nomatch -> offset_usage()
    end;
request(_,Text) -> {message,Text}.
offset_usage() -> {usage,<<"Use /offset 5 to play 5 ms later than now on this Device, or /offset -5 for earlier. Up to 200 ms.">>}.
volume_usage() -> {usage,<<"Use /volume 1% to /volume 100%.">>}.

-spec execute(command()) -> reply().
execute({ask,Request}) -> swarm_config_request:ask(Request);
execute({usage,Help}) -> {error,Help};
%% A correction says how late the speaker is, so a larger one plays earlier. The
%% next calibration measures the whole delay again and replaces this.
execute({offset,Ms}) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} ->
            case ba_audio_engine:set_output_correction(ba_audio_engine:output_correction_ms()-Ms) of
                ok -> ba_chat:notice(calibration,Self,iolist_to_binary(io_lib:format("now plays ~s ms ~s, until its next calibration.",
                          [float_to_binary(abs(Ms),[{decimals,2},compact]),case Ms>0 of true -> "later";false -> "earlier" end])),info);
                Error -> Error
            end;
        _ -> {error,<<"Join a Session before using Chat.">>}
    end;
execute(ai) ->
    {error,<<"Use /ai in the updated native AVOIN app or avoin-mcp in your AI app. Nothing was sent.">>};
execute(calibrate) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} -> ba_calibration:request({start,Self});
        _ -> {error,<<"Join a Session before using Chat.">>}
    end.
