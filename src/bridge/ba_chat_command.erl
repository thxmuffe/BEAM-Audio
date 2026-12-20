%% Only the local Device API submits text here. Incoming and replayed chat
%% records go directly to ba_chat and cannot execute commands.
-module(ba_chat_command).
-export([submit/1]).
-ifdef(TEST).
-export([decode/1]).
-endif.

-type command() :: calibrate | ai | {message,binary()}.
-type reply() :: ok | {error,term()}.

-spec submit(binary()) -> reply().
submit(Text) -> execute(decode(Text)).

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
        _ -> {message,Text}
    end.

-spec execute(command()) -> reply().
execute({message,Text}) -> ba_chat:send(Text);
execute(ai) ->
    {error,<<"Use /ai in the updated native OpenSound app or opensound-mcp in your AI app. Nothing was sent.">>};
execute(calibrate) ->
    case ba_session:published_status() of
        #{state := authorized,id := Self} -> ba_session_calibration:start(Self);
        _ -> {error,<<"Join a Session before using Chat.">>}
    end.
