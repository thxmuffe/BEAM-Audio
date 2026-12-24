%% Conditions on a collected Session graph, for beamaudio monitor --output graph
%% --until: joined, settled, playing or silent. The graph is the JSON the Device API
%% returns (published state only); each check names the Devices that fail it.
-module(ba_cli_graph).
-export([checks/3,coverage/2]).
-define(LISTENED_MS,1000).    % consecutive audio that counts as having listened
-define(RETRY_SHARE,0.01).    % packet re-requests per received packet
-define(LOSS_SHARE,0.01).     % late packets, and missing frames, per received packet

%% Even a complete set of known reports may omit an undiscovered Device.
coverage(#{<<"devices">> := Devices,<<"coverage">> := Coverage}=Graph,Expect) ->
    Missing=maps:get(<<"missing">>,Coverage),
    Count=map_size(Devices),
    Known=Count+length(Missing),
    Expected=case Expect of undefined -> Known;_ -> Expect end,
    Complete=Count>0 andalso Missing=:=[] andalso Count=:=Expected,
    NoCounters=lists:sort([Id || {Id,R} <- maps:to_list(Devices),
        not is_map_key(<<"speakers">>,maps:get(<<"audio">>,R,#{}))]),
    NoMeter=lists:sort([Id || {Id,#{<<"audio">> := A}} <- maps:to_list(Devices),
        maps:get(<<"speakers">>,A,[])=/=[],speaker_peak(A)=:=undefined]),
    Joins=case maps:find(<<"join_graph">>,Graph) of
        {ok,J} -> J;
        error -> ba_join_metrics:from_reports(maps:get(<<"session">>,Graph,null),Devices)
    end,
    Measured=[Id || #{<<"device">> := Id} <- maps:get(<<"observations">>,Joins)],
    Graph#{<<"join_graph">> => Joins,<<"coverage">> := Coverage#{
        <<"without_join_timing">> => lists:sort(maps:keys(Devices)--Measured),<<"without_speaker_counters">> => NoCounters,
        <<"active_without_speaker_meter">> => NoMeter,<<"expected">> => Expected,<<"known">> => Known,
        <<"complete">> => Complete,<<"missing_count">> => max(length(Missing),Expected-Count),
        <<"expected_supplied">> => Expect=/=undefined}}.

%% Context: monitor, the collecting Device (it plays nothing); expect, the
%% number of Devices, or undefined for those present.
checks(joined,G,C) -> joined(G,C);
checks(settled,G,C) -> joined(G,C)++settled(G,C);
checks(playing,G,C) -> joined(G,C)++settled(G,C)++playing(G,C)++agreed(G,C);
checks(silent,G,C) ->
    Edges=edges(<<"stream_graph">>,G),
    [check("No audio streams",Edges=:=[],[fmt("~b stream links",[length(Edges)])])|agreed(G,C)].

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
    Target=min(maps:get(target,C,ba_neighbours:default_target()),Expected-1),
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

%% A Device on air (sending) reaches every listener over open streams, and each
%% listener's own counters and meter show it played the tone.
playing(G,C) ->
    Devices=maps:get(<<"devices">>,G,#{}),
    Publishers=[D || {D,R} <- maps:to_list(Devices),maps:get(<<"on_air">>,maps:get(<<"audio">>,R,#{}),false)],
    Listeners=maps:keys(Devices)--[maps:get(monitor,C,none)|Publishers],
    Active=[{P,L} || #{<<"provider">> := P,<<"listener">> := L,<<"open">> := true,<<"held">> := false} <- edges(<<"stream_graph">>,G)],
    Reached=reach(Publishers,Active),
    Unreached=[label(G,D) || D <- Listeners,not lists:member(D,Reached)],
    Silent=[fmt("~ts: ~ts",[label(G,D),P]) || D <- Listeners,P <- [listened(maps:get(D,Devices))],P=/=ok],
    Unmeasured=[label(G,D) || D <- Listeners,
        maps:get(<<"speaker_start_ms">>,maps:get(<<"audio_measurements">>,maps:get(D,Devices),#{}),[])=:=[]],
    [check("Open audio path to every listener",Publishers=/=[] andalso Unreached=:=[],
           [fmt("~b on air; ~b/~b listeners reached",[length(Publishers),length(Listeners)-length(Unreached),length(Listeners)])|
            [fmt("not reached: ~ts",[D]) || D <- lists:sort(Unreached)]]),
     check("Listeners playing",Silent=:=[],lists:sort(Silent)),
     check("Speaker startup measured",Unmeasured=:=[],[fmt("no measurement: ~ts",[D]) || D <- lists:sort(Unmeasured)])].

%% Every Device's belief about who is on air matches who is sending: a stale
%% offer, or a missed one, shows as a Device that disagrees. The Monitor plays
%% nothing and is not asked; a Device that does not report it is unknown, not wrong.
agreed(G,C) ->
    Devices=maps:without([maps:get(monitor,C,none)],maps:get(<<"devices">>,G,#{})),
    Sending=[D || {D,R} <- maps:to_list(maps:get(<<"devices">>,G,#{})),maps:get(<<"on_air">>,maps:get(<<"audio">>,R,#{}),false)],
    Wrong=[fmt("~ts: ~ts",[label(G,D),describe(Sending--[D],Heard)]) ||
           {D,#{<<"audio">> := #{<<"heard_on_air">> := Heard}}} <- maps:to_list(Devices),
           lists:usort(Heard)=/=lists:usort(Sending--[D])],
    [check("Every Device agrees who is on air",Wrong=:=[],[fmt("~b on air",[length(Sending)])|lists:sort(Wrong)])].

describe(Expected,Heard) ->
    Extra=Heard--Expected,Missing=Expected--Heard,
    lists:join("; ",[fmt("still lists ~b Device(s) that are not on air",[length(Extra)]) || Extra=/=[]]++
                    [fmt("does not list ~b on air",[length(Missing)]) || Missing=/=[]]).

speaker_peak(A) ->
    Meter=maps:get(<<"speaker">>,maps:get(<<"levels">>,A,#{}),#{}),
    case maps:get(<<"meter_age_ms">>,Meter,0) of
        Age when Age>=0,Age=<1000 -> maps:get(<<"peak_db">>,Meter,undefined);
        _ -> undefined
    end.

listened(R) ->
    A=maps:get(<<"audio">>,R,#{}),
    Speakers=maps:get(<<"speakers">>,A,[]),
    Sum=fun(K) -> lists:sum([maps:get(K,S,0) || S <- Speakers]) end,
    Peak=speaker_peak(A),
    Longest=lists:max([0|[maps:get(<<"longest_run_ms">>,S,0) || S <- Speakers]]),
    if
        not is_map_key(<<"speakers">>,A) -> <<"no audio counters">>;
        Speakers=:=[] -> <<"no accepted audio">>;
        Peak=:=undefined -> <<"no fresh speaker meter">>;
        Peak=<-90 -> <<"no tone measured at the native output">>;
        Longest<?LISTENED_MS -> fmt("no ~b ms of consecutive audio",[?LISTENED_MS]);
        true ->
            Packets=Sum(<<"packets">>),
            Over=fun(K) -> Sum(K)>?LOSS_SHARE*Packets end,
            case {Over(<<"retry_requests">>),Over(<<"late">>),Over(<<"missing_frames">>)} of
                {true,_,_} -> fmt("packet re-requests above ~b% of received packets",[round(100*?RETRY_SHARE)]);
                {_,true,_} -> fmt("late packets above ~b% of received packets (~b late of ~b)",[round(100*?LOSS_SHARE),Sum(<<"late">>),Packets]);
                {_,_,true} -> fmt("missing frames above ~b% of received packets (~b missing of ~b)",[round(100*?LOSS_SHARE),Sum(<<"missing_frames">>),Packets]);
                _ -> ok
            end
    end.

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
