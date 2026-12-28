%% Payload-free incident records, from any layer: a reason, a stage, counts
%% and times, never audio. Where they go (measurements and Session chat) and
%% who writes the periodic summary are set by the application at start
%% (ba_app), so this module, used from the lowest layers, calls nothing above it.
-module(swarm_trace).
-export([reset/0,sink/1,emit/2,reporter/1,report/4,wire/1,validate/1,text/1]).

%% The VM can outlive a Device and its application callbacks.
reset() ->
    persistent_term:erase({?MODULE,sink}),
    persistent_term:erase({?MODULE,reporter}),
    ok.

sink(Fun) when is_function(Fun,2) -> persistent_term:put({?MODULE,sink},Fun),ok.
emit(Reason,Fields) ->
    case persistent_term:get({?MODULE,sink},undefined) of
        undefined -> ok;
        Sink -> Sink(Reason,Fields)
    end.

%% The periodic summary of a window of incidents: Fun(WindowMs,Events,
%% Overflow,Previous) -> {Record | none,Next}. Without one, nothing is sent.
reporter(undefined) -> persistent_term:erase({?MODULE,reporter}),ok;
reporter(Fun) when is_function(Fun,4) -> persistent_term:put({?MODULE,reporter},Fun),ok.
report(Window,Events,Overflow,Previous) ->
    case persistent_term:get({?MODULE,reporter},undefined) of
        undefined -> {none,Previous};
        Report -> Report(Window,Events,Overflow,Previous)
    end.

wire(Fields) ->
    Keys=[reason,stage,count,session_us,host_ns,position,value,ssrc,rate,response_ms,confidence,first_us,description],
    Defaults=#{stage => <<"device">>,count => 1,confidence => <<"observed">>,session_us => erlang:system_time(microsecond)},
    W=maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(maps:merge(Defaults,maps:with(Keys,Fields)))]),
    ok=validate(W),W.
validate(W) when is_map(W),map_size(W)=<13 ->
    true=lists:all(fun(K) -> lists:member(K,[<<"reason">>,<<"stage">>,<<"count">>,<<"session_us">>,<<"host_ns">>,
        <<"position">>,<<"value">>,<<"ssrc">>,<<"rate">>,<<"response_ms">>,<<"confidence">>,<<"first_us">>,<<"description">>]) end,maps:keys(W)),
    [begin V=maps:get(K,W),true=is_binary(V) andalso byte_size(V)>0 andalso byte_size(V)=<64 end || K <- [<<"reason">>,<<"stage">>]],
    true=lists:member(maps:get(<<"confidence">>,W),[<<"observed">>,<<"suspected">>]),
    true=is_integer(maps:get(<<"count">>,W)) andalso maps:get(<<"count">>,W)>0,
    maps:foreach(fun(K,V) -> case K of
        <<"description">> -> true=is_binary(V) andalso byte_size(V)=<200;
        _ -> case lists:member(K,[<<"reason">>,<<"stage">>,<<"confidence">>]) of
            true -> ok;false -> true=((is_integer(V) andalso abs(V)=<9223372036854775807) orelse V=:=null) end
        end end,W),
    true=iolist_size(json:encode(W))=<450,ok.
text(#{<<"reason">> := <<"audio_status">>,<<"description">> := Description}) -> Description;
text(W) ->
    Reason=maps:get(<<"reason">>,W),N=maps:get(<<"count">>,W),Rate=maps:get(<<"rate">>,W,0),
    Duration=case Reason=:=<<"missing_frames">> andalso Rate>0 of
        true -> io_lib:format(" (~.1f ms of audio)",[N*1000/Rate]);false -> [] end,
    At=case maps:get(<<"session_us">>,W,null) of null -> "unknown";T -> calendar:system_time_to_rfc3339(T,[{unit,microsecond},{offset,"Z"}]) end,
    Main=iolist_to_binary(io_lib:format("Trace [~s]: ~s; ~s, count ~p~s; ~s, position ~p, detail ~p.",
        [maps:get(<<"stage">>,W),binary:replace(Reason,<<"_">>,<<" ">>,[global]),maps:get(<<"confidence">>,W),N,Duration,
         At,maps:get(<<"position">>,W,-1),maps:get(<<"value">>,W,0)])),
    case maps:get(<<"description">>,W,<<>>) of <<>> -> Main;D -> <<Main/binary," ",D/binary>> end.
