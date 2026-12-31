%% Commands from a remote control Session (AVOIN plan, 2026-12-31): accepting
%% such a Session's invitation means accepting these with no further dialog.
%% They are Device API commands from the short list below. A Device that can
%% give rights in the Session sends them; everyone there, the sender included,
%% carries them out at once, best effort. Nothing is answered and no Device
%% list is made.
-module(swarm_remote_control).
-behaviour(swarm_gossip_owners).
-export([send/1,gossip_topic/1,gossip_event/1]).
-ifdef(TEST).
-export([authorized/0,target/1,held_sessions/0]).
-endif.
-define(LIFETIME,60000).
-define(METHODS,[<<"join_session">>,<<"leave_session">>,<<"capabilities">>,<<"config">>]).

%% One record per send: a later one replaces it for Devices not yet reached.
send(Commands) ->
    case {authorized(),valid(Commands)} of
        {true,true} -> swarm_gossip:promise(<<"remote_command">>,
                           #{<<"id">> => swarm_hex:random(16),<<"commands">> => Commands});
        {false,_} -> {error,<<"Only a Device that can give rights in a remote control Session may send this.">>};
        _ -> {error,<<"That command cannot be sent to a group.">>}
    end.

valid(Commands) ->
    is_list(Commands) andalso Commands=/=[] andalso length(Commands)=<32
        andalso lists:all(fun(#{<<"method">> := M}) -> lists:member(M,?METHODS);(_) -> false end,Commands)
        andalso iolist_size(json:encode(Commands))=<4096.

%% Only inside a Session this Device itself knows is remote control, and only
%% from a Device that can give rights there: the same authority config_request
%% already uses, not a new concept.
authorized() ->
    case swarm_session:status() of
        #{remote_control := true,id := Self,grant_holders := Hosts} -> lists:member(Self,Hosts);
        _ -> false
    end.

gossip_topic(<<"remote_command">>) ->
    {remote_command,promise,?LIFETIME,fun(#{<<"id">> := Id,<<"commands">> := C}=R) when map_size(R)=:=2 ->
        true=swarm_hex:valid(Id,32),true=valid(C),ok end};
gossip_topic(_) -> undefined.

gossip_event({delivered,#{author := Author,topic := <<"remote_command">>,value := #{<<"commands">> := Commands}}}) ->
    case authorized_sender(Author) of
        true -> _=swarm_session_scope:spawn(fun() -> lists:foreach(fun run/1,Commands) end),ok;
        false -> ok
    end;
gossip_event(_) -> ok.

%% Joining and leaving are about Sessions beside this one; the rest is the
%% Device's own command, as its page would send it.
run(#{<<"method">> := <<"join_session">>,<<"invitation">> := Link}) -> join_and_leave_old(Link);
run(#{<<"method">> := <<"leave_session">>}) -> leave([]);
%% Each Device edits its own settings, so it names its own revision.
run(#{<<"method">> := <<"capabilities">>}=Command) ->
    swarm_sessions:request(Command#{<<"expected_revision">> => maps:get(revision,swarm_device_config:snapshot()),
                                    <<"request_id">> => swarm_hex:random(16)});
run(Command) -> swarm_sessions:request(Command).

%% swarm_sessions, not swarm_join directly: it picks an empty tab for the new
%% Session (or the one already holding it), never this remote control tab.

%% A blank tab to join into, never the one occupied by the remote control
%% Session itself or any other. Without naming one, swarm_sessions would try
%% the first tab, which here always holds a Session already.
blank_tab() ->
    #{sessions := Tabs}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    case [Id || #{id := Id,session := null} <- Tabs] of
        [Id|_] -> Id;
        [] -> #{session_id := Id}=swarm_sessions:request(#{<<"method">> => <<"new_session">>}),Id
    end.

%% Joins first; only once that answers does it leave what else this Device
%% held, so a refused or invalid invitation never costs the old Session.
join_and_leave_old(Link) ->
    HeldBefore=held_sessions(),
    Join=#{<<"method">> => <<"join_session">>,<<"invitation">> => Link,<<"session">> => blank_tab()},
    case swarm_sessions:request(Join) of
        #{<<"error">> := null} -> close(HeldBefore,[target(Link)]);
        _ -> ok
    end.
leave(Keep) -> close(held_sessions(),Keep).
%% Never the remote control Session this command came through.
close(Held,Keep) ->
    Kept=[maps:get(session,swarm_session:status())|Keep],
    [swarm_sessions:request(#{<<"method">> => <<"close_session">>,<<"session">> => Id})
     || Id <- Held,not lists:member(Id,Kept)].

%% Every Session this Device already holds, remote control included (it is
%% filtered out above by this gossip's own scope, after the join).
held_sessions() ->
    #{sessions := Tabs}=swarm_sessions:request(#{<<"method">> => <<"list_sessions">>}),
    [Id || #{session := Id} <- Tabs,is_binary(Id)].

target(Link) -> try {_,#{<<"session">> := Id}}=swarm_invitation:parse_invitation(Link),Id catch _:_ -> undefined end.

%% The sender must hold the right in THIS Device's view of the Session; a
%% record from outside it, or before this Device learns who holds grant, does nothing.
authorized_sender(Author) ->
    case swarm_session:status() of
        #{remote_control := true,grant_holders := Hosts} -> lists:member(Author,Hosts);
        _ -> false
    end.
