%% A live selector is scoped to one Device and swarm. A snapshot is an
%% ordinary immutable Erlang value, with no subscription or release step.
-module(swarm_group).
-export([protocol/3,resolve/2,snapshot/1,members/1,unanswered/1,selection/2]).

protocol({neighbours,Swarm},Name,Versions) ->
    Vs=lists:usort(Versions),
    ok=swarm_protocol:validate_offer(Name,Vs),
    {protocol,Swarm,Name,Vs}.

resolve({protocol,Swarm,Name,Vs},Ms) when is_integer(Ms),Ms>0,Ms=<5000 ->
    swarm:within(Swarm,fun() ->
        try gen_server:call(swarm_session_scope:ref(swarm_gossip),{negotiate,Name,Vs,Ms},Ms+1000) of
            {error,_}=Error -> Error;
            Answers -> {resolved,Swarm,Name,Answers}
        catch
            exit:{timeout,_} -> {error,timeout};
            exit:{noproc,_} -> {error,no_session}
        end
    end).

snapshot({neighbours,Swarm}) ->
    Peers=swarm:within(Swarm,fun swarm_direct_path:connected/0),
    {snapshot,Swarm,neighbours,maps:from_keys(Peers,member)};
snapshot({resolved,Swarm,Name,Answers}) -> {snapshot,Swarm,Name,Answers}.

members({snapshot,_,_,Answers}) ->
    lists:sort([P || {P,V} <- maps:to_list(Answers),V=/=unknown,V=/=0]).

unanswered({snapshot,_,_,Answers}) ->
    lists:sort([P || {P,unknown} <- maps:to_list(Answers)]).

selection({snapshot,_,_,Answers},Peer) -> maps:get(Peer,Answers,absent).
