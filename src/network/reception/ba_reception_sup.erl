%% Temporary network workers; the Reception owner reconciles desired connections.
%% A repeatedly crashing worker cannot exhaust a shared restart budget.
-module(ba_reception_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,ensure/2,connections/0,network_changed/0,turn/2,turn_servers/0]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) ->
    %% TURN relays each Reception offers, with credentials that expire.
    ets:new(ba_turn,[named_table,public,set]),
    {ok,{#{strategy => one_for_one,intensity => 8,period => 10},[]}}.

%% A Reception's TURN relays (ba_reception_connection), replacing earlier ones.
turn(URL,Servers) -> ets:insert(ba_turn,{URL,Servers}),ok.
%% Every unexpired TURN relay, as #{host,port,username,password}; both audio
%% (ba_audio_route) and gossip paths (ba_direct_path) use them.
turn_servers() ->
    Now=erlang:system_time(second),
    try [maps:without([expires],T) || {_,Servers} <- ets:tab2list(ba_turn),#{expires := E}=T <- Servers,E>Now]
    catch error:badarg -> [] end.
ensure(URL,Options) ->
    case supervisor:start_child(?MODULE,#{id => URL,start => {ba_reception_connection,start_link,[Options]},restart => temporary}) of
        {ok,P} -> P;
        {error,{already_started,P}} -> P;
        {error,already_present} ->
            case supervisor:restart_child(?MODULE,URL) of {ok,P} -> P;_ -> undefined end;
        {error,_} -> undefined
    end.
%% The host saw the network path change: every Reception connection is
%% replaced at once (ba_reception_connection).
network_changed() -> [gen_server:cast(P,network_changed) || P <- maps:values(connections())],ok.
connections() ->
    try maps:from_list([{URL,P} || {URL,P,_,_} <- supervisor:which_children(?MODULE),is_pid(P)])
    catch exit:_ -> #{} end.
