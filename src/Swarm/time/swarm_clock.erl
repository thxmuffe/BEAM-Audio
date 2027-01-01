%% Session time is UTC. Every Device reads UTC for itself: from SNTP at start,
%% every five minutes (owner 2026-12-01), after a resume or network change and
%% within a second of waking (Erlang's clock stops while the computer sleeps),
%% or from its own system clock when no time server answers. Playback between
%% Devices no longer depends on it: each listener measures its sender's clock
%% directly (PLAN "Playback clock"), so UTC only needs to be roughly right.
%%
%% The mapping from Erlang monotonic time to UTC is published in an ETS table
%% for readers. Small corrections slew it (no audible step); a large one, such
%% as the first answer from the time server, steps it.
-module(swarm_clock).
-behaviour(gen_server).
-export([start_link/0,id/0,session_time/1,session_times/1,status/0,resync/1,network_changed/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
-define(TIMELINE,<<"utc">>).
-define(STEP_NS,50000000).
-define(QUERY_TIMEOUT_MS,2000).
%% This many failed readings in a row, 15 minutes by default, is worth telling.
-define(FAILURES,3).
-define(BURST,4).
-define(WAKE_CHECK_MS,1000).
%% As ba_audio_engine's step: more than this is sleep or a clock set by hand.
-define(WAKE_NS,250000000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% Every Device runs the same timeline: UTC.
id() -> ?TIMELINE.

%% Session time (UTC nanoseconds) at an Erlang monotonic time.
session_time(Monotonic) ->
    case snapshot() of
        #{mapping := M} -> {ok,swarm_clock_mapping:from_monotonic(M,Monotonic)};
        _ -> {error,clock_unavailable}
    end.

%% Session times for Erlang monotonic times, on this clock's timeline.
session_times(Times) ->
    case snapshot() of
        #{mapping := M} -> {ok,#{clock => ?TIMELINE,times => [swarm_clock_mapping:from_monotonic(M,T) || T <- Times]}};
        _ -> {error,clock_unavailable}
    end.

%% For the Session graph: the published copy only, in wire form; nothing is asked.
published() ->
    D=snapshot(),
    Base=#{<<"synchronized">> => maps:is_key(mapping,D),<<"ntp_readings">> => maps:get(ntp_readings,D,0)},
    case maps:get(last_error,D,null) of
        null -> Base;
        E when is_atom(E) -> Base#{<<"error">> => atom_to_binary(E)};
        E when is_tuple(E),tuple_size(E)>0,is_atom(element(1,E)) -> Base#{<<"error">> => atom_to_binary(element(1,E))};
        _ -> Base#{<<"error">> => <<"failed">>}
    end.
status() ->
    case snapshot() of
        #{mapping := M,synced_at := At}=D ->
            Now=mono(),
            (maps:with([source,reference,round_trip_ns,uncertainty_ns,change_ns,last_error,corrections,steps,ntp_readings],D))#{
                state => synchronized,timeline => ?TIMELINE,last_sync => At,age_ns => Now-At,
                utc_time_ns => swarm_clock_mapping:from_monotonic(M,Now),
                remaining_correction_ns => swarm_clock_mapping:remaining(M,Now)};
        _ -> #{state => acquiring}
    end.

%% After a resume or a network change: read UTC again now.
resync(Reason) when Reason=:=resume;Reason=:=network_changed;Reason=:=explicit ->
    gen_server:cast(swarm_session_scope:ref(?MODULE),resync).
%% This Device's network path changed: every Session's clock reads again.
network_changed() -> [gen_server:cast(P,resync) || P <- swarm_session_scope:all(?MODULE)],ok.

init([]) ->
    swarm_published_state:open(swarm_clock_graph_state),
    swarm_session_scope:new_table(?MODULE,[named_table,protected,{read_concurrency,true}]),
    Reference=case swarm_settings:app(clock_reference,{ntp,"ntp.metas.ch"}) of {ntp,H} -> {ntp,H,123};R -> R end,
    Interval=swarm_settings:app(clock_interval_ms,300000),
    PPM=swarm_settings:app(clock_slew_ppm,500),
    true=valid_reference(Reference),
    true=is_integer(Interval) andalso Interval>=100 andalso Interval=<600000,
    true=is_integer(PPM) andalso PPM>0 andalso PPM<1000000,
    %% Usable at once from the system clock; the time server refines it.
    S=#{reference => Reference,interval => Interval,ppm => PPM,query => undefined,timer => undefined,blocked => false,
        os_offset => os_offset(),
        clock => #{reference => reference_name(Reference),last_error => null,corrections => 0,steps => 0,ntp_readings => 0}},
    self() ! read,
    erlang:send_after(?WAKE_CHECK_MS,self(),wake_check),
    {ok,wake_audio(apply_reading(system,measure(system),S))}.

handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% The monotonic clock may have paused (suspend) or the network changed:
%% re-read the system clock now, then ask the time server.
handle_cast(resync,S) -> {noreply,reread(S)};
handle_cast(_,S) -> {noreply,S}.

reread(S) -> start_query(wake_audio(apply_reading(system,measure(system),cancel_timer(S)))).

%% Whoever waits for the clock subscribes to clock_ready (the stream host).
wake_audio(S) -> swarm_published_state:notify(clock_ready),S.

handle_info(read,S) -> {noreply,start_query(S)};
%% Both clocks run alike while awake; asleep, only the wall clock does. A query
%% begun before the sleep would bring the old time back: ask again.
handle_info(wake_check,#{os_offset := Before}=S) ->
    erlang:send_after(?WAKE_CHECK_MS,self(),wake_check),
    Now=os_offset(),
    case abs(Now-Before)>?WAKE_NS of
        true ->
            logger:notice("Computer slept or its clock was set (~b ms): reading the time again",[(Now-Before) div 1000000]),
            {noreply,reread(cancel_query(S#{os_offset := Now}))};
        false -> {noreply,S#{os_offset := Now}}
    end;
handle_info({timeout,Ref,read},#{timer := Ref}=S) ->
    {noreply,start_query(S#{timer := undefined})};
handle_info({reading,Pid,Result},#{query := {Pid,Ref}}=S) ->
    demonitor(Ref,[flush]),
    Next=case Result of
        {ok,_} -> apply_reading(ntp,Result,S);
        {error,{kiss_of_death,_}} -> failed(kiss_of_death,S#{blocked := true});
        {error,Reason} -> failed(Reason,S)
    end,
    {noreply,schedule(Next#{query := undefined})};
handle_info({'DOWN',Ref,process,_,_},#{query := {_,Ref}}=S) ->
    {noreply,schedule(failed(query_failed,S#{query := undefined}))};
handle_info(_,S) -> {noreply,S}.

terminate(_,#{query := {Pid,_}}) -> exit(Pid,kill),ok;
terminate(_,_) -> ok.

start_query(#{query := undefined,blocked := false,reference := {ntp,_,_}=R}=S) ->
    Owner=self(),
    {Pid,Ref}=swarm_session_scope:spawn_monitor(fun() ->
        Owner ! {reading,self(),try measure(R) catch _:_ -> {error,query_failed} end} end),
    S#{query := {Pid,Ref}};
start_query(S) -> S.

schedule(#{blocked := false,interval := I}=S) ->
    S#{timer := erlang:start_timer(I,self(),read)};
schedule(S) -> S.

cancel_query(#{query := {Pid,Ref}}=S) -> demonitor(Ref,[flush]),exit(Pid,kill),S#{query := undefined};
cancel_query(S) -> S.

cancel_timer(#{timer := undefined}=S) -> S;
cancel_timer(#{timer := Ref}=S) ->
    _=erlang:cancel_timer(Ref),
    S#{timer := undefined}.

apply_reading(Source,{ok,#{offset_ns := Offset,sampled_at := At}=R},#{clock := D,ppm := PPM}=S) ->
    {Mapping,Kind}=case maps:get(mapping,D,undefined) of
        undefined -> {swarm_clock_mapping:new(At,Offset),step};
        M ->
            case abs(Offset-swarm_clock_mapping:offset(M,At)) of
                E when E>?STEP_NS -> {swarm_clock_mapping:new(At,Offset),step};
                _ -> {swarm_clock_mapping:correct(M,At,Offset,PPM),slew}
            end
    end,
    Before=case maps:get(mapping,D,undefined) of undefined -> Offset;Old -> swarm_clock_mapping:offset(Old,At) end,
    Reason=case {maps:is_key(mapping,D),Kind} of {false,_} -> <<"initial_clock_mapping">>;{_,step} -> <<"clock_step">>;_ -> <<"clock_slew">> end,
    swarm_trace:emit(Reason,#{stage => <<"clock">>,value => Offset-Before}),
    Count=case Kind of step -> steps;slew -> corrections end,
    Readings=maps:get(ntp_readings,D)+case Source of ntp -> 1;system -> 0 end,
    reading_saved(save(S#{clock := D#{mapping => Mapping,synced_at => At,source => Source,last_error := null,
        round_trip_ns => maps:get(round_trip_ns,R,0),uncertainty_ns => maps:get(uncertainty_ns,R,null),
        change_ns => Offset-Before,
        Count := maps:get(Count,D)+1,ntp_readings := Readings},
        failures => case Source of ntp -> 0;system -> maps:get(failures,S,0) end})).
%% Subscribers receive one notification per successful reading, even if
%% the mapping itself did not change.
reading_saved(#{interval := Interval}=S) ->
    swarm_published_state:notify(clock_synced,Interval),
    S.
%% The mapping keeps running on the monotonic clock; only the error is shown.
failed(Reason,#{clock := D}=S) ->
    Failures=maps:get(failures,S,0)+1,
    %% Said once; a time server that refuses us is not asked again.
    [swarm_chat:notice(clock,swarm_authentication:device_id(),
        <<"cannot reach a time server, so its timing may drift from the others.">>,error)
     || Failures=:=?FAILURES orelse Reason=:=kiss_of_death],
    save(S#{failures => Failures,clock := D#{last_error := Reason}}).

measure(system) ->
    %% The OS clock itself: Erlang's system time follows it only now and then.
    A=mono(),UTC=os:system_time(nanosecond),B=mono(),
    {ok,#{offset_ns => UTC-(A+B) div 2,sampled_at => B,round_trip_ns => B-A}};
%% A short burst; the reading with the shortest round trip has the least
%% path asymmetry (measured: slow replies are off by up to ~8 ms).
measure({ntp,Host,Port}) ->
    Replies=[R || _ <- lists:seq(1,?BURST),{ok,_}=R <- [begin timer:sleep(100),swarm_sntp:query(Host,Port,?QUERY_TIMEOUT_MS) end]],
    case lists:sort(fun({ok,A},{ok,B}) -> maps:get(round_trip_ns,A)=<maps:get(round_trip_ns,B) end,Replies) of
        [Best|_] -> Best;
        [] -> swarm_sntp:query(Host,Port,?QUERY_TIMEOUT_MS)
    end.

save(#{clock := D}=S) ->
    Previous=maps:is_key(mapping,snapshot()),
    ets:insert(swarm_session_scope:table(?MODULE),{clock,D}),
    swarm_published_state:publish(swarm_clock_graph_state,#{clock => published()}),
    [swarm_published_state:notify(swarm_clock_view) || Previous=/=maps:is_key(mapping,D)],S.
snapshot() ->
    try ets:lookup(swarm_session_scope:table(?MODULE),clock) of [{clock,D}] -> D;_ -> #{}
    catch error:badarg -> #{} end.

valid_reference(system) -> true;
valid_reference({ntp,H,P}) -> valid_host(H) andalso is_integer(P) andalso P>0 andalso P<65536;
valid_reference(_) -> false.
valid_host(H) -> is_list(H) andalso H=/=[] andalso length(H)=<253 andalso lists:all(fun(C) -> is_integer(C) andalso C>0 andalso C<128 end,H).
reference_name(system) -> <<"system">>;
reference_name({ntp,H,_}) -> list_to_binary(H).
mono() -> erlang:monotonic_time(nanosecond).
os_offset() -> {ok,#{offset_ns := Offset}}=measure(system),Offset.
