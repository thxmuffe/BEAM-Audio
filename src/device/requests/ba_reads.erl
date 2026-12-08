%% Reads of another Device: its capabilities with metrics and chunks of its logs
%% (private, ONE_MESSAGING_PATH 3), and its chat history (shared, handed once
%% to a Device that has just joined). The CLI can ask;
%% the Device's Inspect consent decides, as for any request.
%%
%%   - The read is a `request:<id>` record addressed to the Device, kind
%%     `read` (ba_requests), so it goes through the same pipeline as every
%%     request.
%%   - The answer goes only to the requester, in blocks that each fit one
%%     datagram (after CoAP block-wise transfer, RFC 7959): `answer:<id>:<n>`
%%     records, signed like any record but never kept or passed on
%%     (ba_gossip:answer/4). A bulk reply to one Device is not shared state.
%%   - A lost block is not repaired: the requester asks once more, with a new
%%     request. Reads are idempotent.
%%
%% One process per Session scope keeps the reads waiting for their answers;
%% each answer is built in its own process.
-module(ba_reads).
-behaviour(gen_server).
-export([start_link/0,read/3,execute/3,answered/4,valid/1,validate_public_capabilities/1]).
-export([init/1,handle_call/3,handle_cast/2,handle_info/2]).
%% Data per block: a signed record of at most 1090 bytes keeps this much.
-define(BLOCK,720).
-define(BLOCKS,32).
%% A read not complete by then is asked once more; the caller waits ?TIMEOUT_MS.
-define(RETRY_MS,2500).
-define(TIMEOUT_MS,7000).

start_link() -> gen_server:start_link(ba_session_scope:registration(?MODULE),?MODULE,[],[]).

%% {ok,Value} | {error,Reason}. Read: #{<<"read">> => <<"capabilities">>,
%% <<"metrics">> => boolean()} or #{<<"read">> => <<"inspect">>, Query...}.
read(Peer,Read,Timeout) when is_integer(Timeout),Timeout>0 ->
    ok=valid(Read),true=ba_hex:valid(Peer,64),
    Deadline=erlang:monotonic_time(millisecond)+min(Timeout,?TIMEOUT_MS),
    try gen_server:call(ba_session_scope:ref(?MODULE),{read,Peer,Read,Deadline},Timeout)
    catch exit:{timeout,_} -> {error,timeout};exit:_ -> {error,unavailable} end.

%% The request's payload, as a record carries it.
valid(#{<<"read">> := <<"state">>}=R) when map_size(R)=:=1 -> ok;
valid(#{<<"read">> := <<"capabilities">>,<<"metrics">> := M}=R) when is_boolean(M),map_size(R)=:=2 -> ok;
valid(#{<<"read">> := <<"inspect">>}=R) -> ba_inspection:validate_request(maps:remove(<<"read">>,R)).

%% Executor of a read addressed to this Device (ba_requests): answered by a
%% worker, so a consent that waits holds up nothing else.
execute(Peer,#{<<"kind">> := <<"read">>,<<"id">> := Id}=Payload,_Context) ->
    Read=maps:without([<<"kind">>,<<"id">>],Payload),
    _=ba_session_scope:spawn(fun() -> answer(Peer,Id,value(Read,Peer)) end),ok.

%% From gossip: a block addressed to this Device.
answered(Author,Id,N,Value) -> gen_server:cast(ba_session_scope:ref(?MODULE),{block,Author,Id,N,Value}).

init([]) -> {ok,#{waiting => #{}}}.

handle_call({read,Peer,Read,Deadline},From,#{waiting := W}=S) ->
    Remaining=Deadline-erlang:monotonic_time(millisecond),
    case Remaining>0 of
        true -> start_read(Peer,Read,Deadline,From,Remaining,W,S);
        false -> {reply,{error,timeout},S}
    end;
handle_call(_,_,S) -> {reply,{error,unsupported},S}.

start_read(Peer,Read,Deadline,From,Remaining,W,S) ->
    Id=ask(Peer,Read),
    [erlang:send_after(?RETRY_MS,self(),{retry,Id}) || Remaining>?RETRY_MS],
    erlang:send_after(Remaining,self(),{timeout,Id}),
    {noreply,S#{waiting := W#{Id => #{from => From,peer => Peer,read => Read,deadline => Deadline,blocks => #{},last => undefined}}}}.

handle_cast({block,Peer,Id,N,#{<<"data">> := Data,<<"more">> := More}},#{waiting := W}=S) ->
    case maps:find(Id,W) of
        {ok,#{peer := Peer,blocks := B,deadline := Deadline}=R} ->
            case erlang:monotonic_time(millisecond)<Deadline of
                true ->
                    Next=R#{blocks := B#{N => Data},last := case More of false -> N;true -> maps:get(last,R) end},
                    {noreply,S#{waiting := complete(Id,Next,W)}};
                false -> handle_info({timeout,Id},S)
            end;
        _ -> {noreply,S}
    end;
handle_cast(_,S) -> {noreply,S}.

%% Still incomplete: the same read once more, under a new request ID.
handle_info({retry,Id},#{waiting := W}=S) ->
    case maps:take(Id,W) of
        {#{peer := Peer,read := Read,deadline := Deadline}=R,Rest} ->
            Remaining=Deadline-erlang:monotonic_time(millisecond),
            case Remaining>0 of
                true ->
                    New=ask(Peer,Read),
                    erlang:send_after(Remaining,self(),{timeout,New}),
                    {noreply,S#{waiting := Rest#{New => R#{blocks := #{},last := undefined}}}};
                false -> handle_info({timeout,Id},S)
            end;
        error -> {noreply,S}
    end;
handle_info({timeout,Id},#{waiting := W}=S) ->
    case maps:take(Id,W) of
        {#{from := From},Rest} -> gen_server:reply(From,{error,timeout}),{noreply,S#{waiting := Rest}};
        error -> {noreply,S}
    end;
handle_info(_,S) -> {noreply,S}.

ask(Peer,Read) ->
    Id=binary:encode_hex(crypto:strong_rand_bytes(16)),
    ba_gossip:request(Peer,Read#{<<"kind">> => <<"read">>,<<"id">> => Id}),Id.

complete(Id,#{from := From,blocks := B,last := Last,read := Read}=R,W) when is_integer(Last) ->
    case lists:all(fun(N) -> maps:is_key(N,B) end,lists:seq(0,Last)) of
        false -> W#{Id => R};
        true ->
            gen_server:reply(From,try reply(Read,ba_cose:decode(iolist_to_binary([maps:get(N,B) || N <- lists:seq(0,Last)])))
                catch _:_ -> {error,invalid_reply} end),
            maps:remove(Id,W)
    end;
complete(Id,R,W) -> W#{Id => R}.

%% The requester checks what came back as the old link protocol did.
reply(_,#{<<"error">> := Reason}) -> true=ba_inspection:error(Reason),{error,binary_to_existing_atom(Reason)};
reply(#{<<"read">> := <<"state">>},#{<<"ok">> := V}) -> ok=ba_inspection:validate_state(V),{ok,V};
reply(#{<<"read">> := <<"inspect">>},#{<<"ok">> := V}) -> ok=ba_inspection:validate_reply(V),{ok,V};
reply(#{<<"read">> := <<"capabilities">>},#{<<"ok">> := V}) -> ok=capabilities(V),{ok,V}.

%% ---- Answering ------------------------------------------------------------------------
value(#{<<"read">> := <<"state">>},Peer) -> ba_inspection:state(Peer);
value(#{<<"read">> := <<"capabilities">>,<<"metrics">> := Metrics},Peer) -> ba_inspection:capabilities(Metrics,Peer);
value(#{<<"read">> := <<"inspect">>}=Read,Peer) -> ba_inspection:read(maps:remove(<<"read">>,Read),Peer).

answer(Peer,Id,Result) ->
    Body=case Result of
        {ok,V} -> #{<<"ok">> => V};
        {error,R} when is_atom(R) -> #{<<"error">> => atom_to_binary(R)};
        _ -> #{<<"error">> => <<"unavailable">>}
    end,
    Blocks=split(ba_cose:encode(Body)),
    case length(Blocks)=<?BLOCKS of
        true ->
            Last=length(Blocks)-1,
            [ba_gossip:answer(Peer,Id,N,#{<<"data">> => B,<<"more">> => N<Last}) || {N,B} <- lists:zip(lists:seq(0,Last),Blocks)],ok;
        false -> answer(Peer,Id,{error,unavailable})
    end.
split(Bin) when byte_size(Bin)=<?BLOCK -> [Bin];
split(<<B:?BLOCK/binary,Rest/binary>>) -> [B|split(Rest)].

%% Session-wide replies are limited to the public capability fields.
validate_public_capabilities(Caps) ->
    true=maps:without([<<"device_name">>,<<"instance">>,<<"revision">>,<<"playback_control">>,<<"audio">>],Caps)=:=#{},
    maps:foreach(fun(_,Row) -> ba_json:exact(Row,[<<"consent">>,<<"state">>,<<"available">>]) end,maps:get(<<"audio">>,Caps,#{})),
    capabilities(Caps).

%% Capabilities with their bounded diagnostics (was the link protocol's check).
capabilities(P) ->
    ba_json:exact(P,[<<"instance">>,<<"revision">>]++[K || K <- [<<"audio">>,<<"device_name">>,<<"audio_diagnostics">>,
        <<"audio_trace">>,<<"audio_meters">>,<<"playback_control">>],maps:is_key(K,P)]),
    case maps:find(<<"playback_control">>,P) of error -> ok;{ok,Offer} -> true=lists:member(Offer,[<<"always">>,<<"ask">>]) end,
    case maps:find(<<"audio_meters">>,P) of error -> ok;{ok,Meters} -> ba_audio_diagnostics:validate_meters(Meters) end,
    case maps:find(<<"audio_trace">>,P) of error -> ok;{ok,Trace} -> ba_audio_diagnostics:validate_trace(Trace) end,
    case maps:find(<<"audio_diagnostics">>,P) of error -> ok;{ok,D} -> ba_audio_diagnostics:validate(D) end,
    case maps:find(<<"device_name">>,P) of error -> ok;{ok,Name} -> text(Name,256) end,
    case maps:find(<<"audio">>,P) of
        {ok,Audio} ->
            ba_json:exact(Audio,[<<"speaker">>,<<"microphone">>,<<"broadcast">>]),
            maps:foreach(fun(_,Entry) ->
                Extra=[<<"error">>,<<"peak_db">>,<<"rms_db">>,<<"meter_age_ms">>,<<"meter_stage">>,<<"blocks">>,<<"frames">>,<<"dropped">>],
                ba_json:exact(Entry,[<<"consent">>,<<"state">>,<<"available">>]++[K || K <- Extra,maps:is_key(K,Entry)]),
                [begin V=maps:get(K,Entry),true=is_number(V) andalso V>= -96 andalso V=<48 end || K <- [<<"peak_db">>,<<"rms_db">>],maps:is_key(K,Entry)],
                [true=uint(maps:get(K,Entry)) || K <- [<<"meter_age_ms">>,<<"blocks">>,<<"frames">>,<<"dropped">>],maps:is_key(K,Entry)],
                case maps:find(<<"meter_stage">>,Entry) of error -> ok;{ok,Stage} -> true=lists:member(Stage,[<<"capture">>,<<"receive_max">>,<<"output_submitted">>]) end,
                case maps:find(<<"error">>,Entry) of error -> ok;{ok,Error} -> text(Error,256) end,
                true=is_boolean(maps:get(<<"consent">>,Entry)),true=is_boolean(maps:get(<<"available">>,Entry)),
                State=maps:get(<<"state">>,Entry),true=is_binary(State) andalso byte_size(State)=<64
            end,Audio);
        error -> ok
    end,
    true=ba_hex:valid(maps:get(<<"instance">>,P),32),true=uint(maps:get(<<"revision">>,P)),ok.
text(B,N) -> true=is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<N,true=is_list(unicode:characters_to_list(B)),ok.
uint(N) -> is_integer(N) andalso N>=0 andalso N=<9007199254740991.
