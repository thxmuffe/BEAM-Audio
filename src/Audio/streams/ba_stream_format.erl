%% The stream's control formats: the publication offer and the two stream
%% setup records. Control only: PCM and encoded audio stay in the engine.
-module(ba_stream_format).
-export([wire/2,unwire/1,validate/1,offer/3,descriptor/1,valid_descriptor/1,wire_profile/0,
         listen/4,listen/5,answer/2,refused/2,refusal/1,flow/2,check_flow/1,observation/2,observation_kind/1,check_observation/1,
         seek/4,check_seek/1,feed/4,feed/5,feed_status/1,check_feed/1,check_listen/1,check_stream/1,
         endpoint/1,stream/1,compact_ice/1,expand_ice/1]).
%% The one audio format: stereo FLAC over SRTP, carried by the native engine.
-define(WIRE_PROFILE,<<"engine_flac_srtp_v3">>).

wire_profile() -> ?WIRE_PROFILE.
validate(#{<<"kind">> := <<"catalog.offer">>} = P) ->
    swarm_json:exact(P,[<<"kind">>,<<"source">>,<<"incarnation">>,<<"name">>,<<"rate">>,<<"channels">>,<<"clock">>,<<"paused">>,<<"transport">>]),
    identity(P),text(maps:get(<<"name">>,P),128),
    true = is_boolean(maps:get(<<"paused">>,P)),_ = descriptor(P),ok.

%% ---- Stream setup records (ONE_MESSAGING_PATH 2) ----------------------------------
%% Two addressed gossip promises per stream, like the direct path's `path`:
%%   listen:<source>  listener -> publisher: the publication it wants
%%                    (incarnation), the attempt, its ephemeral X25519 key and
%%                    its engine's ICE description; null when it stops.
%%   stream:<source>  publisher -> listener: the attempt it answers, its own
%%                    key, the stream key wrapped for the listener, the stream's
%%                    SSRC, rate and a recent position, and its ICE description;
%%                    or the attempt and why it was refused or closed.
%% Every Device can read the records; the stream key is wrapped for one
%% listener's ephemeral key and attempt, so it never travels in the clear.
listen(Inc,Attempt,Public,Sdp) ->
    V=#{<<"incarnation">> => Inc,<<"attempt">> => Attempt,<<"public">> => Public,<<"ice">> => compact_ice(Sdp)},
    ok=check_listen(V),V.
listen(Inc,Attempt,Public,Sdp,false) -> listen(Inc,Attempt,Public,Sdp);
listen(Inc,Attempt,Public,Sdp,true) ->
    (listen(Inc,Attempt,Public,Sdp))#{<<"held">> => true}.
answer(Attempt,#{<<"public">> := Public,<<"wrapped">> := Wrapped,<<"ssrc">> := Ssrc,<<"rate">> := Rate,
                 <<"position">> := Position,<<"packet_index">> := Index,<<"ice">> := Sdp}) ->
    V=#{<<"attempt">> => Attempt,<<"public">> => Public,<<"wrapped">> => Wrapped,<<"ssrc">> => Ssrc,<<"rate">> => Rate,
        <<"position">> => Position,<<"packet_index">> => Index,<<"ice">> => compact_ice(Sdp)},
    ok=check_stream(V),V.
-type refusal() :: contract | unavailable | capacity | transport | closed.
-spec refusal(binary()) -> refusal().
refusal(<<"contract">>) -> contract;
refusal(<<"unavailable">>) -> unavailable;
refusal(<<"capacity">>) -> capacity;
refusal(<<"transport">>) -> transport;
refusal(<<"closed">>) -> closed.

-spec refused(binary(),refusal()) -> map().
refused(Attempt,Reason) ->
    V=#{<<"attempt">> => Attempt,<<"refused">> => atom_to_binary(Reason)},ok=check_stream(V),V.

flow(Attempt,Held) ->
    V=#{<<"attempt">> => Attempt,<<"held">> => Held},ok=check_flow(V),V.
check_flow(#{<<"attempt">> := Attempt,<<"held">> := Held}=V)
        when map_size(V)=:=2,is_boolean(Held) ->
    true=swarm_hex:valid(Attempt,32),ok.

-spec observation_kind(binary()) -> duplicate | needed.
observation_kind(<<"duplicate">>) -> duplicate;
observation_kind(<<"needed">>) -> needed.

-spec observation(binary(),duplicate | needed) -> map().
observation(Attempt,Kind) ->
    V=#{<<"attempt">> => Attempt,<<"observation">> => atom_to_binary(Kind)},ok=check_observation(V),V.
check_observation(#{<<"attempt">> := Attempt,<<"observation">> := Kind}=V) when map_size(V)=:=2 ->
    true=swarm_hex:valid(Attempt,32),
    _=observation_kind(Kind),ok.

seek(Origin,Inc,Search,Depth) ->
    V=#{<<"origin">> => Origin,<<"incarnation">> => Inc,<<"search">> => Search,<<"depth">> => Depth},
    ok=check_seek(V),V.
check_seek(#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"search">> := Search,<<"depth">> := Depth}=V)
        when map_size(V)=:=4,is_integer(Depth),Depth>=0,Depth=<8 ->
    true=swarm_hex:valid(Origin,64),
    true=swarm_hex:valid(Inc,32),
    true=swarm_hex:valid(Search,32),ok.

-type feed_status() :: confirmed | capacity.
-spec feed_status(binary()) -> feed_status().
feed_status(<<"confirmed">>) -> confirmed;
feed_status(<<"capacity">>) -> capacity.

-spec feed(binary(),binary(),binary(),feed_status()) -> map().
feed(Origin,Inc,Search,Status) ->
    V=#{<<"origin">> => Origin,<<"incarnation">> => Inc,<<"search">> => Search,<<"status">> => atom_to_binary(Status)},
    ok=check_feed(V),V.
-spec feed(binary(),binary(),binary(),feed_status(),[binary()]) -> map().
feed(Origin,Inc,Search,Status,Path) ->
    V=(feed(Origin,Inc,Search,Status))#{<<"path">> => Path},ok=check_feed(V),V.
check_feed(#{<<"path">> := Path,<<"origin">> := Origin}=V) ->
    true=is_list(Path) andalso length(Path)=<8,
    true=lists:all(fun(P) -> swarm_hex:valid(P,64) end,Path),
    true=length(Path)=:=length(lists:usort(Path)),
    true=(Path=:=[] orelse hd(Path)=:=Origin),
    check_feed(maps:remove(<<"path">>,V));
check_feed(#{<<"origin">> := Origin,<<"incarnation">> := Inc,<<"search">> := Search,<<"status">> := Status}=V)
        when map_size(V)=:=4 ->
    true=swarm_hex:valid(Origin,64),
    true=swarm_hex:valid(Inc,32),
    true=swarm_hex:valid(Search,32),
    _=feed_status(Status),ok.

check_listen(null) -> ok;
check_listen(#{<<"held">> := true}=V) -> check_listen(maps:remove(<<"held">>,V));
check_listen(V) ->
    swarm_json:exact(V,[<<"incarnation">>,<<"attempt">>,<<"public">>,<<"ice">>]),
    true = swarm_hex:valid(maps:get(<<"incarnation">>,V),32) andalso swarm_hex:valid(maps:get(<<"attempt">>,V),32),
    true = swarm_hex:valid(maps:get(<<"public">>,V),64),
    ice(maps:get(<<"ice">>,V)).
check_stream(#{<<"refused">> := Reason}=V) ->
    swarm_json:exact(V,[<<"attempt">>,<<"refused">>]),true = swarm_hex:valid(maps:get(<<"attempt">>,V),32),
    _=refusal(Reason),ok;
check_stream(V) ->
    swarm_json:exact(V,[<<"attempt">>,<<"public">>,<<"wrapped">>,<<"ssrc">>,<<"rate">>,<<"position">>,<<"packet_index">>,<<"ice">>]),
    true = swarm_hex:valid(maps:get(<<"attempt">>,V),32),
    true = swarm_hex:valid(maps:get(<<"public">>,V),64),
    true = swarm_hex:valid(maps:get(<<"wrapped">>,V),92),
    Ssrc = maps:get(<<"ssrc">>,V),true = is_integer(Ssrc) andalso Ssrc>=0 andalso Ssrc<16#100000000,
    Index=maps:get(<<"packet_index">>,V),true=is_integer(Index) andalso Index>=0 andalso Index<16#1000000000000,
    true = rate(maps:get(<<"rate">>,V)),
    Position=maps:get(<<"position">>,V),true=is_integer(Position) andalso Position>=0 andalso Position<16#20000000000000,
    ice(maps:get(<<"ice">>,V)).

%% The engine's view of a record: the same fields, the description as SDP.
endpoint(#{<<"public">> := Public,<<"ice">> := Ice}) ->
    #{<<"kind">> => <<"signal.endpoint">>,<<"public">> => Public,<<"ice">> => expand_ice(Ice)}.
stream(#{<<"ice">> := Ice}=V) ->
    (maps:remove(<<"attempt">>,V))#{<<"kind">> => <<"signal.stream">>,<<"ice">> => expand_ice(Ice)}.

%% ---- ICE descriptions ---------------------------------------------------------------
%% libjuice writes SDP lines (credentials, then one line per candidate). A
%% record carries the credentials and the ?CANDIDATES best candidates as
%% [priority, address bytes, port, type]: about 25 bytes each instead of 60-80,
%% so a description always fits one datagram (measured 2026-11-29: a Mac's
%% 5 candidates took 449 bytes as SDP).
-define(CANDIDATES,8).
-define(TYPES,[<<"host">>,<<"srflx">>,<<"prflx">>,<<"relay">>]).
compact_ice(Sdp) ->
    Lines=binary:split(Sdp,[<<"\r\n">>,<<"\n">>],[global,trim_all]),
    [U]=[X || <<"a=ice-ufrag:",X/binary>> <- Lines],[P]=[X || <<"a=ice-pwd:",X/binary>> <- Lines],
    Cs=lists:sublist(lists:reverse(lists:sort([C || <<"a=candidate:",L/binary>> <- Lines,C <- candidate(L)])),?CANDIDATES),
    Base=#{<<"u">> => U,<<"p">> => P,<<"c">> => Cs},
    Ice=case binary:match(Sdp,<<"a=end-of-candidates">>) of
        nomatch -> Base#{<<"done">> => false};
        _ -> Base
    end,
    ok=ice(Ice),Ice.
candidate(Line) ->
    try
        [_Foundation,<<"1">>,Transport,Prio,Addr,Port,<<"typ">>,Type|_]=binary:split(Line,<<" ">>,[global,trim_all]),
        <<"udp">>=string:lowercase(Transport),
        {ok,Ip}=inet:parse_strict_address(binary_to_list(Addr)),
        T=index(Type,?TYPES,0),
        [[binary_to_integer(Prio),address(Ip),binary_to_integer(Port),T]]
    catch _:_ -> [] end.
expand_ice(#{<<"u">> := U,<<"p">> := P,<<"c">> := Cs}=Ice) ->
    Lines=[[<<"a=candidate:">>,integer_to_binary(N),<<" 1 UDP ">>,integer_to_binary(Prio),<<" ">>,ip(Addr),<<" ">>,
            integer_to_binary(Port),<<" typ ">>,lists:nth(T+1,?TYPES),<<"\r\n">>]
        || {N,[Prio,Addr,Port,T]} <- lists:zip(lists:seq(1,length(Cs)),Cs)],
    Done=case maps:get(<<"done">>,Ice,true) of true -> <<"a=end-of-candidates\r\n">>;false -> <<>> end,
    iolist_to_binary([<<"a=ice-ufrag:">>,U,<<"\r\na=ice-pwd:">>,P,<<"\r\n">>,Lines,Done,<<"a=ice-options:ice2\r\n">>]).
ice(#{<<"u">> := U,<<"p">> := P,<<"c">> := Cs}=I) when map_size(I)=:=3,is_list(Cs),length(Cs)>=1,length(Cs)=<?CANDIDATES ->
    text(U,256),text(P,256),
    lists:foreach(fun([Prio,Addr,Port,T]) ->
        true = is_integer(Prio) andalso Prio>=0 andalso Prio<16#100000000,
        true = is_binary(Addr) andalso (byte_size(Addr)=:=4 orelse byte_size(Addr)=:=16),
        true = is_integer(Port) andalso Port>0 andalso Port<65536,
        true = is_integer(T) andalso T>=0 andalso T<length(?TYPES)
    end,Cs),ok;
ice(#{<<"done">> := false}=I) when map_size(I)=:=4 -> ice(maps:remove(<<"done">>,I)).
address({A,B,C,D}) -> <<A,B,C,D>>;
address({A,B,C,D,E,F,G,H}) -> <<A:16,B:16,C:16,D:16,E:16,F:16,G:16,H:16>>.
ip(<<A,B,C,D>>) -> list_to_binary(inet:ntoa({A,B,C,D}));
ip(<<A:16,B:16,C:16,D:16,E:16,F:16,G:16,H:16>>) -> list_to_binary(inet:ntoa({A,B,C,D,E,F,G,H})).
index(X,[X|_],N) -> N;
index(X,[_|T],N) -> index(X,T,N+1).

identity(P) -> text(maps:get(<<"source">>,P),128),true = swarm_hex:valid(maps:get(<<"incarnation">>,P),32),ok.
text(B,N) -> true = is_binary(B) andalso byte_size(B)>0 andalso byte_size(B)=<N,ok.
offer(Key,Inc,#{name := Name,paused := Paused,profiles := #{channel := D}}) ->
    P = #{<<"kind">> => <<"catalog.offer">>,<<"source">> => Key,<<"incarnation">> => Inc,
          <<"name">> => Name,<<"paused">> => Paused,<<"rate">> => maps:get(sample_rate,D),
          <<"channels">> => maps:get(channel_count,D),<<"clock">> => maps:get(clock,D)},
    true = valid_descriptor(D),
    Native = P#{<<"transport">> => ?WIRE_PROFILE},ok=validate(Native),Native.
descriptor(#{<<"transport">> := ?WIRE_PROFILE,<<"rate">> := R,<<"channels">> := 2,<<"clock">> := Clock}) ->
    D = #{sample_rate => R,channel_count => 2,clock => Clock},
    true = valid_descriptor(D),D;
descriptor(_) -> error(unsupported_transport).
%% A local publication's stream: its rate and Session clock. Always stereo FLAC.
valid_descriptor(#{sample_rate := R,channel_count := 2,clock := Clock}=D)
        when is_binary(Clock),byte_size(Clock)>0,byte_size(Clock)=<128 ->
    rate(R) andalso map_size(D)=:=3;
valid_descriptor(_) -> false.
%% The capture device's own rate: streams are never converted before playback.
%% The standard rates a FLAC frame header names.
rate(R) -> lists:member(R,[8000,16000,22050,24000,32000,44100,48000,88200,96000,176400,192000]).

%% Stream setup between two Devices names a stream by its source key and the
%% publication's incarnation: several publications can share one source key
%% (every Device's broadcast has the same source key), and one relay can serve
%% a listener more than one of them.
wire(Key,Inc) when is_binary(Key),is_binary(Inc) -> <<Key/binary,$@,Inc/binary>>.
unwire(Wire) ->
    Size=byte_size(Wire)-33,
    case Wire of
        <<Key:Size/binary,$@,Inc:32/binary>> when Size>0 -> {Key,Inc};
        _ -> {Wire,<<>>}
    end.
