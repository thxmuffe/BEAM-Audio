%% A command from a remote control Session (AVOIN plan, 2026-12-31): accepting
%% such a Session's invitation means accepting this with no approval dialog.
%% Today: join another Session. A Device that can give rights in the remote
%% control Session may send one; everyone there, this Device included, acts
%% on it at once, best effort. Leaving a Session this way is still open: which
%% one a Device should leave is not yet decided, and this never touches the
%% remote control Session's own tab.
-module(swarm_remote_control).
-behaviour(swarm_gossip_owners).
-export([join/1,gossip_topic/1,gossip_event/1]).
-ifdef(TEST).
-export([authorized/0]).
-endif.
-define(LIFETIME,60000).

%% Ask every Device in this remote control Session to join another.
join(Invitation) when is_binary(Invitation) ->
    case authorized() of
        true -> swarm_gossip:promise(<<"remote_join">>,#{<<"id">> => swarm_hex:random(16),<<"value">> => Invitation});
        false -> {error,<<"Only a Device that can give rights in a remote control Session may send this.">>}
    end.

%% Only inside a Session this Device itself knows is remote control, and only
%% from a Device that can give rights there: the same authority config_request
%% already uses, not a new concept.
authorized() ->
    case swarm_session:status() of
        #{remote_control := true,id := Self,grant_holders := Hosts} -> lists:member(Self,Hosts);
        _ -> false
    end.

gossip_topic(<<"remote_join">>) ->
    {remote_join,promise,?LIFETIME,fun(#{<<"id">> := Id,<<"value">> := V}=R) when map_size(R)=:=2 ->
        true=swarm_hex:valid(Id,32),true=is_binary(V),true=byte_size(V)=<4096,ok end};
gossip_topic(_) -> undefined.

%% swarm_sessions, not swarm_join directly: it picks an empty tab for the new
%% Session (or the one already holding it), never this remote control tab.
gossip_event({delivered,#{author := Author,topic := <<"remote_join">>,value := #{<<"value">> := Link}}}) ->
    case authorized_sender(Author) of
        true -> _=swarm_session_scope:spawn(fun() ->
            swarm_sessions:request(#{<<"method">> => <<"join_session">>,<<"invitation">> => Link}) end),ok;
        false -> ok
    end;
gossip_event(_) -> ok.

%% The sender must hold the right in THIS Device's view of the Session; a
%% record from outside it, or before this Device learns who holds grant, does nothing.
authorized_sender(Author) ->
    case swarm_session:status() of
        #{remote_control := true,grant_holders := Hosts} -> lists:member(Author,Hosts);
        _ -> false
    end.
