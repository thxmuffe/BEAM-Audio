%% Opt-in unit fixture. Run in an isolated VM as described in docs/SWARM-READ.md.
%% Let real request timers and the gossip retention window elapse.
-module(ba_swarm_measure).
-export([run/0]).

run() ->
    N=500,
    io:format("~s",[erlang:system_info(system_version)]),
    {Pub,Key}=crypto:generate_key(eddsa,ed25519),
    A=binary:encode_hex(Pub),C=ba_hex:random(32),Session=ba_hex:random(16),
    {Inv,IK}=ba_authentication:invitation_key(ba_hex:random(16)),
    Context=#{session => Session,invitation => Inv,join => ba_authentication:join(Session,A,IK)},
    S=#{records => #{},river_packets => #{},river_fp => #{},context => Context,
        envelope => crypto:strong_rand_bytes(32)},
    Options=[protected,set,{read_concurrency,true}],
    Table=ets:new(ba_gossip,[named_table|Options]),
    Plain=ets:new(without_hop,Options),
    Base=ets:info(Table,memory),
    true=register(ba_gossip,self()),
    {ok,Server}=ba_reads:start_link(),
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
    timer:sleep(61000),
    [{K,#{topic := Topic}}|_]=maps:to_list(maps:get(records,Second)),
    []=ba_gossip_table:records(Topic),
    true=ets:member(Table,K),
    sample(idle,T,Server,Second,Plain,Base),
    ok=ba_requests:ask(C,ba_hex:random(16),Read),
    {Micros,Final}=timer:tc(fun() -> batch(1,A,Key,Plain,Second) end),
    1=map_size(maps:get(records,Final)),1=ets:info(Table,size),
    io:format("next store incl signing, sealing, checking and cleanup ~p us~n",[Micros]),
    sample(next_store,T,Server,Final,Plain,Base),
    gen_server:stop(Server),unregister(ba_gossip),ets:delete(Table),ets:delete(Plain),ok.

%% Capture the same casts the origin gossip server would sign. Model one
%% relay's storage using verified records and the incoming peer as reply_via.
batch(0,_,_,_,S) -> S;
batch(N,A,Key,Plain,#{context := Ctx,envelope := Envelope}=S) ->
    {C,Topic,V}=receive {'$gen_cast',{make,To,Q,Value}} -> {To,Q,Value}
                after 4000 -> error(missing_read) end,
    Now=erlang:system_time(millisecond),
    P=ba_gossip_record:sign(Ctx,A,Key,{C,Topic,V},Now),
    Frame=ba_gossip_send:control(P),
    Wire=ba_gossip_send:seal(#{<<"kind">> => <<"relay">>,<<"to">> => {bytes,binary:decode_hex(C)},
                               <<"message">> => Frame},S),
    #{<<"message">> := #{<<"record">> := Packet}}=ba_gossip_seal:open(Envelope,maps:get(session,Ctx),Wire),
    {ok,R}=ba_gossip_record:check(Packet,Ctx,Now),
    K={maps:get(author,R),maps:get(subject,R),maps:get(topic,R)},Row=R#{packet => Packet},
    ets:insert(Plain,{K,Row}),
    case map_size(maps:get(records,S)) of
        0 -> io:format("signed ~p backing ~p relay ~p direct ~p bytes~n",
              [byte_size(Packet),binary:referenced_byte_size(Packet),byte_size(Wire),byte_size(ba_gossip_send:seal(Frame,S))]);
        _ -> ok
    end,
    batch(N-1,A,Key,Plain,ba_gossip_table:store(K,Row#{reply_via => A},S)).

sample(Stage,T,Server,#{records := Records},Plain,Base) ->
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
         length(Monitors),WorkerBytes,map_size(Records),ets:info(ba_gossip,size),(ets:info(ba_gossip,memory)-Base)*Word]),
    case Stage of
        retry ->
            [{K,R}|_]=maps:to_list(Records),
            io:format("one row heap ~p B without hop ~p B ETS hop delta ~p B total~n",
                [Size({K,R}),Size({K,maps:remove(reply_via,R)}),
                 (ets:info(ba_gossip,memory)-ets:info(Plain,memory))*Word]);
        _ -> ok
    end,
    {Workers,Timers}.
