%% Publication API for the one Device-local graph. A read never calls an owner.
-module(ba_published_state).
-export([open/1,publish/2,publish/3,read/1,read/2,get/3,read_shared/1,subscribe/1,unsubscribe/1,notify/1,notify/2,notify_all/1]).

%% Publication and change-subscription API. Storage and
%% publisher lifetime now belong exclusively to the Device's local graph.
open(Key) -> ba_local_graph:open(Key).

publish(Key,Value) -> publish(Key,Value,Value).
publish(Key,Value,Comparable) ->
    case ba_local_graph:publish(Key,Value,Comparable) of
        {Revision,true} -> notify(Key,Revision);
        _ -> ok
    end.

%% Publish an invalidation when the owner already maintains a readable ETS view.
notify(Key) -> notify(Key,undefined).
%% Subscribers get Revision in the message. A reading that nobody keeps may travel there instead.
notify(Key,Revision) ->
    Scope=ba_session_scope:current(),
    [Pid ! {published_state,Scope,Key,Revision} ||
        Pid <- pg:get_local_members(?MODULE,{Scope,Key})],ok.

%% For a process outside any Session scope (Device settings): tell the
%% subscribers to Key in every scope.
notify_all(Key) ->
    Groups=try pg:which_groups(?MODULE) catch error:badarg -> [] end,
    [Pid ! {published_state,Scope,Key,undefined} ||
        {Scope,K} <- Groups,K=:=Key,Pid <- pg:get_local_members(?MODULE,{Scope,K})],ok.

read(Key) -> ba_local_graph:read({ba_session_scope:current(),Key}).
%% The value at Path inside a section; Default when the section or any step is absent.
get(Key,Path,Default) ->
    case read(Key) of
        {ok,#{value := Value}} -> step(Path,Value,Default);
        unknown -> Default
    end.
step([],Value,_) -> Value;
step([Field|Rest],Map,Default) when is_map(Map) ->
    case maps:find(Field,Map) of
        {ok,Next} -> step(Rest,Next,Default);
        error -> Default
    end;
step(_,_,Default) -> Default.

read_shared(Key) -> ba_local_graph:read({undefined,Key}).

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
