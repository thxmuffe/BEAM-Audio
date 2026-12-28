%% How busy this Device is, about once a second, for its own history: the
%% whole machine's processors and memory as the native engine reads them, and
%% what BEAM Audio itself uses and sends. Pure but for reading counters.
%%
%% Processor shares are of the whole machine, all its processors together. On
%% iOS the engine and the Erlang runtime share one process, so each one's
%% processor share is the whole app's.
-module(ba_machine_load).
-export([row/2,rates/2]).

%% Engine: the engine's reading (machine in its levels reply), or undefined.
%% {Numbers for the history, the counters the next row is counted from}.
row(undefined,Before) -> {undefined,Before};
row(Engine,Before) ->
    Now=counters(Engine),
    Shares=maps:with([cpu_pct,memory_pct,engine_cpu_pct,engine_mb],Engine),
    {(maps:merge(Shares,rates(Before,Now)))#{runtime_mb => erlang:memory(total)/1048576},Now}.

counters(Engine) ->
    Gossip=case swarm_gossip_heard:transport_stats() of
        #{sent_bytes := Sent,received_bytes := Received} -> #{gossip_out => Sent,gossip_in => Received};
        null -> #{}
    end,
    Audio=maps:from_list([{To,maps:get(From,Engine)} ||
        {From,To} <- [{audio_sent_bytes,audio_out},{audio_received_bytes,audio_in}],is_map_key(From,Engine)]),
    {Runtime,_}=erlang:statistics(runtime),
    maps:merge(Gossip,Audio#{at => erlang:monotonic_time(millisecond),runtime_ms => Runtime,processors => processors()}).

%% A counter that is new or went back (a new engine or Session) has no rate.
rates(#{at := From,runtime_ms := Used}=Before,#{at := To,runtime_ms := Now,processors := N}=After) when To>From ->
    Ms=To-From,
    Rates=[{Name,(maps:get(Key,After)-maps:get(Key,Before))*8/Ms} ||
        {Key,Name} <- [{audio_in,audio_in_kbps},{audio_out,audio_out_kbps},{gossip_in,gossip_in_kbps},{gossip_out,gossip_out_kbps}],
        is_map_key(Key,Before),is_map_key(Key,After),maps:get(Key,After)>=maps:get(Key,Before)],
    (maps:from_list(Rates))#{runtime_cpu_pct => max(0,Now-Used)*100/Ms/N};
rates(_,_) -> #{}.

processors() ->
    hd([N || Key <- [logical_processors_available,logical_processors,schedulers],
             N <- [erlang:system_info(Key)],is_integer(N)]).
