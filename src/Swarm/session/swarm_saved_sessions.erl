%% Device-local memory of Sessions: each one's name, invitation link and when
%% this Device last took part. Devices are not remembered here (no list):
%% who is in a Session, and who is banned, is known only while it runs.
-module(swarm_saved_sessions).
-behaviour(gen_server).
-export([start_link/0,view/0,list/0,touch/2,on_air/1,link/1,forget_session/1,forgotten/1]).
-export([load_profile/2,save_profile/3]).
-ifdef(TEST).
-export([view/1]).
-endif.
%% Only the person removes an entry; nothing is forgotten automatically.
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
%% The Device took part in this Session now (a Session without a saved link is not kept).
%% Name is undefined until the Session has told it (an invitation carries none).
touch(Session,Name) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{touch,Session,Name}).
%% Somebody, here or elsewhere, is on air in this Session now. Lists are ordered
%% by this, so joining or leaving does not move a Session.
on_air(Session) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{on_air,Session}).
start_link() -> swarm_device_scope:start_link(?MODULE).
list() -> gen_server:call(swarm_device_scope:ref(?MODULE),list).
%% What the UI shows. fresh: this Device has never known a Session, so its app
%% may start the first one; a person who forgot them all does not get a new one.
view() -> view(swarm_settings:get(saved_sessions,#{})).
view(S) ->
    Sessions=maps:get(sessions,S,#{}),
    #{sessions => Sessions,fresh => map_size(Sessions)=:=0 andalso map_size(maps:get(forgotten_sessions,S,#{}))=:=0}.
link(Link) -> gen_server:cast(swarm_device_scope:ref(?MODULE),{link,Link}).
forget_session(Session) -> gen_server:call(swarm_device_scope:ref(?MODULE),{forget_session,Session}).
%% Keep only the ID of a forgotten Session, so background updates and
%% saved return records cannot recreate it. An explicit link remembers it again.
forgotten(Session) -> forgotten(Session,swarm_settings:get(saved_sessions,#{})).
forgotten(Session,S) -> maps:is_key(Session,maps:get(forgotten_sessions,S,#{})).
%% What a part of this Device keeps for one Session, by its invitation ID.
%% swarm_device_store:forget_session/1 deletes it with the Session.
load_profile(Session,Name) ->
    try swarm_scope:run(Session,fun() -> swarm_device_store:load(Name,undefined) end)
    catch error:Reason -> logger:warning("Cannot read ~p: ~p",[Name,Reason]),undefined end.
save_profile(Session,Name,Data) ->
    case forgotten(Session) of
        true -> {error,<<"Session was forgotten.">>};
        false ->
            try swarm_scope:run(Session,fun() -> swarm_device_store:save(Name,Data) end)
            catch error:Reason ->
                logger:warning("Cannot save ~p: ~p",[Name,Reason]),
                {error,<<"Cannot save Session placement.">>}
            end
    end.
init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    S=prune(maps:merge(#{sessions => #{}},swarm_settings:get(saved_sessions,#{}))),
    ok=swarm_settings:put(saved_sessions,S),{ok,S}.
handle_call(list,_,S) -> {reply,maps:with([sessions],S),S};
handle_call({forget_session,Session},_,S) ->
    Sessions=maps:get(sessions,S,#{}),
    case maps:is_key(Session,Sessions) of
        true -> Forgotten=maps:get(forgotten_sessions,S,#{}),
            Next=prune(S#{sessions := maps:remove(Session,Sessions),forgotten_sessions => Forgotten#{Session => true}}),
            ok=swarm_settings:put(saved_sessions,Next),{reply,ok,Next};
        false -> {reply,{error,unknown_session},S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.
handle_cast({touch,Session,Name},S) ->
    Sessions=maps:get(sessions,S,#{}),
    case maps:find(Session,Sessions) of
        {ok,E} -> persist(S#{sessions := Sessions#{Session := (named(Name,E))#{last => now_s()}}},S);
        error -> {noreply,S}
    end;
%% Written at most once a minute.
handle_cast({on_air,Session},S) ->
    Sessions=maps:get(sessions,S,#{}),Now=now_s(),
    case maps:find(Session,Sessions) of
        {ok,E} ->
            case Now-maps:get(on_air,E,0)>=60 of
                true -> persist(S#{sessions := Sessions#{Session := E#{on_air => Now}}},S);
                false -> {noreply,S}
            end;
        error -> {noreply,S}
    end;
%% The first link known for a Session is kept: it is the Session's permanent invitation.
handle_cast({link,Link},S) ->
    try
        {_,I}=swarm_invitation:parse_invitation(Link),
        %% System Sessions are their jobs' to keep (swarm_jobs).
        false=is_map_key(<<"expires">>,I),
        Session=maps:get(<<"session">>,I),Sessions=maps:get(sessions,S,#{}),
        E=maps:get(Session,Sessions,#{link => null}),
        Linked=case maps:get(link,E) of null -> E#{link := Link};_ -> E end,
        persist(S#{sessions => Sessions#{Session => Linked#{last => now_s()}},
                   forgotten_sessions => maps:remove(Session,maps:get(forgotten_sessions,S,#{}))},S)
    catch _:_ -> {noreply,S} end;
handle_cast(_,S) -> {noreply,S}.
named(undefined,E) -> E;
named(Name,E) -> E#{name => Name}.
persist(S,S) -> {noreply,S};
persist(Next,_) -> ok=swarm_settings:put(saved_sessions,Next),{noreply,Next}.
%% When this Device last took part.
now_s() -> erlang:system_time(second).
%% Older settings kept Device names and the Devices seen per Session: drop them.
prune(#{sessions := Sessions}=S) ->
    maps:remove(names,S#{sessions := maps:map(fun(_,E) -> maps:with([name,link,last,on_air],E) end,Sessions)}).
handle_info(_,S) -> {noreply,S}.
