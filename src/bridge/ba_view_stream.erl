%% What a window shows, pushed when it changes (AGENTS.md, Nothing waits).
%% One loop for every host: DeviceWeb streams it as server-sent events, the
%% Mac and iPhone bridges as JSON lines. It looks at the Device's state in its
%% own process every ?INTERVAL_MS and hands over only what changed, so a window
%% never polls and never waits. Events:
%%   #{type => sessions, sessions => Tabs}
%%   #{type => session, session_id => Id, snapshot => View}  (without chat)
%%   #{type => chat, session_id => Id, add => Messages, remove => Ids}
%% Chat goes as additions: a new line is one small event, not the whole history
%% again (2026-11-30: during a network loss the page slowed under full views).
%% The bridges' stream pauses while the app is in the background
%% ({active,false}) and resumes, sending everything once, on {active,true}.
-module(ba_view_stream).
-export([start/1, run/1, active/1]).
-ifdef(TEST).
-export([chat/4]).
-endif.
-define(INTERVAL_MS, 500).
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
run(Send) -> loop(Send, #{}, now_ms(), true, false).

loop(Send, Sent, Beat, Active, Scheduled) ->
    receive
        {active, false} -> loop(Send, Sent, Beat, false, Scheduled);
        {active, true} -> loop(Send, maps:with([watched],Sent), Beat, true, Scheduled);
        {published_state,_,_,_} when Active,not Scheduled ->
            erlang:send_after(?PUBLISH_DELAY_MS,self(),published_update),
            loop(Send,Sent,Beat,Active,true);
        {published_state,_,_,_} when not Active -> update(Send,Sent,Beat,Active,Scheduled);
        {published_state,_,_,_} -> loop(Send,Sent,Beat,Active,Scheduled);
        published_update -> update(Send,Sent,Beat,Active,false)
    after ?INTERVAL_MS ->
        update(Send,Sent,Beat,Active,Scheduled)
    end.

update(Send,Sent,Beat,Active,Scheduled) ->
    Next = case Active of true -> look(Send, Sent); false -> Sent end,
    Now = now_ms(),
    NextBeat = case Now - Beat > ?HEARTBEAT_MS of true -> Send(heartbeat), Now; false -> Beat end,
    loop(Send,Next,NextBeat,Active,Scheduled).

look(Send, Sent) ->
    Start = now_ms(),
    Next = try
        Tabs = maps:get(<<"sessions">>, public(ba_sessions:request(#{<<"method">> => <<"list_sessions">>})), []),
        Watched=watch([Id || #{<<"id">> := Id} <- Tabs],maps:get(watched,Sent,[])),
        S1 = changed(Send, sessions, #{<<"type">> => <<"sessions">>, <<"sessions">> => Tabs}, Sent#{watched => Watched}),
        lists:foldl(fun(#{<<"id">> := Id}, Acc) ->
            Snap = public(ba_sessions:request(#{<<"method">> => <<"snapshot">>, <<"session">> => Id})),
            Viewed = changed(Send, {session, Id}, #{<<"type">> => <<"session">>, <<"session_id">> => Id,
                <<"snapshot">> => view(maps:remove(<<"messages">>, Snap))}, Acc),
            chat(Send, Id, maps:get(<<"messages">>, Snap, []), Viewed)
        end, S1, Tabs)
    catch Class:Why -> logger:warning("View not built: ~p:~p", [Class, Why]), Sent end,
    %% Every window waits for this look: a slow one is a frozen UI.
    case now_ms() - Start of
        Ms when Ms >= 1000 -> logger:warning("View took ~B ms", [Ms]);
        _ -> ok
    end,
    Next.

watch(Ids,Old) ->
    Keys=[ba_audio_receiver_state,ba_audio_handler_state,ba_audio_control_state,
          ba_join_state,ba_membership_state,ba_direct_path_state],
    [ba_session_scope:run(Id,fun() -> [ba_published_state:subscribe(K) || K <- Keys] end) || Id <- Ids--Old],
    [ba_session_scope:run(Id,fun() -> [ba_published_state:unsubscribe(K) || K <- Keys] end) || Id <- Old--Ids],
    Ids.

%% The lines added since the last look, and the ids of those that left the
%% bounded history.
chat(Send, Id, Messages, Sent) ->
    Ids = [message_id(M) || M <- Messages],
    Prev = maps:get({chat, Id}, Sent, []),
    case Ids =:= Prev of
        true -> Sent;
        false ->
            Old = sets:from_list(Prev, [{version, 2}]),
            Add = [M || M <- Messages, not sets:is_element(message_id(M), Old)],
            Remove = Prev -- Ids,
            Send({event, iolist_to_binary(json:encode(#{<<"type">> => <<"chat">>, <<"session_id">> => Id,
                <<"add">> => Add, <<"remove">> => Remove}))}),
            Sent#{{chat, Id} => Ids}
    end.
message_id(#{<<"id">> := Id}) -> Id;
message_id(M) -> iolist_to_binary(json:encode(maps:with([<<"sender">>, <<"time">>, <<"text">>], M))).

changed(Send, Key, Event, Sent) ->
    Body = iolist_to_binary(json:encode(Event)),
    case maps:get(Key, Sent, undefined) =:= Body of
        true -> Sent;
        false -> Send({event, Body}), Sent#{Key => Body}
    end.

public(Result) -> json:decode(iolist_to_binary(json:encode(Result))).

%% What the window shows, without readings that change on every look.
view(Snap) ->
    Clock = maps:with([<<"state">>, <<"offset_policy">>], maps:get(<<"clock">>, Snap, #{})),
    Handler0=maps:get(<<"handler">>,Snap,#{}),
    Handler = (maps:with([<<"audio_controls">>],Handler0))#{
        <<"audio">> => maps:map(fun(_, R) when is_map(R) -> maps:with([<<"state">>, <<"error">>], R); (_, R) -> R end,
                              maps:get(<<"audio">>,Handler0,#{}))},
    Audio0 = maps:get(<<"audio">>, Snap, #{}),
    Audio = #{<<"offers">> => [maps:with([<<"device">>, <<"source_key">>, <<"incarnation">>, <<"paused">>], O)
                               || O <- maps:get(<<"offers">>, Audio0, []), is_map(O)],
              <<"subscriptions">> => maps:map(fun(_, I) when is_map(I) -> maps:with([<<"state">>, <<"device">>, <<"playing">>], I); (_, I) -> I end,
                                             maps:get(<<"subscriptions">>, Audio0, #{}))},
    Managed = maps:with([<<"name">>], maps:get(<<"managed">>, Snap, #{})),
    (maps:without([<<"receptions">>, <<"diagnostics">>, <<"request_id">>], Snap))#{
        <<"clock">> => Clock, <<"handler">> => Handler, <<"audio">> => Audio, <<"managed">> => Managed}.

now_ms() -> erlang:monotonic_time(millisecond).
