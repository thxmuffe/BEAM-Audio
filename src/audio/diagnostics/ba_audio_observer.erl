%% Bounded observation only: never starts audio, changes consent or retimes PCM.
%% Separate from the automation Worker so manually controlled/CLI Devices expose
%% exactly the same diagnostic projection. Remote ingress reads the Handler cache.
-module(ba_audio_observer).
-behaviour(gen_server).
-export([start_link/0,levels_interest/0,request_levels/0,reported_levels/2,session_levels/0,init/1,handle_call/3,handle_cast/2,handle_info/2,terminate/2]).
start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
levels_interest() -> cast(levels_interest).
request_levels() -> cast(request_levels).
reported_levels(Author,Body) -> cast({reported_levels,Author,Body}).
session_levels() ->
    try gen_server:call(ba_session_scope:ref(?MODULE),session_levels,100)
    catch exit:_ -> #{} end.
cast(Message) -> gen_server:cast(ba_session_scope:ref(?MODULE),Message).

init([]) ->
    process_flag(trap_exit,true),
    Owner=ba_session_scope:whereis(ba_session_device_handler), monitor(process,Owner),self() ! sample,{ok,#{owner => Owner}}.
handle_call(session_levels,_,S) ->
    Now=now_ms(),
    Levels=maps:map(fun(_,Rows) ->
        maps:map(fun(_,#{level := Level,received := At}) ->
            Age=maps:get(<<"meter_age_ms">>,Level),
            Level#{<<"meter_age_ms">> := Age+max(0,Now-At)}
        end,Rows)
    end,maps:get(session_levels,S,#{})),
    {reply,Levels,S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({refresh_published_state,ba_audio_handler_state},S) ->
    {noreply,read_levels(S)};
handle_cast(request_levels,S) ->
    Now=now_ms(),
    Local=schedule_levels(S),
    case Now>=maps:get(interest_due,Local,Now) andalso not maps:is_key(interest_timer,Local) of
        true ->
            Ref=erlang:start_timer(rand:uniform(250),self(),announce_interest),
            {noreply,Local#{interest_timer => Ref}};
        false -> {noreply,Local}
    end;
handle_cast(levels_interest,S) ->
    %% A recent request from any peer satisfies our pending session request.
    [erlang:cancel_timer(Timer) || {ok,Timer} <- [maps:find(interest_timer,S)]],
    {noreply,schedule_levels((maps:remove(interest_timer,S))#{interest_due => now_ms()+1000})};
handle_cast({reported_levels,Author,#{<<"levels">> := Levels,<<"sampled_at_ms">> := Sampled}},S) ->
    Known=maps:get(session_levels,S,#{}),
    Current=maps:get(Author,Known,#{}),Now=now_ms(),
    Rows=maps:fold(fun(Key,Level,Acc) ->
        case Sampled>maps:get(sampled,maps:get(Key,Acc,#{}),0) of
            true -> Acc#{Key => #{level => Level,sampled => Sampled,received => Now}};
            false -> Acc
        end
    end,Current,Levels),
    {noreply,S#{session_levels => Known#{Author => Rows}}};
handle_cast(_,S) -> {noreply,S}.
handle_info(sample,#{owner := Owner}=S) ->
    erlang:send_after(250,self(),sample),
    Current=read_levels(S),
    View=ba_audio_receiver:published_snapshot(),
    Diagnostics=maps:get(diagnostic_snapshot,Current,{#{},#{},undefined}),
    Owner ! {audio_observation,self(),View#{levels => levels(Current)},Diagnostics},
    {noreply,read_diagnostics(Current)};
handle_info({timeout,Ref,announce_interest},#{interest_timer := Ref}=S) ->
    ba_gossip:observe(session,<<"levels_interest">>,#{<<"requested_ms">> => erlang:system_time(millisecond)}),
    {noreply,(maps:remove(interest_timer,S))#{interest_due => now_ms()+1000}};
handle_info({timeout,_,announce_interest},S) -> {noreply,S};
handle_info(publish_levels,S0) ->
    S=maps:remove(levels_pending,S0),
    %% The note goes to the Session. A per-request Inspect approval does
    %% not authorize broadcasting the Device's meters to other members.
    try ba_device_permission:allowed(inspect) andalso ba_device_config:policy(inspect)=:=always of
        true ->
            Levels=maps:from_list([{atom_to_binary(Key),#{<<"peak_db">> => Peak,<<"rms_db">> => Rms,<<"meter_age_ms">> => Age}}
                || {Key,#{peak_db := Peak,rms_db := Rms,meter_age_ms := Age}} <- maps:to_list(levels(S)),Age=<1000]),
            case map_size(Levels)>0 of
                true -> ba_gossip:promise(<<"levels">>,#{<<"levels">> => Levels,
                    <<"sampled_at_ms">> => erlang:system_time(millisecond)});
                false -> ok
            end;
        false -> ok
    catch exit:_ -> ok end,
    {noreply,S};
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
        {reply,{ok,Levels}} when is_map(Levels) ->
            Next=finish_levels(Timer,S),
            case ba_session_scope:whereis(ba_audio_engine) of
                Engine -> {noreply,Next#{level_snapshot => {Engine,Levels,now_ms()}}};
                _ -> {noreply,maps:remove(level_snapshot,Next)}
            end;
        _ -> {noreply,finish_levels(Timer,S)}
    end;
handle_info(_,S) -> {noreply,S}.

finish_levels(Timer,S) ->
    erlang:cancel_timer(Timer),maps:remove(level_request,S).

read_diagnostics(#{diagnostic_request := _}=S) -> S;
read_diagnostics(S) ->
    case ba_audio_diagnostics:enabled(analysis) of
        false -> maps:remove(diagnostic_snapshot,S);
        true ->
            {Pid,Ref}=ba_session_scope:spawn_link_monitor(fun() ->
                View=ba_audio_receiver:diagnostic_snapshot(),
                exit({diagnostics,ba_audio_diagnostics:snapshot(View,ba_clock:status()),
                      ba_audio_diagnostics:trace(View),now_ms()})
            end),
            S#{diagnostic_request => {Pid,Ref}}
    end.

%% One request in flight, including while the native engine is waiting for
%% hardware permissions. Both local UI and remote Inspect use the same cache.
read_levels(S) ->
    read_levels(ba_session_scope:whereis(ba_audio_engine),S).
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
    maps:map(fun(_,#{meter_age_ms := Age}=Level) -> Level#{meter_age_ms := Age+Elapsed} end,Levels);
levels(_) -> #{}.

now_ms() -> erlang:monotonic_time(millisecond).

schedule_levels(#{levels_pending := true}=S) -> S;
schedule_levels(S) -> erlang:send_after(250,self(),publish_levels),S#{levels_pending => true}.

terminate(_,S) ->
    case maps:find(diagnostic_request,S) of
        {ok,{Pid,Ref}} -> exit(Pid,kill),receive {'DOWN',Ref,process,Pid,_} -> ok end;
        error -> ok
    end.
