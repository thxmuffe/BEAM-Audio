%% Only locally submitted text goes through command dispatch. Received and
%% replayed messages go straight to the chat history.
-module(swarm_chat_command).
-export([submit/1]).
-callback command(binary()) -> unhandled | ok | {error,term()}.

submit(Text) ->
    case string:trim(Text,leading) of
        <<"/",_/binary>> ->
            case (swarm_settings:component(chat_commands)):command(Text) of
                unhandled -> swarm_chat:send(Text);
                Result -> Result
            end;
        _ -> swarm_chat:send(Text)
    end.
