%% Conditions on a collected Session graph, for beamaudio monitor --output graph
%% --until: joined, settled, playing or silent. The graph is the JSON the Device API
%% returns (published state only); each check names the Devices that fail it.
-module(ba_cli_graph).
-export([checks/3,coverage/2]).
-import(swarm_cli_graph,[joined/2,settled/2,reach/2,parts/2,edges/2,label/2,check/3,fmt/2]).
-define(LISTENED_MS,1000).    % consecutive audio that counts as having listened
-define(RETRY_SHARE,0.01).    % packet re-requests per received packet
-define(LOSS_SHARE,0.01).     % late packets, and missing frames, per received packet

coverage(#{<<"devices">> := Devices}=G,Expect) ->
    #{<<"coverage">> := Coverage}=Graph=swarm_cli_graph:coverage(G,Expect),
    NoCounters=lists:sort([Id || {Id,R} <- maps:to_list(Devices),
        not is_map_key(<<"speakers">>,maps:get(<<"audio">>,R,#{}))]),
    NoMeter=lists:sort([Id || {Id,#{<<"audio">> := A}} <- maps:to_list(Devices),
        maps:get(<<"speakers">>,A,[])=/=[],speaker_peak(A)=:=undefined]),
    Graph#{<<"coverage">> := Coverage#{<<"without_speaker_counters">> => NoCounters,
                                      <<"active_without_speaker_meter">> => NoMeter}}.

%% Context: monitor, the collecting Device (it plays nothing); expect, the
%% number of Devices, or undefined for those present.
checks(joined,G,C) -> joined(G,C);
checks(settled,G,C) -> joined(G,C)++settled(G,C);
checks(playing,G,C) -> joined(G,C)++settled(G,C)++playing(G,C)++agreed(G,C);
checks(silent,G,C) ->
    Edges=edges(<<"stream_graph">>,G),
    [check("No audio streams",Edges=:=[],[fmt("~b stream links",[length(Edges)])])|agreed(G,C)].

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
    case ba_meter:fresh(maps:get(<<"meter_age_ms">>,Meter,0)) of
        true -> maps:get(<<"peak_db">>,Meter,undefined);
        false -> undefined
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
