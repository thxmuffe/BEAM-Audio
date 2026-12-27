%% A bounded session-wide request over the signed gossip river. Each author
%% answers once; an idle timeout or the deadline ends collection, never membership.
-module(swarm_collection).
-behaviour(gen_server).
-export([start_link/0,collect/3,collect/4,partial/0,max_ms/0,request/4,report/4,decode_kind/1,answer/3,valid_request/1,valid_answer/1]).
-export([graph_block/4,valid_graph_block/1,complete/2,complete_report/3]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
-export_type([kind/0]).
-callback answer(monitor | monitor_graph) -> map().
-callback encode(map()) -> binary().
-callback decode(binary(),binary(),binary()) -> {ok,map()} | error.
-callback valid_capabilities(map()) -> ok.
-ifdef(TEST).
-export([newest/2,spread/3,local_value/1]).
-endif.
-define(FIRST_MS,4000).
-define(LIMIT_MS,120000).
-define(GRAPH_BLOCK,720).
-define(GRAPH_BLOCKS,32).
%% Packets in a typical graph report.
-define(REPORT_BLOCKS,4).
%% Answers to one question aim to reach the asker at this rate, half of what
%% its report queue can process (swarm_gossip_work).
-define(ANSWERS_PER_S,400).

max_ms() -> ?LIMIT_MS.

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).
-type kind() :: devices | monitor | monitor_graph.
-spec decode_kind(binary()) -> kind().
decode_kind(<<"devices">>) -> devices;
decode_kind(<<"monitor">>) -> monitor;
decode_kind(<<"monitor_graph">>) -> monitor_graph.

-spec collect(kind(),pos_integer(),pos_integer()) -> {ok,list()}.
collect(Kind,Idle,Max) -> collect(Kind,Idle,Max,infinity).
-spec collect(kind(),pos_integer(),pos_integer(),pos_integer() | infinity) -> {ok,list()}.
collect(Kind,Idle,Max,Limit) when is_integer(Idle),Idle>0,is_integer(Max),Max>0,Max=< ?LIMIT_MS ->
    ba_collection_limits:run(collection,fun() ->
        Value=local_value(Kind),
        Server=ba_session_scope:ref(?MODULE),Token=make_ref(),
        try gen_server:call(Server,{collect,Kind,Value,Idle,Max,Limit,Token},Max+2000)
        catch exit:Reason -> gen_server:cast(Server,{cancel,Token}),exit(Reason) end
    end).
%% What the newest running graph and device collections have heard so far; a
%% collection keeps no state once it has finished.
partial() -> gen_server:call(ba_session_scope:ref(?MODULE),partial).
%% Answer a question everybody got: at a random moment, so that the answers of a
%% large Session do not arrive in one burst. Nobody knows its size; the Devices
%% whose messages came by give an estimate.
-spec request(binary(),binary(),kind(),integer()) -> ok.
request(Author,Id,Kind,Expires) ->
    answer_after(fun() ->
        Devices=map_size(swarm_gossip_heard:authored())+1,
        rand:uniform(spread(Kind,Devices,Expires-erlang:system_time(millisecond))+1)-1
    end,Author,Id,Kind,Expires).
%% Answer now: a Watch already gives each Device its own moment.
report(Author,Id,Kind,Expires) -> answer_after(fun() -> 0 end,Author,Id,Kind,Expires).

%% Never more than half the time left, so that late answers still count.
spread(Kind,Devices,Left) ->
    Packets=case Kind of monitor_graph -> ?REPORT_BLOCKS;_ -> 1 end,
    max(0,min(Left div 2,Devices*Packets*1000 div ?ANSWERS_PER_S)).

answer_after(Delay,Author,Id,Kind,Expires) ->
    _=ba_session_scope:spawn(fun() ->
        timer:sleep(Delay()),
        try
            Value=local_value(Kind),
            case erlang:system_time(millisecond)<Expires of
                true -> send_answer(Author,Kind,Id,Value,Expires);
                false -> ok
            end
        catch exit:_ -> ok end
    end),ok.

send_answer(To,monitor_graph,Id,Snapshot,Expires) ->
    Blocks=split((reports()):encode(Snapshot)),
    case length(Blocks)=< ?GRAPH_BLOCKS of
        true ->
            Last=length(Blocks)-1,
            [ba_gossip:observe(To,<<"collect_answer:",Id/binary,":",(integer_to_binary(N))/binary>>,
                #{<<"expires_ms">> => Expires,<<"data">> => Data,<<"more">> => N<Last})
                || {N,Data} <- lists:zip(lists:seq(0,Last),Blocks)],ok;
        false -> ok
    end;
send_answer(To,_,Id,Value,Expires) ->
    ba_gossip:observe(To,<<"collect_answer:",Id/binary>>,Value#{<<"expires_ms">> => Expires}).

split(Bin) when byte_size(Bin)=< ?GRAPH_BLOCK -> [Bin];
split(<<Block:?GRAPH_BLOCK/binary,Rest/binary>>) -> [Block|split(Rest)].

%% Device lists need no application capabilities. Use the same label as the
%% current capability publisher, or the Device identity without a publisher.
local_value(devices) ->
    Instance=case ba_published_state:read(swarm_label_instance) of
        {ok,#{value := Id}} -> Id;
        unknown -> ba_authentication:device_id()
    end,
    #{<<"name">> => ba_device_label:local(Instance)};
local_value(Kind) -> (reports()):answer(Kind).
reports() -> ba_settings:component(session_reports).

answer(Author,Id,Value) -> gen_server:cast(ba_session_scope:ref(?MODULE),{answer,Author,Id,Value}).
graph_block(Author,Id,N,Value) -> gen_server:cast(ba_session_scope:ref(?MODULE),{graph_block,Author,Id,N,Value}).
valid_request(#{<<"kind">> := Kind,<<"expires_ms">> := End}=V)
        when map_size(V)=:=2,is_integer(End),End>0 ->
    _=decode_kind(Kind),ok.
valid_graph_block(#{<<"expires_ms">> := End,<<"data">> := Data,<<"more">> := More}=V)
        when map_size(V)=:=3,is_integer(End),End>0,is_binary(Data),byte_size(Data)=< ?GRAPH_BLOCK,
             is_boolean(More) -> ok.
valid_answer(#{<<"name">> := Name,<<"expires_ms">> := End}=V)
        when is_integer(End),End>0,is_binary(Name),byte_size(Name)>0,byte_size(Name)=<256 ->
    true=is_list(unicode:characters_to_list(Name)),
    case V of
        _ when map_size(V)=:=2 -> ok;
        #{<<"capabilities">> := #{<<"device_name">> := Name}=Caps} when map_size(V)=:=3 ->
            ok=(reports()):valid_capabilities(Caps)
    end.

init([]) -> {ok,#{}}.
handle_call({collect,Kind,Value,Idle,MaxMs,Limit,Token},From,S)
        when Kind=:= devices; Kind=:= monitor; Kind=:= monitor_graph ->
    Id=ba_hex:random(16),
    Self=ba_authentication:device_id(),
    Now=erlang:monotonic_time(millisecond),
    Expires=erlang:system_time(millisecond)+MaxMs,
    %% Graph blocks can arrive in bursts under load; use the full existing
    %% deadline instead of declaring the graph complete during a quiet gap,
    %% unless every Device named as a neighbour has reported (complete/2).
    Wait=case Kind of monitor_graph -> MaxMs;_ -> min(Idle,MaxMs) end,
    %% In a large Session the first answers can take longer than a short idle
    %% time (gossip hops); until one arrives, wait up to ?FIRST_MS, not Idle.
    First=case Kind of monitor_graph -> MaxMs;_ -> min(max(Idle,?FIRST_MS),MaxMs) end,
    Timer=erlang:start_timer(First,self(),{idle,Id}),
    Max=erlang:start_timer(MaxMs,self(),{deadline,Id}),
    ba_gossip:observe(session,<<"collect_request:",Id/binary>>,#{<<"kind">> => atom_to_binary(Kind),<<"expires_ms">> => Expires}),
    {noreply,S#{Id => #{from => From,token => Token,monitor => monitor(process,element(1,From)),kind => Kind,limit => Limit,rows => #{Self => row(Self,Value)},blocks => #{},
                         timer => Timer,max => Max,idle => Wait,deadline => Now+MaxMs,expires => Expires}}};
handle_call(partial,_,S) ->
    {reply,#{graph => newest(monitor_graph,S),devices => newest(devices,S)},S};
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

handle_cast({cancel,Token},S) -> {noreply,discard(token,Token,S)};
handle_cast({answer,Author,Id,#{<<"expires_ms">> := Expires}=Value},S) ->
    Now=erlang:monotonic_time(millisecond),
    case maps:find(Id,S) of
        {ok,#{rows := Rows,deadline := Deadline,expires := Expires,kind := Kind}=C}
                when Now<Deadline,Kind=/= monitor_graph,not is_map_key(Author,Rows) ->
            case (Kind=:= monitor) =:= maps:is_key(<<"capabilities">>,Value) of
                true -> add_row(Id,Author,row(Author,Value),C,S,Now);
                false -> {noreply,S}
            end;
        _ -> {noreply,S}
    end;
handle_cast({graph_block,Author,Id,N,#{<<"expires_ms">> := Expires,<<"data">> := Data,<<"more">> := More}},S) ->
    Now=erlang:monotonic_time(millisecond),
    case maps:find(Id,S) of
        {ok,#{kind := monitor_graph,deadline := Deadline,expires := Expires,rows := Rows,blocks := Pending}=C}
                when Now<Deadline,not is_map_key(Author,Rows) ->
            Blocks=(maps:get(Author,Pending,#{}))#{N => {Data,More}},
            [#{snapshot := #{<<"session">> := Session}}|_]=maps:values(Rows),
            case complete_report(Blocks,Author,Session) of
                {ok,Report} -> add_row(Id,Author,row(Author,Report),C#{blocks := maps:remove(Author,Pending)},S,Now);
                error -> {noreply,S};
                incomplete -> wait_more(Id,C#{blocks := Pending#{Author => Blocks}},S,Now)
            end;
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

newest(Kind,S) ->
    case [{Deadline,Rows} || #{kind := K,deadline := Deadline,rows := Rows} <- maps:values(S),K=:=Kind] of
        [] -> [];
        Running -> {_,Rows}=lists:max(Running),lists:sort(maps:values(Rows))
    end.

%% The report of Author once every block of it has arrived: {ok,Report}, incomplete or error.
complete_report(Blocks,Author,Session) ->
    case [N || {N,{_,false}} <- maps:to_list(Blocks)] of
        [Last] when map_size(Blocks)=:=Last+1 ->
            case lists:all(fun(N) -> maps:is_key(N,Blocks) end,lists:seq(0,Last)) of
                true ->
                    (reports()):decode(iolist_to_binary([element(1,maps:get(N,Blocks)) || N <- lists:seq(0,Last)]),
                        Author,Session);
                false -> error
            end;
        [] -> incomplete;
        [_] -> incomplete;
        _ -> error
    end.

add_row(Id,Author,Row,#{rows := Rows,limit := Limit}=C,S,Now) ->
    Updated=Rows#{Author => Row},
    case complete(Updated,Limit) of
        true -> finish(Id,S#{Id := C#{rows := Updated}});
        false -> wait_more(Id,C#{rows := Updated},S,Now)
    end.

%% No Device knows the whole Session; in a connected one, following neighbours
%% reaches every Device, so the graph is whole once each one named has reported.
complete(Rows,neighbours) ->
    lists:all(fun(Id) -> is_map_key(Id,Rows) end,
              [N || #{snapshot := Snapshot} <- maps:values(Rows),N <- maps:get(<<"neighbours">>,Snapshot,[])]);
complete(Rows,Limit) -> map_size(Rows)=:=Limit.

wait_more(Id,#{timer := Timer,idle := Idle,deadline := Deadline}=C,S,Now) ->
    erlang:cancel_timer(Timer),
    T=erlang:start_timer(min(Idle,Deadline-Now),self(),{idle,Id}),
    {noreply,S#{Id := C#{timer := T}}}.

handle_info({timeout,T,{idle,Id}},S) ->
    case maps:find(Id,S) of {ok,#{timer := T}} -> finish(Id,S);_ -> {noreply,S} end;
handle_info({timeout,T,{deadline,Id}},S) ->
    case maps:find(Id,S) of {ok,#{max := T}} -> finish(Id,S);_ -> {noreply,S} end;
handle_info({'DOWN',Ref,process,_,_},S) -> {noreply,discard(monitor,Ref,S)};
handle_info(_,S) -> {noreply,S}.
cleanup(#{timer := T,max := M}=C) ->
    erlang:cancel_timer(T),erlang:cancel_timer(M),
    [demonitor(Ref,[flush]) || {ok,Ref} <- [maps:find(monitor,C)]],ok.
discard(Key,Value,S) ->
    maps:filter(fun(_,C) ->
        case maps:get(Key,C,undefined)=:=Value of true -> cleanup(C),false;false -> true end
    end,S).
finish(Id,S) ->
    case maps:take(Id,S) of
        {#{from := From,rows := Rows}=C,Rest} ->
            cleanup(C),
            gen_server:reply(From,{ok,lists:sort(maps:values(Rows))}),{noreply,Rest};
        error -> {noreply,S}
    end.

row(Id,#{<<"name">> := Name,<<"capabilities">> := Caps}) -> #{id => Id,name => Name,capabilities => Caps};
row(Id,#{<<"name">> := Name}) -> #{id => Id,name => Name};
row(Id,#{<<"device">> := Id}=Snapshot) -> #{id => Id,snapshot => Snapshot}.
