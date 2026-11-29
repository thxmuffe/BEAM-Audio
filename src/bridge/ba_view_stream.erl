%% What a window shows, pushed when it changes (AGENTS.md, Nothing waits).
%% One loop for every host: DeviceWeb streams it as server-sent events, the
%% Mac and iPhone bridges as JSON lines. It looks at the Device's state in its
%% own process every ?INTERVAL_MS and hands over only what changed, so a window
%% never polls and never waits. Events:
%%   #{type => sessions, sessions => Tabs}
%%   #{type => session, session_id => Id, snapshot => View}
%% The bridges' stream pauses while the app is in the background
%% ({active,false}) and resumes, sending everything once, on {active,true}.
-module(ba_view_stream).
-export([start/1, run/1, active/1]).
-define(INTERVAL_MS, 500).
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
run(Send) -> loop(Send, #{}, now_ms(), true).

loop(Send, Sent, Beat, Active) ->
    receive
        {active, false} -> loop(Send, Sent, Beat, false);
        {active, true} -> loop(Send, #{}, Beat, true)
    after ?INTERVAL_MS ->
        Next = case Active of true -> look(Send, Sent); false -> Sent end,
        Now = now_ms(),
        NextBeat = case Now - Beat > ?HEARTBEAT_MS of true -> Send(heartbeat), Now; false -> Beat end,
        loop(Send, Next, NextBeat, Active)
    end.

look(Send, Sent) ->
    Start = now_ms(),
    Next = try
        Tabs = maps:get(<<"sessions">>, public(ba_sessions:request(#{<<"method">> => <<"list_sessions">>})), []),
        S1 = changed(Send, sessions, #{<<"type">> => <<"sessions">>, <<"sessions">> => Tabs}, Sent),
        lists:foldl(fun(#{<<"id">> := Id}, Acc) ->
            Snap = public(ba_sessions:request(#{<<"method">> => <<"snapshot">>, <<"session">> => Id})),
            changed(Send, {session, Id}, #{<<"type">> => <<"session">>, <<"session_id">> => Id, <<"snapshot">> => view(Snap)}, Acc)
        end, S1, Tabs)
    catch Class:Why -> logger:warning("View not built: ~p:~p", [Class, Why]), Sent end,
    %% Every window waits for this look: a slow one is a frozen UI.
    case now_ms() - Start of
        Ms when Ms >= 1000 -> logger:warning("View took ~B ms", [Ms]);
        _ -> ok
    end,
    Next.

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
    Handler = #{<<"audio">> => maps:map(fun(_, R) when is_map(R) -> maps:with([<<"state">>, <<"error">>], R); (_, R) -> R end,
                                        maps:get(<<"audio">>, maps:get(<<"handler">>, Snap, #{}), #{}))},
    Audio0 = maps:get(<<"audio">>, Snap, #{}),
    Audio = #{<<"offers">> => [maps:with([<<"device">>, <<"source_key">>, <<"incarnation">>, <<"paused">>], O)
                               || O <- maps:get(<<"offers">>, Audio0, []), is_map(O)],
              <<"subscriptions">> => maps:map(fun(_, I) when is_map(I) -> maps:with([<<"state">>, <<"device">>, <<"playing">>], I); (_, I) -> I end,
                                             maps:get(<<"subscriptions">>, Audio0, #{}))},
    Managed = maps:with([<<"name">>], maps:get(<<"managed">>, Snap, #{})),
    (maps:without([<<"receptions">>, <<"diagnostics">>, <<"request_id">>], Snap))#{
        <<"clock">> => Clock, <<"handler">> => Handler, <<"audio">> => Audio, <<"managed">> => Managed}.

now_ms() -> erlang:monotonic_time(millisecond).
