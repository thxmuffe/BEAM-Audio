%% Bounded observation only: never starts audio, changes consent or retimes PCM.
%% Separate from the automation Worker so manually controlled/CLI Devices expose
%% exactly the same diagnostic projection. Remote ingress reads the Handler cache.
%% Meters stay local: other Devices see them only in collected graph reports.
-module(ba_audio_observer).
-behaviour(gen_server).
-export([start_link/0,level_history/2,trouble/1,flag/1,problem/0]).
-export([gossip_topic/1,gossip_event/1]).
-ifdef(TEST).
-export([keep/3,closer_look/2]).
-endif.
-define(ROW_MS,9750). %% readings come every 250 ms: the fortieth closes a row
%% While all is well, levels stay out of the history: the last minute is held
%% aside. Something wrong writes it in and records for a while.
-define(HELD_ROWS,6).
-define(CLOSER_MS,300000).
-define(FLAG_MS,60000). %% at most one flag to a neighbour in this time
-export([init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% This Device saw a fault of its own.
trouble(Kind) -> gen_server:cast(swarm_session_scope:ref(?MODULE),{trouble,Kind}).
problem() -> gen_server:call(swarm_session_scope:ref(?MODULE),problem,500).
%% What came from this neighbour failed: look closer here, and ask it to.
flag(Peer) -> gen_server:cast(swarm_session_scope:ref(?MODULE),swarm_sticky_labels:attach(needs_attention,Peer)).

%% A neighbour's flag (swarm_gossip_owners): a request to look closer, which lapses.
gossip_topic(<<"closer">>) -> {closer,addressed,60000,fun(V) when map_size(V)=:=0 -> ok end};
gossip_topic(_) -> undefined.
gossip_event({delivered,#{author := A,topic := <<"closer">>}}) ->
    case swarm_session:current() of
        {ok,#{neighbours := Neighbours}} -> [trouble(flag) || lists:member(A,Neighbours)],ok;
        _ -> ok
    end;
gossip_event(_) -> ok.

level_history(From,To) ->
    try gen_server:call(swarm_session_scope:ref(?MODULE),{level_history,From,To},1000)
    catch exit:_ -> {error,unavailable} end.

init([]) ->
    process_flag(trap_exit,true),
    Owner=swarm_session_scope:whereis(ba_session_device_handler), monitor(process,Owner),self() ! sample,{ok,#{owner => Owner,history => ba_level_history:new(swarm_settings:app(level_history_hours,undefined)),load => #{},sync_seen => {none,none}}}.
handle_call(problem,_,S) ->
    {reply,problem(now_ms(),S),S};
handle_call({level_history,From,To},_,#{history := H}=S) ->
    {reply,{ok,ba_level_history:page(H,From,To)},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({refresh_published_state,ba_audio_handler_state},S) ->
    {noreply,read_levels(S)};
handle_cast({trouble,Kind},S) -> {noreply,closer_look(Kind,now_ms(),S)};
handle_cast({needs_attention,Peer},S) ->
    Now=now_ms(),Sent=maps:get(flagged,S,#{}),
    Recent=maps:filter(fun(_,At) -> Now-At<?FLAG_MS end,Sent),
    Flagged=case is_binary(Peer) andalso not is_map_key(Peer,Recent) of
        true -> swarm_gossip:direct(Peer,<<"closer">>,#{}),Recent#{Peer => Now};
        false -> Recent
    end,
    {noreply,closer_look(starved,Now,S#{flagged => Flagged})};
handle_cast(_,S) -> {noreply,S}.
handle_info(sample,#{owner := Owner}=S) ->
    erlang:send_after(250,self(),sample),
    Current=read_levels(clock_sync(S)),
    View=ba_stream_host:published_snapshot(),
    Diagnostics=maps:get(diagnostic_snapshot,Current,{#{},#{},undefined}),
    Owner ! {audio_observation,self(),View#{levels => levels(Current)},Diagnostics},
    {noreply,read_diagnostics(Current)};
handle_info({'DOWN',_,process,Owner,_},#{owner := Owner}=S) -> {stop,normal,S};
handle_info({'DOWN',Ref,process,_,Result},#{diagnostic_request := {_,Ref}}=S) ->
    Next=maps:remove(diagnostic_request,S),
    case Result of
        {diagnostics,Diagnostics,Trace,At} -> {noreply,Next#{diagnostic_snapshot => {Diagnostics,Trace,At}}};
        _ -> {noreply,Next}
    end;
handle_info({timeout,Timer,levels},#{level_request := {Request,Timer,_}}=S) ->
    _=gen_server:receive_response(Request,0),
    {noreply,maps:remove(level_request,S)};
handle_info({timeout,_,levels},S) -> {noreply,S};
handle_info(Message,#{level_request := {Request,Timer,Engine}}=S) ->
    case gen_server:check_response(Message,Request) of
        no_reply -> {noreply,S};
        {reply,{ok,Reply}} when is_map(Reply) ->
            Next=finish_levels(Timer,S),
            %% The machine's load comes with the levels but is only for the history.
            Levels=maps:remove(machine,Reply),
            case swarm_session_scope:whereis(ba_audio_engine) of
                Engine ->
                    {Load,Counters}=ba_machine_load:row(maps:get(machine,Reply,undefined),maps:get(load,Next,#{})),
                    {Sync,Seen}=sync(maps:get(sync_seen,Next,{none,none})),
                    Timing=(ba_response_time:own_timing())#{queues => queues(),machine => Load,sync => Sync},
                    {noreply,record(Levels,Timing,Next#{load => Counters,sync_seen => Seen,level_snapshot => {Engine,Levels,now_ms()}})};
                _ -> {noreply,maps:remove(level_snapshot,Next)}
            end;
        _ -> {noreply,finish_levels(Timer,S)}
    end;
handle_info(_,S) -> {noreply,S}.

%% One row every ten seconds, holding the worst of the readings in it.
record(Levels,Timing,State) ->
    Now=now_ms(),
    S=case State of
        #{closer_until := End,problems := Details} when End>Now ->
            Peak=lists:max([0|maps:values(maps:get(queues,Timing,#{}))]),
            Values=case Timing of
                #{delay_ms := D} when is_integer(D),D>=0 -> #{<<"delay_ms">> => D,<<"queue">> => Peak};
                _ -> #{<<"queue">> => Peak}
            end,
            State#{problems := ba_level_history:worst(Details,Values)};
        _ -> State
    end,
    {Since,Kept}=case S of
        #{pending := {From,Old}} -> {From,ba_level_history:worst(Old,{Levels,Timing})};
        _ -> {Now,{Levels,Timing}}
    end,
    case Now-Since>=?ROW_MS of
        true ->
            {RowLevels,RowTiming}=Kept,
            keep({erlang:system_time(millisecond),RowLevels,RowTiming},Now,maps:remove(pending,S));
        false -> S#{pending => {Since,Kept}}
    end.

%% A finished row: into the history during a closer look, else held for a minute.
keep({At,Levels,Timing},Now,#{history := History}=S) ->
    case Now<maps:get(closer_until,S,Now) of
        true -> S#{history := ba_level_history:append(History,At,Levels,Timing)};
        false -> S#{held => lists:sublist([{At,Levels,Timing}|maps:get(held,S,[])],?HELD_ROWS)}
    end.

%% Write what was held, oldest first, and keep recording for a while.
problem(Now,#{closer_until := End,problems := Details}) when End>Now -> {<<"closer">>,Details};
problem(_,_) -> {<<"ok">>,#{}}.

-ifdef(TEST).
closer_look(Now,S) -> closer_look(playback,Now,S).
-endif.
closer_look(Kind,Now,#{history := History}=S) ->
    At=erlang:system_time(millisecond),
    Old=case problem(Now,S) of
        {<<"closer">>,D} -> D;
        _ -> #{<<"first_ms">> => At}
    end,
    Details=maps:update_with(atom_to_binary(Kind),fun(N) -> N+1 end,1,Old),
    Written=lists:foldr(fun({Stamp,Levels,Timing},H) -> ba_level_history:append(H,Stamp,Levels,Timing) end,
                        History,maps:get(held,S,[])),
    S#{history := Written,held => [],closer_until => Now+?CLOSER_MS,
       problems => Details#{<<"last_ms">> => At}}.

%% The gossip lanes, and the Session process that works for two of them
%% (Device and Session): its queue is not a lane's.
queues() ->
    Lanes=swarm_gossip_owners:waiting(),
    case swarm_session_scope:whereis(swarm_session) of
        undefined -> Lanes;
        Pid -> case process_info(Pid,message_queue_len) of
            {_,N} -> Lanes#{<<"session_process">> => N};
            undefined -> Lanes
        end
    end.

%% What places this Device's sound in time, once per native report (about a
%% second): calibration's correction (it plays that much earlier), and of the
%% received stream that is worst: how far playback is from its place (positive:
%% ahead), the sender's clock minus this one's, and the fastest round trip of
%% that measurement, which can be wrong by half of it.
sync(Before) ->
    case swarm_published_state:read(ba_audio_connection_stats) of
        {ok,#{observed_at_ms := At}} when At=:=element(1,Before) -> {undefined,Before};
        {ok,#{observed_at_ms := At,value := #{audio := #{speakers := Speakers,callbacks := Callbacks}}}} ->
            Worst=fun(Key) -> case [V/1000 || #{Key := V} <- Speakers,is_number(V)] of
                [] -> undefined;
                L -> lists:foldl(fun(A,B) when abs(A)>abs(B) -> A;(_,B) -> B end,hd(L),L) end end,
            {maps:filter(fun(_,V) -> V=/=undefined end,
                #{correction_ms => maps:get(ms,ba_session_alignment:settings()),
                  %% An output that stands still has no position.
                  sync_error_ms => case Callbacks=:=element(2,Before) of true -> undefined;false -> Worst(sync_error_us) end,
                  sender_clock_ms => Worst(sender_clock_us),sender_rtt_ms => Worst(sender_rtt_us)}),{At,Callbacks}};
        _ -> {undefined,Before}
    end.

%% Every reading of UTC, and every new reason why one failed, as an event.
clock_sync(S) ->
    Before=maps:get(clock,S,undefined),
    Us=fun(K,C) -> case C of #{K := Ns} when is_integer(Ns) -> Ns div 1000;_ -> undefined end end,
    case swarm_clock:status() of
        #{last_sync := At,source := Source,last_error := Error}=C when {At,Error}=/=Before ->
            case Before of
                {At,_} when Error=/=null -> ba_stream_history:event(clock_sync_failed,if is_tuple(Error) -> element(1,Error);true -> Error end,#{});
                {At,_} -> ok;
                _ -> ba_stream_history:event(clock_sync,Source,#{change_us => Us(change_ns,C),
                        round_trip_us => Us(round_trip_ns,C),uncertainty_us => Us(uncertainty_ns,C)})
            end,
            S#{clock => {At,Error}};
        _ -> S
    end.

finish_levels(Timer,S) ->
    erlang:cancel_timer(Timer),maps:remove(level_request,S).

read_diagnostics(#{diagnostic_request := _}=S) -> S;
read_diagnostics(S) ->
    case ba_audio_diagnostics:enabled(analysis) of
        false -> maps:remove(diagnostic_snapshot,S);
        true ->
            {Pid,Ref}=swarm_session_scope:spawn_link_monitor(fun() ->
                View=ba_stream_host:diagnostic_snapshot(),
                exit({diagnostics,ba_audio_diagnostics:snapshot(View,ba_response_time:clock_status()),
                      ba_audio_diagnostics:trace(View),now_ms()})
            end),
            S#{diagnostic_request => {Pid,Ref}}
    end.

%% One request in flight, including while the native engine is waiting for
%% hardware permissions. Both local UI and remote Inspect use the same cache.
read_levels(S) ->
    read_levels(swarm_session_scope:whereis(ba_audio_engine),S).
read_levels(Engine,#{level_request := {_,_,Engine}}=S) -> S;
read_levels(Engine,#{level_request := {Request,Timer,_}}=S) ->
    _=gen_server:receive_response(Request,0),
    read_levels(Engine,maps:remove(level_snapshot,finish_levels(Timer,S)));
read_levels(undefined,S) -> maps:remove(level_snapshot,S);
read_levels(Engine,S0) ->
    S=case maps:get(level_snapshot,S0,undefined) of {Engine,_,_} -> S0;_ -> maps:remove(level_snapshot,S0) end,
    case maps:get(level_snapshot,S,undefined) of
        {Engine,_,At} ->
            case now_ms()-At>=250 of true -> send_levels(Engine,S);false -> S end;
        _ -> send_levels(Engine,S)
    end.

send_levels(Engine,S) ->
    Request=ba_audio_engine:send_command(Engine,#{op => levels}),
    S#{level_request => {Request,erlang:start_timer(1000,self(),levels),Engine}}.

levels(#{level_snapshot := {_,Levels,At}}) ->
    Elapsed=max(0,now_ms()-At),
    maps:map(fun(_,#{meter_age_ms := Age}=Level) -> Level#{meter_age_ms := Age+Elapsed};
                (_,Level) -> Level  % OS volume can arrive before playback
             end,Levels);
levels(_) -> #{}.

now_ms() -> erlang:monotonic_time(millisecond).

terminate(_,S) ->
    case maps:find(diagnostic_request,S) of
        {ok,{Pid,Ref}} -> exit(Pid,kill),receive {'DOWN',Ref,process,Pid,_} -> ok end;
        error -> ok
    end.

-ifdef(TEST).
-include_lib("eunit/include/eunit.hrl").
volume_before_playback_test() ->
    Knob=#{muted => 0,volume_pct => 63,volume_cdb => -1330},
    Rows=#{speaker => Knob,broadcast => #{meter_age_ms => 10}},
    #{speaker := Knob,broadcast := #{meter_age_ms := Age}} =
        levels(#{level_snapshot => {self(),Rows,now_ms()-20}}),
    ?assert(Age>=30).
-endif.
