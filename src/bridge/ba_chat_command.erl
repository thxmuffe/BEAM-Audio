%% Only the local Device API submits text here. Incoming and replayed chat
%% records go directly to ba_chat and cannot execute commands.
-module(ba_chat_command).
-export([submit/1]).
-ifdef(TEST).
-export([decode/1]).
-endif.

-type command() :: calibrate | {message,binary()}.
-type reply() :: ok | {error,term()}.

-spec submit(binary()) -> reply().
submit(Text) -> execute(decode(Text)).

%% The wire vocabulary is closed. Keep all other text, including whitespace.
-spec decode(binary()) -> command().
decode(Text) ->
    case string:trim(Text) of
        <<"/calibrate">> -> calibrate;
        <<"/calbirate">> -> calibrate;
        _ -> {message,Text}
    end.

-spec execute(command()) -> reply().
execute({message,Text}) -> ba_chat:send(Text);
execute(calibrate) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} -> calibrate(Self);
        _ -> {error,<<"Join a Session before using Chat.">>}
    end.

-spec calibrate(binary()) -> reply().
calibrate(Self) ->
    Notify=fun(Event) -> ba_chat:notice(calibration,Self,message(Event),info) end,
    case ba_local_calibration:start(Notify) of
        {ok,_} -> ok;
        {error,waiting_for_approval} ->
            {error,<<"Approve calibration in Requests, then send /calibrate again.">>};
        Error -> Error
    end.

-spec message(ba_local_calibration:event()) -> binary().
message(opening) -> <<"is opening the microphone and speakers for local calibration.">>;
message({playing,Outputs,Inputs}) ->
    iolist_to_binary(io_lib:format("is playing one sweep per output (~B out, ~B in).",[Outputs,Inputs]));
message({error,Reason}) when is_binary(Reason) -> <<"could not finish local calibration. ",Reason/binary>>;
message({error,_}) -> <<"could not finish local calibration.">>;
message({ok,#{pairs := Pairs,clipped := Clipped}}) ->
    Warning=case Clipped of 0 -> [];_ -> " Clipping detected. Lower the volume and repeat." end,
    iolist_to_binary(["finished local calibration. ",lists:join(" | ",[pair(P) || P <- Pairs]),Warning]).

pair(#{output_channel := Out,input_channel := In}=Pair) ->
    [io_lib:format("Output ~B to mic ~B ",[Out,In]),reading(Pair)].

reading(#{detected := false}) -> "no reliable signal";
reading(#{arrival_ms := Delay,ir_snr_db := SNR}) ->
    io_lib:format("~.2f ms (~.1f dB SNR)",[Delay,SNR]).
