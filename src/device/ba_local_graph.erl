%% One Device-local diagnostic owner. Operational processes publish sections;
%% readers use one protected table and never call those processes. Session IDs
%% are namespaces within this Device, not separate graph processes.
-module(ba_local_graph).
-behaviour(gen_server).
-export([start_link/0,open/1,publish/3,read/1,snapshot/0,changed/0]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

start_link() -> gen_server:start_link({local,?MODULE},?MODULE,[],[]).
open(Key) -> gen_server:call(?MODULE,{open,{ba_session_scope:current(),Key}}).
publish(Key,Value,Comparable) ->
    gen_server:call(?MODULE,{publish,{ba_session_scope:current(),Key},Value,Comparable}).
read(Key) ->
    try ets:lookup(?MODULE,Key) of
        [{Key,Owner,Revision,At,Value,_}] ->
            case is_process_alive(Owner) of
                true -> {ok,#{revision => Revision,observed_at_ms => At,value => Value}};
                false -> unknown
            end;
        [] -> unknown
    catch error:badarg -> unknown end.
snapshot() ->
    Key={snapshot,ba_session_scope:current()},
    try ets:lookup(?MODULE,Key) of
        [{Key,Snapshot}] -> Snapshot;
        [] -> {error,no_authorized_membership}
    catch error:badarg -> {error,local_graph_unavailable} end.
changed() -> gen_server:cast(?MODULE,{changed,ba_session_scope:current()}).

init([]) ->
    ets:new(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    erlang:send_after(1000,self(),sample),
    {ok,#{}}.
handle_call({open,Key},{Owner,_},Owners) ->
    Next=claim(Owner,Key,Owners),
    ets:delete(?MODULE,Key),
    refresh(element(1,Key)),
    {reply,ok,Next};
handle_call({publish,Key,Value,Comparable},{Owner,_},Owners) ->
    case owns(Key,Owner,Owners) of
        true ->
            {Revision,Changed}=case ets:lookup(?MODULE,Key) of
                [{Key,Owner,Rev,_,_,Comparable}] -> {Rev,false};
                _ -> {erlang:unique_integer([monotonic,positive]),true}
            end,
            ets:insert(?MODULE,{Key,Owner,Revision,erlang:monotonic_time(millisecond),Value,Comparable}),
            refresh(element(1,Key)),
            {reply,{Revision,Changed},Owners};
        false -> {reply,ignored,Owners}
    end.
handle_cast({changed,Scope},S) -> refresh(Scope),{noreply,S}.
handle_info(sample,S) ->
    %% Native counters already arrive in bounded pushes. This only samples
    %% readable transport/clock tables and ages meters; no owner or network calls.
    [refresh(Scope) || Scope <- scopes(S)],
    erlang:send_after(1000,self(),sample),
    {noreply,S};
handle_info({'DOWN',Ref,process,Owner,_},S) ->
    case maps:take(Owner,S) of
        {#{ref := Ref,keys := Keys},Next} ->
            [ets:delete(?MODULE,Key) || Key <- Keys],
            [ba_session_scope:run(Scope,fun() -> ba_published_state:notify(Key) end) || {Scope,Key} <- Keys],
            [refresh(Scope) || Scope <- lists:usort([Scope || {Scope,_} <- Keys])],
            {noreply,Next};
        _ -> {noreply,S}
    end.

claim(Owner,Key,Owners) ->
    %% Replacing a publisher revokes the old owner before its DOWN arrives.
    Cleared=maps:map(fun(_,V=#{keys := Keys}) -> V#{keys := lists:delete(Key,Keys)} end,Owners),
    Entry=maps:get(Owner,Cleared,#{keys => []}),
    WithRef=case Entry of #{ref := _} -> Entry;_ -> Entry#{ref => monitor(process,Owner)} end,
    Cleared#{Owner => WithRef#{keys := [Key|maps:get(keys,WithRef)]}}.
owns(Key,Owner,Owners) ->
    case maps:find(Owner,Owners) of
        {ok,#{keys := Keys}} -> lists:member(Key,Keys);
        error -> false
    end.
scopes(Owners) -> lists:usort([Scope || #{keys := Keys} <- maps:values(Owners),{Scope,_} <- Keys]).
refresh(Scope) ->
    Snapshot=ba_session_scope:run(Scope,fun ba_connection_map:build_snapshot/0),
    case Snapshot of
        {error,no_authorized_membership} -> ets:delete(?MODULE,{snapshot,Scope});
        {ok,_} -> ets:insert(?MODULE,{{snapshot,Scope},Snapshot})
    end.
