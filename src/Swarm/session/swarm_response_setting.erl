%% The Session's Response time as a setting: the values a Device holding
%% on_air or grant may choose (`response_setting`, a Session record).
%% A build may include the automatic response policy.
-module(swarm_response_setting).
-export([default/0,max_ms/0,valid/1,selection/1,valid_selection/1,margin_percent/1,valid_margin/1]).
-export([setting/1,control/1,select/2,apply_adjustment/3,session_changed/1,may_set/1,controller/0,writer/2,automatic_writer/2]).
-define(MAX_MS,10000).

default() -> 1500.
max_ms() -> ?MAX_MS.
valid(Ms) when is_integer(Ms),Ms>=0,Ms=<?MAX_MS -> ok;
valid(_) -> {error,invalid_response_time}.

%% Automatic takes one parameter, -4 (fastest) to 4 (safest): "automatic-2",
%% "automatic", "automatic+1". Fast is -1 and Safe is 1.
-spec selection(term()) -> {automatic,-4..4} | non_neg_integer() | {error,invalid_response_time}.
selection(<<"fast">>) -> {automatic,-1};
selection(<<"safe">>) -> {automatic,1};
selection(<<"automatic">>) -> {automatic,0};
selection(<<"automatic",Sign,N>>) when (Sign=:=$- orelse Sign=:=$+),N>=$1,N=<$4 -> {automatic,binary_to_integer(<<Sign,N>>)};
selection(Ms) -> case valid(Ms) of ok -> Ms;Error -> Error end.

valid_selection(Value) ->
    case selection(Value) of {error,_}=Error -> Error;_ -> ok end.

%% Automatic's safety margin in percent: each step down halves it, up doubles it.
margin_percent({automatic,N}) -> round(100*math:pow(2,N)).
valid_margin(Percent) ->
    case lists:member(Percent,[margin_percent({automatic,N}) || N <- lists:seq(-4,4)]) of
        true -> ok;
        false -> {error,invalid_response_time}
    end.

%% These functions run in the Session process, which owns signed settings.
control(S) -> {setting(S),automatic_writer(S),margin(S)}.

%% Published for ba_response_time, which subscribes: the setting, whether
%% this Device writes Automatic's adjustments, and the margin.
session_changed(S) -> swarm_published_state:publish(response_control,control(S)).

%% Automatic's safety margin in percent, from the newest record.
margin(S) ->
    case swarm_session_records:setting(<<"response_setting">>,S) of
        {_,#{<<"margin">> := Percent}} -> Percent;
        _ -> 100
    end.

%% {Ms, Automatic, Revision, Ready}, from the newest record.
setting(#{state := State}=S) ->
    case swarm_session_records:setting(<<"response_setting">>,S) of
        {Rev,#{<<"response_ms">> := Ms,<<"automatic">> := Auto}} -> {Ms,Auto,Rev,State=:=authorized};
        undefined -> {swarm_response_setting:default(),true,0,State=:=authorized}
    end.
%% Whether a Device with these privileges may set the Response time.
may_set(Held) -> swarm_privileges:has(grant,Held) orelse swarm_privileges:has(on_air,Held).

%% The setting a request asks for: {Ms, Automatic}, or an error.
response_change(#{<<"selection">> := Selection},#{held := Held}=S) ->
    case may_set(Held) of
        false -> {error,forbidden};
        true ->
            case swarm_response_setting:selection(Selection) of
                %% Only the parameter changes here; ba_response_time calculates the new value from the known delays.
                {automatic,_}=Mode -> {Current,_,_,_}=setting(S),{Current,true,swarm_response_setting:margin_percent(Mode)};
                Ms when is_integer(Ms) -> {Ms,false,100};
                Error -> Error
            end
    end;
%% Recheck the mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := Ms},S) ->
    case setting(S) of
        {Current,false,_,_} -> {Current,false,100};
        _ -> case swarm_response_setting:valid(Ms) of ok -> {Ms,true,margin(S)};Error -> Error end
    end.
select(Request,#{state := authorized}=S) ->
    {Current,Auto,_,_} = setting(S),
    Margin=margin(S),
    %% Choosing the same automatic setting again recalculates, even if unchanged.
    Recalibrate=is_binary(maps:get(<<"selection">>,Request,undefined)),
    case response_change(Request,S) of
        {error,_}=Error -> {Error,S};
        {Current,Auto,Margin} when not Recalibrate -> {ok,S};
        {Ms,Automatic,Percent} ->
            %% Plain automatic carries no margin, so other records keep the older two-key shape.
            Body=#{<<"response_ms">> => Ms,<<"automatic">> => Automatic},
            Next=swarm_session_records:write(<<"response_setting">>,case Percent of 100 -> Body;_ -> Body#{<<"margin">> => Percent} end,S),
            session_changed(Next),
            {ok,Next}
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

automatic_writer(#{id := Self,held := Held}) ->
    writer(Self,(swarm_privileges:promised())#{Self => Held}).

%% The optional module is on the application code path at build time.
%% Only Devices with it renew watch_delay or commit automatic adjustments.
controller() ->
    case code:ensure_loaded(ba_response_policy) of
        {module,Module} -> Module;
        _ -> undefined
    end.

writer(Self,Privileges) ->
    controller()=/=undefined andalso automatic_writer(Self,Privileges).

%% One Device writes Automatic's adjustments: grant holders first, then on_air
%% holders, each by ID. It asks the Session for delays while it does, and that
%% record (`watch_delay`) lives a minute: a Device gives way only to one before it
%% that is asking, and takes over when that one has gone.
automatic_writer(Self,Privileges) ->
    Rank=fun(Id) -> Held=maps:get(Id,Privileges,[]),{not swarm_privileges:has(grant,Held),Id} end,
    May=fun(Id) -> may_set(maps:get(Id,Privileges,[])) andalso not swarm_gossip:banned(Id) end,
    May(Self) andalso not lists:any(fun(#{subject := Id}) -> Rank(Id)<Rank(Self) andalso May(Id) end,
        swarm_gossip:records(<<"watch_delay">>)).
