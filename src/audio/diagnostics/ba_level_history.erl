%% One private rolling table per Session observer. No polling or network traffic.
-module(ba_level_history).
-export([new/0,append/4,page/3,validate/3]).
-define(LIMIT,96000).
%% Leave room for three meters per sample in a bounded private read.
-define(PAGE,48).
%% This Device's own delay and the Response time in force, beside its meters.
-define(TIMING,[delay_ms,response_ms]).

new() -> {ets:new(?MODULE,[private,ordered_set,compressed]),0,0,binary:encode_hex(crypto:strong_rand_bytes(8))}.

append({T,Last,Dropped,Id},Now,Levels,Timing) ->
    At=max(Last+1,Now),
    true=ets:insert(T,{At,maps:with([speaker,microphone,broadcast],Levels),maps:with(?TIMING,Timing)}),
    case ets:info(T,size)>?LIMIT of
        true -> ets:delete(T,ets:first(T)),{T,At,Dropped+1,Id};
        false -> {T,At,Dropped,Id}
    end.

%% Inclusive UTC millisecond range. Advance by the last returned key.
page({T,Last,Dropped,Id},From,To) ->
    First=ets:first(T),
    {Rows,More}=rows(T,ets:next(T,From-1),To,?PAGE,[]),
    #{<<"history_id">> => Id,<<"oldest_ms">> => case First of '$end_of_table' -> null;_ -> First end,
      <<"latest_ms">> => case Last of 0 -> null;_ -> Last end,
      <<"dropped">> => Dropped,<<"more">> => More,<<"samples">> => Rows}.

rows(_,At,To,_,Acc) when At=:='$end_of_table';At>To -> {lists:reverse(Acc),false};
rows(_,_,_,0,Acc) -> {lists:reverse(Acc),true};
rows(T,At,To,N,Acc) ->
    [{At,Levels,Timing}]=ets:lookup(T,At),
    Meters=maps:from_list([{atom_to_binary(K),meter(V)} || {K,V} <- maps:to_list(Levels)]),
    rows(T,ets:next(T,At),To,N-1,[#{<<"at_ms">> => At,<<"levels">> => Meters,
        <<"timing">> => maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(Timing)])}|Acc]).

meter(V) ->
    maps:from_list([{atom_to_binary(K),N} || {K,N} <- maps:to_list(V),
        lists:member(K,[peak_db,rms_db,meter_age_ms,mix_gain_cdb,limit_cdb]),is_number(N)]).

validate(#{<<"samples">> := Rows,<<"more">> := More,<<"dropped">> := D,
           <<"oldest_ms">> := First,<<"latest_ms">> := Last}=Page,From,To) ->
    true=ba_hex:valid(maps:get(<<"history_id">>,Page),16),
    true=map_size(Page)=:=6 andalso is_integer(D) andalso D>=0,
    true=is_boolean(More) andalso length(Rows)=< ?PAGE andalso (not More orelse length(Rows)=:=?PAGE),
    true=(First=:=null andalso Last=:=null andalso Rows=:=[]) orelse
         (is_integer(First) andalso First>=0 andalso is_integer(Last) andalso First=<Last),
    lists:foldl(fun(#{<<"at_ms">> := At,<<"levels">> := Levels}=Row,Previous) ->
        %% Rows from Devices built before the timing was kept have none.
        Timing=maps:get(<<"timing">>,Row,#{}),
        true=map_size(maps:remove(<<"timing">>,Row))=:=2 andalso map_size(Timing)=<length(?TIMING),
        true=lists:all(fun({K,V}) -> lists:member(K,[atom_to_binary(A) || A <- ?TIMING]) andalso is_number(V) end,maps:to_list(Timing)),
        true= is_integer(At) andalso At>Previous andalso At=<To
             andalso At>=First andalso At=<Last,
        maps:foreach(fun(K,V) ->
            true=lists:member(K,[<<"speaker">>,<<"microphone">>,<<"broadcast">>]),
            true=maps:with([<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"mix_gain_cdb">>,<<"limit_cdb">>],V)=:=V,
            true=lists:all(fun is_number/1,maps:values(V))
        end,Levels),At
    end,From-1,Rows),ok.
