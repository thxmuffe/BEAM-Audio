%% What a window shows, pushed when it changes (AGENTS.md, Nothing waits).
%% One loop for every host: DeviceWeb streams it as server-sent events, the
%% Mac and iPhone bridges as JSON lines. Published changes schedule a read of
%% the affected Session. A separate timer handles time-based gossip status.
%% Events:
%%   #{type => sessions, sessions => Tabs}
%%   #{type => session, session_id => Id, snapshot => View}  (without chat)
%%   #{type => chat, session_id => Id, add => Messages, remove => Ids}
%%   #{type => delay, session_id => Id, ms => Ms}  one measurement, kept nowhere
%% Chat goes as additions: a new line is one small event, not the whole history
%% again (2026-11-30: during a network loss the page slowed under full views).
%% The bridges' stream pauses while the app is in the background
%% ({active,false}) and resumes, sending everything once, on {active,true}.
-module(ba_view_stream).
-export([start/1, run/1, active/1]).
-ifdef(TEST).
-export([chat/4,view/1]).
-endif.
-define(PUBLISH_DELAY_MS, 100).
-define(HEARTBEAT_MS, 15000).

%% A linked stream for a bridge; Send(Event) is called with {event,JSON} or
%% heartbeat. Registered so the host can pause it.
start(Send) ->
    Pid = spawn_link(fun() -> run(Send) end),
    true = register(?MODULE, Pid),
    {ok, Pid}.

active(Active) when is_boolean(Active) ->
    case whereis(?MODULE) of undefined -> ok; Pid -> Pid ! {active, Active}, ok end.

%% Runs in the caller's process until it is stopped.
run(Send) ->
    self() ! subscribe_publications,
    loop(Send,#{publication_registry => pending},true,all,false).

loop(Send,Sent,Active,Dirty,Scheduled) ->
    receive
        {published_registry_down,Ref,process,_,_} when map_get(publication_registry,Sent)=:=Ref ->
            self() ! subscribe_publications,
            loop(Send,Sent#{publication_registry := pending},Active,all,Scheduled);
        subscribe_publications ->
            case attach_publications(maps:get(watched,Sent,[])) of
                {ok,Ref} when Active -> loop(Send,look(Send,Sent#{publication_registry := Ref},all),Active,#{},Scheduled);
                {ok,Ref} -> loop(Send,Sent#{publication_registry := Ref},Active,all,Scheduled);
                false -> erlang:send_after(100,self(),subscribe_publications),
                         loop(Send,Sent,Active,all,Scheduled)
            end;
        {active,false} -> loop(Send,Sent,false,Dirty,Scheduled);
        {active,true} -> loop(Send,look(Send,maps:with([watched,expiry,publication_registry],Sent),all),true,#{},Scheduled);
        {published_state,Id,ba_delay_view,Ms} ->
            [Send({event,iolist_to_binary(json:encode(#{type => delay,session_id => Id,ms => Ms}))}) || Active],
            loop(Send,Sent,Active,Dirty,Scheduled);
        {published_state,Scope,Key,_} ->
            Next=dirty(Scope,Key,Dirty),
            case Active andalso not Scheduled of
                true -> erlang:send_after(maps:get(rest,Sent,?PUBLISH_DELAY_MS),self(),published_update),
                        loop(Send,Sent,Active,Next,true);
                false -> loop(Send,Sent,Active,Next,Scheduled)
            end;
        published_update when Active ->
            Began=now_ms(),
            Next=case Dirty of Empty when Empty=:=#{} -> Sent;_ -> look(Send,Sent,Dirty) end,
            %% A large Session's view is slow to build and draw: rest at least as long.
            loop(Send,Next#{rest => max(?PUBLISH_DELAY_MS,now_ms()-Began)},Active,#{},false);
        published_update -> loop(Send,Sent,Active,Dirty,false);
        {timeout,Ref,gossip_expiry} when map_get(expiry,Sent)=:=Ref ->
            Scopes=maps:get(due,Sent,[]),
            Refreshed=lists:foldl(fun(Id,Acc) -> dirty(Id,swarm_gossip_view,Acc) end,Dirty,Scopes),
            case Active of
                true -> loop(Send,look(Send,Sent,Refreshed),Active,#{},Scheduled);
                false -> loop(Send,Sent,Active,Refreshed,Scheduled)
            end;
        {timeout,_,gossip_expiry} -> loop(Send,Sent,Active,Dirty,Scheduled)
    after ?HEARTBEAT_MS ->
        Send(heartbeat),loop(Send,Sent,Active,Dirty,Scheduled)
    end.

%% A bridge/SSE stream outlives Device recovery. Watch the actual pg owner,
%% rejoin before reading, and retry only while that real recovery is pending.
attach_publications(Scopes) ->
    case swarm_device_scope:registry(swarm_published_state) of
        undefined -> false;
        Pid ->
            Ref=monitor(process,Pid,[{tag,published_registry_down}]),
            try
                subscribe([swarm_session_tabs,swarm_configuration_state,swarm_settings_view,swarm_connected_peers]),
                watch(Scopes,[]),{ok,Ref}
            catch exit:_ -> demonitor(Ref,[flush]),false end
    end.

dirty(undefined,_,_) -> all;
dirty(_,_,all) -> all;
dirty(Scope,swarm_chat_state,Dirty) when not is_map_key(Scope,Dirty) -> Dirty#{Scope => chat};
dirty(_,swarm_chat_state,Dirty) -> Dirty;
dirty(Scope,_,Dirty) -> Dirty#{Scope => view}.

look(_,#{publication_registry := pending}=Sent,_) -> Sent;
look(Send,Sent,Changed) ->
    try look_ready(Send,Sent,Changed)
    catch exit:{Reason,_} when Reason=:=noproc;Reason=:=normal;Reason=:=shutdown -> Sent end.

look_ready(Send,Sent,Changed) ->
    Tabs=swarm_sessions:tabs(),
    Ids=[Id || #{id := Id} <- Tabs],
    Old=maps:get(watched,Sent,[]),
    watch(Ids,Old),
    Dropped=[K || Id <- Old--Ids,K <- [{session,Id},{chat,Id},{expiry,Id}]],
    Clean=maps:without(Dropped,Sent),
    S1=changed(Send,sessions,#{type => sessions,sessions => Tabs,ui => swarm_settings:get(ui,#{})},Clean#{watched => Ids}),
    S2=lists:foldl(fun(Id,Acc) ->
        case Changed of
            all -> look_session(Send,Id,view,Acc);
            #{Id := Kind} -> look_session(Send,Id,Kind,Acc);
            _ -> Acc
        end
    end,S1,Ids),
    schedule_expiry(Ids,S2).

look_session(Send,Id,Kind,Sent) ->
    try swarm_session_scope:run(Id,fun() ->
        case {Kind,swarm_session_scope:whereis(swarm_join)} of
            {_,undefined} -> Sent;
            {chat,_} -> chat(Send,Id,public(swarm_chat:history()),Sent);
            {view,_} ->
                Snap=swarm_device_state:application_snapshot(),
                Viewed=changed(Send,{session,Id},#{type => session,session_id => Id,
                    snapshot => view(public(maps:remove(messages,Snap)))},Sent),
                AsOf=Viewed#{{expiry,Id} => swarm_gossip_heard:view_expiry()},
                chat(Send,Id,public(maps:get(messages,Snap,[])),AsOf)
        end
    end) catch Class:Why ->
        logger:warning("Session view not built: ~p:~p",[Class,Why]),Sent
    end.

watch(Ids,Old) ->
    Keys=[ba_stream_host_state,ba_audio_handler_state,ba_audio_control_state,
          swarm_join_state,swarm_membership_state,swarm_direct_path_state,swarm_chat_state,
          swarm_gossip_view,swarm_clock_view,ba_delay_view,swarm_exclusions_view,ba_session_volume],
    [swarm_session_scope:run(Id,fun() -> subscribe(Keys) end) || Id <- Ids--Old],
    [swarm_session_scope:run(Id,fun() -> [swarm_published_state:unsubscribe(K) || K <- Keys] end) || Id <- Old--Ids],
    ok.
subscribe(Keys) ->
    [swarm_published_state:subscribe(K) || K <- Keys],ok.

schedule_expiry(Ids,Sent) ->
    [erlang:cancel_timer(Ref) || {ok,Ref} <- [maps:find(expiry,Sent)]],
    case [{At,Id} || Id <- Ids,At <- [maps:get({expiry,Id},Sent,infinity)],is_integer(At)] of
        [] -> maps:without([expiry,due],Sent);
        Due ->
            {First,_}=lists:min(Due),
            Next=erlang:start_timer(max(1,First-now_ms()),self(),gossip_expiry),
            Sent#{expiry => Next,due => [Id || {At,Id} <- Due,At=:=First]}
    end.

%% The lines added since the last look, and the ids of those that left the
%% bounded history.
chat(Send, Id, Messages, Sent) ->
    Ids = [message_id(M) || M <- Messages],
    Key={chat,Id},
    case maps:find(Key,Sent) of
        {ok,Ids} -> Sent;
        {ok,Prev} ->
            Old=sets:from_list(Prev,[{version,2}]),
            Add=[M || M <- Messages,not sets:is_element(message_id(M),Old)],
            send_chat(Send,Id,Add,Prev--Ids,false),Sent#{Key => Ids};
        error -> send_chat(Send,Id,Messages,[],true),Sent#{Key => Ids}
    end.
send_chat(Send,Id,Add,Remove,Reset) ->
    Send({event,iolist_to_binary(json:encode(#{type => chat,session_id => Id,
        add => Add,remove => Remove,reset => Reset}))}).
message_id(#{<<"id">> := Id}) -> Id;
message_id(M) -> iolist_to_binary(json:encode(maps:with([<<"sender">>, <<"time">>, <<"text">>], M))).

changed(Send, Key, Event, Sent) ->
    Body = iolist_to_binary(json:encode(Event)),
    case maps:get(Key, Sent, undefined) =:= Body of
        true -> Sent;
        false -> Send({event, Body}), Sent#{Key => Body}
    end.

public(Result) -> json:decode(iolist_to_binary(json:encode(Result))).

%% Keep only the local button readings. The handler already expires old peaks.
view_control(Key,#{<<"meter">> := M}=R) ->
    Fields=case Key of
        <<"broadcast">> -> [<<"peak_db">>,<<"meter_stage">>];
        <<"speaker">> -> [<<"volume_pct">>,<<"output_name">>];
        _ -> [<<"volume_pct">>]
    end,
    Base=view_control(Key,maps:remove(<<"meter">>,R)),
    case maps:with(Fields,M) of
        Empty when map_size(Empty)=:=0 -> Base;
        Meter -> Base#{<<"meter">> => Meter}
    end;
view_control(_,R) when is_map(R) -> maps:with([<<"state">>,<<"error">>],R);
view_control(_,R) -> R.

%% What the window shows, without readings that change on every look.
view(Snap) ->
    Clock0=maps:get(<<"clock">>,Snap,#{}),
    Clock=(maps:with([<<"state">>],Clock0))#{<<"offset_policy">> =>
        maps:with([<<"offset_ms">>,<<"ready">>,<<"automatic">>,<<"margin">>,<<"revision">>],maps:get(<<"offset_policy">>,Clock0,#{}))},
    Handler0=maps:get(<<"handler">>,Snap,#{}),
    Handler = (maps:with([<<"audio_controls">>],Handler0))#{
        <<"audio">> => maps:map(fun view_control/2,
                              maps:get(<<"audio">>,Handler0,#{}))},
    Audio0 = maps:get(<<"audio">>, Snap, #{}),
    Audio = #{<<"offers">> => [maps:with([<<"device">>, <<"source_key">>, <<"incarnation">>, <<"paused">>], O)
                               || O <- maps:get(<<"offers">>, Audio0, []), is_map(O)],
              <<"subscriptions">> => maps:map(fun(_, I) when is_map(I) -> maps:with([<<"state">>, <<"device">>, <<"playing">>], I); (_, I) -> I end,
                                             maps:get(<<"subscriptions">>, Audio0, #{}))},
    Managed = maps:with([<<"name">>], maps:get(<<"managed">>, Snap, #{})),
    Devices=[view_device(D) || D <- maps:get(<<"devices">>,Snap,[])],
    (maps:without([<<"receptions">>, <<"diagnostics">>, <<"request_id">>], Snap))#{
        <<"devices">> => Devices,
        <<"clock">> => Clock, <<"handler">> => Handler, <<"audio">> => Audio, <<"managed">> => Managed}.

view_device(#{<<"gossip">> := #{<<"state">> := <<"last_message">>,<<"age_seconds">> := Age}=Gossip}=Device) ->
    Group=if Age<60 -> 0;Age>3600 -> 3601;true -> 60 end,
    Stable=case Group of 60 -> Gossip;_ -> maps:remove(<<"last_at_ms">>,Gossip) end,
    Device#{<<"gossip">> := Stable#{<<"age_seconds">> := Group}};
view_device(Device) -> Device.

now_ms() -> erlang:monotonic_time(millisecond).
