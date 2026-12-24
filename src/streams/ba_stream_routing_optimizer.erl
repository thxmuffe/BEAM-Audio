%% Propose which redundant inputs to hold. Only the route applies changes.
-module(ba_stream_routing_optimizer).
-export([suggest/2]).

-define(SAMPLES,16).
-define(WINDOW_NS,250000000).

suggest(Rows,S) -> choose(lists:foldl(fun sample/2,S,Rows)).

%% Use consecutive copies of the same original packets. A gap or a different
%% winner breaks the evidence that the slower input adds no coverage.
sample(#{ssrc := Ssrc,conn := Other,first_conn := First,sequence := Seq,
         first_arrival_ns := At,first_timely := true,reason := <<"replay">>},
       #{ssrc := Ssrc,inputs := Inputs,held := Held,runs := Runs0}=S)
        when Other=/=First,is_map_key(Other,Inputs),is_map_key(First,Inputs),
             not is_map_key(Other,Held),not is_map_key(First,Held) ->
    Runs=maps:remove(First,Runs0),
    Run=case maps:get(Other,Runs,undefined) of
        {First,Prev,N,Start,Last} when Seq=:=((Prev+1) band 16#ffff),At>=Last,At-Start=< ?WINDOW_NS ->
            {First,Seq,N+1,Start,At};
        {First,Seq,_,_,_}=Existing -> Existing;
        _ -> {First,Seq,1,At,At}
    end,
    S#{runs := Runs#{Other => Run},latest_ns => max(At,maps:get(latest_ns,S,At))};
sample(_,S) -> S.

choose(#{primary := Primary,runs := Runs,latest_ns := Latest}=S) ->
    Ready=lists:sort([{Other,First} || {Other,{First,_,N,_,Last}} <- maps:to_list(Runs),
                      N>= ?SAMPLES,Latest-Last=< ?WINDOW_NS]),
    case winner(Primary,Ready) of
        undefined -> {S,undefined,[]};
        Keep ->
            Hold=[Other || {Other,First} <- Ready,First=:=Keep,Other=/=Keep],
            [begin
                {_,_,N,Start,Last}=maps:get(Conn,Runs),
                ba_stream_history:event(hold,duplicate_run,#{ssrc => maps:get(ssrc,S),conn => Conn,
                    keep_conn => Keep,samples => N,threshold => ?SAMPLES,span_ns => Last-Start,
                    age_ns => Latest-Last,window_ns => ?WINDOW_NS})
            end || Conn <- Hold],
            {S,Keep,Hold}
    end;
choose(S) -> {S,undefined,[]}.

winner(undefined,[{_,First}|_]) -> First;
winner(Primary,Ready) ->
    case lists:keyfind(Primary,1,Ready) of {_,First} -> First;false -> Primary end.
