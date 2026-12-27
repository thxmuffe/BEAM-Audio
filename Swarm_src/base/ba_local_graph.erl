%% The store behind ba_published_state: operational processes publish
%% sections; readers use one protected table and never call those processes.
%% Session IDs are namespaces within this Device, not separate processes.
-module(ba_local_graph).
-behaviour(gen_server).
-export([start_link/0,open/1,publish/3,read/1]).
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
init([]) ->
    ets:new(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {ok,#{}}.
handle_call({open,Key},{Owner,_},Owners) ->
    Next=claim(Owner,Key,Owners),
    ets:delete(?MODULE,Key),
    {reply,ok,Next};
handle_call({publish,Key,Value,Comparable},{Owner,_},Owners) ->
    case owns(Key,Owner,Owners) of
        true ->
            {Revision,Changed}=case ets:lookup(?MODULE,Key) of
                [{Key,Owner,Rev,_,_,Comparable}] -> {Rev,false};
                _ -> {erlang:unique_integer([monotonic,positive]),true}
            end,
            ets:insert(?MODULE,{Key,Owner,Revision,erlang:monotonic_time(millisecond),Value,Comparable}),
            {reply,{Revision,Changed},Owners};
        false -> {reply,ignored,Owners}
    end.
handle_cast(_,S) -> {noreply,S}.
handle_info({'DOWN',Ref,process,Owner,_},S) ->
    case maps:take(Owner,S) of
        {#{ref := Ref,keys := Keys},Next} ->
            [ets:delete(?MODULE,Key) || Key <- Keys],
            [ba_session_scope:run(Scope,fun() -> ba_published_state:notify(Key) end) || {Scope,Key} <- Keys],
            {noreply,Next};
        _ -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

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
