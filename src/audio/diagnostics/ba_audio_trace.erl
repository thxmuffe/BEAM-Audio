%% Payload-free incident summaries. The engine's existing report drives deltas;
%% chat owns coalescing and signed Session distribution, never audio callbacks.
-module(ba_audio_trace).
-export([sample/2,emit/2,wire/1,validate/1,text/1]).

emit(Reason,Fields) ->
    ba_measurements:record(<<"audio.incident">>,Fields#{reason => Reason}),
    ba_chat:trace(Fields#{reason => Reason,confidence => maps:get(confidence,Fields,<<"observed">>),
        session_us => maps:get(session_us,Fields,erlang:system_time(microsecond))}).

sample(Audio,Previous) ->
    Rows=[{engine,#{ssrc => 0,incidents => maps:get(engine_incidents,Audio,#{})}}]++[{speaker,R} || R <- maps:get(speakers,Audio,[])]++[{capture,R} || R <- maps:get(captures,Audio,[])],
    Now=erlang:monotonic_time(millisecond),
    Next=lists:foldl(fun({Stage,Row},Acc0) ->
        Ssrc=maps:get(ssrc,Row),
        Acc=case Stage of
            capture ->
                Key0={capture,Ssrc,progress},Frames=maps:get(frames,Row,0),
                {OldFrames,At,Reported}=maps:get(Key0,Previous,{Frames,Now,false}),
                Stalled=Frames=:=OldFrames andalso Now-At>=2000,
                case {Stalled,Reported,Frames>OldFrames} of
                    {true,false,_} -> emit(<<"capture_no_progress">>,#{stage => <<"capture">>,ssrc => Ssrc,
                        confidence => <<"suspected">>,value => Now-At,description => <<"Capture has no new frames; the OS source may be idle.">>});
                    {_,true,true} -> emit(<<"capture_resumed">>,#{stage => <<"capture">>,ssrc => Ssrc,value => Now-At});
                    _ -> ok
                end,
                Acc0#{Key0 => {Frames,case Frames=:=OldFrames of true -> At;false -> Now end,Stalled}};
            _ -> Acc0
        end,
        maps:fold(fun(Reason,#{count := N}=Incident,A) ->
            Key={Stage,Ssrc,Reason},Old=maps:get(Key,Previous,0),Delta=case N>=Old of true -> N-Old;false -> N end,
            case Delta>0 of
                true -> emit(atom_to_binary(Reason),
                    (maps:with([host_ns,session_us,position,value],Incident))#{stage => atom_to_binary(Stage),
                        ssrc => Ssrc,count => Delta,rate => maps:get(rate,Row,0),response_ms => maps:get(delay_ms,Row,0)});
                false -> ok
            end,
            A#{Key => N}
        end,Acc,maps:get(incidents,Row,#{}))
    end,#{},Rows),
    Next.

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
text(W) ->
    Reason=maps:get(<<"reason">>,W),N=maps:get(<<"count">>,W),Rate=maps:get(<<"rate">>,W,0),
    Duration=case Reason=:=<<"missing_frames">> andalso Rate>0 of
        true -> io_lib:format(" (~.1f ms of audio)",[N*1000/Rate]);false -> [] end,
    At=case maps:get(<<"session_us">>,W,null) of null -> "unknown";T -> calendar:system_time_to_rfc3339(T,[{unit,microsecond},{offset,"Z"}]) end,
    Main=iolist_to_binary(io_lib:format("Trace [~s]: ~s; ~s, count ~p~s; ~s, position ~p, detail ~p.",
        [maps:get(<<"stage">>,W),binary:replace(Reason,<<"_">>,<<" ">>,[global]),maps:get(<<"confidence">>,W),N,Duration,
         At,maps:get(<<"position">>,W,-1),maps:get(<<"value">>,W,0)])),
    case maps:get(<<"description">>,W,<<>>) of <<>> -> Main;D -> <<Main/binary," ",D/binary>> end.
