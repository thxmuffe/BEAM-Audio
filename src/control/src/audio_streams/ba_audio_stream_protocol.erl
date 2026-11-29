%% Exact, flat control messages; PCM/encoded audio never enter Reception envelopes.
-module(ba_audio_stream_protocol).
-export([validate/1,offer/3,descriptor/1,valid_descriptor/1,wire_profile/0,rate/1]).
%% The one audio format: stereo FLAC over SRTP, carried by the native engine.
-define(WIRE_PROFILE,<<"engine_flac_srtp_v3">>).

wire_profile() -> ?WIRE_PROFILE.
validate(#{<<"kind">> := K} = P) ->
    case K of
        <<"catalog.offer">> ->
            ba_session_passport:exact(P,[<<"kind">>,<<"source">>,<<"incarnation">>,<<"name">>,<<"rate">>,<<"channels">>,<<"clock">>,<<"paused">>,<<"transport">>]),
            identity(P),text(maps:get(<<"name">>,P),128),
            true = is_boolean(maps:get(<<"paused">>,P)),_ = descriptor(P);
        <<"subscribe">> ->
            ba_session_passport:exact(P,base()++[<<"contract">>,<<"revision">>]),media(P),
            true = ba_hex:valid(maps:get(<<"contract">>,P),32),
            N = maps:get(<<"revision">>,P),true = is_integer(N) andalso N>0 andalso N=<9007199254740991;
        <<"accepted">> -> ba_session_passport:exact(P,base()++[<<"paused">>]),media(P),true = is_boolean(maps:get(<<"paused">>,P));
        <<"state">> -> ba_session_passport:exact(P,base()++[<<"paused">>]),media(P),true = is_boolean(maps:get(<<"paused">>,P));
        <<"rejected">> ->
            ba_session_passport:exact(P,base()++[<<"reason">>]),media(P),
            true = lists:member(maps:get(<<"reason">>,P),[<<"contract">>,<<"unavailable">>,<<"capacity">>,<<"transport">>]);
        <<"close">> -> ba_session_passport:exact(P,base()),media(P);
        %% Receiver -> provider: its ephemeral X25519 key and the ICE
        %% description of its engine connection (credentials and candidates).
        <<"signal.endpoint">> ->
            ba_session_passport:exact(P,base()++[<<"public">>,<<"ice">>]),media(P),
            true = ba_hex:valid(maps:get(<<"public">>,P),64),
            ice(maps:get(<<"ice">>,P));
        %% Provider -> receiver: its ephemeral key, the stream key wrapped for this
        %% receiver, and a recent stream position and packet index to place the
        %% stream's 32-bit timestamps and sequence numbers. Where positions sit
        %% on the Session timeline arrives in the stream itself (RTCP sender
        %% reports). Keys never travel in the clear: the Reception can read
        %% these payloads. With the provider's own ICE description.
        <<"signal.stream">> ->
            ba_session_passport:exact(P,base()++[<<"public">>,<<"wrapped">>,<<"ssrc">>,<<"rate">>,<<"position">>,<<"packet_index">>,<<"ice">>]),media(P),
            ice(maps:get(<<"ice">>,P)),
            true = ba_hex:valid(maps:get(<<"public">>,P),64),
            true = ba_hex:valid(maps:get(<<"wrapped">>,P),92),
            Ssrc = maps:get(<<"ssrc">>,P),true = is_integer(Ssrc) andalso Ssrc>=0 andalso Ssrc<16#100000000,
            Index=maps:get(<<"packet_index">>,P),true=is_integer(Index) andalso Index>=0 andalso Index<16#1000000000000,
            true = rate(maps:get(<<"rate">>,P)),
            Position=maps:get(<<"position">>,P),true=is_integer(Position) andalso Position>=0 andalso Position<16#20000000000000
    end,ok.
base() -> [<<"kind">>,<<"source">>,<<"incarnation">>,<<"attempt">>].
%% An ICE description as libjuice writes it (SDP lines: credentials and
%% candidates). Bounded; libjuice parses it in the engine.
ice(Text) ->
    text(Text,4000),
    true = binary:match(Text,<<"a=ice-ufrag:">>)=/=nomatch andalso binary:match(Text,<<"a=ice-pwd:">>)=/=nomatch,ok.
media(P) -> identity(P),true = ba_hex:valid(maps:get(<<"attempt">>,P),32).
identity(P) -> text(maps:get(<<"source">>,P),128),true = ba_hex:valid(maps:get(<<"incarnation">>,P),32),ok.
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
