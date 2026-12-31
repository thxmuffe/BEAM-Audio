%% One private rolling table per Session observer. No polling or network traffic.
-module(ba_level_history).
-export([new/0,new/1,append/4,page/3,validate/3,worst/2]).
%% One row every ten seconds: the observer keeps the worst of what it reads meanwhile.
-define(LIMIT,2400).
%% At most this many an hour, so an hour's worth is never cut short.
-define(PER_HOUR,360).
%% Leave room for three meters per sample in a bounded private read.
-define(PAGE,48).
%% This Device's own delay and the Response time in force, beside its meters,
%% under queues how many records wait on each gossip lane, and about once a
%% second under machine how busy the Device is (ba_machine_load) and under sync
%% what places its sound in time (ba_audio_observer).
-define(TIMING,[delay_ms,response_ms]).
%% Which output played: words, so kept apart from the samples, one entry for
%% each change. A page carries the newest few that held during its samples.
-define(OUTPUTS,32).
-define(PAGE_OUTPUTS,4).

new() -> new(undefined).
%% Hours: how far back to remember (the level_history_hours setting). Memory
%% follows it, about 0.1 MB an hour. Never more than ?LIMIT, the default.
new(Hours) ->
    Limit=case is_number(Hours) andalso Hours>0 of true -> min(?LIMIT,ceil(Hours*?PER_HOUR));false -> ?LIMIT end,
    {ets:new(?MODULE,[private,ordered_set,compressed]),0,0,swarm_hex:random(8),[],Limit}.

%% Two readings as one. Numbers keep the larger: the loudest peak, the longest
%% delay and queue. Signed errors keep the larger either way. Words keep the newest.
worst(Old,New) -> worst(Old,New,false).
worst(Old,New,Signed) when is_map(Old),is_map(New) ->
    maps:fold(fun(K,V,M) ->
        case M of
            #{K := Was} -> M#{K := worst(Was,V,Signed orelse K=:=sync)};
            _ -> M#{K => V}
        end
    end,Old,New);
worst(Old,New,true) when is_number(Old),is_number(New) ->
    case abs(New)>abs(Old) of true -> New;false -> Old end;
worst(Old,New,false) when is_number(Old),is_number(New) -> max(Old,New);
worst({A,B},{C,D},Signed) -> {worst(A,C,Signed),worst(B,D,Signed)};
worst(Old,undefined,_) -> Old;
worst(_,New,_) -> New.

append({T,Last,Dropped,Id,Outputs0,Limit},Now,Levels,Timing) ->
    At=max(Last+1,Now),
    Outputs=output(At,Levels,Outputs0),
    true=ets:insert(T,{At,maps:with([speaker,microphone,broadcast],Levels),maps:with(?TIMING,Timing),
        maps:filter(fun(_,V) -> V=/=undefined end,maps:with([queues,machine,sync],Timing))}),
    case ets:info(T,size)>Limit of
        true -> ets:delete(T,ets:first(T)),{T,At,Dropped+1,Id,Outputs,Limit};
        false -> {T,At,Dropped,Id,Outputs,Limit}
    end.

%% Newest first.
output(At,#{speaker := #{output := #{name := Name,kind := Kind}=Output}},Outputs) ->
    Known=maps:filter(fun(_,V) -> V=/=null end,#{<<"name">> => text(Name),<<"kind">> => text(Kind),
        <<"enhancements">> => maps:get(enhancements,Output,null),
        <<"effects">> => case Output of
            #{effects := On} when is_list(On) -> [text(E) || E <- lists:sublist(On,16)];
            _ -> null
        end}),
    case Outputs of
        [{_,Known}|_] -> Outputs;
        _ -> lists:sublist([{At,Known}|Outputs],?OUTPUTS)
    end;
output(_,_,Outputs) -> Outputs.
text(B) -> string:slice(B,0,48).

outputs(_,[]) -> [];
outputs(Outputs,[#{<<"at_ms">> := First}|_]=Rows) ->
    #{<<"at_ms">> := Last}=lists:last(Rows),
    {During,Before}=lists:splitwith(fun({At,_}) -> At>First end,[O || {At,_}=O <- Outputs,At=<Last]),
    [V#{<<"at_ms">> => At} || {At,V} <- lists:reverse(lists:sublist(During++lists:sublist(Before,1),?PAGE_OUTPUTS))].

%% Inclusive UTC millisecond range. Advance by the last returned key.
page({T,Last,Dropped,Id,Outputs,_},From,To) ->
    First=ets:first(T),
    {Rows,More}=rows(T,ets:next(T,From-1),To,?PAGE,[]),
    Meta=#{<<"history_id">> => Id,<<"oldest_ms">> => case First of '$end_of_table' -> null;_ -> First end,
      <<"latest_ms">> => case Last of 0 -> null;_ -> Last end,
      <<"dropped">> => Dropped},
    fit_page(Meta,Outputs,Rows,More).

%% Rich readings can exceed the private reply budget before the row limit.
%% The next page resumes after the last row actually returned.
fit_page(Meta,Outputs,Rows,More) ->
    Page=Meta#{<<"more">> => More,<<"samples">> => Rows,<<"outputs">> => outputs(Outputs,Rows)},
    case Rows of
        [_,_|_] ->
            case swarm_reads:reply_fits(Page) of
                true -> Page;
                false -> fit_page(Meta,Outputs,lists:sublist(Rows,length(Rows) div 2),true)
            end;
        _ -> Page
    end.

rows(_,At,To,_,Acc) when At=:='$end_of_table';At>To -> {lists:reverse(Acc),false};
rows(_,_,_,0,Acc) -> {lists:reverse(Acc),true};
rows(T,At,To,N,Acc) ->
    [{At,Levels,Timing,Counts}]=ets:lookup(T,At),
    Meters=maps:from_list([{atom_to_binary(K),meter(V)} || {K,V} <- maps:to_list(Levels)]),
    Row=#{<<"at_ms">> => At,<<"levels">> => Meters,
        <<"timing">> => maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(Timing)])},
    rows(T,ets:next(T,At),To,N-1,[maps:fold(fun(queues,V,R) -> R#{<<"queues">> => V};
        (Part,V,R) -> R#{atom_to_binary(Part) => maps:from_list([{atom_to_binary(K),round(X*10)/10} || {K,X} <- maps:to_list(V)])} end,Row,Counts)|Acc]).

meter(V) ->
    maps:from_list([{atom_to_binary(K),N} || {K,N} <- maps:to_list(V),
        lists:member(K,[peak_db,rms_db,mix_gain_cdb,limit_cdb,volume_pct,volume_cdb,muted,endpoint_peak_db,output_ms]),is_number(N)]).

validate(#{<<"samples">> := Rows,<<"more">> := More,<<"dropped">> := D,
           <<"oldest_ms">> := First,<<"latest_ms">> := Last}=Page,From,To) ->
    true=swarm_hex:valid(maps:get(<<"history_id">>,Page),16),
    true=map_size(Page)=<16 andalso is_integer(D) andalso D>=0,
    true=is_boolean(More) andalso length(Rows)=< ?PAGE andalso (not More orelse Rows=/=[]),
    true=(First=:=null andalso Last=:=null andalso Rows=:=[]) orelse
         (is_integer(First) andalso First>=0 andalso is_integer(Last) andalso First=<Last),
    %% Absent before 2026-12-25.
    Text=fun(B) -> is_binary(B) andalso byte_size(B)=<256 end,
    Outputs=maps:get(<<"outputs">>,Page,[]),
    true=length(Outputs)=<16 andalso lists:all(fun(#{<<"at_ms">> := OutputAt,<<"name">> := Name,<<"kind">> := Kind}=O) ->
        On=maps:get(<<"effects">>,O,[]),
        map_size(O)=<16 andalso is_integer(OutputAt) andalso OutputAt=<To andalso Text(Name) andalso Text(Kind)
            andalso length(On)=<16 andalso lists:all(Text,On) end,Outputs),
    %% A newer Device may measure more: accept any short-named number.
    Numbers=fun(M) -> map_size(M)=<32 andalso lists:all(fun({K,V}) ->
        is_binary(K) andalso byte_size(K)=<32 andalso is_number(V) end,maps:to_list(M)) end,
    lists:foldl(fun(#{<<"at_ms">> := At,<<"levels">> := Levels}=Row,Previous) ->
        true=is_integer(At) andalso At>Previous andalso At=<To
             andalso At>=First andalso At=<Last,
        true=map_size(Row)=<8 andalso map_size(Levels)=<8,
        true=lists:all(Numbers,maps:values(Levels)++maps:values(maps:without([<<"at_ms">>,<<"levels">>],Row))),At
    end,From-1,Rows),ok.
