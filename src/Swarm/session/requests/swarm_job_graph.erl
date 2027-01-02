%% The "graph" task of a job (docs/SESSIONS.md). It runs in the job, on every
%% member, and stops with it. A worker asks its share of the parent Session's
%% Devices for their graphs and keeps the newest of each; the asker fetches them
%% from the workers only when somebody wants them. What is fetched is what has
%% arrived: a missing Device or worker is a smaller answer, never a wait.
-module(swarm_job_graph).
-behaviour(gen_server).
-behaviour(swarm_gossip_owners).
-export([start_link/0,fetch/2,gossip_topic/1,gossip_event/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).

-define(TICK_MS,1000).
-define(INTERVAL_MS,10000).
-define(MIN_MS,5000).
%% The most Devices one worker watches.
-define(SHARE,50).
-define(FETCH_MS,3000).
-define(PART_MS,30000).
-define(BLOCK,720).
%% A held part's record has a longer name, so less room for the part.
-define(HELD,600).
-define(BLOCKS,32).

start_link() -> gen_server:start_link(swarm_scope:registration(?MODULE),?MODULE,[],[]).

%% The asker's fetch of at most Limit graphs.
fetch(Job,Limit) when is_integer(Limit),Limit>0,Limit=<1000 ->
    case swarm_jobs:info(Job) of
        #{role := asker,task := <<"graph">>} ->
            swarm_scope:run(Job,fun() -> gen_server:call(swarm_scope:ref(?MODULE),{fetch,Limit},?FETCH_MS+2000) end);
        _ -> {error,<<"No graph job of this Device has that ID.">>}
    end;
fetch(_,_) -> {error,<<"Fetch 1 to 1000 graphs.">>}.

%% ---- Records -----------------------------------------------------------------------------
%% In the parent Session: a worker asks a Device, which answers in blocks. In the
%% job: the asker asks a worker, which sends what it holds and says how much.
gossip_topic(<<"graph_ask">>) ->
    {graph_ask,addressed,?PART_MS,fun(#{<<"job">> := J}=V) when map_size(V)=:=1 -> true=swarm_hex:valid(J,32),ok end};
gossip_topic(<<"graph_report:",N/binary>>) ->
    _=block(N),
    {graph_report,addressed,?PART_MS,fun(#{<<"job">> := J,<<"data">> := D,<<"more">> := M}=V)
        when map_size(V)=:=3,is_binary(D),byte_size(D)=<?BLOCK,is_boolean(M) -> true=swarm_hex:valid(J,32),ok end};
gossip_topic(<<"graph_fetch">>) ->
    {graph_fetch,addressed,?PART_MS,fun(#{<<"fetch">> := F,<<"limit">> := L}=V)
        when map_size(V)=:=2,is_integer(L),L>0,L=<1000 -> true=swarm_hex:valid(F,32),ok end};
%% The topic names the Device: a newer record replaces an older one of its topic.
gossip_topic(<<"graph_held:",Id:64/binary,":",N/binary>>) ->
    true=swarm_hex:valid(Id,64),_=block(N),
    {graph_held,addressed,?PART_MS,fun(#{<<"fetch">> := F,<<"data">> := D,<<"more">> := M}=V)
        when map_size(V)=:=3,is_binary(D),byte_size(D)=<?HELD,is_boolean(M) -> true=swarm_hex:valid(F,32),ok end};
gossip_topic(<<"graph_sent">>) ->
    {graph_sent,addressed,?PART_MS,fun(#{<<"fetch">> := F,<<"count">> := C}=V)
        when map_size(V)=:=2,is_integer(C),C>=0 -> true=swarm_hex:valid(F,32),ok end};
gossip_topic(_) -> undefined.
block(N) ->
    I=binary_to_integer(N),true=I>=0 andalso I<?BLOCKS andalso N=:=integer_to_binary(I),I.

%% Anyone in a Session may already ask every Device for its graph, so a worker's
%% question needs no more than that.
gossip_event({delivered,#{author := Author,topic := <<"graph_ask">>,value := #{<<"job">> := Job}}}) ->
    _=swarm_scope:spawn(fun() ->
        send(Author,<<"graph_report:">>,#{<<"job">> => Job},swarm_collection:graph_blocks())
    end),ok;
gossip_event({delivered,#{author := Author,topic := <<"graph_report:",N/binary>>,value := #{<<"job">> := Job,<<"data">> := D,<<"more">> := M}}}) ->
    tell(Job,{report,Author,block(N),D,M});
gossip_event({delivered,#{author := Author,topic := <<"graph_fetch">>,value := #{<<"fetch">> := F,<<"limit">> := L}}}) ->
    tell(swarm_scope:current(),{wanted,Author,F,L});
gossip_event({delivered,#{author := Author,topic := <<"graph_held:",Id:64/binary,":",N/binary>>,
                          value := #{<<"fetch">> := F,<<"data">> := D,<<"more">> := M}}}) ->
    tell(swarm_scope:current(),{held,Author,F,Id,block(N),D,M});
gossip_event({delivered,#{author := Author,topic := <<"graph_sent">>,value := #{<<"fetch">> := F,<<"count">> := C}}}) ->
    tell(swarm_scope:current(),{sent,Author,F,C});
gossip_event(_) -> ok.
%% To this process in Job, if it runs there.
tell(Job,Message) -> swarm_scope:run(Job,fun() -> gen_server:cast(swarm_scope:ref(?MODULE),Message) end).
send(To,Prefix,Value,Blocks) when length(Blocks)=<?BLOCKS ->
    Last=length(Blocks)-1,
    [swarm_gossip:observe(To,<<Prefix/binary,(integer_to_binary(N))/binary>>,Value#{<<"data">> => D,<<"more">> => N<Last})
     || {N,D} <- lists:zip(lists:seq(0,Last),Blocks)],ok;
send(_,_,_,_) -> ok.

%% ---- The process -------------------------------------------------------------------------
init([]) ->
    erlang:send_after(?TICK_MS,self(),tick),
    %% reports: Device -> {At,Blocks}, the newest complete one. parts: still arriving.
    {ok,#{job => swarm_scope:current(),due => now_ms(),reports => #{},parts => #{},fetches => #{}}}.

handle_call({fetch,Limit},From,#{job := Job,fetches := Fetches}=S) ->
    #{parent := Parent,workers := Workers}=swarm_jobs:info(Job),
    case Workers of
        [] -> {reply,{ok,#{graphs => [],answered => 0,workers => 0}},S};
        _ ->
            F=swarm_hex:random(16),
            Each=(Limit+length(Workers)-1) div length(Workers),
            [swarm_gossip:observe(W,<<"graph_fetch">>,#{<<"fetch">> => F,<<"limit">> => Each}) || W <- Workers],
            erlang:send_after(?FETCH_MS,self(),{fetched,F}),
            Fetch=#{from => From,parent => Parent,workers => Workers,limit => Limit,sent => #{},parts => #{},graphs => #{}},
            {noreply,S#{fetches := Fetches#{F => Fetch}}}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% A worker's Devices answering.
handle_cast({report,Device,N,Data,More},#{reports := Reports,parts := Parts}=S) ->
    Block=(maps:get(Device,Parts,#{}))#{N => {Data,More}},
    case joined(Block) of
        incomplete -> {noreply,S#{parts := Parts#{Device => Block}}};
        Bin -> {noreply,S#{parts := maps:remove(Device,Parts),
                           reports := Reports#{Device => {now_ms(),Bin}}}}
    end;
%% The asker wants what this worker holds.
handle_cast({wanted,Asker,F,Limit},#{reports := Reports}=S) ->
    Held=lists:sublist(lists:sort(maps:to_list(Reports)),Limit),
    [send(Asker,<<"graph_held:",Device/binary,":">>,#{<<"fetch">> => F},split(Bin,?HELD)) || {Device,{_,Bin}} <- Held],
    swarm_gossip:observe(Asker,<<"graph_sent">>,#{<<"fetch">> => F,<<"count">> => length(Held)}),
    {noreply,S};
handle_cast({held,Worker,F,Device,N,Data,More},#{fetches := Fetches}=S) ->
    case Fetches of
        #{F := #{parts := Parts,graphs := Graphs,parent := Parent}=Fetch} ->
            Key={Worker,Device},Block=(maps:get(Key,Parts,#{}))#{N => {Data,More}},
            Next=case joined(Block) of
                incomplete -> Fetch#{parts := Parts#{Key => Block}};
                Bin -> Fetch#{parts := maps:remove(Key,Parts),
                              graphs := case graph(Bin,Device,Parent) of
                                  {ok,Graph} -> Graphs#{Device => {Worker,Graph}};
                                  error -> Graphs
                              end}
            end,
            {noreply,complete(F,S#{fetches := Fetches#{F := Next}})};
        _ -> {noreply,S}
    end;
handle_cast({sent,Worker,F,Count},#{fetches := Fetches}=S) ->
    case Fetches of
        #{F := #{sent := Sent}=Fetch} -> {noreply,complete(F,S#{fetches := Fetches#{F := Fetch#{sent := Sent#{Worker => Count}}}})};
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

handle_info(tick,#{job := Job,due := Due}=S) ->
    erlang:send_after(?TICK_MS,self(),tick),
    case now_ms()>=Due andalso swarm_jobs:info(Job) of
        #{role := worker,task := <<"graph">>}=Info -> {noreply,watch(Job,Info,S)};
        _ -> {noreply,S}
    end;
handle_info({fetched,F},S) -> {noreply,answer(F,S)};
handle_info(_,S) -> {noreply,S}.

%% Ask this worker's share again. A report not renewed for three rounds goes.
watch(Job,#{parent := Parent,workers := Workers,settings := Settings},#{reports := Reports}=S) ->
    Interval=case Settings of #{<<"interval_ms">> := I} when is_integer(I) -> max(?MIN_MS,I);_ -> ?INTERVAL_MS end,
    Self=swarm_authentication:device_id(),
    Mine=swarm_scope:run(Parent,fun() ->
        Known=lists:usort(Workers++swarm_direct_path:connected()++maps:keys(swarm_gossip_heard:authored())),
        Share=swarm_jobs:share(Self,Workers,{Known,?SHARE}),
        [swarm_gossip:observe(D,<<"graph_ask">>,#{<<"job">> => Job}) || D <- Share,D=/=Self],
        Share
    end),
    Own=case lists:member(Self,Mine) of
        true -> #{Self => {now_ms(),iolist_to_binary(swarm_scope:run(Parent,fun swarm_collection:graph_blocks/0))}};
        false -> #{}
    end,
    Old=now_ms()-3*Interval,
    Kept=maps:filter(fun(D,{At,_}) -> At>Old andalso lists:member(D,Mine) end,Reports),
    S#{due := now_ms()+Interval,reports := maps:merge(Kept,Own),parts := #{}}.

%% Every worker has said how much it sent and that much has arrived.
complete(F,#{fetches := Fetches}=S) ->
    #{F := #{workers := Workers,sent := Sent,graphs := Graphs}}=Fetches,
    Arrived=fun(W) -> length([ok || {_,{From,_}} <- maps:to_list(Graphs),From=:=W]) end,
    case lists:all(fun(W) -> is_map_key(W,Sent) andalso Arrived(W)>=map_get(W,Sent) end,Workers) of
        true -> answer(F,S);
        false -> S
    end.
answer(F,#{fetches := Fetches}=S) ->
    case maps:take(F,Fetches) of
        {#{from := From,workers := Workers,sent := Sent,graphs := Graphs,limit := Limit},Rest} ->
            Rows=[#{id => Device,snapshot => Graph} || {Device,{_,Graph}} <- lists:sort(maps:to_list(Graphs))],
            gen_server:reply(From,{ok,#{graphs => lists:sublist(Rows,Limit),
                                        answered => map_size(Sent),workers => length(Workers)}}),
            S#{fetches := Rest};
        error -> S
    end.
%% The report once every block of it has arrived.
joined(Blocks) ->
    case [N || {N,{_,false}} <- maps:to_list(Blocks)] of
        [Last] when map_size(Blocks)=:=Last+1 -> iolist_to_binary([element(1,maps:get(N,Blocks)) || N <- lists:seq(0,Last)]);
        _ -> incomplete
    end.
%% Checked against the Device it is about and the parent Session.
graph(Bin,Device,Parent) ->
    swarm_scope:run(Parent,fun() ->
        #{session := Session}=swarm_membership:status(),
        (swarm_settings:component(session_reports)):decode(Bin,Device,Session)
    end).
split(Bin,Size) when byte_size(Bin)=<Size -> [Bin];
split(Bin,Size) -> <<Part:Size/binary,Rest/binary>> =Bin,[Part|split(Rest,Size)].
now_ms() -> erlang:monotonic_time(millisecond).
