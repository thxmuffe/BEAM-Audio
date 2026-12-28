-module(swarm_device_ice_tests).
-export([getifaddrs/0]).
-include_lib("eunit/include/eunit.hrl").
-define(ICE,'Elixir.ExICE.ICEAgent').
-define(IP,{127,0,0,1}).

%% Supply only loopback without changing VM-wide interface discovery.
getifaddrs() -> {ok,[{"configured",[{flags,[up,running]},{addr,?IP}]}]}.

shared_address_test_() -> {spawn,fun shared_address/0}.

shared_address() ->
    {ok,Socket}=gen_udp:open(0,[binary,{active,false},{ip,?IP}]),
    {ok,Port}=inet:port(Socket),
    URL = <<"stun:127.0.0.1:",(integer_to_binary(Port))/binary>>,
    Options=[{role,controlling},{if_discovery_module,?MODULE},{ice_servers,[#{urls => URL}]}],
    {ok,A}=swarm_ice_agent:start_link(Options),
    {ok,B}=swarm_ice_agent:start_link(Options),
    try
        ?assertNotEqual(?ICE:get_local_credentials(A),?ICE:get_local_credentials(B)),
        PortA=binding(A,Socket),
        PortB=binding(B,Socket),
        ?assertNotEqual(PortA,PortB)
    after
        ?ICE:stop(A),?ICE:stop(B),gen_udp:close(Socket)
    end.

binding(Agent,Socket) ->
    ok=?ICE:gather_candidates(Agent),
    {ok,{?IP,Port,<<1:16,_:16,16#2112A442:32,Tx:12/binary,_/binary>>}}=gen_udp:recv(Socket,0,1500),
    %% STUN Binding success with the observed XOR-MAPPED-ADDRESS.
    ok=gen_udp:send(Socket,?IP,Port,<<16#101:16,12:16,16#2112A442:32,Tx/binary,
        16#20:16,8:16,1:16,(Port bxor 16#2112):16,(16#7F000001 bxor 16#2112A442):32>>),
    receive {ex_ice,Agent,{gathering_state_change,complete}} -> Port
    after 1500 -> error(gather_timeout) end.
