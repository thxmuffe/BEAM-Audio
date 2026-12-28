%% A locally assigned bind address supplied at Device startup. A configured
%% address replaces interface discovery; ICE still verifies the actual path.
-module(swarm_local_ip).
-export([configure/0,address/0,getifaddrs/0]).

configure() ->
    case os:getenv("BA_LOCAL_IP") of
        false -> application:unset_env(ba_device,local_ip);
        Value ->
            case inet:parse_strict_address(Value) of
                {ok,{0,0,0,0}} -> {error,{invalid_local_ip,"BA_LOCAL_IP"}};
                %% ExICE does not gather addresses in ::/96 (use 127.0.0.1 for loopback).
                {ok,{0,0,0,0,0,0,_,_}} -> {error,{invalid_local_ip,"BA_LOCAL_IP"}};
                {ok,IP} -> application:set_env(ba_device,local_ip,IP);
                {error,_} -> {error,{invalid_local_ip,"BA_LOCAL_IP"}}
            end
    end.

address() -> application:get_env(ba_device,local_ip,undefined).

%% ExICE's discovery callback. The OS still has to bind this address.
getifaddrs() -> {ok,[{"configured",[{flags,[up,running]},{addr,address()}]}]}.
