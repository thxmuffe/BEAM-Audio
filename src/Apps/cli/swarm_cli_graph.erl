%% Network coverage, neighbour connectivity and clock checks.
-module(swarm_cli_graph).
-export([coverage/2,joined/2,settled/2,reach/2,parts/2,edges/2,label/2,check/3,fmt/2]).

%% Even a complete set of known reports may omit an undiscovered Device.
coverage(#{<<"devices">> := Devices,<<"coverage">> := Coverage}=Graph,Expect) ->
    Missing=maps:get(<<"missing">>,Coverage),
    Count=map_size(Devices),
    Known=Count+length(Missing),
    Expected=case Expect of undefined -> Known;_ -> Expect end,
    Complete=Count>0 andalso Missing=:=[] andalso Count=:=Expected,
    Joins=case maps:find(<<"join_graph">>,Graph) of
        {ok,J} -> J;
        error -> swarm_join_metrics:from_reports(maps:get(<<"session">>,Graph,null),Devices)
    end,
    Measured=[Id || #{<<"device">> := Id} <- maps:get(<<"observations">>,Joins)],
    Graph#{<<"join_graph">> => Joins,<<"coverage">> := Coverage#{
        <<"without_join_timing">> => lists:sort(maps:keys(Devices)--Measured),
        <<"expected">> => Expected,<<"known">> => Known,
        <<"complete">> => Complete,<<"missing_count">> => max(length(Missing),Expected-Count),
        <<"expected_supplied">> => Expect=/=undefined}}.

joined(G,C) ->
    {Names,Devices,Expected}=parts(G,C),
    Missing=maps:get(<<"missing">>,maps:get(<<"coverage">>,G,#{}),[]),
    Lonely=[label(G,D) || {D,R} <- maps:to_list(Devices),maps:get(<<"neighbours">>,R,[])=:=[]],
    [check("Devices in the Session",map_size(Names)=:=Expected,[fmt("~b/~b present",[map_size(Names),Expected])]),
     check("Devices reported to the Monitor",map_size(Devices)=:=Expected andalso Missing=:=[],
           [fmt("~b/~b reported",[map_size(Devices),Expected])|[fmt("no report from ~ts",[label(G,D)]) || D <- Missing]]),
     check("Devices with neighbours",Lonely=:=[] andalso map_size(Devices)=:=Expected,
           [fmt("no neighbours: ~ts",[D]) || D <- lists:sort(Lonely)])].

%% The Session has settled: the neighbour search reached its target (so it
%% converged and stopped), one group over direct links, every clock synchronized.
settled(G,C) ->
    {_,Devices,Expected}=parts(G,C),
    Target=min(maps:get(target,C,swarm_neighbours:default_target()),Expected-1),
    Short=[fmt("~ts: ~b",[label(G,D),length(N)]) || {D,R} <- maps:to_list(Devices),
           N <- [maps:get(<<"neighbours">>,R,[])],length(N)<Target],
    Direct=[{A,B} || #{<<"a">> := A,<<"b">> := B,<<"route">> := <<"direct">>} <- edges(<<"neighbour_graph">>,G)],
    Reached=case maps:keys(Devices) of [] -> [];[First|_] -> reach([First],Direct++[{B,A} || {A,B} <- Direct]) end,
    Unreached=[label(G,D) || D <- maps:keys(Devices),not lists:member(D,Reached)],
    Clocks=[fmt("~ts: ~ts",[label(G,D),P]) || {D,R} <- maps:to_list(Devices),P <- [clock(maps:get(<<"clock">>,R,none))],P=/=ok],
    [check(fmt("Neighbour search converged (~b each)",[Target]),Short=:=[] andalso map_size(Devices)=:=Expected,
           [fmt("below ~b neighbours: ~ts",[Target,S]) || S <- lists:sort(Short)]),
     check("Devices reachable over UDP",length(Reached)=:=Expected,
           [fmt("~b/~b in one direct-link group",[length(Reached),Expected])|[fmt("not reached: ~ts",[D]) || D <- lists:sort(Unreached)]]),
     check("Clocks synchronized",Clocks=:=[] andalso map_size(Devices)=:=Expected,lists:sort(Clocks))].

clock(none) -> <<"no clock in its report">>;
clock(#{<<"error">> := E}) -> fmt("last time-server read failed: ~ts",[E]);
clock(#{<<"synchronized">> := true,<<"ntp_readings">> := N}) when N>=1 -> ok;
clock(#{<<"ntp_readings">> := N}) -> fmt("not synchronized (~b time-server readings)",[N]).

%% Every node reachable from Starts over directed links {From,To}.
reach(Starts,Links) -> reach(Starts,Links,lists:usort(Starts)).
reach([],_,Seen) -> Seen;
reach([N|Rest],Links,Seen) ->
    New=lists:usort([T || {F,T} <- Links,F=:=N,not lists:member(T,Seen)]),
    reach(Rest++New,Links,lists:umerge(Seen,New)).

parts(G,C) ->
    Names=maps:get(<<"names">>,G,#{}),
    {Names,maps:get(<<"devices">>,G,#{}),case maps:get(expect,C,undefined) of undefined -> map_size(Names);N -> N end}.
edges(Kind,G) -> maps:get(<<"edges">>,maps:get(Kind,G,#{}),[]).
label(G,D) -> maps:get(D,maps:get(<<"names">>,G,#{}),binary:part(D,0,min(12,byte_size(D)))).
check(Name,Passed,Details) -> #{name => unicode:characters_to_binary(Name),passed => Passed,details => Details}.
fmt(F,A) -> unicode:characters_to_binary(io_lib:format(F,A)).
