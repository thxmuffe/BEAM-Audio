%% Reception's HTTP pages and the WebSocket each Device keeps open: it proves the
%% Device's identity, then passes messages to and from ba_reception_sessions.
-module(ba_reception_socket).
-behaviour(cowboy_websocket).
-export([init/2, websocket_init/1, websocket_handle/2, websocket_info/2]).
-define(MAX_FRAME, 131072).
-define(MAX_MESSAGES, 512).        % a second
-define(MAX_BYTES, 8388608).       % a second

init(Req, Opts) ->
    %% Split, so a saved address ending in / still connects.
    case {cowboy_req:method(Req), binary:split(cowboy_req:path(Req), <<"/">>, [global, trim_all])} of
        {<<"GET">>, [<<"reception">>]} ->
            %% Render's proxy drops a WebSocket idle for about 100 s, so each
            %% connection gets a rare ping (schedule_ping/0); the Device's pong
            %% also keeps this idle timeout from closing it.
            {cowboy_websocket, Req, address(Req), #{idle_timeout => 180000, max_frame_size => ?MAX_FRAME}};
        {<<"GET">>, [<<"health">>]} ->
            reply(200, <<"application/json">>, json:encode(#{service => <<"Reception">>, protocol => 1,
                version => ba_reception_service:version()}), Req, Opts);
        {<<"GET">>, []} ->
            reply(200, <<"text/html">>, page(), Req, Opts);
        _ -> reply(404, <<"text/plain">>, <<"Not found">>, Req, Opts)
    end.

reply(Status, Type, Body, Req, Opts) ->
    {ok, cowboy_req:reply(Status, #{<<"content-type">> => <<Type/binary, "; charset=utf-8">>,
        <<"cache-control">> => <<"max-age=0, private, must-revalidate">>,
        <<"content-security-policy">> => <<"default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'">>,
        <<"referrer-policy">> => <<"no-referrer">>}, Body, Req), Opts}.

websocket_init(Address) ->
    Nonce = binary:encode_hex(crypto:strong_rand_bytes(32)),
    erlang:send_after(10000, self(), auth_timeout),
    schedule_ping(),
    {[text(#{op => challenge, v => 1, nonce => Nonce})],
     #{id => none, address => Address, nonce => Nonce, window => now_s(), count => 0, bytes => 0}}.

websocket_handle({text, Data}, S0) ->
    case count(byte_size(Data), S0) of
        #{count := Count, bytes := Bytes} = S when Count > ?MAX_MESSAGES; Bytes > ?MAX_BYTES -> close(<<"Rate limit">>, S);
        S -> try command(json:decode(Data), S) catch error:_ -> close(<<"Invalid protocol message">>, S) end
    end;
websocket_handle({binary, _}, S) -> close(<<"Text messages required">>, S);
websocket_handle(_, S) -> {[], S}.    % ping and pong

websocket_info(auth_timeout, #{id := none} = S) -> close(<<"Authentication timeout">>, S);
websocket_info(ping, S) -> schedule_ping(), {[ping], S};
%% Credentials are renewed at half their lifetime, on this connection only.
websocket_info(turn, S) -> {turn(S), S};
websocket_info({turn, Servers, Seconds}, S) ->
    erlang:send_after(Seconds * 1000, self(), turn),
    {[text(#{op => turn, v => 1, servers => Servers}) || Servers =/= []], S};
websocket_info(replaced, S) -> close(<<"Session replaced">>, S);
websocket_info({reception, Message}, S) -> {[text(Message)], S};
websocket_info(_, S) -> {[], S}.

command(#{<<"op">> := <<"hello">>, <<"v">> := 1, <<"id">> := Id, <<"signature">> := Signature},
        #{id := none, nonce := Nonce, address := Address} = S) ->
    64 = byte_size(Id),
    true = crypto:verify(eddsa, none, <<"beamaudio-reception/v1:", Nonce/binary>>, unhex(Signature), [unhex(Id), ed25519]),
    ok = ba_reception_sessions:attach(Id, self(), Address),
    Next = S#{id := Id},
    {[text(#{op => ready, v => 1, id => Id}) | turn(Next)], Next};
command(Message, #{id := Id} = S) when is_binary(Id) ->
    case ba_reception_sessions:command(Id, self(), Message) of
        ok -> {[], S};
        {error, Reason} -> {[text(#{op => error, error => Reason, request => maps:get(<<"request">>, Message, null)})], S}
    end.

%% Cloudflare's come later, as a message; our own relay's are signed here.
turn(#{id := Id, address := Address}) ->
    case ba_reception_cloudflare:enabled() of
        true -> ba_reception_cloudflare:ask(Id, Address), [];
        false ->
            case ba_reception_service:turn_credentials(Id) of
                none -> [];
                {Message, Ttl} -> erlang:send_after(Ttl div 2 * 1000, self(), turn), [text(Message)]
            end
    end.

%% Who to count: one IPv4 address or one IPv6 network. On Render the connection
%% comes from its proxy, which names the client; elsewhere anyone could set that header.
address(Req) ->
    {Peer, _} = cowboy_req:peer(Req),
    Named = case os:getenv("RENDER") of false -> undefined; _ -> cowboy_req:header(<<"cf-connecting-ip">>, Req) end,
    case is_binary(Named) andalso inet:parse_address(binary_to_list(Named)) of
        {ok, Ip} -> network(Ip);
        _ -> network(Peer)
    end.
network({A, B, C, D, _, _, _, _}) -> {A, B, C, D};
network(Ip) -> {v4, Ip}.

count(Size, #{window := Window, count := Count, bytes := Bytes} = S) ->
    case now_s() of
        Window -> S#{count := Count + 1, bytes := Bytes + Size};
        Now -> S#{window := Now, count := 1, bytes := Size}
    end.
%% At a random time per connection (60-90 s), so pings to many Devices never go
%% out together; still under the proxy's idle limit.
schedule_ping() -> erlang:send_after(60000 + rand:uniform(30000), self(), ping).
%% IDs are compared as text everywhere, so only upper-case hex is valid.
unhex(Hex) -> Hex = string:uppercase(Hex), binary:decode_hex(Hex).
text(Message) -> {text, json:encode(Message)}.
close(Reason, S) -> {[{close, 1008, Reason}], S}.
now_s() -> erlang:monotonic_time(second).

page() ->
    [<<"""
    <!doctype html><html lang="en"><meta charset="utf-8"><meta name="viewport" content="width=device-width">
    <title>BEAM Audio Reception</title><body style="font:18px system-ui;max-width:44rem;margin:4rem auto;padding:1rem">
    <h1>BEAM Audio Reception</h1><p>Reception authenticates Devices, introduces them and routes messages over their open WebSocket connections.</p>
    <p>In your app, set Reception’s WebSocket address (this origin with <code>/reception</code>),
    create a Session and share its invitation. Choose <strong>Join a Session</strong> in AVOIN and paste an invitation to join.</p>
    <p>Your Device controls its participation, audio and computing capacity. Reception introduces Devices; it does not carry audio or control their resources.</p>
    <p>Version
    """/utf8>>, " ", ba_reception_service:version(), "</p></body></html>"].
