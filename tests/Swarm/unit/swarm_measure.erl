%% Opt-in unit fixture. Run in an isolated VM as described in docs/SWARM-ROUTING.md.
%% Let real request timers and the gossip retention window elapse.
-module(swarm_measure).
-export([run/0,lookup_cost/0]).

run() ->
    N=500,
    io:format("~s",[erlang:system_info(system_version)]),
    {Pub,Key}=crypto:generate_key(eddsa,ed25519),
    A=binary:encode_hex(Pub),C=swarm_hex:random(32),Session=swarm_hex:random(16),
    {Inv,IK}=swarm_authentication:invitation_key(swarm_hex:random(16)),
    Context=#{session => Session,invitation => Inv,join => swarm_authentication:join(Session,A,IK)},
    S=#{routes => undefined,records => #{},river_packets => #{},river_fp => #{},context => Context,
        envelope => crypto:strong_rand_bytes(32)},
    Options=[protected,set,{read_concurrency,true}],
    Table=ets:new(swarm_gossip,[named_table|Options]),
    Plain=ets:new(without_hop,Options),
    Base=ets:info(Table,memory),
    true=register(swarm_gossip,self()),
    {ok,Server}=swarm_reads:start_link(),
    Peer=swarm:peer(swarm:current(),C),
    Read=#{<<"read">> => <<"capabilities">>,<<"metrics">> => false},
    T=erlang:monotonic_time(millisecond),
    Refs=[begin {ok,R}=swarm:request(Peer,read,Read),R end || _ <- lists:seq(1,N)],
    First=batch(N,A,Key,Plain,S),
    {Workers,Timers}=sample(first,T,Server,First,Plain,Base),
    Second=batch(N,A,Key,Plain,First),
    {_,Remaining}=sample(retry,T,Server,Second,Plain,Base),
    [receive {swarm,R,{done,timeout}} -> ok after 6000 -> error(missing_timeout) end || R <- Refs],
    {[],[]}=sample(timeout,T,Server,Second,Plain,Base),
    []=[X || X <- Timers++Remaining,erlang:read_timer(X)=/=false],
    []=[P || P <- Workers,is_process_alive(P)],
    #{routes := {TableId,_}=Routes}=Second,
    true=2*N=:=ets:info(TableId,size),
    %% The owner handles expiry even if no more casts arrive.
    drain_routes(Routes,T),
    undefined=ets:info(TableId),
    Idle=Second#{routes := undefined},
    [{K,#{topic := Topic}}|_]=maps:to_list(maps:get(records,Second)),
    []=swarm_gossip_table:records(Topic),
    true=ets:member(Table,K),
    sample(idle,T,Server,Idle,Plain,Base),
    ok=swarm_requests:ask(C,swarm_hex:random(16),Read),
    {Micros,Final}=timer:tc(fun() -> batch(1,A,Key,Plain,Idle) end),
    1=map_size(maps:get(records,Final)),1=ets:info(Table,size),
    io:format("next store incl signing, sealing, checking and cleanup ~p us~n",[Micros]),
    sample(next_store,T,Server,Final,Plain,Base),
    swarm_read_routes:close(maps:get(routes,Final)),
    gen_server:stop(Server),unregister(swarm_gossip),ets:delete(Table),ets:delete(Plain),ok.

%% Capture the same casts the origin gossip server would sign. Model one
%% relay's storage using verified records and the incoming peer as reply_via.
batch(0,_,_,_,S) -> S;
batch(N,A,Key,Plain,#{context := Ctx,envelope := Envelope}=S) ->
    {C,Topic,V}=receive {'$gen_cast',{make,To,Q,Value}} -> {To,Q,Value}
                after 4000 -> error(missing_read) end,
    Now=erlang:system_time(millisecond),
    P=swarm_gossip_record:sign(Ctx,A,Key,{C,Topic,V},Now),
    Frame=swarm_gossip_send:control(P),
    Wire=swarm_gossip_send:seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(C)},
                               <<"message">> => Frame},S),
    #{<<"message">> := #{<<"record">> := Packet}}=swarm_gossip_seal:open(Envelope,maps:get(session,Ctx),Wire),
    {ok,R}=swarm_gossip_record:check(Packet,Ctx,Now),
    K={maps:get(author,R),maps:get(subject,R),maps:get(topic,R)},Row=R#{packet => Packet},
    ets:insert(Plain,{K,Row}),
    #{lifetime := Life}=swarm_gossip_record:topic(Topic),
    {accepted,Routes}=swarm_read_routes:accept(maps:get(routes,S),K,maps:get(revision,R)+Life,A,maps:get(<<"id">>,V)),
    {ok,A}=swarm_read_routes:lookup(Routes,K,Now),
    case map_size(maps:get(records,S)) of
        0 ->
            io:format("signed ~p backing ~p relay ~p direct ~p bytes~n",
              [byte_size(Packet),binary:referenced_byte_size(Packet),byte_size(Wire),byte_size(swarm_gossip_send:seal(Frame,S))]);
        _ -> ok
    end,
    batch(N-1,A,Key,Plain,swarm_gossip_table:store(K,Row#{reply_via => A},S#{routes := Routes})).

drain_routes(undefined,_) -> ok;
drain_routes({_,Ref}=Routes,T) ->
    receive {timeout,Ref,expire_read_routes} ->
        Now=erlang:system_time(millisecond),
        {Us,Next}=timer:tc(swarm_read_routes,expire,[Routes,Ref,Now]),
        io:format("~p ms compact sweep ~p us~n",[erlang:monotonic_time(millisecond)-T,Us]),
        drain_routes(Next,T)
    after 62000 -> error(missing_sweep) end.

sample(Stage,T,Server,#{records := Records,routes := Routes},Plain,Base) ->
    Ms=erlang:monotonic_time(millisecond)-T,
    #{waiting := W}=sys:get_state(Server),
    Timers=[Timer || #{timers := Ts} <- maps:values(W), Timer <- Ts],
    {monitors,Monitors}=process_info(Server,monitors),
    Workers=[Pid || {process,Pid} <- Monitors],
    WorkerBytes=lists:sum([B || P <- Workers,{memory,B} <- [process_info(P,memory)]]),
    Word=erlang:system_info(wordsize),
    Size=fun(X) -> Word*erts_debug:size(X) end,
    io:format("~p ~p ms waiting ~p term ~p B live timers ~p monitors ~p workers ~p B records ~p ETS rows ~p delta ~p B~n",
        [Stage,Ms,map_size(W),Size(W),length([X || X <- Timers,erlang:read_timer(X)=/=false]),
         length(Monitors),WorkerBytes,map_size(Records),ets:info(swarm_gossip,size),(ets:info(swarm_gossip,memory)-Base)*Word]),
    case Routes of
        undefined -> io:format("compact table released~n");
        {Table,_} -> io:format("compact rows ~p total ~p B~n",[ets:info(Table,size),ets:info(Table,memory)*Word])
    end,
    case Stage of
        retry ->
            [{K,R}|_]=maps:to_list(Records),
            io:format("one row heap ~p B without hop ~p B ETS hop delta ~p B total~n",
                [Size({K,R}),Size({K,maps:remove(reply_via,R)}),
                 (ets:info(swarm_gossip,memory)-ets:info(Plain,memory))*Word]);
        _ -> ok
    end,
    {Workers,Timers}.

%% Isolate the per-block lookup. Use fresh copies of the keys, as a decoded
%% answer does, and alternate the order to reduce warm-up bias.
lookup_cost() ->
    A=swarm_hex:random(32),C=swarm_hex:random(32),Now=erlang:system_time(millisecond),
    Keys=[{A,C,<<"request:",(swarm_hex:random(16))/binary>>} || _ <- lists:seq(1,1000)],
    Records=maps:from_keys(Keys,#{reply_via => A,revision => Now}),
    Routes=lists:foldl(fun({_,_,<<"request:",Id/binary>>}=K,Acc) ->
        #{lifetime := Life}=swarm_gossip_record:topic(element(3,K)),
        {accepted,Next}=swarm_read_routes:accept(Acc,K,Now+Life,A,Id),Next
    end,undefined,Keys),
    Queries=binary_to_term(term_to_binary(Keys)),
    Map=fun(K) -> #{reply_via := Hop}=maps:get(K,Records),Hop end,
    Compact=fun(K) -> {ok,Hop}=swarm_read_routes:lookup(Routes,K,erlang:system_time(millisecond)),Hop end,
    lists:foreach(fun({Name,F}) ->
        {Us,ok}=timer:tc(fun() ->
            lists:foreach(fun(_) -> lists:foreach(fun(K) -> A=F(K) end,Queries) end,lists:seq(1,100))
        end),
        io:format("~p 100000 lookups ~p us~n",[Name,Us])
    end,[{map,Map},{compact,Compact},{compact,Compact},{map,Map}]),
    swarm_read_routes:close(Routes).
