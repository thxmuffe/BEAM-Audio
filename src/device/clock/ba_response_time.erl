%% The Session's Response time: the delay between capture and playback that
%% every speaker in the Session uses.
%%
%% The setting is a Session record (`response_setting`, like the Session
%% name) that grant holders write, also on member requests (PLAN 4d).
%%
%% Each listening Device gossips a batch of delay measurements. Use the
%% highest fresh listener average and a logarithmic margin for adjustment.
%% Each Device keeps the measurements. The designated grant holder writes.
-module(ba_response_time).
-behaviour(gen_server).
-export([start_link/0,default/0,valid/1,valid_selection/1,valid_margin/1,current/0,view/0,delay_reports/0,playback_states/0,set/1,setting/0,adjust_response_time/2,activity/3,remote_playback/2,forget_playback/1,reported/2,network_changed/0]).
-export([setting/1,control/1,select/2,apply_adjustment/3,session_changed/1]).
-ifdef(TEST).
-export([report/2,target/2]).
-endif.
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(MAX_MS,10000).
-define(MIN_AUTOMATIC_MS,400).
-define(IMIN_MS,250).
-define(IMAX_MS,3000).
-define(HALF_LIFE_MS,20000).
-define(PRUNE_BELOW,0.01).
-define(FRESH_MS,12000).
-define(REPORT_REFRESH_MS,6000).
-define(REPORT_CHANGE_NS,25000000).
%% Cover the 10 s decrease window plus fresh Trickle reports (at most 3 s apart).
-define(CALIBRATION_MS,16000).
%% Stable reports must also refresh inside the 5 s initial warmup.
-define(CALIBRATION_REFRESH_MS,1000).
-define(SETTLE_UP_MS,5000).
-define(SETTLE_DOWN_MS,10000).
%% How long timings stay out after this Device's network changes or its audio
%% reconnects; late packets from the switch would otherwise raise the setting.
-define(SETTLE_MS,10000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

default() -> 1500.
valid(Ms) when is_integer(Ms),Ms>=0,Ms=<?MAX_MS -> ok;
valid(_) -> {error,invalid_response_time}.
valid_selection(Mode) when Mode=:= <<"fast">>;Mode=:= <<"automatic">>;Mode=:= <<"safe">> -> ok;
valid_selection(Ms) -> valid(Ms).
%% Automatic's safety margin in percent: Fast halves it, Safe doubles it.
margin_percent(<<"fast">>) -> 50;
margin_percent(<<"safe">>) -> 200;
margin_percent(<<"automatic">>) -> 100.
valid_margin(Percent) when Percent=:=50;Percent=:=100;Percent=:=200 -> ok;
valid_margin(_) -> {error,invalid_response_time}.

%% The Response time in force, for starting and moving speakers.
current() ->
    case snapshot() of
        #{ready := true,offset_ms := Ms} -> {ok,Ms};
        _ -> {error,unavailable}
    end.
%% Setting and measurement, for the monitor and the UI.
view() ->
    D=snapshot(),
    #{count := Count,sum := Sum,mean := Mean}=measured(D),
    #{offset_ms => maps:get(offset_ms,D,null),automatic => maps:get(automatic,D,true),margin => maps:get(margin,D,100),
      revision => maps:get(revision,D,null),ready => maps:get(ready,D,false),
      measured_ms => case Mean of undefined -> null;_ -> round(Mean/1000000) end,
      measurement_count => round(Count),measurement_sum_ns => round(Sum)}.
%% Show the same per-Device measurements that feed Automatic, including
%% batches recorded locally before their gossip is sent.
delay_reports() ->
    Now=now_utc(),
    case snapshot() of
        #{observations := #{entries := Entries}} ->
            maps:map(fun(_,#{count := Count,sum := Sum,at := At}) ->
                #{reported_delay_ms => round(Sum/(Count*1000000)),
                  reported_delay_age_ms => max(0,Now-At)}
            end,maps:filter(fun(_,#{at := At}) -> Now-At=<160000 end,Entries));
        _ -> #{}
    end.
playback_states() ->
    maps:map(fun(_,#{playing := Playing,failed := Failed}) -> #{playing => Playing,failed => Failed} end,
        maps:get(playback_states,snapshot(),#{})).
set(Selection) ->
    gen_server:call(ba_session_scope:ref(ba_session),{response_time,#{<<"selection">> => Selection}}).
setting() -> gen_server:call(ba_session_scope:ref(ba_session),response_setting).
adjust_response_time(Ms,Revision) ->
    gen_server:cast(ba_session_scope:ref(ba_session),{automatic_response_time,Ms,Revision}).

%% These functions run in the Session process, which owns signed settings.
control(S) -> {setting(S),automatic_writer(S),margin(S)}.

session_changed(S) ->
    {Setting,Writer,Margin}=control(S),
    cast({setting,Setting,Writer,Margin}).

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
        undefined -> {default(),true,0,State=:=authorized}
    end.
%% The setting a request asks for: {Ms, Automatic}, or an error.
response_change(#{<<"selection">> := Selection},S) ->
    case ba_privileges:holds(grant,S) orelse ba_privileges:holds(on_air,S) of
        false -> {error,forbidden};
        true ->
            case valid_selection(Selection) of
                ok when is_binary(Selection) -> {default(),true,margin_percent(Selection)};
                ok -> {Selection,false,100};
                Error -> Error
            end
    end;
%% Recheck the mode here so an in-flight adjustment cannot unpin it.
response_change(#{<<"response_ms">> := Ms},S) ->
    case setting(S) of
        {Current,false,_,_} -> {Current,false,100};
        _ -> case valid(Ms) of ok -> {Ms,true,margin(S)};Error -> Error end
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

%% From gossip: another Device's observed delay.
reported(Author,Body) -> cast({reported,Author,Body}).
activity(Known,Playing,Failed) -> cast({activity,self(),Known,Playing,Failed}).
remote_playback(Device,Body) -> cast({remote_playback,Device,Body}).
forget_playback(Device) -> cast({forget_playback,Device}).
%% From the audio route: this Device's network changed, or its audio reconnected.
network_changed() -> cast(network_changed).
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    ba_session_scope:new_table(?MODULE,[named_table,protected,{read_concurrency,true}]),
    {Pub,_}=ba_authentication:identity(),
    %% Membership starts first and may have published the setting already.
    {{Ms,Auto,Revision,Ready},Writer,Margin}=gen_server:call(ba_session_scope:ref(ba_session),response_control),
    S=save(#{self => binary:encode_hex(Pub),offset_ms => Ms,automatic => Auto,margin => Margin,revision => Revision,ready => Ready,
               observations => ba_observations:new(infinity),writer => Writer,requested => undefined,
               warming => true,analysis => undefined,calibration_until => undefined,
               playback_states => #{},active => [],started => [],failed => false,receiver => undefined,
               revision_playback => 0,report_revision => 0,settle_until => 0,trickle => undefined,timer => undefined}),
    [Pid ! response_time_ready || Pid <- [ba_session_scope:whereis(ba_audio_receiver)],is_pid(Pid)],
    {ok,calibration_reports(S)}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({setting,Setting,Writer},S) ->
    handle_cast({setting,Setting,Writer,maps:get(margin,S,100)},S);
handle_cast({setting,{Ms,Auto,Revision,Ready},Writer,Margin},S) ->
    Changed=Revision=/=maps:get(revision,S) orelse Ms=/=maps:get(offset_ms,S)
        orelse Auto=/=maps:get(automatic,S) orelse Writer=/=maps:get(writer,S)
        orelse Margin=/=maps:get(margin,S,100),
    Next=S#{offset_ms := Ms,automatic := Auto,margin => Margin,revision := Revision,ready := Ready,writer := Writer},
    Updated=case Changed of true -> Next#{requested := undefined};false -> Next end,
    %% Automatic is selected by writing its starting budget again, even if it
    %% was already selected. Re-evaluate from fresh observations every time.
    Reset=Auto andalso (not maps:get(automatic,S) orelse (Changed andalso Ms=:=default())),
    Armed=case Reset of
        true -> cancel_analysis(Updated#{warming := true,observations := ba_observations:new(infinity)});
        false -> Updated
    end,
    Collect=case Changed of true -> calibration_reports(Armed);false -> Armed end,
    Measured=case Changed andalso Auto andalso maps:get(active,Collect)=/=[] of
        true -> request_measure(report,Collect);
        false -> Collect
    end,
    {noreply,save(adjust(Measured))};
handle_cast({reported,Author,#{<<"count">> := N,<<"sum_ns">> := Sum,<<"revision">> := Rev}},S) ->
    {noreply,save(adjust(observe(Author,{N,Sum},Rev,S)))};
handle_cast(network_changed,S) ->
    Next=calibration_reports(S),
    {noreply,request_measure(discard,Next#{settle_until := now_utc()+?SETTLE_MS,
        calibration_until => now_ms()+?SETTLE_MS+?CALIBRATION_MS})};
handle_cast({activity,Pid,Known,Active,Failed},#{receiver := Receiver}=S) ->
    Next=case Receiver of
        {Pid,_} -> S;
        undefined -> S#{receiver := {Pid,monitor(process,Pid)}};
        {_,Ref} -> demonitor(Ref,[flush]),S#{receiver := {Pid,monitor(process,Pid)}}
    end,
    {noreply,save(local_playback(Known,Active,Failed,Next))};
handle_cast({remote_playback,Device,#{<<"playing">> := Playing,<<"failed">> := Failed,
        <<"revision">> := Revision}},#{playback_states := States}=S) ->
    case Revision > maps:get(revision,maps:get(Device,States,#{}),0) of
        true ->
            Next=S#{playback_states := States#{Device => #{playing => Playing,failed => Failed,revision => Revision}}},
            {noreply,save(Next)};
        false -> {noreply,S}
    end;
handle_cast({forget_playback,Device},#{playback_states := States}=S) when is_map_key(Device,States) ->
    {noreply,save(S#{playback_states := maps:remove(Device,States)})};
handle_cast(_,S) -> {noreply,S}.

handle_info({timeout,Timer,response_analysis},#{analysis := {Phase,Timer,Started}}=S) ->
    {noreply,save(finish_analysis(Phase,Started,S#{analysis := undefined}))};
handle_info({trickle,Ref},#{timer := {Ref,_},trickle := T}=S) ->
    {Action,Next}=ba_trickle:fire(T,now_ms()),
    Sent=case Action of send -> request_measure(report,S);quiet -> S end,
    {noreply,save(adjust(schedule(Sent#{trickle := Next})))};
handle_info({'DOWN',Ref,process,Pid,_},#{receiver := {Pid,Ref}}=S) ->
    {noreply,save(local_playback([],[],false,S#{receiver := undefined}))};
handle_info({timeout,Timer,measurement},#{measurement := {Request,Timer,_}}=S) ->
    _=gen_server:receive_response(Request,0),
    {noreply,maps:remove(measurement,S)};
handle_info(Message,#{measurement := {Request,Timer,Mode}}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> {noreply,S};
        Result ->
            erlang:cancel_timer(Timer),
            Next=maps:remove(measurement,S),
            case Mode of
                report -> {noreply,save(adjust(report(measurement(Result),Next)))};
                discard -> {noreply,Next}
            end
    end;
handle_info(_,S) -> {noreply,S}.

local_playback(Known,Active,Failed,#{active := Old,started := Previous,failed := OldFailed,
        self := Self,playback_states := States}=S) ->
    Started=(Active--Previous)=/=[],
    Playing=Active=/=[],
    Remembered=lists:usort(Active++[Id || Id <- Previous,lists:member(Id,Known)]),
    Next=S#{active := Active,started := Remembered,failed := Failed},
    Reported=case Started orelse Playing=/=(Old=/=[]) orelse Failed=/=OldFailed of
        true ->
            Revision=max(erlang:system_time(microsecond),maps:get(revision_playback,S)+1),
            ba_gossip:promise(<<"playback">>,#{<<"playing">> => Playing,<<"failed">> => Failed,<<"started">> => Started}),
            Next#{revision_playback := Revision,playback_states :=
                States#{Self => #{playing => Playing,failed => Failed,revision => Revision}}};
        false -> Next
    end,
    case {Old,Playing} of
        {[],true} -> start_reporting(Reported);
        {[_|_],false} -> stop(Reported);
        _ -> Reported
    end.

%% ---- Reporting (Trickle) -------------------------------------------------------
%% One timer per listening Device, from its first playback to its last.
start_reporting(S) -> schedule((calibration_reports(S))#{trickle := ba_trickle:new(?IMIN_MS,?IMAX_MS,1,now_ms())}).
calibration_reports(#{automatic := true}=S) ->
    maps:remove(last_sent,S#{calibration_until => now_ms()+?CALIBRATION_MS});
calibration_reports(S) -> S#{calibration_until => undefined}.
stop(#{timer := Timer}=S) ->
    cancel_report_timer(Timer),
    maps:remove(last_sent,S#{trickle := undefined,timer := undefined}).
schedule(#{trickle := undefined}=S) -> S;
schedule(#{trickle := T,timer := Old}=S) ->
    cancel_report_timer(Old),
    Ref=make_ref(),
    Timer=erlang:send_after(max(0,ba_trickle:due(T)-now_ms()),self(),{trickle,Ref}),
    S#{timer := {Ref,Timer}}.

cancel_report_timer(undefined) -> ok;
cancel_report_timer({_,Timer}) -> erlang:cancel_timer(Timer).

%% This Device's newest batch, kept locally. While the network settles the
%% batch is measured and discarded. During a bounded Automatic calibration
%% window all listeners share fresh measurements, including healthy ones, so
%% a capture-only writer can lower the budget. Afterwards only cries for a
%% higher setting are sent. Equal samples are rate-limited in both cases.
report(Measurement,S) ->
    case {Measurement,now_utc() < maps:get(settle_until,S)} of
        {{0,_},_} -> S;
        {_,true} -> S;
        {{Count,Sum},false} ->
            Rev=max(now_utc(),maps:get(report_revision,S)+1),
            Mean=Sum/Count,Now=now_ms(),
            {Target,Threshold}=target(Mean,maps:get(margin,S,100)),
            Help=case effective_offset(S) of
                Current when is_integer(Current) -> Target>Current+Threshold;
                _ -> true
            end,
            Calibrating=maps:get(automatic,S) andalso case maps:get(calibration_until,S,undefined) of
                Until when is_integer(Until) -> Now<Until;
                _ -> false
            end,
            Refresh=case Calibrating of true -> ?CALIBRATION_REFRESH_MS;false -> ?REPORT_REFRESH_MS end,
            Send=(Help orelse Calibrating) andalso case maps:get(last_sent,S,undefined) of
                undefined -> true;
                {Previous,At,_} -> abs(Mean-Previous)>=?REPORT_CHANGE_NS orelse Now-At>=Refresh
            end,
            Next=case Send of
                true ->
                    ba_gossip:observe(session,<<"response">>,#{<<"count">> => Count,<<"sum_ns">> => Sum}),
                    Sent=case maps:get(last_sent,S,undefined) of undefined -> 1;{_,_,N0} -> N0+1 end,
                    S#{last_sent => {Mean,Now,Sent}};
                false -> S
            end,
            observe(maps:get(self,S),{Count,Sum},Rev,Next#{report_revision := Rev})
    end.

%% Independent listeners must report even when another listener saw a
%% similar delay. Keep just the newest batch per listener.
observe(Author,Value,Rev,#{observations := Old}=S) ->
    New=ba_observations:put(Author,Value,Rev,Rev,Old),
    Now=now_utc(),
    Next=case maps:get(analysis,S) of
        undefined -> S;
        _ ->
            case ba_observations:slowest(Old,Now-?FRESH_MS) of
                undefined -> cancel_analysis(S);
                _ -> S
            end
    end,
    Next#{observations := ba_observations:prune(New,?HALF_LIFE_MS,Now,?PRUNE_BELOW)}.

measured(#{observations := O}) -> ba_observations:aggregate(O,?HALF_LIFE_MS,now_utc());
measured(_) -> #{count => 0,sum => 0,mean => undefined}.

%% ---- Automatic adjustment ------------------------------------------------------
adjust(#{writer := true,automatic := true,ready := true}=S) ->
    case estimate(S) of
        undefined -> cancel_analysis(S);
        {Target,Threshold,_} -> adjust(Target,Threshold,S)
    end;
adjust(S) -> cancel_analysis(S).

adjust(Target,Threshold,S) ->
    Current=effective_offset(S),
    case {Target>Current+Threshold,Target<Current-Threshold,maps:get(analysis,S)} of
        {true,_,{{up,Previous},Timer,Started}} when Target>Previous+Threshold ->
            raise(Threshold,S#{analysis := {{up,Target},Timer,Started}});
        {_,_,{{up,_},_,_}} -> S;
        {true,_,_} -> start_analysis({up,Target},?SETTLE_UP_MS,raise(Threshold,S));
        {_,_,{warmup,_,_}} -> S;
        {_,_,undefined} when map_get(warming,S) -> start_analysis(warmup,?SETTLE_UP_MS,S);
        {_,true,undefined} -> start_analysis(down,?SETTLE_DOWN_MS,S);
        {_,true,{down,_,_}} -> S;
        _ -> cancel_analysis(S)
    end.

%% An emergency increase is immediate. Further increases during the window
%% can raise it again without postponing the decision.
raise(Threshold,S) ->
    request(min(?MAX_MS,effective_offset(S)+2*Threshold),S).

start_analysis(Phase,Delay,S) ->
    Next=cancel_analysis(S),
    Timer=erlang:start_timer(Delay,self(),response_analysis),
    Next#{analysis := {Phase,Timer,now_utc()}}.

cancel_analysis(#{analysis := undefined}=S) -> S;
cancel_analysis(#{analysis := {_,Timer,_}}=S) ->
    _=erlang:cancel_timer(Timer),
    S#{analysis := undefined}.

finish_analysis(Phase,Started,#{writer := true,automatic := true,ready := true}=S) ->
    Current=effective_offset(S),
    case estimate(S) of
        {Target,Threshold,Latest} when Latest>Started ->
            Next=S#{warming := false},
            case is_tuple(Phase) orelse Target<Current-Threshold of
                true -> request(Target,Next);
                false -> Next
            end;
        _ -> S
    end;
finish_analysis(_,_,S) -> S.

estimate(#{observations := Observations}=S) ->
    case ba_observations:slowest(Observations,now_utc()-?FRESH_MS) of
        undefined -> undefined;
        {Mean,Latest} -> {Target,Threshold}=target(Mean,maps:get(margin,S,100)),{Target,Threshold,Latest}
    end.

%% The Response time a mean delay (ns) needs, and the change worth making.
%% Percent scales the safety margin; each mode has its own lowest setting.
target(Mean,Percent) ->
    Delay=Mean/1000000,
    Margin=300*math:log(1+Delay/200)*Percent/100,
    {min(?MAX_MS,max(floor_ms(Percent),round(Delay+Margin))),max(25,round(Margin/4))}.

%% Fast may go down to 50 ms and Safe not below 200 ms; plain Automatic keeps 400 ms.
floor_ms(50) -> 50;
floor_ms(200) -> 200;
floor_ms(_) -> ?MIN_AUTOMATIC_MS.

effective_offset(#{requested := undefined,offset_ms := Offset}) -> Offset;
effective_offset(#{requested := Offset}) -> Offset.

request(Ms,S) ->
    case Ms=:=effective_offset(S) of
        true -> S;
        false ->
            adjust_response_time(Ms,maps:get(revision,S)),
            S#{requested := Ms}
    end.

%% Reading the engine drains each speaker's current window exactly once.
request_measure(discard,#{measurement := {Request,Timer,_}}=S) ->
    S#{measurement := {Request,Timer,discard}};
request_measure(_,#{measurement := _}=S) -> S;
request_measure(Mode,S) ->
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> S;
        Engine ->
            Request=ba_audio_engine:send_command(Engine,#{op => response}),
            S#{measurement => {Request,erlang:start_timer(500,self(),measurement),Mode}}
    end.
measurement({reply,{ok,#{speakers := Speakers}}}) ->
    lists:foldl(fun
        (#{count := N,sum_ns := Ns},{Count,Sum}) -> {Count+N,Sum+Ns};
        (_,Totals) -> Totals
    end,{0,0},Speakers);
measurement(_) -> {0,0}.

now_ms() -> erlang:monotonic_time(millisecond).
%% Observations carry Session time (UTC) so their ages agree across Devices.
now_utc() -> erlang:system_time(millisecond).
save(S) ->
    Keys=[offset_ms,automatic,margin,revision,ready,playback_states],
    Previous=maps:with(Keys,snapshot()),
    ets:insert(ba_session_scope:table(?MODULE),{state,maps:with([observations|Keys],S)}),
    [ba_published_state:notify(ba_clock_view) || Previous=/=maps:with(Keys,S)],S.
snapshot() ->
    try ets:lookup(ba_session_scope:table(?MODULE),state) of [{state,D}] -> D;_ -> #{}
    catch error:badarg -> #{} end.
