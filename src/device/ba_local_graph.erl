%% One Device-local diagnostic owner. Operational processes publish sections;
%% readers use one protected table and never call those processes. Session IDs
%% are namespaces within this Device, not separate graph processes.
-module(ba_local_graph).
-behaviour(gen_server).
-export([start_link/0,open/1,publish/3,read/1,snapshot/0]).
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
snapshot() -> gen_server:call(?MODULE,{snapshot,ba_session_scope:current()}).

init([]) ->
    ets:new(?MODULE,[named_table,protected,set,{read_concurrency,true}]),
    {ok,#{}}.
handle_call({snapshot,Scope},_,S) ->
    Copy=ba_session_scope:run(Scope,fun() ->
        case ba_published_state:read(ba_membership_state) of
            {ok,#{value := #{status := #{state := authorized}}}} ->
                [{_,Snapshot}]=ets:lookup(?MODULE,{snapshot,Scope}),{ok,Snapshot};
            _ -> {error,no_authorized_membership}
        end
    end),
    {reply,Copy,S};
handle_call({open,Key},{Owner,_},Owners) ->
    Next=claim(Owner,Key,Owners),
    ets:delete(?MODULE,Key),
    update(Key),
    {reply,ok,Next};
handle_call({publish,Key,Value,Comparable},{Owner,_},Owners) ->
    case owns(Key,Owner,Owners) of
        true ->
            {Revision,Changed}=case ets:lookup(?MODULE,Key) of
                [{Key,Owner,Rev,_,_,Comparable}] -> {Rev,false};
                _ -> {erlang:unique_integer([monotonic,positive]),true}
            end,
            ets:insert(?MODULE,{Key,Owner,Revision,erlang:monotonic_time(millisecond),Value,Comparable}),
            update(Key),
            {reply,{Revision,Changed},Owners};
        false -> {reply,ignored,Owners}
    end.
handle_cast(_,S) -> {noreply,S}.
handle_info({'DOWN',Ref,process,Owner,_},S) ->
    case maps:take(Owner,S) of
        {#{ref := Ref,keys := Keys},Next} ->
            [ets:delete(?MODULE,Key) || Key <- Keys],
            [ba_session_scope:run(Scope,fun() -> ba_published_state:notify(Key) end) || {Scope,Key} <- Keys],
            [update(Key) || Key <- Keys],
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
%% Apply only the fields belonging to the changed section. Unrelated
%% publications do not touch the connection copy; nothing polls or rebuilds it.
update({Scope,Key}) ->
    ba_session_scope:run(Scope,fun() ->
        case ba_connection_map:changed_fields(Key) of
            unchanged -> ok;
            Fields ->
                Old=case ets:lookup(?MODULE,{snapshot,Scope}) of
                    [{_,Value}] -> Value;
                    [] -> #{<<"direct">> => [],<<"neighbours">> => [],<<"relayed">> => [],<<"media">> => [],
                            <<"errors">> => [],<<"audio_measurements">> => #{},<<"audio">> => #{},
                            <<"clock">> => #{<<"synchronized">> => false,<<"ntp_readings">> => 0}}
                end,
                Patched=maps:fold(fun(K,remove,Acc) -> maps:remove(K,Acc);(K,V,Acc) -> Acc#{K => V} end,Old,Fields),
                ets:insert(?MODULE,{{snapshot,Scope},Patched#{<<"at_us">> => erlang:system_time(microsecond)}})
        end
    end).
