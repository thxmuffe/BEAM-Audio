%% What a Device says again after a restart, saved: its own promises and the
%% Session settings, its own or another's, kept on disk per Session.
%% One file writer per Session slot. Signing and forwarding never wait for disk.
-module(swarm_gossip_store).
-behaviour(gen_server).
-export([start_link/0,forget/1,flush/0]).
-export([maybe_save/4,put_back/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-define(OWN_SESSIONS,32).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% Joining or restarting gossip reads the last saved records once. Binding the
%% current gossip process also prevents a late write from restoring forgotten data.
restore(Session) ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> records(Session,load());
        Pid -> gen_server:call(Pid,{restore,Session})
    end.
flush() ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> ok;
        Pid -> gen_server:call(Pid,flush)
    end.
forget(Session) ->
    case swarm_session_scope:whereis(?MODULE) of
        undefined -> All=load(),persist(All,maps:remove(Session,All));
        Pid -> gen_server:call(Pid,{forget,Session})
    end.

init([]) ->
    All=try load() catch _:Reason -> logger:warning("Own gossip could not be read: ~p",[Reason]),#{} end,
    {ok,#{records => All,owner => undefined}}.

handle_call(flush,_,S) -> {reply,ok,S};
handle_call({restore,Session},{Pid,_},#{records := All}=S) ->
    {reply,records(Session,All),S#{owner := {Pid,Session}}};
handle_call({forget,Session},_,#{records := All,owner := Owner}=S) ->
    Rest=maps:remove(Session,All),
    Next=case Owner of {_,Session} -> undefined;_ -> Owner end,
    case persist(All,Rest) of
        ok -> {reply,ok,S#{records := Rest,owner := Next}};
        Error -> {reply,Error,S#{owner := Next}}
    end.
handle_cast({remember,Pid,Session,Key,Packet,At},#{owner := {Pid,Session},records := All}=S) ->
    Existing=records(Session,All),
    Others=lists:sublist(lists:reverse(lists:keysort(2,[{K,maps:get(at,V,0)}
        || {K,V} <- maps:to_list(maps:remove(Session,All))])),?OWN_SESSIONS-1),
    Next=(maps:with([K || {K,_} <- Others],All))#{Session => #{records => Existing#{Key => Packet},at => At}},
    case persist(All,Next) of
        ok -> {noreply,S#{records := Next}};
        {error,Reason} -> logger:warning("Own gossip could not be saved: ~p",[Reason]),{noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.
handle_info(_,S) -> {noreply,S}.

records(Session,All) -> maps:get(records,maps:get(Session,All,#{}),#{}).
load() -> swarm_device_store:load(gossip_own,#{}).
persist(All,All) -> ok;
persist(_,Next) ->
    try swarm_stall:measure({swarm_device_store,save,2},fun() -> swarm_device_store:save(gossip_own,Next) end)
    catch _:Reason -> {error,Reason} end.

%% ---- Saved records, inside the gossip process -----------------------------------------
%% A Device remembers its own word (topics that never expire and are not
%% addressed to one Device) and every Session setting it holds. They are put back,
%% signed as they were, when its Session starts again. A newer record from anyone
%% still wins. Others' other records are not saved.
remembered(#{subject := Kind,lifetime := Life}=Definition) ->
    maps:get(remember,Definition,Life=:=infinity andalso Kind=/=device).
maybe_save(Definition,Key,Packet,S) ->
    case remembered(Definition) of
        false -> ok;
        true ->
            #{context := #{session := Session}}=S,
            gen_server:cast(swarm_session_scope:ref(?MODULE),
                {remember,self(),Session,key_id(Key),Packet,erlang:system_time(millisecond)})
    end.
put_back(#{id := Id,context := #{session := Session}=C}=S) ->
    Saved=try restore(Session) catch _:_ -> #{} end,
    Restored=maps:fold(fun(_,Packet,Acc) ->
        case swarm_gossip_record:check(Packet,C,erlang:system_time(millisecond)) of
            {ok,#{author := Author,subject := Subj,topic := Topic}=Record} ->
                Definition=swarm_gossip_record:topic(Topic),
                case remembered(Definition) andalso (Author=:=Id orelse is_map_key(copied,Definition)) of
                    true -> swarm_gossip_table:store({Author,Subj,Topic},Record#{packet => Packet},Acc);
                    false -> Acc
                end;
            _ -> Acc
        end
    end,S,Saved),
    [gen_server:cast(swarm_session_scope:ref(swarm_session),gossip_changed) || map_size(Saved)>0],
    Restored.
key_id(Key) -> binary:encode_hex(binary:part(crypto:hash(sha256,term_to_binary(Key)),0,16)).