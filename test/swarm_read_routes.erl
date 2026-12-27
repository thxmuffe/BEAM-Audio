%% Experimental storage for verified incoming reads only. One owner per swarm.
%% The measurement fixture owns the expiry timer.
-module(swarm_read_routes).
-export([new/0,accept/4,lookup/3,sweep/2]).
-define(LIFETIME_MS,60000).

new() -> ets:new(?MODULE,[private,set]).

accept(Table,Key,Rev,Via) ->
    case ets:lookup(Table,Key) of
        [{_,Old,_}] when Old>=Rev -> duplicate;
        _ ->
            true=ets:insert(Table,{Key,Rev,Via}),
            accepted
    end.

lookup(Table,Key,Now) ->
    case ets:lookup(Table,Key) of
        [{_,Rev,Via}] when Rev+?LIFETIME_MS>Now -> {ok,Via};
        _ -> missing
    end.

sweep(Table,Now) ->
    ets:select_delete(Table,[{{'_', '$1', '_'},[{'=<','$1',Now-?LIFETIME_MS}],[true]}]).
