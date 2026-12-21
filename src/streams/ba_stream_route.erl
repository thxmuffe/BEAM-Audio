%% How a stream reaches another Device: the connectivity configuration handed
%% to the payload's ICE connections (the engine's libjuice) and noticing local
%% network changes.
%% ICE itself (candidates, checks, path choice, STUN, TURN) runs in libjuice;
%% Erlang decides when to connect and carries the descriptions in signed
%% Session messages (ba_media_session).
-module(ba_stream_route).
-export([ice_config/1,interfaces/0]).
-ifdef(TEST).
-export([addresses/1]).
-endif.

%% STUN for public addresses, TURN relays for networks hole punching cannot
%% cross (symmetric carrier NAT, Wi-Fi that isolates its clients). TURN relays
%% and their time-limited credentials come from Reception
%% (ba_reception_sup:turn_servers/0), shared with the gossip paths. Pass hostnames through:
%% libjuice resolves them on its resolver thread and probes the STUN addresses
%% returned by the system. Resolving here and taking only the first address
%% discards other address families before ICE can check them.
%% TURN only for a Peer an earlier connection failed with (ba_reception_sup:relay_needed/1).
ice_config(Peer) ->
    Stun=case ba_settings:app(direct_stun_urls,[]) of
        [First|_] -> {Host,Port}=stun(First),[list_to_binary(Host),Port];
        [] -> undefined
    end,
    Turn=[[unicode:characters_to_binary(H),P,U,W] || #{host := H,port := P,username := U,password := W}
        <- ba_reception_sup:turn_servers(Peer)],
    Config=#{stun => Stun,turn => Turn},
    case ba_local_ip:address() of
        undefined -> Config;
        IP -> Config#{bind_address => list_to_binary(inet:ntoa(IP))}
    end.
stun(Url) ->
    ["stun",Host|Rest]=string:split(binary_to_list(Url),":",all),
    {Host,case Rest of [P] -> list_to_integer(P);[] -> 3478 end}.

%% This Device's usable addresses; a change means its network changed and its
%% connections must be set up again (ICE restart).
interfaces() ->
    case ba_local_ip:address() of
        undefined -> discover_interfaces();
        IP -> [IP]
    end.

discover_interfaces() ->
    {ok,Interfaces}=inet:getifaddrs(),
    addresses(Interfaces).
%% Tunnels (point-to-point: VPNs, Xcode's link to a paired iPhone) come and
%% go on their own; a change there would restart every audio connection.
addresses(Interfaces) ->
    lists:usort([A || {_,Options} <- Interfaces,Flags <- [proplists:get_value(flags,Options,[])],
        lists:member(up,Flags),lists:member(running,Flags),not lists:member(pointtopoint,Flags),
        {addr,A} <- Options,usable(A)]).
usable({127,_,_,_}) -> false;
usable({169,254,_,_}) -> false;
usable({_,_,_,_}) -> true;
usable({16#fe80,_,_,_,_,_,_,_}) -> false;
usable({0,0,0,0,0,0,0,1}) -> false;
usable({_,_,_,_,_,_,_,_}) -> true.
