%% A Session's rolling decision log. Only bounded control metadata and the
%% existing native counter pushes cross this boundary, never packet contents.
-module(ba_stream_history).
-behaviour(gen_server).
-export([start_link/0,event/3,path/4,sample/1,page/1,validate/2]).
-export([init/1,handle_call/3,handle_cast/2]).
-define(LIMIT,10000).
-define(PAGE,20).
-define(MAX_MS,2500).
%% A row of unchanged playback grows this long; a disturbed one stays short to keep its place in time.
-define(RUN_MS,60000).
-define(DISTURBED_MS,10000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).
stamp() -> {erlang:monotonic_time(millisecond),erlang:system_time(millisecond)}.

event(Action,Reason,Details) ->
    gen_server:cast(swarm_session_scope:ref(?MODULE),{event,stamp(),Action,Reason,Details}).

path(Action,Reason,R,Extra) ->
    Intent=maps:get(intent,R,#{}),
    Peer=maps:get(upstream,R,maps:get(device,Intent,undefined)),
    Ssrc=case maps:get(answer,R,undefined) of #{<<"ssrc">> := Id} -> Id;_ -> undefined end,
    event(Action,Reason,maps:merge(#{peer => Peer,origin => maps:get(device,Intent,undefined),
        incarnation => maps:get(incarnation,R,undefined),subscription => maps:get(id,Intent,undefined),attempt => maps:get(attempt,R,undefined),
        ssrc => Ssrc},Extra)).

sample(#{callbacks := C,speakers := Speakers,host_ns := Host,render_gap_ms := Gap}) ->
    Rows=maps:from_list([{Id,maps:with([receiver_started_ns,missing_frames,current_run_ms,jumps,
        primary_changes,standby_recovered,packets,late,volume],R)} || #{ssrc := Id}=R <- Speakers]),
    gen_server:cast(swarm_session_scope:ref(?MODULE),{sample,stamp(),self(),{C,Host,Gap},Rows});
sample(_) -> ok.

page(Before) ->
    try gen_server:call(swarm_session_scope:ref(?MODULE),{page,Before},2000)
    catch exit:_ -> {error,unavailable} end.

init([]) ->
    {ok,#{events => ets:new(events,[ordered_set,private,compressed]),seq => 0,checked => 0,runs => #{},
          session => swarm_session_scope:current(),id => swarm_hex:random(8)}}.

%% Slow-operation tracing shares the graph identity and rolling history, with
%% its own rate bound so a distressed runtime cannot replace all useful rows.
handle_cast({event,{Time,_}=Stamp,runtime_stall,Reason,Details},S) ->
    Second=max(Time div 1000,maps:get(stall_second,S,Time div 1000)),
    Count=case maps:get(stall_second,S,undefined) of Second -> maps:get(stall_count,S,0);_ -> 0 end,
    trouble(stall),
    case Count<4 of
        true -> store_event(Stamp,runtime_stall,Reason,
            Details#{omitted => maps:get(stall_omitted,S,0)},
            S#{stall_second => Second,stall_count => Count+1,stall_omitted => 0});
        false -> {noreply,S#{stall_omitted => maps:get(stall_omitted,S,0)+1,
                             stall_omitted_total => maps:get(stall_omitted_total,S,0)+1}}
    end;
handle_cast({event,Stamp,Action,Reason,Details},S) ->
    [trouble(starved) || Action=:=starved],
    store_event(Stamp,Action,Reason,Details,S);
handle_cast({sample,_,_,_,_}=Sample,#{events := T,seq := Seq,checked := Checked}=S) ->
    Before=maps:get(previous,S,undefined),
    Windows=windows(Before,Sample),
    lists:foreach(fun(I) -> annotate(T,I,Before,Sample,Windows) end,lists:seq(max(Seq-?LIMIT,Checked)+1,Seq)),
    #{seq := Last}=Next=runs(Windows,Sample,S),
    {noreply,Next#{previous => Sample,checked := Last}};
handle_cast(_,S) -> {noreply,S}.

store_event({Time,At},Action,Reason,Details,#{events := T,seq := Seq}=S) ->
    Row=#{<<"seq">> => Seq+1,<<"at_ms">> => At,<<"action">> => text(Action),<<"reason">> => text(Reason),
          <<"details">> => maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(Details),scalar(V)]),
          <<"playback">> => #{<<"status">> => <<"unknown">>}},
    true=ets:insert(T,{Seq+1,Time,Row}),ets:delete(T,Seq+1-?LIMIT),
    {noreply,S#{seq := Seq+1}}.

trouble(Kind) -> swarm_published_state:notify(ba_stream_trouble,{trouble,Kind}).

text(A) when is_atom(A) -> atom_to_binary(A);
text(B) when is_binary(B),byte_size(B)=<64 -> B;
text(_) -> <<"unknown">>.
scalar(N) -> is_integer(N) orelse is_boolean(N) orelse (is_binary(N) andalso byte_size(N)=<64).

%% Playback of every received stream, between decisions too. Windows that say
%% the same grow one row, so a steady stream adds about one a minute.
runs(Windows,{sample,{Time,_},_,_,_},#{events := T,runs := Old,seq := Seq}=S) ->
    {Runs,Last}=maps:fold(fun(Id,{Volume,P},{Runs,N}) ->
        case Old of
            #{Id := {I,Volume,Was}} when I>N+1-?LIMIT ->
                case grown(Was,P) of
                    false -> run(T,Time,Id,Volume,P,Runs,N);
                    Longer ->
                        true=ets:update_element(T,I,{3,row(I,Id,Volume,Longer)}),
                        {Runs#{Id => {I,Volume,Longer}},N}
                end;
            _ -> run(T,Time,Id,Volume,P,Runs,N)
        end
    end,{#{},Seq},Windows),
    S#{runs := Runs,seq := Last}.

run(T,Time,Id,Volume,#{<<"status">> := Status}=P,Runs,N) ->
    [trouble(playback) || Status=/=<<"continuous">>,Status=/=<<"unknown">>],
    true=ets:insert(T,{N+1,Time,row(N+1,Id,Volume,P)}),ets:delete(T,N+1-?LIMIT),
    {Runs#{Id => {N+1,Volume,P}},N+1}.

%% volume_pct: the broadcaster's volume knob, which this Device applies to the stream.
row(I,Id,Volume,#{<<"from_ms">> := From,<<"status">> := Status}=P) ->
    #{<<"seq">> => I,<<"at_ms">> => From,<<"action">> => <<"playback">>,<<"reason">> => Status,
      <<"details">> => Volume#{<<"ssrc">> => Id},<<"playback">> => P}.

grown(#{<<"status">> := Status,<<"to_ms">> := At,<<"duration_ms">> := A}=Was,
      #{<<"status">> := Status,<<"from_ms">> := At,<<"duration_ms">> := B}=P) ->
    Limit=case Status of <<"continuous">> -> ?RUN_MS;<<"unknown">> -> ?RUN_MS;_ -> ?DISTURBED_MS end,
    A+B=<Limit andalso maps:merge_with(fun
        (<<"status">>,V,_) -> V;
        (<<"from_ms">>,V,_) -> V;
        (<<"to_ms">>,_,V) -> V;
        (K,X,Y) when K=:= <<"render_gap_ms">>;K=:= <<"gap_limit_ms">> -> max(X,Y);
        (_,X,Y) -> X+Y
    end,Was,P);
grown(_,_) -> false.

%% Only compare adjacent samples from the same receiver on the same engine.
%% A shared counter window can cover several decisions. It cannot prove cause.
windows({sample,{A,From},Engine,{C0,H0,_},Old},{sample,{B,To},Engine,{C1,H1,Gap},New})
        when B>A,B-A=< ?MAX_MS,C1>=C0,H1>H0,H1-H0=< ?MAX_MS*1000000 ->
    maps:from_list([{Id,{volume(Y),
        (evidence(X,Y,C1-C0,ceil((H1-H0)/1000000),Gap))#{<<"from_ms">> => From,<<"to_ms">> => To}}} ||
        {Id,#{receiver_started_ns := Start}=Y} <- maps:to_list(New),
        #{receiver_started_ns := Began}=X <- [maps:get(Id,Old,#{receiver_started_ns => none})],Began=:=Start]);
windows(_,_) -> #{}.

volume(#{volume := V}) when is_number(V) -> #{<<"volume_pct">> => round(100*V)};
volume(_) -> #{}.

annotate(T,I,{sample,{A,_},_,_,_},{sample,{B,_},_,_,_},Windows) ->
    [{I,Time,#{<<"details">> := Details}=Row}]=ets:lookup(T,I),
    case maps:find(maps:get(<<"ssrc">>,Details,undefined),Windows) of
        {ok,{_,Evidence}} when Time>=A,Time<B -> ets:insert(T,{I,Time,Row#{<<"playback">> := Evidence}});
        _ -> ok
    end;
annotate(_,_,_,_,_) -> ok.

evidence(X,Y,Callbacks,Duration,Gap) ->
    Delta=fun(K) -> maps:get(K,Y)-maps:get(K,X) end,
    Late=maps:get(late,Y,0)-maps:get(late,X,0),
    Missing=Delta(missing_frames),Jumps=Delta(jumps),Run=Delta(current_run_ms),
    %% Conservative evidence only. Allow rate correction and callback quantisation.
    Required=ceil(Duration*0.9),
    GapLimit=2*ceil(Duration/max(1,Callbacks)),
    Status=if
        Missing>0 -> <<"missing_frames">>;
        Jumps>0 -> <<"timing_jump">>;
        Callbacks=:=0 -> <<"callbacks_stalled">>;
        Gap>GapLimit -> <<"callback_gap">>;
        Missing=:=0,Jumps=:=0,map_get(current_run_ms,X)>0,Run>=Required -> <<"continuous">>;
        true -> <<"unknown">>
    end,
    #{<<"status">> => Status,<<"callbacks">> => Callbacks,<<"duration_ms">> => Duration,
      <<"render_gap_ms">> => Gap,<<"gap_limit_ms">> => GapLimit,<<"required_run_ms">> => Required,
      <<"run_delta_ms">> => Run,<<"missing_frames">> => Missing,<<"jumps">> => Jumps,<<"late">> => Late,
      <<"primary_changes">> => Delta(primary_changes),<<"standby_recovered">> => Delta(standby_recovered),
      <<"packets">> => Delta(packets)}.

handle_call({page,Before},_,#{events := T,id := Id,seq := Seq,session := Session}=S) ->
    Last=min(Seq,Before-1),Oldest=max(1,Seq-?LIMIT+1),First=max(Oldest,Last-?PAGE+1),
    Rows=case Last<First of true -> [];false -> [ets:lookup_element(T,I,3) || I <- lists:seq(Last,First,-1)] end,
    {reply,{ok,#{<<"history_id">> => Id,<<"session">> => Session,<<"events">> => Rows,
                 <<"rolled">> => Seq>?LIMIT,<<"more">> => First>Oldest,
                 <<"runtime_stalls_omitted">> => maps:get(stall_omitted_total,S,0)}},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

validate(#{<<"history_id">> := Id,<<"session">> := Session,<<"events">> := Rows,
           <<"rolled">> := Rolled,<<"more">> := More}=Page,Before) ->
    Omitted=maps:get(<<"runtime_stalls_omitted">>,Page,0),
    true=is_integer(Omitted) andalso Omitted>=0,
    true=map_size(Page)=<16 andalso swarm_hex:valid(Id,16) andalso swarm_hex:valid(Session,32),
    true=is_boolean(Rolled) andalso is_boolean(More) andalso length(Rows)=< ?PAGE
        andalso (not More orelse length(Rows)=:=?PAGE),
    lists:foldl(fun(#{<<"seq">> := N,<<"at_ms">> := At,<<"action">> := A,<<"reason">> := R,
                      <<"details">> := D,<<"playback">> := P}=Row,Prev) ->
        true=map_size(Row)=<16 andalso is_integer(N) andalso N>0 andalso N<Prev andalso is_integer(At),
        true=is_binary(A) andalso scalar(A) andalso is_binary(R) andalso scalar(R),
        [true=map_size(M)=<32 andalso lists:all(fun({K,V}) -> is_binary(K) andalso scalar(K) andalso scalar(V) end,
            maps:to_list(M)) || M <- [D,P]],
        case P of
            #{<<"status">> := <<"unknown">>} when map_size(P)=:=1 -> ok;
            _ ->
                [true=is_integer(maps:get(K,P)) || K <- [<<"from_ms">>,<<"to_ms">>,<<"missing_frames">>,
                    <<"primary_changes">>,<<"standby_recovered">>]]
        end,
        true=is_binary(maps:get(<<"status">>,P)),N
    end,Before,Rows),ok.
