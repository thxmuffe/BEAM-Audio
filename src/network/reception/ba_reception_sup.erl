%% Temporary network workers; the Reception owner reconciles desired connections.
%% A repeatedly crashing worker cannot exhaust a shared restart budget.
-module(ba_reception_sup).
-behaviour(supervisor).
-export([start_link/0,init/1,ensure/2,connections/0,network_changed/0]).
start_link() -> supervisor:start_link({local,?MODULE},?MODULE,[]).
init([]) -> {ok,{#{strategy => one_for_one,intensity => 8,period => 10},[]}}.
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
