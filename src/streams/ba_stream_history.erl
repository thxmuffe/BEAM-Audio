%% A Session's rolling decision log. Only bounded control metadata and the
%% existing native counter pushes cross this boundary, never packet contents.
-module(ba_stream_history).
-behaviour(gen_server).
-export([start_link/0,event/3,path/4,sample/1,page/1,validate/2]).
-export([init/1,handle_call/3,handle_cast/2]).
-define(LIMIT,10000).
-define(PAGE,20).
-define(MAX_MS,2500).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
stamp() -> {erlang:monotonic_time(millisecond),erlang:system_time(millisecond)}.

event(Action,Reason,Details) ->
    gen_server:cast(ba_session_scope:ref(?MODULE),{event,stamp(),Action,Reason,Details}).

path(Action,Reason,R,Extra) ->
    Intent=maps:get(intent,R,#{}),
    Peer=maps:get(upstream,R,maps:get(device,Intent,undefined)),
    Ssrc=case maps:get(answer,R,undefined) of #{<<"ssrc">> := Id} -> Id;_ -> undefined end,
    event(Action,Reason,maps:merge(#{peer => Peer,origin => maps:get(device,Intent,undefined),
        incarnation => maps:get(incarnation,R,undefined),subscription => maps:get(id,Intent,undefined),attempt => maps:get(attempt,R,undefined),
        ssrc => Ssrc},Extra)).

sample(#{callbacks := C,speakers := Speakers,host_ns := Host,render_gap_ms := Gap}) ->
    Rows=maps:from_list([{Id,maps:with([receiver_started_ns,missing_frames,current_run_ms,jumps,
        primary_changes,standby_recovered,packets],R)} || #{ssrc := Id}=R <- Speakers]),
    gen_server:cast(ba_session_scope:ref(?MODULE),{sample,stamp(),self(),{C,Host,Gap},Rows});
sample(_) -> ok.

page(Before) ->
    try gen_server:call(ba_session_scope:ref(?MODULE),{page,Before},2000)
    catch exit:_ -> {error,unavailable} end.

init([]) ->
    {ok,#{events => ets:new(events,[ordered_set,private,compressed]),seq => 0,checked => 0,
          session => ba_session_scope:current(),id => binary:encode_hex(crypto:strong_rand_bytes(8))}}.

handle_cast({event,{Time,At},Action,Reason,Details},#{events := T,seq := Seq}=S) ->
    Row=#{<<"seq">> => Seq+1,<<"at_ms">> => At,<<"action">> => text(Action),<<"reason">> => text(Reason),
          <<"details">> => maps:from_list([{atom_to_binary(K),V} || {K,V} <- maps:to_list(Details),scalar(V)]),
          <<"playback">> => #{<<"status">> => <<"unknown">>}},
    ets:insert(T,{Seq+1,Time,Row}),ets:delete(T,Seq+1-?LIMIT),
    {noreply,S#{seq := Seq+1}};
handle_cast({sample,_,_,_,_}=Sample,#{events := T,seq := Seq,checked := Checked}=S) ->
    Before=maps:get(previous,S,undefined),
    lists:foreach(fun(I) -> annotate(T,I,Before,Sample) end,lists:seq(max(Seq-?LIMIT,Checked)+1,Seq)),
    {noreply,S#{previous => Sample,checked := Seq}};
handle_cast(_,S) -> {noreply,S}.

text(A) when is_atom(A) -> atom_to_binary(A);
text(B) when is_binary(B),byte_size(B)=<64 -> B;
text(_) -> <<"unknown">>.
scalar(N) -> is_integer(N) orelse is_boolean(N) orelse (is_binary(N) andalso byte_size(N)=<64).

%% Only compare adjacent samples from the same receiver on the same engine.
%% A shared counter window can cover several decisions. It cannot prove cause.
annotate(T,I,{sample,{A,From},Engine,{C0,H0,_},Old},{sample,{B,To},Engine,{C1,H1,Gap},New})
        when B>A,B-A=< ?MAX_MS,C1>=C0,H1>H0,H1-H0=< ?MAX_MS*1000000 ->
    [{I,Time,#{<<"details">> := Details}=Row}]=ets:lookup(T,I),
    Id=maps:get(<<"ssrc">>,Details,undefined),
    case {Time>=A andalso Time<B,maps:find(Id,Old),maps:find(Id,New)} of
        {true,{ok,#{receiver_started_ns := Start}=X},{ok,#{receiver_started_ns := Start}=Y}} ->
            Evidence=evidence(X,Y,C1-C0,ceil((H1-H0)/1000000),Gap),
            ets:insert(T,{I,Time,Row#{<<"playback">> := Evidence#{<<"from_ms">> => From,<<"to_ms">> => To}}});
        _ -> ok
    end;
annotate(_,_,_,_) -> ok.

evidence(X,Y,Callbacks,Duration,Gap) ->
    Delta=fun(K) -> maps:get(K,Y)-maps:get(K,X) end,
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
      <<"run_delta_ms">> => Run,<<"missing_frames">> => Missing,<<"jumps">> => Jumps,
      <<"primary_changes">> => Delta(primary_changes),<<"standby_recovered">> => Delta(standby_recovered),
      <<"packets">> => Delta(packets)}.

handle_call({page,Before},_,#{events := T,id := Id,seq := Seq,session := Session}=S) ->
    Last=min(Seq,Before-1),Oldest=max(1,Seq-?LIMIT+1),First=max(Oldest,Last-?PAGE+1),
    Rows=case Last<First of true -> [];false -> [ets:lookup_element(T,I,3) || I <- lists:seq(Last,First,-1)] end,
    {reply,{ok,#{<<"history_id">> => Id,<<"session">> => Session,<<"events">> => Rows,
                 <<"rolled">> => Seq>?LIMIT,<<"more">> => First>Oldest}},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

validate(#{<<"history_id">> := Id,<<"session">> := Session,<<"events">> := Rows,
           <<"rolled">> := Rolled,<<"more">> := More}=Page,Before) ->
    true=map_size(Page)=:=5 andalso ba_hex:valid(Id,16) andalso ba_hex:valid(Session,32),
    true=is_boolean(Rolled) andalso is_boolean(More) andalso length(Rows)=< ?PAGE
        andalso (not More orelse length(Rows)=:=?PAGE),
    lists:foldl(fun(#{<<"seq">> := N,<<"at_ms">> := At,<<"action">> := A,<<"reason">> := R,
                      <<"details">> := D,<<"playback">> := P}=Row,Prev) ->
        true=map_size(Row)=:=6 andalso is_integer(N) andalso N>0 andalso N<Prev andalso is_integer(At),
        true=is_binary(A) andalso scalar(A) andalso is_binary(R) andalso scalar(R),
        [true=map_size(M)=<16 andalso lists:all(fun({K,V}) -> is_binary(K) andalso scalar(K) andalso scalar(V) end,
            maps:to_list(M)) || M <- [D,P]],
        case P of
            #{<<"status">> := <<"unknown">>} when map_size(P)=:=1 -> ok;
            _ ->
                [true=is_integer(maps:get(K,P)) || K <- [<<"from_ms">>,<<"to_ms">>,<<"missing_frames">>,
                    <<"primary_changes">>,<<"standby_recovered">>]]
        end,
        true=lists:member(maps:get(<<"status">>,P),[<<"unknown">>,<<"continuous">>,<<"missing_frames">>,
            <<"callbacks_stalled">>,<<"callback_gap">>,<<"timing_jump">>]),N
    end,Before,Rows),ok.
