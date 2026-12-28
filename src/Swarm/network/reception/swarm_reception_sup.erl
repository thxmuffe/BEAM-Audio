%% Temporary network workers; the Reception owner reconciles desired connections.
%% A repeatedly crashing worker cannot exhaust a shared restart budget.
-module(swarm_reception_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,ensure/2,connections/0,network_changed/0,turn/2,turn_servers/0,turn_servers/1,relay_needed/1]).
start_link() -> swarm_device_scope:supervisor(?MODULE,[]).
init({Device,[]}) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    %% TURN relays each Reception offers, with credentials that expire.
    swarm_device_scope:new_table(swarm_turn,[named_table,public,set]),
    swarm_device_scope:new_table(swarm_turn_need,[named_table,public,set]),
    {ok,{#{strategy => one_for_one,intensity => 8,period => 10},[]}}.

%% A Reception's TURN relays (swarm_reception_connection), replacing earlier ones.
turn(URL,Servers) -> ets:insert(swarm_device_scope:table(swarm_turn),{URL,Servers}),ok.
%% Every unexpired TURN relay, as #{host,port,username,password}; both audio
%% (ba_stream_ice) and gossip paths (swarm_direct_path) use them.
turn_servers() ->
    Now=erlang:system_time(second),
    try [maps:without([expires],T) || {_,Servers} <- ets:tab2list(swarm_device_scope:table(swarm_turn)),#{expires := E}=T <- Servers,E>Now]
    catch error:badarg -> [] end.
%% A relay port is scarce (one per ICE agent that gathers it), so a connection to
%% Peer first tries without TURN. Only after one to it failed or timed out, or
%% this Device's network changed under a working one, do later ones, for
%% ?RELAY_NEEDED_MS, offer the relays too.
-define(RELAY_NEEDED_MS,600000).
-define(RELAY_NEEDED_MAX,4096).
relay_needed(Peer) ->
    try
        case ets:info(swarm_device_scope:table(swarm_turn_need),size)>= ?RELAY_NEEDED_MAX of true -> ets:delete_all_objects(swarm_device_scope:table(swarm_turn_need));false -> ok end,
        ets:insert(swarm_device_scope:table(swarm_turn_need),{Peer,erlang:monotonic_time(millisecond)+?RELAY_NEEDED_MS}),ok
    catch error:badarg -> ok end.
turn_servers(Peer) ->
    try ets:lookup(swarm_device_scope:table(swarm_turn_need),Peer) of
        [{_,Until}] -> case erlang:monotonic_time(millisecond)<Until of true -> turn_servers();false -> [] end;
        [] -> []
    catch error:badarg -> [] end.
ensure(URL,Options) ->
    case supervisor:start_child(swarm_device_scope:ref(?MODULE),#{id => URL,start => {swarm_reception_connection,start_link,[Options]},restart => temporary}) of
        {ok,P} -> P;
        {error,{already_started,P}} -> P;
        {error,already_present} ->
            case supervisor:restart_child(swarm_device_scope:ref(?MODULE),URL) of {ok,P} -> P;_ -> undefined end;
        {error,_} -> undefined
    end.
%% The host saw the network path change: every Reception connection is
%% replaced at once (swarm_reception_connection).
network_changed() -> [gen_server:cast(P,network_changed) || P <- maps:values(connections())],ok.
connections() ->
    try maps:from_list([{URL,P} || {URL,P,_,_} <- supervisor:which_children(swarm_device_scope:ref(?MODULE)),is_pid(P)])
    catch exit:_ -> #{} end.
