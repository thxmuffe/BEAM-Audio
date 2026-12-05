%% One protected copy per owner and Session. A read never calls the owner.
-module(ba_published_state).
-export([open/1,publish/2,publish/3,read/1,read/2,read_shared/1,subscribe/1,unsubscribe/1,notify/1]).

open(Key) -> ba_session_scope:new_table(Key,[named_table,protected,set,{read_concurrency,true}]).

publish(Key,Value) -> publish(Key,Value,Value).
publish(Key,Value,Comparable) ->
    Table=ba_session_scope:table(Key),
    case ets:info(Table,owner) of
        Owner when Owner=:=self() ->
            Now=erlang:monotonic_time(millisecond),
            case ets:lookup(Table,value) of
                [{value,Revision,_,_,Comparable}] ->
                    ets:insert(Table,{value,Revision,Now,Value,Comparable}),ok;
                _ ->
                    Revision=erlang:unique_integer([monotonic,positive]),
                    ets:insert(Table,{value,Revision,Now,Value,Comparable}),
                    notify(Key,Revision)
            end;
        _ -> ok
    end.

%% Publish an invalidation when the owner already maintains a readable ETS view.
notify(Key) -> notify(Key,undefined).
notify(Key,Revision) ->
    Scope=ba_session_scope:current(),
    [Pid ! {published_state,Scope,Key,Revision} ||
        Pid <- pg:get_local_members(?MODULE,{Scope,Key})],ok.

read(Key) -> read_table(ba_session_scope:table(Key)).
%% A Device-wide publication is a named table, even for a Session worker.
read_shared(Key) -> read_table(Key).

read_table(Table) ->
    try ets:lookup(Table,value) of
        [{value,Revision,At,Value,_}] -> {ok,#{revision => Revision,observed_at_ms => At,value => Value}};
        [] -> unknown
    catch error:badarg -> unknown end.

%% The refresh owner controls the cadence and coalesces outstanding requests.
read(Key,RefreshOwner) ->
    Copy=read(Key),
    gen_server:cast(ba_session_scope:ref(RefreshOwner),{refresh_published_state,Key}),
    Copy.

%% Join before reading so a publication during subscription is either in the
%% returned copy or in the caller's mailbox. Revisions identify duplicates.
subscribe(Key) ->
    Group={ba_session_scope:current(),Key},
    case lists:member(self(),pg:get_local_members(?MODULE,Group)) of
        true -> ok;
        false -> ok=pg:join(?MODULE,Group,self())
    end,
    read(Key).

unsubscribe(Key) ->
    _=pg:leave(?MODULE,{ba_session_scope:current(),Key},self()),ok.
