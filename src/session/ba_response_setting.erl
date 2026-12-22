%% The Session's Response time as a setting: the values a grant holder may
%% choose (`response_setting`, a Session record like the Session name).
%% Measuring delays and choosing a value automatically is ba_response_time.
-module(ba_response_setting).
-export([default/0,max_ms/0,valid/1,selection/1,valid_selection/1,margin_percent/1,valid_margin/1]).
-export([setting/1,control/1,select/2,apply_adjustment/3,session_changed/1]).
-export_type([mode/0]).
-define(MAX_MS,10000).

default() -> 1500.
max_ms() -> ?MAX_MS.
valid(Ms) when is_integer(Ms),Ms>=0,Ms=<?MAX_MS -> ok;
valid(_) -> {error,invalid_response_time}.

-type mode() :: fast | safe | automatic.
-spec selection(term()) -> mode() | non_neg_integer() | {error,invalid_response_time}.
selection(<<"fast">>) -> fast;
selection(<<"safe">>) -> safe;
selection(<<"automatic">>) -> automatic;
selection(Ms) -> case valid(Ms) of ok -> Ms;Error -> Error end.

valid_selection(Value) ->
    case selection(Value) of {error,_}=Error -> Error;_ -> ok end.

%% Automatic's safety margin in percent: Fast halves it, Safe doubles it.
-spec margin_percent(mode()) -> 50 | 100 | 200.
margin_percent(fast) -> 50;
margin_percent(safe) -> 200;
margin_percent(automatic) -> 100.
valid_margin(Percent) when Percent=:=50;Percent=:=100;Percent=:=200 -> ok;
valid_margin(_) -> {error,invalid_response_time}.

%% These functions run in the Session process, which owns signed settings.
control(S) -> {setting(S),automatic_writer(S),margin(S)}.

%% Published for ba_response_time, which subscribes: the setting, whether
%% this Device writes Automatic's adjustments, and the margin.
session_changed(S) -> ba_published_state:publish(response_control,control(S)).

%% Automatic's safety margin in percent, from the newest record.
margin(S) ->
    case ba_session_records:setting(<<"response_setting">>,S) of
        {_,#{<<"margin">> := Percent}} -> Percent;
        _ -> 100
    end.

%% {Ms, Automatic, Revision, Ready}, from the newest record.
setting(#{state := State}=S) ->
    case ba_session_records:setting(<<"response_setting">>,S) of
        {Rev,#{<<"response_ms">> := Ms,<<"automatic">> := Auto}} -> {Ms,Auto,Rev,State=:=authorized};
        undefined -> {ba_response_setting:default(),true,0,State=:=authorized}
    end.
%% The setting a request asks for: {Ms, Automatic}, or an error.
response_change(#{<<"selection">> := Selection},S) ->
    case ba_privileges:holds(grant,S) orelse ba_privileges:holds(on_air,S) of
        false -> {error,forbidden};
        true ->
            case ba_response_setting:selection(Selection) of
                %% Automatic calibrates from the Response time in force and moves once, to the calibrated value.
                Mode when is_atom(Mode) -> {Current,_,_,_}=setting(S),{Current,true,ba_response_setting:margin_percent(Mode)};
                Ms when is_integer(Ms) -> {Ms,false,100};
                Error -> Error
            end
    end;
%% Recheck the mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := Ms},S) ->
    case setting(S) of
        {Current,false,_,_} -> {Current,false,100};
        _ -> case ba_response_setting:valid(Ms) of ok -> {Ms,true,margin(S)};Error -> Error end
    end.
select(Request,#{state := authorized}=S) ->
    {Current,Auto,_,_} = setting(S),
    Margin=margin(S),
    %% Choosing Fast, Automatic or Safe again recalibrates, even if unchanged.
    Recalibrate=is_binary(maps:get(<<"selection">>,Request,undefined)),
    case response_change(Request,S) of
        {error,_}=Error -> {Error,S};
        {Current,Auto,Margin} when not Recalibrate -> {ok,S};
        {Ms,Automatic,Percent} ->
            case ba_privileges:holds(grant,S) of
                true ->
                    %% Only Fast and Safe carry a margin, so other records keep the older two-key shape.
                    Body=#{<<"response_ms">> => Ms,<<"automatic">> => Automatic},
                    Next=ba_session_records:write(<<"response_setting">>,case Percent of 100 -> Body;_ -> Body#{<<"margin">> => Percent} end,S),
                    session_changed(Next),
                    {ok,Next};
                false -> {ba_gossip:promise(<<"wish:response_setting">>,Request),S}
            end
    end;
select(_,S) -> {{error,forbidden},S}.

apply_adjustment(Ms,Revision,S) ->
    case setting(S) of
        {_,true,Revision,true} ->
            case automatic_writer(S) of
                true -> {_,Next}=select(#{<<"response_ms">> => Ms},S),Next;
                false -> S
            end;
        _ -> S
    end.

%% Use a stable order over promised grant holders. A quiet or distant
%% grant holder can still receive the same listener observations.
automatic_writer(#{id := Self}=S) ->
    case [Id || Id <- ba_privileges:grant_holders(S),not ba_gossip:banned(Id)] of
        [Self|_] -> true;
        _ -> false
    end.
