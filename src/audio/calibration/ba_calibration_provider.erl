%% The contract with a calibration provider: an optional process that turns what a
%% round measured into how late each Device plays. This core measures, checks and
%% applies; it has no provider of its own. See docs/protocols/calibration.md.
%%
%% A provider is any OTP process registered locally as ba_calibration_provider,
%% supervised by its own application. It answers the gen_server call
%%   {calibration,1,Round} -> {ok,Offsets} | {error,Reason}
%% Round is the measuring Device's result with its peers' arrivals
%% (ba_session_calibration:with_peers/1). Offsets maps a Device ID to ms later
%% than the median Device: a number, or #{min, max, estimate} when only a range
%% is known. A Device it cannot tell is absent. Offsets may also map a slot number
%% to the lateness of the output that played it, against the same reference: then
%% a Device has a correction for each output it may switch to. Without an answer
%% the Device keeps the corrections it had.
-module(ba_calibration_provider).
-export([request/1,answer/2,solve/1,correction/2]).
-define(VERSION,1).
-define(WAIT_MS,5000).
-define(MAX_MS,500).

%% Never waits: the answer, or a missing or stopped provider, comes as a message.
request(Round) -> gen_server:send_request(?MODULE,{calibration,?VERSION,Round}).

answer(Message,Request) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> no_reply;
        {reply,Reply} -> offsets(Reply);
        {error,_} -> #{}
    end.

%% For a view, in the caller's own process.
solve(Round) ->
    try offsets(gen_server:call(?MODULE,{calibration,?VERSION,Round},?WAIT_MS))
    catch exit:_ -> #{} end.

%% Another application's answer: keep only what the contract allows.
offsets({ok,Offsets}) when is_map(Offsets) -> maps:filter(fun(K,V) -> (is_binary(K) orelse is_integer(K)) andalso valid(V) end,Offsets);
offsets(_) -> #{}.
valid(#{min := Lo,max := Hi,estimate := Ms}=V) -> map_size(V)=:=3 andalso lists:all(fun is_number/1,[Lo,Hi,Ms]);
valid(Ms) -> is_number(Ms).

%% What a Device, or the output that played a slot, should correct by. The measurement ignores the correction already
%% applied, so each value replaces the last one instead of adding to it.
correction(Key,Offsets) ->
    case Offsets of
        #{Key := #{estimate := Ms}} when abs(Ms)=<?MAX_MS -> {ok,Ms};
        #{Key := Ms} when is_number(Ms),abs(Ms)=<?MAX_MS -> {ok,Ms};
        _ -> unknown
    end.
