%% One peer, or everyone, in one local swarm. The existing Session runtime supplies the
%% scope until join and leave move behind this interface.
-module(swarm).
-export([current/0,neighbours/1,indirect/1,within/2,peer/2,peer_id/1,request/3,await/1,ask/2,reply_handle/1,reply/2]).
-export_type([swarm/0,peer/0,request/0]).

-opaque swarm() :: {swarm,swarm_device_scope:context(),binary() | undefined}.
-opaque peer() :: {peer,swarm(),binary()}.

-spec current() -> swarm().
current() -> {swarm,swarm_device_scope:current(),swarm_session_scope:current()}.

neighbours({swarm,_,_}=Swarm) -> {neighbours,Swarm}.
indirect({swarm,_,_}=Swarm) -> {indirect,Swarm}.
within({swarm,Device,Scope},Fun) -> within(Device,Scope,Fun).

-spec peer(swarm(),binary()) -> peer().
peer({swarm,_,_}=Swarm,Id) -> {peer,Swarm,Id}.

-spec peer_id(peer()) -> binary().
peer_id({peer,_,Id}) -> Id.

%% A question to one peer or to the whole swarm, answered by {swarm,Ref,Event}
%% messages to the caller. Options for the swarm: idle_ms and timeout_ms bound the
%% wait; until ends it early at that many answers, or once every neighbour named
%% in a graph has answered (neighbours).
%%
%% Swarm: {reply,Peer,Answer} for each Device heard, this one included, when the
%% collection ends; then {done,ok} or {done,Reason}. Who did not answer is unknown.
%% The collection ends with a caller that is killed.
%% Peer: one terminal event. The local Ref survives the read's wire-level retry.
%% Keep the blocking adapter off the caller's mailbox and in the peer's scope.
-spec request(peer(),read,map()) -> {ok,reference()};
             (swarm(),swarm_collection:kind(),#{idle_ms := pos_integer(),timeout_ms := pos_integer(),
                                             until => pos_integer() | neighbours | infinity}) -> {ok,reference()}.
request({peer,{swarm,Device,Scope},Id}=Peer,read,Read) ->
    Owner=self(),Ref=make_ref(),
    spawn(fun() ->
        Result=within(Device,Scope,fun() -> swarm_reads:read(Id,Read,5000) end),
        Event=case Result of
            {ok,Value} -> {reply,Peer,Value};
            {error,Reason} -> {done,Reason}
        end,
        Owner ! {swarm,Ref,Event}
    end),
    {ok,Ref};
request({swarm,Device,Scope}=Swarm,Question,#{idle_ms := Idle,timeout_ms := Max}=Options)
        when is_integer(Idle),Idle>0,is_integer(Max),Max>0 ->
    true=Max=<swarm_collection:max_ms(),
    Owner=self(),Ref=make_ref(),
    spawn_link(fun() ->
        Result=try within(Device,Scope,fun() ->
                swarm_collection:collect(Question,Idle,Max,maps:get(until,Options,infinity)) end)
            catch _:_ -> {error,unavailable} end,
        Done=case Result of
            {ok,Rows} ->
                [Owner ! {swarm,Ref,{reply,peer(Swarm,Id),maps:remove(id,Row)}} || #{id := Id}=Row <- Rows],ok;
            {error,Reason} -> Reason
        end,
        unlink(Owner),
        Owner ! {swarm,Ref,{done,Done}}
    end),
    {ok,Ref}.

%% Ask everyone in the current swarm and wait for the end.
ask(Question,Options) ->
    {ok,Ref}=request(current(),Question,Options),await(Ref).

%% Wait for a question to the whole swarm to end.
-spec await(reference()) -> {ok,[{peer(),map()}]} | {error,term()}.
await(Ref) -> await(Ref,[]).
await(Ref,Replies) ->
    receive
        {swarm,Ref,{reply,Peer,Answer}} -> await(Ref,[{Peer,Answer}|Replies]);
        {swarm,Ref,{done,ok}} -> {ok,lists:reverse(Replies)};
        {swarm,Ref,{done,Reason}} -> {error,Reason}
    end.

%% The receiving adapter binds the return address and wire ID in Send.
%% Preserve its scope even if another local process supplies the result.
-opaque request() :: {reply,swarm(),fun((term()) -> ok)}.

-spec reply_handle(fun((term()) -> ok)) -> request().
reply_handle(Send) -> {reply,current(),Send}.

-spec reply(request(),term()) -> ok.
reply({reply,{swarm,Device,Scope},Send},Result) ->
    within(Device,Scope,fun() -> Send(Result) end).

within(Device,Scope,Fun) ->
    swarm_device_scope:run(Device,fun() -> swarm_session_scope:run(Scope,Fun) end).
