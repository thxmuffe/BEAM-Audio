%% What this Device knows about the other Devices of the Session without being told:
%% their name, whether they take playback requests and whether their audio has an
%% error. Nothing here is gossiped: a Device is read once, when first wanted, through
%% the public capabilities read (swarm), and the answer is kept while it is wanted.
%% A read that fails is tried again after ?RETRY_MS.
-module(ba_device_facts).
-behaviour(gen_server).
-export([start_link/0,get/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(RETRY_MS,10000).
-define(READ,#{<<"read">> => <<"capabilities">>,<<"metrics">> => false}).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% The facts known so far about these Devices, keyed by Device. The others are asked for.
get(Devices) ->
    case ba_session_scope:whereis(?MODULE) of
        undefined -> #{};
        Pid -> try gen_server:call(Pid,{get,Devices},100) catch exit:_ -> #{} end
    end.

init([]) -> {ok,#{facts => #{},asked => #{}}}.

handle_call({get,Devices},_,#{facts := Facts,asked := Asked}=S) ->
    Now=erlang:monotonic_time(millisecond),
    Due=[D || D <- Devices,not is_map_key(D,Facts),due(maps:get(D,Asked,undefined),Now)],
    New=maps:from_list([{D,{Now,ask(D)}} || D <- Due]),
    Kept=maps:with(Devices,Facts),
    {reply,Kept,S#{facts := Kept,asked := maps:merge(maps:with(Devices,Asked),New)}};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast(_,S) -> {noreply,S}.

handle_info({swarm,Ref,{reply,Peer,Caps}},#{asked := Asked,facts := Facts}=S) ->
    Device=swarm:peer_id(Peer),
    case maps:find(Device,Asked) of
        {ok,{_,Ref}} ->
            ba_published_state:notify(ba_gossip_view),
            {noreply,S#{facts := Facts#{Device => facts(Caps)},asked := maps:remove(Device,Asked)}};
        _ -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

due(undefined,_) -> true;
due({At,_},Now) -> Now-At>=?RETRY_MS.

ask(Device) ->
    Peer=swarm:peer(swarm:current(),Device),
    {ok,Ref}=swarm:request(Peer,read,?READ),
    Ref.

facts(Caps) ->
    Audio=maps:get(<<"audio">>,Caps,#{}),
    #{<<"name">> => maps:get(<<"device_name">>,Caps,<<>>),
      <<"playback_control">> => maps:get(<<"playback_control">>,Caps,null),
      <<"audio_error">> => lists:any(fun(Row) -> maps:get(<<"state">>,Row,undefined)=:= <<"error">> end,maps:values(Audio))}.
