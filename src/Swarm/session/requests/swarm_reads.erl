%% Reads of another Device: its capabilities with metrics and chunks of its logs
%% (private, ONE_MESSAGING_PATH 3), and its chat history (shared, handed once
%% to a Device that has just joined). The CLI can ask;
%% the Device's Inspect consent decides, as for any request.
%%
%%   - The read is a `request:<id>` record addressed to the Device, kind
%%     `read` (swarm_requests), so it goes through the same pipeline as every
%%     request.
%%   - The answer goes only to the requester, in blocks that each fit one
%%     datagram (after CoAP block-wise transfer, RFC 7959): `answer:<id>:<n>`
%%     records, signed like any record but relayed along the request path and never kept
%%     (swarm_requests:answer/4). A bulk reply to one Device is not shared state.
%%   - A lost block is not repaired: each retry uses a fresh ID. Idempotent
%%     reads allow one timed retry and one extra attempt on a new direct path.
%%
%% One process per Session scope keeps the reads waiting for their answers;
%% each answer is built in its own process.
-module(swarm_reads).
-behaviour(gen_server).
-export([reply_fits/1,start_link/0,read/3,execute/3,answered/4,valid/1,lane/1,check_reply/2]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
%% The application owns the request schema, access policy and result.
-callback valid_read(map()) -> ok.
-callback read_lane(map()) -> atom().
-callback answer_read(map(),binary()) -> {ok,term()} | {error,term()}.
-callback handle_read(map(),binary(),swarm:request()) -> ok.
-callback check_reply(map(),map()) -> {ok,term()} | {error,term()}.

%% Data per block: a signed record of at most 1090 bytes keeps this much.
-define(BLOCK,720).
-define(BLOCKS,32).
%% A read not complete by then is asked once more; the caller waits ?TIMEOUT_MS.
-define(RETRY_MS,2500).
-define(TIMEOUT_MS,7000).

start_link() -> gen_server:start_link(swarm_session_scope:registration(?MODULE),?MODULE,[],[]).

%% {ok,Value} | {error,Reason}. Read: #{<<"read">> => <<"capabilities">>,
%% <<"metrics">> => boolean()} or #{<<"read">> => <<"inspect">>, Query...}.
read(Peer,Read,Timeout) when is_integer(Timeout),Timeout>0 ->
    %% Reject bad input before sending. An asynchronous caller needs a
    %% terminal result even when a local argument fails validation.
    try {valid(Read),swarm_hex:valid(Peer,64)} of
        {ok,true} -> fetch(Peer,Read,Timeout);
        _ -> {error,invalid_request}
    catch error:_ -> {error,invalid_request} end.

fetch(Peer,Read,Timeout) ->
    Deadline=now_ms()+min(Timeout,?TIMEOUT_MS),
    Token=make_ref(),Server=swarm_session_scope:ref(?MODULE),
    Fetch=fun() ->
        Left=Deadline-now_ms(),
        case Left>0 of
            false -> {error,timeout};
            true ->
                try swarm_stall:measure({?MODULE,read,3},fun() ->
                    gen_server:call(Server,{read,Peer,Read,Deadline,Token},Left) end)
                catch exit:{timeout,_} -> gen_server:cast(Server,{cancel,Token}),{error,timeout};
                      exit:_ -> gen_server:cast(Server,{cancel,Token}),{error,unavailable} end
        end
    end,
    case swarm_gossip_work:diagnostic(Read) of true -> swarm_collection_limits:run(history,Fetch);false -> Fetch() end.

%% The request's payload, as a record carries it.
valid(#{<<"read">> := <<"protocol">>,<<"protocol">> := Name,<<"versions">> := Vs}=R) when map_size(R)=:=3 ->
    swarm_protocol:validate_offer(Name,Vs);
valid(#{<<"read">> := <<"protocol">>}) -> error(invalid_request);
valid(R) -> (reads()):valid_read(R).
check_reply(#{<<"read">> := <<"protocol">>,<<"versions">> := Vs},Reply) ->
    #{<<"ok">> := N}=Reply,
    true=map_size(Reply)=:=1 andalso (N=:=0 orelse lists:member(N,Vs)),
    {ok,N};
check_reply(Read,Reply) -> (reads()):check_reply(Read,Reply).

%% The gossip lane of what a read is about.
lane(#{<<"read">> := <<"protocol">>}) -> swarm_gossip;
lane(R) -> (reads()):read_lane(R).

%% What a read asks, answers and may return belongs to the Device
%% (application environment private_reads: valid_read/1, read_lane/1, handle_read/3, check_reply/2).
reads() -> swarm_settings:component(private_reads).

%% Executor of a read addressed to this Device (swarm_requests): answered by a
%% worker, so a consent that waits holds up nothing else.
execute(Peer,#{<<"kind">> := <<"read">>,<<"id">> := Id}=Payload,_Context) ->
    Read=maps:without([<<"kind">>,<<"id">>],Payload),
    Request=swarm:reply_handle(fun(Result) -> answer(Peer,Id,Result) end),
    _=swarm_session_scope:spawn(fun() -> handle_read(Read,Peer,Request) end),ok.

handle_read(#{<<"read">> := <<"protocol">>,<<"protocol">> := Name,<<"versions">> := Vs},_,Request) ->
    swarm:reply(Request,{ok,swarm_protocol:select(Name,Vs)});
handle_read(Read,Peer,Request) -> (reads()):handle_read(Read,Peer,Request).

%% From gossip: a block addressed to this Device.
answered(Author,Id,N,Value) -> gen_server:cast(swarm_session_scope:ref(?MODULE),{block,Author,Id,N,Value}).

init([]) -> {ok,#{waiting => #{}}}.

handle_call({read,Peer,Read,Deadline,Token},From,#{waiting := W}=S) ->
    Now=now_ms(),
    RetryAt=case Read of
        #{<<"read">> := <<"protocol">>} -> none;
        _ when Now+?RETRY_MS<Deadline -> Now+?RETRY_MS;
        _ -> none
    end,
    case Now<Deadline of
        true ->
            R=#{from => From,peer => Peer,read => Read,deadline => Deadline,token => Token,
                monitor => monitor(process,element(1,From)),
                retry_at => RetryAt,
                await_path => not swarm_direct_path:connected(Peer)},
            {noreply,S#{waiting := attempt(R,W)}};
        false -> {reply,{error,timeout},S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

%% Re-key timers to the new wire ID without moving either absolute deadline.
attempt(#{peer := Peer,read := Read,deadline := Deadline,retry_at := RetryAt}=R,W) ->
    cancel_timers(R),
    Id=ask(Peer,Read),
    Timers=[erlang:send_after(RetryAt,self(),{retry,Id},[{abs,true}]) || RetryAt=/=none]++
           [erlang:send_after(Deadline,self(),{timeout,Id},[{abs,true}])],
    W#{Id => R#{timers => Timers,blocks => #{},last => undefined}}.

handle_cast({cancel,Token},S) -> {noreply,discard(token,Token,S)};
handle_cast({block,Peer,Id,N,#{<<"data">> := Data,<<"more">> := More}},#{waiting := W}=S) ->
    case maps:find(Id,W) of
        {ok,#{peer := Peer,blocks := B}=R} ->
            case in_time(R) of
                true ->
                    Next=R#{blocks := B#{N => Data},last := case More of false -> N;true -> maps:get(last,R) end},
                    {noreply,S#{waiting := complete(Id,Next,W)}};
                false -> handle_info({timeout,Id},S)
            end;
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

%% A greeting may be repeated or queued after the path has closed.
%% Never interrupt an answer already arriving over the relay.
handle_info({path_connected,Peer},#{waiting := W}=S) ->
    Next=maps:fold(fun
        (Id,#{peer := P,await_path := true,blocks := B}=R,Acc) when P=:=Peer,map_size(B)=:=0 ->
            case swarm_direct_path:connected(Peer) andalso in_time(R) of
                true -> attempt(R#{await_path := false},maps:remove(Id,Acc));
                false -> Acc
            end;
        (_,_,Acc) -> Acc
    end,W,W),
    {noreply,S#{waiting := Next}};
handle_info({retry,Id},#{waiting := W}=S) ->
    case maps:take(Id,W) of
        {R,Rest} ->
            case in_time(R) of
                true ->
                    %% Only the timed fallback leaves the learned route.
                    swarm_gossip:reroute(maps:get(peer,R)),
                    {noreply,S#{waiting := attempt(R#{retry_at := none},Rest)}};
                false -> handle_info({timeout,Id},S)
            end;
        error -> {noreply,S}
    end;
handle_info({timeout,Id},#{waiting := W}=S) ->
    case maps:take(Id,W) of
        {#{from := From}=R,Rest} -> cleanup(R),gen_server:reply(From,{error,timeout}),{noreply,S#{waiting := Rest}};
        error -> {noreply,S}
    end;
handle_info({'DOWN',Ref,process,_,_},S) -> {noreply,discard(monitor,Ref,S)};
handle_info(_,S) -> {noreply,S}.

now_ms() -> erlang:monotonic_time(millisecond).
in_time(#{deadline := Deadline}) -> now_ms()<Deadline.
cancel_timers(R) -> [erlang:cancel_timer(T) || T <- maps:get(timers,R,[])],ok.
cleanup(R) ->
    cancel_timers(R),
    [demonitor(Ref,[flush]) || {ok,Ref} <- [maps:find(monitor,R)]],ok.
discard(Key,Value,#{waiting := W}=S) ->
    S#{waiting := maps:filter(fun(_,R) ->
        case maps:get(Key,R,undefined)=:=Value of true -> cleanup(R),false;false -> true end
    end,W)}.

ask(Peer,Read) ->
    Id=swarm_hex:random(16),
    swarm_requests:ask(Peer,Id,Read),Id.

complete(Id,#{from := From,blocks := B,last := Last,read := Read}=R,W) when is_integer(Last) ->
    case lists:all(fun(N) -> maps:is_key(N,B) end,lists:seq(0,Last)) of
        false -> W#{Id => R};
        true ->
            cleanup(R),
            gen_server:reply(From,try check_reply(Read,swarm_cose:decode(iolist_to_binary([maps:get(N,B) || N <- lists:seq(0,Last)])))
                catch _:_ -> {error,invalid_reply} end),
            maps:remove(Id,W)
    end;
complete(Id,R,W) -> W#{Id => R}.

%% ---- Answering ------------------------------------------------------------------------
%% Providers can shorten a page before returning it to the requester.
reply_fits(Value) ->
    byte_size(swarm_cose:encode(#{<<"ok">> => Value})) =< ?BLOCK*?BLOCKS.

answer(Peer,Id,Result) ->
    Body=case Result of
        {ok,V} -> #{<<"ok">> => V};
        {error,R} when is_atom(R) -> #{<<"error">> => atom_to_binary(R)};
        _ -> #{<<"error">> => <<"unavailable">>}
    end,
    Blocks=split(swarm_cose:encode(Body)),
    case length(Blocks)=<?BLOCKS of
        true ->
            Last=length(Blocks)-1,
            [swarm_requests:answer(Peer,Id,N,#{<<"data">> => B,<<"more">> => N<Last}) || {N,B} <- lists:zip(lists:seq(0,Last),Blocks)],ok;
        false -> answer(Peer,Id,{error,unavailable})
    end.
split(Bin) when byte_size(Bin)=<?BLOCK -> [Bin];
split(<<B:?BLOCK/binary,Rest/binary>>) -> [B|split(Rest)].
