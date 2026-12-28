%% Device lifetime, outside the Session trees. Never polls a peer or stores links.
-module(swarm_join_history).
-behaviour(gen_server).
-export([start_link/0,started/1,changed/2,ended/1,page/2,page/4,measurements/0,validate/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-define(LIMIT,10000).
-define(PAGE,48).

start_link() -> swarm_device_scope:start_link(?MODULE).
now_ms() -> erlang:monotonic_time(millisecond).
stamp() -> {now_ms(),erlang:system_time(millisecond)}.

started(Kind) ->
    gen_server:cast(swarm_device_scope:ref(?MODULE),{start,swarm_session_scope:current(),self(),Kind,swarm_neighbours:target(),stamp()}).
changed(Session,Count) ->
    gen_server:cast(swarm_device_scope:ref(?MODULE),{count,Session,Count,stamp()}).
ended(Reason) ->
    gen_server:cast(swarm_device_scope:ref(?MODULE),{stop,swarm_session_scope:current(),self(),Reason,stamp()}).

init(Device) ->
    ok=swarm_device_scope:enter(Device,?MODULE),
    swarm_device_scope:new_table(?MODULE,[named_table,protected,set]),
    {ok,#{events => ets:new(events,[ordered_set,private]),seq => 0,active => #{},
          id => swarm_hex:random(8)}}.

handle_cast({start,Session,Owner,Kind,Target,{Start,At}=Time},S) when is_binary(Session) ->
    Next=finish(Session,replaced,Time,S),
    Row=#{<<"session">> => Session,<<"attempt">> => maps:get(seq,Next)+1,
          <<"started_ms">> => At,<<"target">> => Target,<<"count">> => 0,
          <<"half_ms">> => null,<<"full_ms">> => null},
    A=#{owner => Owner,ref => monitor(process,Owner),start => Start,row => Row},
    {noreply,record(Session,A,Kind,Time,Next)};
handle_cast({count,Session,N,{Now,_}=Time},#{active := Active}=S) ->
    case maps:find(Session,Active) of
        {ok,#{start := Start,row := #{<<"target">> := Target}=Row}=A} when Now>=Start ->
            Elapsed=Now-Start,
            Half=first(maps:get(<<"half_ms">>,Row),2*N>=Target,Elapsed),
            Full=first(maps:get(<<"full_ms">>,Row),N>=Target,Elapsed),
            Updated=Row#{<<"count">> := N,<<"half_ms">> := Half,<<"full_ms">> := Full},
            {noreply,record(Session,A#{row := Updated},neighbours,Time,S)};
        _ -> {noreply,S}
    end;
handle_cast({stop,Session,Owner,Reason,Time},#{active := Active}=S) ->
    case maps:find(Session,Active) of
        {ok,#{owner := Owner}} -> {noreply,finish(Session,Reason,Time,S)};
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

first(null,true,Elapsed) -> Elapsed;
first(Value,_,_) -> Value.

handle_info({'DOWN',Ref,process,_,_},#{active := Active}=S) ->
    case [Id || {Id,#{ref := R}} <- maps:to_list(Active),R=:=Ref] of
        [Session] -> {noreply,finish(Session,owner_down,stamp(),S)};
        [] -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

record(Session,#{row := Row,start := Start}=A,Kind,{Now,At},#{events := T,seq := Seq,active := Active}=S) ->
    Event=Row#{<<"event">> => atom_to_binary(Kind),<<"at_ms">> => At,
               <<"elapsed_ms">> => Now-Start,<<"seq">> => Seq+1},
    ets:insert(T,{Seq+1,Session,Event}),
    ets:delete(T,Seq+1-?LIMIT),
    ets:insert(swarm_device_scope:table(?MODULE),{Session,Event}),
    S#{seq := Seq+1,active := Active#{Session => A}}.

finish(Session,Reason,Time,#{active := Active}=S) ->
    case maps:find(Session,Active) of
        error -> S;
        {ok,#{ref := Ref}=A} ->
            demonitor(Ref,[flush]),
            Row=maps:get(row,A),
            Next=record(Session,A#{row := Row#{<<"count">> := 0}},Reason,Time,S),
            ets:delete(swarm_device_scope:table(?MODULE),Session),
            Next#{active := maps:remove(Session,Active)}
    end.

%% Reuse the graph's bounded list of timestamped measurements. No full history
%% in a graph report, and no new top-level fields for older graph readers.
measurements() ->
    try ets:lookup(swarm_device_scope:table(?MODULE),swarm_session_scope:current()) of
        [{_,R}] ->
            Start=maps:get(<<"started_ms">>,R),
            maps:from_list([{Name,[#{<<"at_ms">> => At,<<"value">> => V}]} ||
                {Name,At,V} <- [{<<"join_target">>,Start,maps:get(<<"target">>,R)},
                                {<<"join_attempt">>,Start,maps:get(<<"attempt">>,R)},
                                {<<"join_seq">>,maps:get(<<"at_ms">>,R),maps:get(<<"seq">>,R)},
                                {<<"join_elapsed_ms">>,maps:get(<<"at_ms">>,R),maps:get(<<"elapsed_ms">>,R)},
                                {<<"join_neighbours">>,maps:get(<<"at_ms">>,R),maps:get(<<"count">>,R)},
                                {<<"join_half_ms">>,Start,maps:get(<<"half_ms">>,R)},
                                {<<"join_full_ms">>,Start,maps:get(<<"full_ms">>,R)}],is_integer(V)]);
        [] -> #{}
    catch error:badarg -> #{} end.

page(Scope,Before) -> page(Scope,Before,0,undefined).
page(Scope,Before,After,Expected) ->
    try gen_server:call(swarm_device_scope:ref(?MODULE),{page,Scope,Before,After,Expected},2000)
    catch exit:_ -> {error,unavailable} end.

handle_call({page,Scope,Before,After,Expected},_,#{events := T,seq := Seq,id := Id}=S) ->
    Lower=case Expected=:=Id of true -> After;false -> 0 end,
    Filter=case Scope of all -> '_';_ -> Scope end,
    Match=[{{'$1',Filter,'$2'},[{'<','$1',Before},{'>','$1',Lower}],['$2']}],
    Rows=case ets:select_reverse(T,Match,?PAGE+1) of '$end_of_table' -> [];{List,_} -> List end,
    {reply,{ok,#{<<"history_id">> => Id,<<"rolled">> => Seq>?LIMIT,
                 <<"events">> => lists:sublist(Rows,?PAGE),<<"more">> => length(Rows)>?PAGE,
                 <<"after_seq">> => Lower,<<"retention_boundary">> => Lower>0 andalso Seq-?LIMIT>Lower}},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

validate(#{<<"history_id">> := Id,<<"rolled">> := Rolled,<<"events">> := Rows,<<"more">> := More}=P,Before) ->
    true=map_size(P)=<16 andalso swarm_hex:valid(Id,16) andalso is_boolean(Rolled) andalso is_boolean(More),
    After=maps:get(<<"after_seq">>,P,0),
    true=is_integer(After) andalso After>=0,
    true=is_boolean(maps:get(<<"retention_boundary">>,P,false)),
    true=length(Rows)=< ?PAGE andalso (not More orelse length(Rows)=:=?PAGE),
    lists:foldl(fun(#{<<"seq">> := Seq,<<"session">> := Session,<<"event">> := Kind}=Row,Prev) ->
        true=map_size(Row)=<32 andalso swarm_hex:valid(Session,32),
        true=lists:member(Kind,[<<"create">>,<<"join">>,<<"restore">>,<<"neighbours">>,<<"leave">>,
            <<"disconnect">>,<<"failed">>,<<"ended">>,<<"runtime_down">>,<<"owner_down">>,<<"replaced">>]),
        true=Seq<Prev andalso Seq>After andalso Seq>=maps:get(<<"attempt">>,Row),
        [true=is_integer(N) andalso N>=0 || K <- [<<"seq">>,<<"attempt">>,<<"started_ms">>,<<"at_ms">>,
            <<"elapsed_ms">>,<<"count">>,<<"target">>],N <- [maps:get(K,Row)]],
        [true=N=:=null orelse (is_integer(N) andalso N>=0 andalso N=<maps:get(<<"elapsed_ms">>,Row))
            || K <- [<<"half_ms">>,<<"full_ms">>],N <- [maps:get(K,Row)]],
        Seq
    end,Before,Rows),ok.
