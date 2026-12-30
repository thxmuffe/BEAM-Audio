%% Groups of this Device and the repair of their records, for swarm_gossip. A
%% record of group delivery is not on the river, so members compare what they
%% hold: one member neighbour at a time is told the fingerprints, and asks for
%% those it lacks. This also serves a member that joins late or restarts.
-module(swarm_gossip_group).
-export([members/2,offer/1,repair/5]).

%% 16 bytes each: 60 fit a datagram.
-define(PER_MESSAGE,60).

members(Group,S) ->
    lists:usort(lists:append([maps:get(Group,Groups,[]) || Groups <- maps:values(maps:get(groups,S,#{}))])).

offer(S) ->
    Ids=lists:usort(lists:append([maps:keys(G) || G <- maps:values(maps:get(groups,S,#{}))])),
    Connected=case Ids of [] -> [];_ -> swarm_direct_path:connected() end,
    [case [P || P <- Connected,lists:member(P,members(Group,S))] of
        [] -> ok;
        Peers ->
            Peer=lists:nth(rand:uniform(length(Peers)),Peers),
            [send(Peer,<<"group_have">>,Group,Fps,S) || Fps <- chunks(maps:keys(held(Group,S)))]
    end || Group <- Ids],
    ok.

repair(Kind,Group,Data,Peer,S) ->
    case lists:member(Peer,members(Group,S)) andalso swarm_direct_path:connected(Peer) of
        true ->
            Asked=[F || <<F:16/binary>> <= Data],
            Held=held(Group,S),
            case Kind of
                <<"group_have">> ->
                    [send(Peer,<<"group_want">>,Group,Fps,S) || Fps <- chunks(Asked--maps:keys(Held))];
                <<"group_want">> ->
                    [swarm_gossip_send:send_copies(group,forwarded,maps:get(F,Held),[Peer],S)
                        || F <- Asked,is_map_key(F,Held)]
            end,
            S;
        false -> S
    end.

held(Group,#{records := Records}) ->
    maps:from_list([{swarm_gossip_river:fingerprint(Packet),Record} ||
        #{topic := Topic,packet := Packet,value := #{<<"group">> := G}}=Record <- maps:values(Records),
        G=:=Group,swarm_gossip_record:delivery(swarm_gossip_record:topic(Topic))=:=group]).

send(Peer,Kind,Group,Fps,S) ->
    swarm_gossip_send:send_record(Peer,#{<<"kind">> => Kind,<<"group">> => Group,
                                        <<"record">> => {bytes,iolist_to_binary(Fps)}},S).

chunks([]) -> [];
chunks(List) when length(List)=<?PER_MESSAGE -> [List];
chunks(List) -> {Head,Rest}=lists:split(?PER_MESSAGE,List),[Head|chunks(Rest)].
