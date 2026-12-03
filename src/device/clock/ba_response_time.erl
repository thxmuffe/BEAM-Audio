%% The Session's Response time: the delay between capture and playback that
%% every speaker in the Session uses.
%%
%% The setting is a Session record (`response_setting`, like the Session
%% name) that grant holders write, also on member requests (PLAN 4d).
%%
%% The measurement follows the one gossip pattern (PLAN 4b). Each playing
%% Device observes the delay its packets needed and reports its newest batch
%% as an observation; ba_observations keeps each Device's newest one and
%% weighs it by age (half-life ?HALF_LIFE_MS). Reports are timed by Trickle
%% (ba_trickle): often after playback starts, then sparser, at most ?IMAX_MS
%% apart, and skipped when ?K other Devices already reported about the same
%% delay. Devices publishing any input request 2.5 times the weighted mean as
%% the setting, when it changes, while audio plays and after at least
%% ?MIN_REPORTS reports. A network switch is not a reason to change it:
%% timings measured around one are discarded.
-module(ba_response_time).
-behaviour(gen_server).
-export([start_link/0,default/0,valid/1,valid_selection/1,current/0,view/0,playback_states/0,set/1,setting/1,activity/4,remote_playback/2,forget_playback/1,reported/2,network_changed/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(MAX_MS,5000).
-define(IMIN_MS,250).
-define(IMAX_MS,3000).
-define(K,2).
-define(HALF_LIFE_MS,20000).
-define(PRUNE_BELOW,0.01).
-define(AUTHORS,16).
-define(MIN_REPORTS,2).
-define(RAISE,1.1).
-define(LOWER,0.75).
%% Another report is about the same delay when within this share or 2 ms.
-define(SAME_SHARE,0.1).
%% How long timings stay out after this Device's network changes or its audio
%% reconnects; late packets from the switch would otherwise raise the setting.
-define(SETTLE_MS,10000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

default() -> 150.
valid(Ms) when is_integer(Ms),Ms>=0,Ms=<?MAX_MS -> ok;
valid(_) -> {error,invalid_response_time}.
valid_selection(<<"automatic">>) -> ok;
valid_selection(Ms) -> valid(Ms).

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
    #{offset_ms => maps:get(offset_ms,D,null),automatic => maps:get(automatic,D,true),
      revision => maps:get(revision,D,null),ready => maps:get(ready,D,false),
      measured_ms => case Mean of undefined -> null;_ -> round(Mean/1000000) end,
      measurement_count => round(Count),measurement_sum_ns => round(Sum)}.
playback_states() ->
    maps:map(fun(_,#{playing := Playing,failed := Failed}) -> #{playing => Playing,failed => Failed} end,
        maps:get(playback_states,snapshot(),#{})).
set(Ms) -> ba_session_records:set_response_time(Ms).

%% From membership: the setting changed.
setting(Setting) -> cast({setting,Setting}).
%% From gossip: another Device's observed delay.
reported(Author,Body) -> cast({reported,Author,Body}).
activity(Known,Playing,Failed,Published) -> cast({activity,self(),Known,Playing,Failed,Published}).
remote_playback(Device,Body) -> cast({remote_playback,Device,Body}).
forget_playback(Device) -> cast({forget_playback,Device}).
%% From the audio route: this Device's network changed, or its audio reconnected.
network_changed() -> cast(network_changed).
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    ba_session_scope:new_table(?MODULE,[named_table,protected,{read_concurrency,true}]),
    {Pub,_}=ba_authentication:identity(),
    %% Membership starts first and may have published the setting already.
    {Ms,Auto,Revision,Ready}=ba_session_records:response_setting(),
    S=save(#{self => binary:encode_hex(Pub),offset_ms => Ms,automatic => Auto,revision => Revision,ready => Ready,
               observations => ba_observations:new(?AUTHORS),reports => 0,reported => undefined,requested => undefined,
               playback_states => #{},active => [],started => [],failed => false,receiver => undefined,
               revision_playback => 0,report_revision => 0,published => [],settle_until => 0,trickle => undefined,timer => undefined}),
    [Pid ! response_time_ready || Pid <- [ba_session_scope:whereis(ba_audio_receiver)],is_pid(Pid)],
    {ok,S}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({setting,{Ms,Auto,Revision,Ready}},S) ->
    {noreply,save(adjust(S#{offset_ms := Ms,automatic := Auto,revision := Revision,ready := Ready,requested := undefined}))};
handle_cast({reported,Author,#{<<"count">> := N,<<"sum_ns">> := Sum,<<"revision">> := Rev}},S) ->
    {noreply,save(adjust(consistent(N,Sum,observe(Author,{N,Sum},Rev,S))))};
handle_cast(network_changed,S) ->
    _ = measure(),
    {noreply,S#{settle_until := now_utc()+?SETTLE_MS}};
handle_cast({activity,Pid,Known,Active,Failed,Published},#{receiver := Receiver}=S) ->
    Next=case Receiver of
        {Pid,_} -> S;
        undefined -> S#{receiver := {Pid,monitor(process,Pid)}};
        {_,Ref} -> demonitor(Ref,[flush]),S#{receiver := {Pid,monitor(process,Pid)}}
    end,
    {noreply,save(adjust(local_playback(Known,Active,Failed,Next#{published := Published})))};
handle_cast({remote_playback,Device,#{<<"playing">> := Playing,<<"failed">> := Failed,
        <<"started">> := Started,<<"revision">> := Revision}},#{playback_states := States}=S) ->
    case Revision > maps:get(revision,maps:get(Device,States,#{}),0) of
        true ->
            Next=S#{playback_states := States#{Device => #{playing => Playing,failed => Failed,revision => Revision}}},
            {noreply,save(adjust(case Started of true -> restart(Next);false -> Next end))};
        false -> {noreply,S}
    end;
handle_cast({forget_playback,Device},#{playback_states := States}=S) when is_map_key(Device,States) ->
    {noreply,save(S#{playback_states := maps:remove(Device,States)})};
handle_cast(_,S) -> {noreply,S}.

handle_info({trickle,Ref},#{timer := Ref,trickle := T}=S) ->
    {Action,Next}=ba_trickle:fire(T,now_ms()),
    Sent=case Action of send -> report(S);quiet -> S end,
    {noreply,save(adjust(schedule(Sent#{trickle := Next})))};
handle_info({'DOWN',Ref,process,Pid,_},#{receiver := {Pid,Ref}}=S) ->
    {noreply,save(local_playback([],[],false,S#{receiver := undefined,published := []}))};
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
            case Playing=/=(Old=/=[]) of
                true -> ba_audio_observer:request_levels();
                false -> ok
            end,
            Next#{revision_playback := Revision,playback_states :=
                States#{Self => #{playing => Playing,failed => Failed,revision => Revision}}};
        false -> Next
    end,
    case {Started,Playing} of
        {true,_} -> restart(Reported);
        {_,false} -> stop(Reported);
        _ -> Reported
    end.

%% ---- Reporting (Trickle) -------------------------------------------------------
%% A new playback starts reporting from Imin; a stopped one stops it.
restart(#{active := []}=S) -> S;
restart(#{trickle := undefined}=S) -> schedule(S#{trickle := ba_trickle:new(?IMIN_MS,?IMAX_MS,?K,now_ms())});
restart(#{trickle := T}=S) -> schedule(S#{trickle := ba_trickle:reset(T,now_ms())}).
stop(#{timer := Timer}=S) ->
    case Timer of undefined -> ok;_ -> erlang:cancel_timer(Timer) end,
    S#{trickle := undefined,timer := undefined}.
schedule(#{trickle := undefined}=S) -> S;
schedule(#{trickle := T,timer := Old}=S) ->
    case Old of undefined -> ok;_ -> erlang:cancel_timer(Old) end,
    Ref=make_ref(),
    erlang:send_after(max(0,ba_trickle:due(T)-now_ms()),self(),{trickle,Ref}),
    S#{timer := Ref}.

%% This Device's newest batch, as an observation for the Session. While the
%% network settles the batch is measured and discarded.
report(S) ->
    case {measure(),now_utc() < maps:get(settle_until,S)} of
        {{0,_},_} -> S;
        {_,true} -> S;
        {{Count,Sum},false} ->
            Rev=max(now_utc(),maps:get(report_revision,S)+1),
            ba_gossip:observe(session,<<"response">>,#{<<"count">> => Count,<<"sum_ns">> => Sum}),
            observe(maps:get(self,S),{Count,Sum},Rev,S#{report_revision := Rev,reported := Sum/Count})
    end.

%% Another Device reported about the delay this one last reported: this
%% Device's next report would add nothing (Trickle's consistent message).
consistent(N,Sum,#{reported := Mine,trickle := T}=S) when is_number(Mine),T=/=undefined ->
    case abs(Sum/N-Mine) =< max(2000000,?SAME_SHARE*Mine) of
        true -> S#{trickle := ba_trickle:heard(T)};
        false -> S
    end;
consistent(_,_,S) -> S.

%% Batches measured while this Device's network settles include the switch.
observe(Author,Value,Rev,S) ->
    case Rev < maps:get(settle_until,S) of
        true -> S;
        false ->
            Old=maps:get(observations,S),
            case ba_observations:put(Author,Value,Rev,Rev,Old) of
                Old -> S;  % already known: the same report by another route
                New -> S#{observations := ba_observations:prune(New,?HALF_LIFE_MS,now_utc(),?PRUNE_BELOW),
                          reports := maps:get(reports,S)+1}
            end
    end.

measured(#{observations := O}) -> ba_observations:aggregate(O,?HALF_LIFE_MS,now_utc());
measured(_) -> #{count => 0,sum => 0,mean => undefined}.

%% ---- Automatic adjustment ------------------------------------------------------
%% Checked whenever something it depends on changes; each new value is asked
%% for once. Every change moves every speaker, and one beyond 20 ms is a
%% re-position, an audible jump (owner 2026-11-29: a jump each time the
%% measurement wandered between 424 and 467 ms; none at a fixed 2 s). So the
%% setting follows the measurement only outside a band: up as soon as it
%% needs more than ?RAISE times the current value, down only when ?LOWER
%% times would do.
adjust(#{published := []}=S) -> S;
adjust(#{ready := false}=S) -> S;
adjust(#{automatic := false}=S) -> S;
adjust(#{reports := N}=S) when N < ?MIN_REPORTS -> S;
adjust(S) ->
    case {playing(S),measured(S)} of
        {true,#{mean := Mean}} when is_number(Mean) ->
            Ms=min(?MAX_MS,round(Mean*5/2000000)),Current=maps:get(offset_ms,S),
            Outside=Ms>Current*?RAISE orelse Ms<Current*?LOWER,
            case Outside andalso Ms=/=maps:get(requested,S) of
                false -> S;
                true -> ba_session_records:adjust_response_time(Ms),S#{requested := Ms}
            end;
        _ -> S
    end.

%% Audio is streaming: some Device in the Session is playing it.
playing(#{playback_states := States}) -> lists:any(fun(#{playing := P}) -> P end,maps:values(States)).

%% Reading the engine drains each speaker's current window exactly once.
measure() ->
    case ba_session_scope:whereis(ba_audio_engine) of
        undefined -> {0,0};
        Engine ->
            try ba_audio_engine:command(Engine,#{op => response},500) of
                {ok,#{speakers := Speakers}} ->
                    lists:foldl(fun
                        (#{count := N,sum_ns := Ns},{Count,Sum}) -> {Count+N,Sum+Ns};
                        (_,Totals) -> Totals
                    end,{0,0},Speakers);
                _ -> {0,0}
            catch exit:_ -> {0,0} end
    end.

now_ms() -> erlang:monotonic_time(millisecond).
%% Observations carry Session time (UTC) so their ages agree across Devices.
now_utc() -> erlang:system_time(millisecond).
save(S) -> ets:insert(ba_session_scope:table(?MODULE),{state,maps:with([offset_ms,automatic,revision,ready,observations,playback_states],S)}),S.
snapshot() ->
    try ets:lookup(ba_session_scope:table(?MODULE),state) of [{state,D}] -> D;_ -> #{}
    catch error:badarg -> #{} end.
