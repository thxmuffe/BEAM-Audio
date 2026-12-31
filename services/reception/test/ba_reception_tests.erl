%% The running service over real WebSockets, and the relay's routing rules.
-module(ba_reception_tests).
-include_lib("eunit/include/eunit.hrl").
-export([init/2]).

service_test_() ->
    {setup, fun start/0, fun(_) -> application:stop(reception) end,
     [{"forged identity", fun forged/0}, {"identity in lower case", fun lower_case/0}, {"HTTP pages", fun pages/0},
      {"introduction and delivery", fun delivery_on_the_wire/0}, {"invalid messages", fun invalid/0},
      {"rate limit", fun rate/0}, {"a second connection replaces the first", fun replaced/0},
      {"TURN credentials", fun turn/0}, {"TURN credentials from Cloudflare", fun cloudflare/0}, {"mailboxes", fun mailboxes/0}, {"lookup", fun lookup/0},
      {"offline Devices in lookup", fun crowded_lookup/0},
      {"own network first", fun nearby_lookup/0}]}.

start() ->
    [os:unsetenv(V) || V <- ["BA_TURN_SECRET", "BA_TURN_CLOUDFLARE_KEY_ID", "BA_TURN_CLOUDFLARE_KEY", "BA_RECEPTION_BIND"]],
    os:putenv("PORT", "0"),
    {ok, _} = application:ensure_all_started([reception, gun]).

forged() ->
    {Conn, Stream, Nonce} = open(),
    ?assertEqual(64, byte_size(Nonce)),
    {Public, _} = crypto:generate_key(eddsa, ed25519),
    hello(Conn, Stream, binary:encode_hex(Public), binary:copy(<<"0">>, 128)),
    ?assertEqual({close, 1008, <<"Invalid protocol message">>}, frame(Conn)), gun:close(Conn).

lower_case() ->
    {Conn, Stream, Nonce} = open(),
    {Public, Private} = crypto:generate_key(eddsa, ed25519),
    hello(Conn, Stream, binary:encode_hex(Public, lowercase), sign(Nonce, Private)),
    ?assertMatch({close, 1008, _}, frame(Conn)), gun:close(Conn).

pages() ->
    ?assertMatch({200, #{<<"service">> := <<"Reception">>, <<"protocol">> := 1, <<"version">> := <<"0.", _/binary>>}}, begin {S, B} = get_("/health"), {S, json:decode(B)} end),
    {200, <<"<!doctype html>", _/binary>> = Page} = get_("/"),
    ?assertNotEqual(nomatch, binary:match(Page, <<"Version ", (ba_reception_service:version())/binary>>)),
    ?assertEqual({404, <<"Not found">>}, get_("/other")),
    {Conn, _, _} = open("/reception/"), gun:close(Conn).

delivery_on_the_wire() ->
    {A, As, AId, _} = device(), {B, Bs, BId, _} = device(),
    [Cap, Session, Request] = [hex(16) || _ <- [1, 2, 3]],
    send(A, As, #{op => open, mailbox => Cap, session => Session}),
    send(A, As, #{op => watch, nodes => [BId]}),
    presence(A, [BId]),
    send(B, Bs, #{op => lookup, mailbox => Cap, session => Session, request => Request}),
    ?assertEqual(#{<<"op">> => <<"found">>, <<"request">> => Request, <<"owners">> => [AId]}, message(B)),
    %% The payload arrives as it was sent, whatever it holds.
    Payload = #{<<"session">> => Session, <<"n">> => null, <<"t">> => true, <<"f">> => 1.5, <<"s">> => <<"ä€\n"/utf8>>, <<"l">> => [1, #{}]},
    send(B, Bs, #{op => send, to => AId, mailbox => Cap, payload => Payload}),
    ?assertEqual(#{<<"op">> => <<"delivery">>, <<"from">> => BId, <<"mailbox">> => Cap, <<"payload">> => Payload}, message(A)),
    send(B, Bs, #{op => send, to => hex(32), mailbox => Cap, payload => Payload}),
    ?assertEqual(#{<<"op">> => <<"error">>, <<"error">> => <<"unavailable">>, <<"request">> => null}, message(B)),
    gun:close(B),
    presence(A, []), gun:close(A).

invalid() ->
    [begin {C, S, _, _} = device(), gun:ws_send(C, S, Frame), ?assertEqual({close, 1008, Reason}, frame(C)), gun:close(C) end ||
        {Frame, Reason} <- [{{text, <<"{">>}, <<"Invalid protocol message">>}, {{text, <<"[]">>}, <<"Invalid protocol message">>},
                            {{binary, <<"x">>}, <<"Text messages required">>}]],
    %% Nothing but hello before authentication.
    {Conn, Stream, _} = open(),
    send(Conn, Stream, #{op => watch, nodes => []}),
    ?assertMatch({close, 1008, _}, frame(Conn)), gun:close(Conn).

%% Called directly: a client still sending may lose the close frame to a reset.
rate() ->
    Handle = fun(Count, Bytes) ->
        {[{close, 1008, Reason}], _} = ba_reception_socket:websocket_handle({text, <<"{">>},
            #{id => none, nonce => <<>>, window => erlang:monotonic_time(second), count => Count, bytes => Bytes}), Reason end,
    ?assertEqual(<<"Invalid protocol message">>, Handle(511, 8388607)),
    ?assertEqual(<<"Rate limit">>, Handle(512, 0)),
    ?assertEqual(<<"Rate limit">>, Handle(0, 8388608)).

replaced() ->
    Key = crypto:generate_key(eddsa, ed25519),
    {A, _, Id, _} = device(Key), {B, _, Id, _} = device(Key),
    ?assertEqual({close, 1008, <<"Session replaced">>}, frame(A)), gun:close(A), gun:close(B).

turn() ->
    Secret = binary:copy(<<"s">>, 32),
    application:set_env(reception, turn, #{secret => Secret, host => <<"turn.example">>, port => 3478, ttl => 2}),
    {Conn, _, Id, _} = device(),
    %% Once after ready, and again at half the lifetime.
    [begin
        #{<<"op">> := <<"turn">>, <<"v">> := 1, <<"servers">> := [Server]} = message(Conn),
        #{<<"host">> := <<"turn.example">>, <<"port">> := 3478, <<"username">> := User, <<"credential">> := Credential, <<"expires">> := Expires} = Server,
        ?assertEqual(<<(integer_to_binary(Expires))/binary, ":", Id/binary>>, User),
        ?assert(Expires > os:system_time(second)),
        ?assertEqual(base64:encode(crypto:mac(hmac, sha, Secret, User)), Credential)
     end || _ <- [1, 2]],
    application:set_env(reception, turn, undefined), gun:close(Conn).

%% A stand-in for Cloudflare that numbers the passwords it gives.
init(Req, Test) ->
    {ok, Body, _} = cowboy_req:read_body(Req),
    Test ! {asked, cowboy_req:path(Req), cowboy_req:header(<<"authorization">>, Req), json:decode(Body)},
    {Status, Reply} = receive_reply(Test),
    {ok, cowboy_req:reply(Status, #{}, Reply, Req), Test}.
receive_reply(Test) -> Test ! {reply_to, self()}, receive {reply, Status, Reply} -> {Status, Reply} after 2000 -> {500, <<>>} end.
answer(Status, Password) ->
    Asked = receive {asked, Path, Key, Body} -> {Path, Key, Body} after 2000 -> error(not_asked) end,
    receive {reply_to, Pid} -> Pid ! {reply, Status, json:encode(#{iceServers => [#{urls => [<<"stun:x">>]},
        #{urls => [<<"turn:x">>], username => <<"user">>, credential => Password}]})} end,
    Asked.

cloudflare() ->
    {ok, _} = cowboy:start_clear(cloudflare, [{ip, {127, 0, 0, 1}}, {port, 0}],
        #{env => #{dispatch => cowboy_router:compile([{'_', [{"/[...]", ?MODULE, self()}]}])}}),
    application:set_env(reception, cloudflare_url, "http://127.0.0.1:" ++ integer_to_list(ranch:get_port(cloudflare))),
    application:set_env(reception, turn_per_address, 3),
    os:putenv("BA_TURN_CLOUDFLARE_KEY_ID", "id"),
    ?assertNot(ba_reception_cloudflare:enabled()),
    os:putenv("BA_TURN_CLOUDFLARE_KEY", "key\n"),
    try
        Key = crypto:generate_key(eddsa, ed25519),
        {A, _, _, _} = device(Key),
        ?assertEqual({<<"/v1/turn/keys/id/credentials/generate-ice-servers">>, <<"Bearer key">>, #{<<"ttl">> => 14400}}, answer(201, <<"one">>)),
        #{<<"op">> := <<"turn">>, <<"servers">> := [Server]} = message(A),
        ?assertMatch(#{<<"host">> := <<"turn.cloudflare.com">>, <<"port">> := 3478, <<"username">> := <<"user">>, <<"credential">> := <<"one">>}, Server),
        ?assert(maps:get(<<"expires">>, Server) > os:system_time(second) + 14000), gun:close(A),
        %% The same Device again: the same password, and Cloudflare is not asked.
        {B, _, _, _} = device(Key),
        ?assertMatch(#{<<"servers">> := [Server]}, message(B)), gun:close(B),
        %% An error gives nothing and the connection stays.
        {C, Cs, _, _} = device(), answer(500, <<"two">>), nothing(C, Cs), gun:close(C),
        {D, _, _, _} = device(), answer(201, <<"three">>), ?assertMatch(#{<<"op">> := <<"turn">>}, message(D)), gun:close(D),
        %% New identities from one address: the fourth is over the limit.
        {E, Es, _, _} = device(), nothing(E, Es), gun:close(E),
        receive {asked, _, _, _} -> error(asked) after 0 -> ok end
    after
        [os:unsetenv(V) || V <- ["BA_TURN_CLOUDFLARE_KEY_ID", "BA_TURN_CLOUDFLARE_KEY"]],
        [application:unset_env(reception, V) || V <- [cloudflare_url, turn_per_address]],
        cowboy:stop_listener(cloudflare)
    end.
%% The next message is the answer to our own, not credentials.
nothing(Conn, Stream) ->
    timer:sleep(200), send(Conn, Stream, #{op => watch, nodes => [<<"bad">>]}),
    ?assertMatch(#{<<"op">> := <<"error">>}, message(Conn)).

%% Mailboxes bind the authenticated sender, recipient and Session; no offline queue.
mailboxes() ->
    [Owner, Sender] = [hex(32), hex(32)], [Cap, Session] = [hex(16), hex(16)],
    ok = ba_reception_sessions:attach(Owner, self()), ok = ba_reception_sessions:attach(Sender, self()),
    Command = fun(Id, M) -> ba_reception_sessions:command(Id, self(), M) end,
    ok = Command(Owner, #{<<"op">> => <<"open">>, <<"mailbox">> => Cap, <<"session">> => Session}),
    Envelope = #{<<"op">> => <<"send">>, <<"to">> => Owner, <<"mailbox">> => Cap, <<"payload">> => #{<<"session">> => Session, <<"from">> => <<"forged">>}},
    ok = Command(Sender, Envelope),
    receive {reception, #{op := <<"delivery">>, from := Sender, mailbox := Cap}} -> ok after 1000 -> error(no_delivery) end,
    ?assertEqual({error, unavailable}, Command(Sender, Envelope#{<<"mailbox">> := <<"wrong">>})),
    ?assertEqual({error, unavailable}, Command(Sender, Envelope#{<<"payload">> := #{<<"session">> => <<"wrong">>}})),
    ?assertEqual({error, unauthenticated}, ba_reception_sessions:command(Sender, spawn(fun() -> ok end), Envelope)),
    ok = Command(Owner, #{<<"op">> => <<"close">>, <<"mailbox">> => Cap}),
    ?assertEqual({error, unavailable}, Command(Sender, Envelope)).

lookup() ->
    {Find, Cap, Session} = finder(),
    ?assertEqual([], Find()),
    [{First, FirstPid}, {Closed, ClosedPid}] = Owners = [owner(Cap, Session) || _ <- [1, 2]],
    ?assertEqual(lists:sort([First, Closed]), lists:sort(Find())),
    stop(ClosedPid),
    ?assertEqual([First], Find()),
    %% Authenticating again does not bring back the old advertisements.
    ok = ba_reception_sessions:attach(First, FirstPid),
    ?assertEqual([], Find()), [exit(P, kill) || {_, P} <- Owners].

%% Up to eight live owners are introduced; stopped ones cannot crowd them out.
crowded_lookup() ->
    {Find, Cap, Session} = finder(),
    {Live, Stopped} = lists:split(2, [owner(Cap, Session) || _ <- lists:seq(1, 32)]),
    ?assertEqual(8, length(Find())),
    [stop(P) || {_, P} <- Stopped],
    ?assertEqual(lists:sort([Id || {Id, _} <- Live]), lists:sort(Find())), [exit(P, kill) || {_, P} <- Live].

%% Devices on the asker's network are introduced among many others, and the
%% others still fill at least half.
nearby_lookup() ->
    {Find, Cap, Session} = finder(home),
    Far = [owner(Cap, Session, away) || _ <- lists:seq(1, 30)],
    Near = [owner(Cap, Session, home) || _ <- lists:seq(1, 4)],
    NearIds = [Id || {Id, _} <- Near],
    [First | _] = Found = Find(),
    ?assert(lists:member(First, NearIds)),
    ?assertEqual(8, length(lists:usort(Found))),
    ?assertEqual(4, length([Id || Id <- Found, lists:member(Id, NearIds)])),
    [exit(P, kill) || {_, P} <- Far ++ Near].

finder() -> finder(undefined).
finder(Network) ->
    [Cap, Session, Request, Client] = [hex(16), hex(16), hex(16), hex(32)],
    ok = ba_reception_sessions:attach(Client, self(), Network),
    {fun() ->
        ok = ba_reception_sessions:command(Client, self(), #{<<"op">> => <<"lookup">>, <<"mailbox">> => Cap, <<"session">> => Session, <<"request">> => Request}),
        receive {reception, #{op := <<"found">>, request := Request, owners := Owners}} -> Owners after 1000 -> error(no_answer) end
     end, Cap, Session}.
owner(Cap, Session) -> owner(Cap, Session, undefined).
owner(Cap, Session, Network) ->
    Id = hex(32), Pid = spawn(fun() -> timer:sleep(infinity) end),
    ok = ba_reception_sessions:attach(Id, Pid, Network),
    ok = ba_reception_sessions:command(Id, Pid, #{<<"op">> => <<"open">>, <<"mailbox">> => Cap, <<"session">> => Session}),
    {Id, Pid}.
stop(Pid) -> Ref = monitor(process, Pid), exit(Pid, kill), receive {'DOWN', Ref, _, _, _} -> ok end.

%% A Device's connection: the challenge, then an authenticated one.
open() -> open("/reception").
open(Path) ->
    {ok, Conn} = gun:open("127.0.0.1", ranch:get_port(reception), #{protocols => [http], retry => 0}),
    {ok, http} = gun:await_up(Conn),
    Stream = gun:ws_upgrade(Conn, Path),
    receive {gun_upgrade, Conn, Stream, _, _} -> ok after 2000 -> error(no_upgrade) end,
    #{<<"op">> := <<"challenge">>, <<"v">> := 1, <<"nonce">> := Nonce} = message(Conn),
    {Conn, Stream, Nonce}.
device() -> device(crypto:generate_key(eddsa, ed25519)).
device({Public, Private}) ->
    {Conn, Stream, Nonce} = open(), Id = binary:encode_hex(Public),
    hello(Conn, Stream, Id, sign(Nonce, Private)),
    #{<<"op">> := <<"ready">>, <<"v">> := 1, <<"id">> := Id} = message(Conn),
    {Conn, Stream, Id, Nonce}.
hello(Conn, Stream, Id, Signature) -> send(Conn, Stream, #{op => hello, v => 1, id => Id, signature => Signature}).
sign(Nonce, Private) -> binary:encode_hex(crypto:sign(eddsa, none, <<"beamaudio-reception/v1:", Nonce/binary>>, [Private, ed25519])).
send(Conn, Stream, Message) -> gun:ws_send(Conn, Stream, {text, json:encode(Message)}).
message(Conn) -> {text, Data} = frame(Conn), json:decode(Data).
%% Presence comes whenever any Device connects or leaves: read on its own.
frame(Conn) ->
    receive {gun_ws, Conn, _, Frame} -> case online(Frame) of none -> Frame; _ -> frame(Conn) end
    after 3000 -> error(no_frame) end.
presence(Conn, Online) ->
    receive {gun_ws, Conn, _, Frame} -> case online(Frame) of Online -> ok; _ -> presence(Conn, Online) end
    after 3000 -> error(no_presence) end.
online({text, Data}) -> case json:decode(Data) of #{<<"op">> := <<"presence">>, <<"online">> := Online} -> Online; _ -> none end;
online(_) -> none.
get_(Path) ->
    {ok, Conn} = gun:open("127.0.0.1", ranch:get_port(reception), #{protocols => [http], retry => 0}),
    Stream = gun:get(Conn, Path), {response, nofin, Status, _} = gun:await(Conn, Stream),
    {ok, Body} = gun:await_body(Conn, Stream), gun:close(Conn), {Status, Body}.
hex(Bytes) -> binary:encode_hex(crypto:strong_rand_bytes(Bytes)).
