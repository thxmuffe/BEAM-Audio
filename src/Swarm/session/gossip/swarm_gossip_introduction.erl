%% Neighbour searches (DESIGN "neighbours"): a Device looking for more
%% neighbours sends a search a few hops out, to a couple of random neighbours
%% at each hop. A Device that hears it may call back (swarm_session); the search
%% itself is never kept. Runs inside the gossip process, on its state.
-module(swarm_gossip_introduction).
-export([start/3,heard/5,max_hops/0]).
-define(INTRODUCTION_HOPS,3).
-define(INTRODUCTION_FANOUT,2).
-define(INTRODUCTION_SPREAD_MS,250).
-define(MAX_INTRODUCTIONS,64).

max_hops() -> ?INTRODUCTION_HOPS.
%% This Device's own search, signed (Packet) and sent to Peer.
start(Peer,Packet,S) -> forward([Peer],?INTRODUCTION_HOPS,Packet,S).

%% Deduplicate by author and search ID. A later spare can carry the same
%% search into another part of the graph without inviting a second callback.
heard(Peer,Hops,Packet,#{author := Origin,topic := <<"neighbour_search:",Search/binary>>,
        revision := Rev},#{id := Id,introductions := Seen}=S)
        when Origin=/=Id,map_size(Seen)<?MAX_INTRODUCTIONS ->
    Key={Origin,Search},
    case is_map_key(Key,Seen) of
        true -> S;
        false ->
            #{lifetime := Lifetime}=swarm_gossip_record:topic(<<"neighbour_search:",Search/binary>>),
            erlang:send_after(Lifetime,self(),{expire_introduction,Key}),
            [gen_server:cast(swarm_session_scope:ref(swarm_session),{introduction,Origin,Search}) || Peer=/=Origin],
            case Hops>0 andalso utc()-Rev<?INTRODUCTION_SPREAD_MS of
                true ->
                    Next=swarm_direct_path:connected()--[Peer,Origin],
                    Selected=lists:sublist(lists:sort([{rand:uniform(),N} || N <- Next]),?INTRODUCTION_FANOUT),
                    forward([N || {_,N} <- Selected],Hops-1,Packet,S);
                false -> ok
            end,
            S#{introductions := Seen#{Key => true}}
    end;
heard(_,_,_,_,S) -> S.

forward([],_,_,_) -> ok;
forward(Peers,Hops,Packet,S) ->
    Sealed=swarm_gossip_send:seal((swarm_gossip_send:frame(introduce,Packet))#{<<"hops">> => Hops},S),
    [swarm_gossip_send:send_datagram(Peer,Sealed) || Peer <- Peers],ok.

utc() -> erlang:system_time(millisecond).
