%% A peer in one local swarm. The existing Session runtime supplies the
%% scope until join and leave move behind this interface.
-module(swarm).
-export([current/0,peer/2,peer_id/1,request/3,reply_handle/1,reply/2]).
-export_type([swarm/0,peer/0,request/0]).

-opaque swarm() :: {swarm,binary() | undefined}.
-opaque peer() :: {peer,swarm(),binary()}.

-spec current() -> swarm().
current() -> {swarm,ba_session_scope:current()}.

-spec peer(swarm(),binary()) -> peer().
peer({swarm,_}=Swarm,Id) -> {peer,Swarm,Id}.

-spec peer_id(peer()) -> binary().
peer_id({peer,_,Id}) -> Id.

%% One terminal event. The local Ref survives the read's wire-level retry.
%% Keep the blocking adapter off the caller's mailbox and in the peer's scope.
-spec request(peer(),read,map()) -> {ok,reference()}.
request({peer,{swarm,Scope},Id}=Peer,read,Read) ->
    Owner=self(),Ref=make_ref(),
    spawn(fun() ->
        Result=ba_session_scope:run(Scope,fun() -> swarm_reads:read(Id,Read,5000) end),
        Event=case Result of
            {ok,Value} -> {reply,Peer,Value};
            {error,Reason} -> {done,Reason}
        end,
        Owner ! {swarm,Ref,Event}
    end),
    {ok,Ref}.

%% The receiving adapter binds the return address and wire ID in Send.
%% Preserve its scope even if another local process supplies the result.
-opaque request() :: {reply,swarm(),fun((term()) -> ok)}.

-spec reply_handle(fun((term()) -> ok)) -> request().
reply_handle(Send) -> {reply,current(),Send}.

-spec reply(request(),term()) -> ok.
reply({reply,{swarm,Scope},Send},Result) ->
    ba_session_scope:run(Scope,fun() -> Send(Result) end).
