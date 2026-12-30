%% A live selector is scoped to one Device and swarm. A snapshot is an
%% ordinary immutable Erlang value, with no subscription or release step.
-module(swarm_group).
-export([protocol/3,resolve/2,snapshot/1,members/1,map/2,unanswered/1,selection/2,read/3]).

protocol({Scope,Swarm},Name,Versions) when Scope=:=neighbours;Scope=:=indirect ->
    Vs=lists:usort(Versions),
    ok=swarm_protocol:validate_offer(Name,Vs),
    {protocol,Scope,Swarm,Name,Vs}.

resolve({protocol,indirect,Swarm,Name,Vs},Ms) when is_integer(Ms),Ms>0,Ms=<5000 ->
    swarm:within(Swarm,fun() ->
        Offer=#{<<"read">> => <<"protocol">>,<<"protocol">> => Name,<<"versions">> => Vs},
        Results=ask(swarm_gossip_heard:indirect(16),Offer,Ms),
        Answers=maps:map(fun(_, {ok,N}) -> N;(_, {error,_}) -> unknown end,Results),
        {resolved,Swarm,Name,Answers}
    end);
resolve({protocol,neighbours,Swarm,Name,Vs},Ms) when is_integer(Ms),Ms>0,Ms=<5000 ->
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

%% The snapshot may have been taken in another local Device or swarm.
map(Fun,{snapshot,Swarm,_,_}=Snapshot) ->
    swarm:within(Swarm,fun() -> lists:map(Fun,members(Snapshot)) end).

unanswered({snapshot,_,_,Answers}) ->
    lists:sort([P || {P,unknown} <- maps:to_list(Answers)]).

selection({snapshot,_,_,Answers},Peer) -> maps:get(Peer,Answers,absent).

%% Use the frozen scope and identities. Each Device still authorizes the read.
read({snapshot,Swarm,_,_}=Snapshot,Read,Ms) when is_map(Read),is_integer(Ms),Ms>0,Ms=<5000 ->
    swarm:within(Swarm,fun() -> ask(members(Snapshot),Read,Ms) end).

ask(Ids,Read,Ms) ->
    Deadline=erlang:monotonic_time(millisecond)+Ms,
    Ask=fun(Id) ->
        case Deadline-erlang:monotonic_time(millisecond) of
            Left when Left>0 -> swarm_reads:read(Id,Read,Left);
            _ -> {error,timeout}
        end
    end,
    Width=case swarm_gossip_work:diagnostic(Read) of true -> swarm_collection_limits:limit(history);false -> 16 end,
    maps:from_list(swarm_parallel:map(Ask,Ids,Width)).
